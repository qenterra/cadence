import Foundation
import QenTerraFoundation

struct InitialLibrarySnapshot: Sendable {
    let tracks: LibraryPage<LibraryTrackProjection>
    let favoriteTracks: LibraryPage<LibraryTrackProjection>
    let favoriteTrackIDs: [UUID]
    let recentlyPlayedTracks: [LibraryTrackProjection]
    let artists: LibraryPage<LibraryArtistProjection>
    let favoriteArtists: LibraryPage<LibraryArtistProjection>
    let albums: LibraryPage<LibraryAlbumProjection>
    let favoriteAlbums: LibraryPage<LibraryAlbumProjection>
    let tags: LibraryPage<LibraryTagProjection>
    let counts: LibraryCatalogCounts
    let trashOperations: [LibraryTrashProjection]
}

typealias InitialLibrarySnapshotLoader = @Sendable (
    _ repository: LibraryRepository
) async throws -> InitialLibrarySnapshot

typealias LibraryTrackPageLoader = @Sendable (
    _ query: LibraryTrackQuery,
    _ cursor: LibraryPageCursor?
) async throws -> LibraryPage<LibraryTrackProjection>

extension LibraryStore {
    func loadInitialLibrary(
        snapshotLoader: InitialLibrarySnapshotLoader? = nil
    ) async {
        initialLibraryLoadGeneration &+= 1
        let generation = initialLibraryLoadGeneration
        let context = captureLibraryContext()
        guard mode == .production else {
            resetLibrary(availability: .empty)
            return
        }

        availability = .loading
        do {
            let repository = try requireRepository()
            let snapshot = if let snapshotLoader {
                try await snapshotLoader(repository)
            } else {
                try await initialSnapshot(from: repository)
            }
            guard
                generation == initialLibraryLoadGeneration,
                isCurrentLibraryContext(context)
            else {
                return
            }
            apply(snapshot)
            await synchronizeLyricsSearch(for: context)
        } catch {
            guard
                generation == initialLibraryLoadGeneration,
                isCurrentLibraryContext(context)
            else {
                return
            }
            resetLibrary(
                availability: .failed(
                    LibraryStoreFailure(message: error.localizedDescription)
                )
            )
        }
    }

    func loadLibraryForLaunch(destination: NavigationDestination) async {
        let context = captureLibraryContext()
        initialLibraryLoadGeneration &+= 1
        let generation = initialLibraryLoadGeneration
        availability = .loading
        do {
            let repository = try requireRepository()
            let counts = try await repository.catalogCounts()
            guard generation == initialLibraryLoadGeneration, isCurrentLibraryContext(context) else { return }
            catalogCounts = counts
            let primary = destination.refreshScope
            if primary == .allTracks {
                await replaceTracks(query: .allTracks, preservingRows: true)
            } else if let primary {
                await refresh(primary)
            }
            guard generation == initialLibraryLoadGeneration, isCurrentLibraryContext(context) else { return }
            hasPublishedInitialCatalog = true
            availability = .ready
            scheduleLaunchHydration(excluding: primary, context: context)
        } catch {
            guard generation == initialLibraryLoadGeneration, isCurrentLibraryContext(context) else { return }
            resetLibrary(availability: .failed(LibraryStoreFailure(message: error.localizedDescription)))
        }
    }

    func refreshAfterMetadataRepair(
        repairedCount: Int,
        context: LibraryStoreContext? = nil
    ) async {
        let context = context ?? captureLibraryContext()
        guard
            repairedCount > 0,
            isCurrentLibraryContext(context)
        else {
            return
        }
        await refreshAfterSemanticTrackMutation(context: context)
    }

    func refreshAfterSemanticTrackMutation(
        context: LibraryStoreContext? = nil
    ) async {
        let context = context ?? captureLibraryContext()
        guard isCurrentLibraryContext(context) else {
            return
        }
        let refresh = retireActiveTrackSourcesForSemanticRefresh()
        advanceAllTracksWindowContentVersion()
        await loadInitialLibrary()
        guard
            isCurrentLibraryContext(context),
            availability == .ready
        else {
            return
        }
        await reloadActiveTrackSources(after: refresh, context: context)
    }

