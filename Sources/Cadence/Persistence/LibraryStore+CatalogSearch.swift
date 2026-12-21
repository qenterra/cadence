import Foundation

typealias LibraryCatalogSearchLoader = @Sendable (
    _ repository: LibraryRepository,
    _ query: String
) async throws -> CatalogSearchResults

extension LibraryStore {
    func loadNextCatalogSearchGroup(
        _ group: CatalogSearchGroup
    ) async {
        guard
            !isCatalogSearching,
            !loadingCatalogSearchGroups.contains(group),
            let cursor = catalogSearchCursor(for: group)
        else {
            return
        }
        let generation = catalogSearchGeneration
        let query = catalogSearchQuery
        loadingCatalogSearchGroups.insert(group)
        defer {
            if generation == catalogSearchGeneration {
                loadingCatalogSearchGroups.remove(group)
            }
        }
        do {
            let repository = try requireRepository()
            try await appendCatalogSearchPage(
                group,
                repository: repository,
                query: query,
                cursor: cursor,
                generation: generation
            )
        } catch {
            guard generation == catalogSearchGeneration else {
                return
            }
            recordOperationFailure(.catalogSearch, error: error)
        }
    }

    private func catalogSearchCursor(
        for group: CatalogSearchGroup
    ) -> LibraryPageCursor? {
        switch group {
        case .artists: catalogSearchResults.artistCursor
        case .albums: catalogSearchResults.albumCursor
        case .tags: catalogSearchResults.tagCursor
        case .tracks: catalogSearchResults.trackCursor
        case .lyrics: nil
        }
    }

    private func appendCatalogSearchPage(
        _ group: CatalogSearchGroup,
        repository: LibraryRepository,
        query: String,
        cursor: LibraryPageCursor,
        generation: Int
    ) async throws {
        if let page = try await catalogSubstringIndex?.search(
            repository: repository,
            query: query,
            limit: LibraryRepository.maximumPageSize,
            group: group,
            after: cursor
        ) {
            guard isCurrentCatalogSearch(query, generation: generation) else { return }
            appendIndexedCatalogSearchPage(page, group: group)
            return
        }
        switch group {
        case .artists:
            let page = try await repository.artistsPage(after: cursor, search: query)
            guard isCurrentCatalogSearch(query, generation: generation) else {
                return
            }
            catalogSearchResults.artists.append(contentsOf: page.items)
            catalogSearchResults.artistCursor = page.nextCursor
        case .albums:
            let page = try await repository.albumsPage(after: cursor, search: query)
            guard isCurrentCatalogSearch(query, generation: generation) else {
                return
            }
            catalogSearchResults.albums.append(contentsOf: page.items)
            catalogSearchResults.albumCursor = page.nextCursor
        case .tags:
            let page = try await repository.tagsPage(after: cursor, search: query)
            guard isCurrentCatalogSearch(query, generation: generation) else {
                return
            }
            catalogSearchResults.tags.append(contentsOf: page.items)
            catalogSearchResults.tagCursor = page.nextCursor
        case .tracks:
            try await appendFallbackTrackPage(repository, query: query, cursor: cursor, generation: generation)
        case .lyrics:
            break
        }
    }

    private func appendFallbackTrackPage(
        _ repository: LibraryRepository, query: String, cursor: LibraryPageCursor, generation: Int
    ) async throws {
        let page = try await repository.tracksPage(after: cursor, search: query)
        guard isCurrentCatalogSearch(query, generation: generation) else {
            return
        }
        if !page.items.isEmpty {
            catalogSearchResults.tracks.append(contentsOf: page.items)
            catalogSearchTracksContentClock.advance()
        }
        catalogSearchResults.trackCursor = page.nextCursor
    }

    private func appendIndexedCatalogSearchPage(_ page: CatalogSearchResults, group: CatalogSearchGroup) {
        switch group {
        case .tracks:
            catalogSearchResults.tracks.append(contentsOf: page.tracks)
            catalogSearchResults.trackCursor = page.trackCursor
            if !page.tracks.isEmpty {
                catalogSearchTracksContentClock.advance()
            }
        case .albums:
            catalogSearchResults.albums.append(contentsOf: page.albums)
            catalogSearchResults.albumCursor = page.albumCursor
        case .artists:
            catalogSearchResults.artists.append(contentsOf: page.artists)
            catalogSearchResults.artistCursor = page.artistCursor
        case .tags:
            catalogSearchResults.tags.append(contentsOf: page.tags)
            catalogSearchResults.tagCursor = page.tagCursor
        case .lyrics:
            break
        }
    }

    private func isCurrentCatalogSearch(
        _ query: String,
        generation: Int
    ) -> Bool {
        generation == catalogSearchGeneration
            && query == catalogSearchQuery
    }
}
