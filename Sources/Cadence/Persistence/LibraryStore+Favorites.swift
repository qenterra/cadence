import Foundation

typealias LibraryTrackFavoriteOperation = @Sendable (
    _ repository: LibraryRepository,
    _ id: UUID,
    _ isFavorite: Bool
) async throws -> LibraryTrackProjection

typealias LibraryFavoriteAlbumsPageLoader = @Sendable (
    _ repository: LibraryRepository
) async throws -> LibraryPage<LibraryAlbumProjection>

typealias LibraryFavoriteArtistsPageLoader = @Sendable (
    _ repository: LibraryRepository
) async throws -> LibraryPage<LibraryArtistProjection>

extension LibraryStore {
    func setTrackFavorite(
        id: UUID,
        isFavorite: Bool,
        operation: LibraryTrackFavoriteOperation? = nil
    ) async throws -> LibraryTrackProjection {
        let context = captureLibraryContext()
        let repository = try requireRepository()
        let projection: LibraryTrackProjection
        do {
            projection = if let operation {
                try await operation(repository, id, isFavorite)
            } else {
                try await repository.setTrackFavorite(
                    id: id,
                    isFavorite: isFavorite
                )
            }
        } catch {
            guard isCurrentLibraryContext(context) else {
                throw CancellationError()
            }
            throw error
        }
        guard isCurrentLibraryContext(context) else {
            return projection
        }
        HomeFavoriteRecencyStore.recordTrack(
            projection.id,
            isFavorite: projection.isFavorite
        )
        publishTrackProjection(
            projection,
            updatesResidentFavorite: false
        )
        await synchronizeFavoriteTrackMutation(
            projection,
            repository: repository,
            context: context
        )
        return projection
    }

    func setAlbumFavorite(
        id: UUID,
        isFavorite: Bool,
        firstPageLoader: LibraryFavoriteAlbumsPageLoader = {
            try $0.favoriteAlbumsPage()
        }
    ) async throws -> LibraryAlbumProjection {
        let context = captureLibraryContext()
        let repository = try requireRepository()
        let projection: LibraryAlbumProjection
        do {
            projection = try await repository.setAlbumFavorite(
                id: id,
                isFavorite: isFavorite
            )
        } catch {
            guard isCurrentLibraryContext(context) else {
                throw CancellationError()
            }
            throw error
        }
        guard isCurrentLibraryContext(context) else {
            return projection
        }
        publishFavoriteAlbumProjectionInBaseSources(projection)
        await synchronizeFavoriteAlbumMutation(
            projection,
            repository: repository,
            context: context,
            firstPageLoader: firstPageLoader
        )
        return projection
    }

    func setArtistFavorite(
        id: UUID,
        isFavorite: Bool,
        firstPageLoader: LibraryFavoriteArtistsPageLoader = {
            try $0.favoriteArtistsPage()
        }
    ) async throws -> LibraryArtistProjection {
        let context = captureLibraryContext()
        let repository = try requireRepository()
        let projection: LibraryArtistProjection
        do {
            projection = try await repository.setArtistFavorite(
                id: id,
                isFavorite: isFavorite
            )
        } catch {
            guard isCurrentLibraryContext(context) else {
                throw CancellationError()
            }
            throw error
        }
        guard isCurrentLibraryContext(context) else {
            return projection
        }
        publishFavoriteArtistProjectionInBaseSources(projection)
        await synchronizeFavoriteArtistMutation(
            projection,
            repository: repository,
            context: context,
            firstPageLoader: firstPageLoader
        )
        return projection
    }

    func isTrackFavorite(_ id: UUID) -> Bool {
        favoriteTrackIDs.contains(id)
    }
}

extension LibraryStore {
    func publishTrackProjection(_ projection: LibraryTrackProjection) {
        publishTrackProjection(projection, updatesResidentFavorite: true)
    }