    func refreshAfterTrackRename(
        _ renamed: LibraryTrackProjection,
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async {
        guard isCurrentLibraryContext(context) else { return }
        initialLibraryLoadGeneration &+= 1
        if availability == .loading {
            availability = .ready
        }
        let wasFavorite = favoriteTrackIDs.contains(renamed.id)
        publishRenamedTrackProjection(renamed, wasFavorite: wasFavorite)
        invalidateRenamedTrackOrder(includingFavorites: wasFavorite)
        let albumID = browserAlbumID
        let browserSort = browserTrackSort
        let search = activeCatalogSearchQuery
        let activeRule = smartCollectionResults.keys.first
        async let tracks: Void = reloadTrackPageAfterRename(context: context)
        async let favorites: Void = reloadFavoritePageAfterRename(
            repository: repository,
            context: context,
            needed: wasFavorite
        )
        async let browser: Void = reloadAlbumPageAfterRename(
            albumID: albumID,
            sort: browserSort,
            track: renamed,
            context: context
        )
        async let results: Void = reloadSearchAfterRename(search, context: context)
        async let smart: Void = reloadSmartCollectionAfterRename(activeRule, context: context)
        _ = await (tracks, favorites, browser, results, smart)
    }

    func resetLibraryContent(
        availability: LibraryAvailability
    ) {
        resetLibrary(availability: availability)
    }
}

extension LibraryStore {
    func configureLyricsSearch(
        package: ManagedLibraryPackage?,
        repository: LibraryRepository
    ) {
        guard let package else {
            lyricsSearchIndexer = nil
            lyricsSearchIndexState = .unavailable
            return
        }
        do {
            lyricsSearchIndexer = try LyricsSearchIndexer(
                package: package,
                repository: repository
            )
            lyricsSearchIndexState = .idle
        } catch {
            lyricsSearchIndexer = nil
            lyricsSearchIndexState = .failed(error.localizedDescription)
        }
    }
}

private extension LibraryStore {
    func scheduleLaunchHydration(excluding primary: LibraryRefreshScope?, context: LibraryStoreContext) {
        _ = startAttachmentTask(context: context) { [weak self] in
            guard let self else { return }
            let completed: Set<LibraryRefreshScope> = switch primary {
            case .library: [.allTracks, .albums, .artists]
            case .home: [.favorites]
            case let scope?: [scope]
            case nil: []
            }
            let scopes: [LibraryRefreshScope] = [.allTracks, .favorites, .albums, .artists, .tags, .trash]
            for scope in scopes where !completed.contains(scope) {
                try Task.checkCancellation()
                guard self.isCurrentLibraryContext(context) else { return }
                await self.hydrateSecondaryScope(scope)
                await Task.yield()
            }
            guard isCurrentLibraryContext(context) else { return }
            if primary != .home, let repository = context.repository,
               let recent = try? await repository.recentlyPlayedTracks(),
               isCurrentLibraryContext(context), recentlyPlayedTracks.isEmpty {
                recentlyPlayedTracks = recent
            }
            try Task.checkCancellation()
            warmCatalogSubstringIndex()
            await synchronizeLyricsSearch(for: context)
        }
    }

    func hydrateSecondaryScope(_ scope: LibraryRefreshScope) async {
        switch scope {
        case .allTracks:
            if tracks.isEmpty, trackQuery == .allTracks, catalogCounts.liveTrackCount > 0 {
                await replaceTracks(query: .allTracks, preservingRows: true)
            }
        case .favorites:
            await loadFavoriteCatalog()
        default:
            await refresh(scope)
        }
    }

    func reloadTrackPageAfterRename(context: LibraryStoreContext) async {
        guard isCurrentLibraryContext(context), trackQuery.sort.field == .song || !trackQuery.search.isEmpty else {
            return
        }
        await replaceTracks(query: trackQuery, preservingRows: true)
    }

    func reloadFavoritePageAfterRename(
        repository: LibraryRepository,
        context: LibraryStoreContext,
        needed: Bool
    ) async {
        guard needed, isCurrentLibraryContext(context) else { return }
        favoriteTrackPageGeneration &+= 1
        let generation = favoriteTrackPageGeneration
        isLoadingNextFavoriteTracks = false
        await reloadFavoriteTrackFirstPage(repository: repository, context: context, generation: generation)
    }

    func reloadAlbumPageAfterRename(
        albumID: UUID?,
        sort: LibraryTrackSort,
        track: LibraryTrackProjection,
        context: LibraryStoreContext
    ) async {
        guard let albumID, albumID == track.albumID, albumID == browserAlbumID, sort == browserTrackSort,
              sort.field == .song, isCurrentLibraryContext(context) else { return }
        await browseTracks(albumID: albumID, sort: sort, preservingRows: true)
    }

    func reloadSearchAfterRename(_ search: String?, context: LibraryStoreContext) async {
        guard let search, search == catalogSearchQuery, isCurrentLibraryContext(context) else { return }
        await searchCatalog(search)
    }

    func reloadSmartCollectionAfterRename(_ rule: SmartCollectionRuleGroup?, context: LibraryStoreContext) async {
        guard let rule, smartCollectionResults[rule] != nil, isCurrentLibraryContext(context) else { return }
        await loadSmartCollectionResult(rule: rule)
    }

    func initialSnapshot(
        from repository: LibraryRepository
    ) async throws -> InitialLibrarySnapshot {
        async let tracks = repository.tracksPage()
        async let favoriteTracks = repository.favoriteTracksPage()
        async let favoriteTrackIDs = repository.favoriteTrackIDs()
        async let recentlyPlayedTracks = repository.recentlyPlayedTracks()
        async let artists = repository.artistsPage()
        async let favoriteArtists = repository.favoriteArtistsPage()
        async let albums = repository.albumsPage()
        async let favoriteAlbums = repository.favoriteAlbumsPage()
        async let tags = repository.tagsPage()
        async let counts = repository.catalogCounts()
        async let trash = repository.trashOperations(
            location: managedPackage?.location
        )
        return try await InitialLibrarySnapshot(
            tracks: tracks,
            favoriteTracks: favoriteTracks,
            favoriteTrackIDs: favoriteTrackIDs,
            recentlyPlayedTracks: recentlyPlayedTracks,
            artists: artists,
            favoriteArtists: favoriteArtists,
            albums: albums,
            favoriteAlbums: favoriteAlbums,
            tags: tags,
            counts: counts,
            trashOperations: trash
        )
    }

    func apply(_ snapshot: InitialLibrarySnapshot) {
        if residentTrackCatalogTask != nil {
            advanceAllTracksWindowContentVersion()
        }
        trackRequestGeneration += 1
        favoriteTrackPageGeneration &+= 1
        isLoadingNextFavoriteTracks = false
        isReplacingFavoriteTrackPage = false
        replaceTracksContent(with: snapshot.tracks.items)
        replaceFavoriteTracksContent(with: snapshot.favoriteTracks.items)
        favoriteTrackIDs = Set(snapshot.favoriteTrackIDs)
        favoriteTrackCursor = snapshot.favoriteTracks.nextCursor
        recentlyPlayedTracks = snapshot.recentlyPlayedTracks
        trackCursor = snapshot.tracks.nextCursor
        trackQuery = .allTracks
        searchQuery = ""
        isLoadingNextTracks = false
        artists = snapshot.artists.items
        artistCursor = snapshot.artists.nextCursor
        favoriteArtists = snapshot.favoriteArtists.items
        favoriteArtistCursor = snapshot.favoriteArtists.nextCursor
        albums = snapshot.albums.items
        albumCursor = snapshot.albums.nextCursor
        favoriteAlbums = snapshot.favoriteAlbums.items
        favoriteAlbumCursor = snapshot.favoriteAlbums.nextCursor
        tags = snapshot.tags.items
        tagCursor = snapshot.tags.nextCursor
        tagGeneration &+= 1
        catalogCounts = snapshot.counts
        trashOperations = snapshot.trashOperations
        hasPublishedInitialCatalog = true
        availability = .ready
    }
}