    func reloadFavoriteTrackFirstPage(
        repository: LibraryRepository,
        context: LibraryStoreContext,
        generation: UInt64
    ) async {
        isReplacingFavoriteTrackPage = true
        defer {
            if generation == favoriteTrackPageGeneration {
                isReplacingFavoriteTrackPage = false
            }
        }
        do {
            let page = try await repository.favoriteTracksPage()
            guard generation == favoriteTrackPageGeneration, isCurrentLibraryContext(context) else { return }
            replaceFavoriteTracksContent(with: page.items)
            favoriteTrackCursor = page.nextCursor
        } catch {
            guard generation == favoriteTrackPageGeneration, isCurrentLibraryContext(context) else { return }
            recordOperationFailure(.favoriteCatalog, error: error)
        }
    }

    func publishRenamedTrackProjection(_ projection: LibraryTrackProjection, wasFavorite: Bool) {
        cacheResidentTrackOverrides([projection])
        if let window = allTracksWindow, window.query.sort.field != .song, window.query.search.isEmpty {
            window.replace(projection)
        }
        if let window = favoriteTracksWindow, !wasFavorite || window.query.sort.field != .song {
            window.replace(projection)
        }
        publishTrackProjection(projection, updatesResidentFavorite: true, updatesWindows: false)
    }

    func publishTrackProjections(_ projections: [LibraryTrackProjection]) {
        guard !projections.isEmpty else { return }
        cacheResidentTrackOverrides(projections)
        allTracksWindow?.replace(projections)
        favoriteTracksWindow?.replace(projections)
        publishTrackProjectionBatch(Dictionary(uniqueKeysWithValues: projections.map { ($0.id, $0) }))
    }
}

private extension LibraryStore {
    func publishTrackProjection(
        _ projection: LibraryTrackProjection,
        updatesResidentFavorite: Bool,
        updatesWindows: Bool = true
    ) {
        if updatesWindows {
            cacheResidentTrackOverrides([projection])
            allTracksWindow?.replace(projection)
            favoriteTracksWindow?.replace(projection)
        }
        publishTrackProjectionInResidentSources(projection)
        publishTrackProjectionInPlaybackQueue(projection)
        publishTrackProjectionInSmartCollections(projection)
        if updatesResidentFavorite {
            publishTrackProjectionInFavorites(projection)
        }
    }

    func publishTrackProjectionBatch(_ replacements: [UUID: LibraryTrackProjection]) {
        if tracks.replaceMatchingTracks(from: replacements) {
            tracksContentClock.advance()
        }
        if favoriteTracks.replaceMatchingTracks(from: replacements) {
            favoriteTracksContentClock.advance()
        }
        if browserTracks.replaceMatchingTracks(from: replacements) {
            browserTracksContentClock.advance()
        }
        if selectedPlaylistTracks.replaceMatchingTracks(from: replacements) {
            selectedPlaylistTracksContentClock.advance()
        }
        selectedPlaylistWindow?.replace(Array(replacements.values))
        if catalogSearchResults.tracks.replaceMatchingTracks(from: replacements) {
            catalogSearchTracksContentClock.advance()
        }
        recentlyPlayedTracks.replaceMatchingTracks(from: replacements)

        let queue = playbackQueueTracks.map { item in
            guard let projection = replacements[item.id] else { return item }
            return PlaybackQueueTrackProjection(id: item.id, state: .available(projection))
        }
        if queue != playbackQueueTracks {
            playbackQueueTracks = queue
        }
        for key in Array(smartCollectionResults.keys) {
            guard var result = smartCollectionResults[key],
                  result.tracks.replaceMatchingTracks(from: replacements) else {
                continue
            }
            result.contentVersion = result.contentVersion.advanced()
            smartCollectionResults[key] = result
        }
    }

    func cacheResidentTrackOverrides(_ projections: [LibraryTrackProjection]) {
        guard residentTrackCatalogTask != nil else { return }
        for projection in projections {
            residentTrackCatalogOverrides[projection.id] = projection
        }
    }

    func publishTrackProjectionInResidentSources(
        _ projection: LibraryTrackProjection
    ) {
        if tracks.replaceElement(id: projection.id, with: projection) {
            tracksContentClock.advance()
        }
        if browserTracks.replaceElement(id: projection.id, with: projection) {
            browserTracksContentClock.advance()
        }
        if selectedPlaylistTracks.replaceElement(
            id: projection.id,
            with: projection
        ) {
            selectedPlaylistTracksContentClock.advance()
        }
        selectedPlaylistWindow?.replace(projection)
        if catalogSearchResults.tracks.replaceElement(
            id: projection.id,
            with: projection
        ) {
            catalogSearchTracksContentClock.advance()
        }
        recentlyPlayedTracks.replaceElement(id: projection.id, with: projection)
    }

    func publishTrackProjectionInPlaybackQueue(
        _ projection: LibraryTrackProjection
    ) {
        let updatedPlaybackQueueTracks = playbackQueueTracks.map { item in
            guard item.id == projection.id else {
                return item
            }
            return PlaybackQueueTrackProjection(
                id: projection.id,
                state: .available(projection)
            )
        }
        if updatedPlaybackQueueTracks != playbackQueueTracks {
            playbackQueueTracks = updatedPlaybackQueueTracks
        }
    }

    func publishTrackProjectionInSmartCollections(
        _ projection: LibraryTrackProjection
    ) {
        for key in smartCollectionResults.keys {
            guard var result = smartCollectionResults[key] else {
                continue
            }
            if result.tracks.replaceElement(
                id: projection.id,
                with: projection
            ) {
                result.contentVersion = result.contentVersion.advanced()
                smartCollectionResults[key] = result
            }
        }
    }

    func publishTrackProjectionInFavorites(
        _ projection: LibraryTrackProjection
    ) {
        if favoriteTracks.replaceElement(
            id: projection.id,
            with: projection
        ) {
            favoriteTracksContentClock.advance()
        }
    }

    func synchronizeFavoriteTrackMutation(
        _ projection: LibraryTrackProjection,
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async {
        guard isCurrentLibraryContext(context) else {
            return
        }
        let membershipChanged = favoriteTrackIDs.contains(projection.id)
            != projection.isFavorite
        guard membershipChanged else {
            if favoriteTracks.replaceElement(
                id: projection.id,
                with: projection
            ) {
                favoriteTracksContentClock.advance()
            }
            return
        }

        favoriteTracksWindowContentVersion = favoriteTracksWindowContentVersion.advanced()
        favoriteTrackPageGeneration &+= 1
        let generation = favoriteTrackPageGeneration
        isLoadingNextFavoriteTracks = false

        if projection.isFavorite {
            favoriteTrackIDs.insert(projection.id)
        } else {
            favoriteTrackIDs.remove(projection.id)
        }

        guard favoriteTrackCursor != nil || isReplacingFavoriteTrackPage else {
            updateCompleteFavoriteTrackSnapshot(with: projection)
            return
        }
        await reloadFavoriteTrackFirstPage(repository: repository, context: context, generation: generation)
    }

    func updateCompleteFavoriteTrackSnapshot(
        with projection: LibraryTrackProjection
    ) {
        if projection.isFavorite {
            if favoriteTracks.upsert(
                projection,
                sortedBy: {
                    $0.title.localizedStandardCompare($1.title)
                        == .orderedAscending
                }
            ) {
                favoriteTracksContentClock.advance()
            }
        } else {
            let previousCount = favoriteTracks.count
            favoriteTracks.removeAll { $0.id == projection.id }
            if favoriteTracks.count != previousCount {
                favoriteTracksContentClock.advance()
            }
        }
    }
}

private extension Array where Element: Identifiable & Equatable, Element.ID == UUID {
    @discardableResult
    mutating func replaceElement(id: UUID, with replacement: Element) -> Bool {
        guard let index = firstIndex(where: { $0.id == id }), self[index] != replacement else {
            return false
        }
        self[index] = replacement
        return true
    }

    @discardableResult
    mutating func upsert(
        _ element: Element,
        sortedBy areInIncreasingOrder: (Element, Element) -> Bool
    ) -> Bool {
        let before = self
        if let index = firstIndex(where: { $0.id == element.id }) {
            self[index] = element
        } else {
            append(element)
        }
        sort(by: areInIncreasingOrder)
        return self != before
    }
}

private extension [LibraryTrackProjection] {
    @discardableResult
    mutating func replaceMatchingTracks(from replacements: [UUID: Element]) -> Bool {
        var changed = false
        for index in indices {
            guard let replacement = replacements[self[index].id], replacement != self[index] else { continue }
            self[index] = replacement
            changed = true
        }
        return changed
    }
}
