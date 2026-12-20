import Foundation
import QenTerraFoundation

struct SemanticTrackSourceRefresh: Sendable {
    let browserAlbumID: UUID?
    let browserSort: LibraryTrackSort
    let browserGeneration: Int
    let playlistID: UUID?
    let playlistGeneration: UInt64
    let catalogSearchQuery: String?
    let catalogSearchGeneration: Int
    let playbackQueueIDs: [UUID]
    let playbackQueueGeneration: Int
    let smartResultRule: SmartCollectionRuleGroup?
    let smartResultGeneration: Int
    let smartSummaryRules: [SmartCollectionRuleGroup]
    let smartSummaryGeneration: Int
}

extension LibraryStore {
    func retireActiveTrackSourcesForSemanticRefresh()
        -> SemanticTrackSourceRefresh {
        let browserAlbumID = browserAlbumID
        let browserSort = browserTrackSort
        let playlistID = selectedPlaylistID
        let searchQuery = activeCatalogSearchQuery
        let playbackQueueIDs = playbackQueueTracks.map(\.id)
        let smartResultRule = smartCollectionResults.keys.first
        let smartSummaryRules = Array(
            Set(smartCollectionSummaries.keys).subtracting(
                smartResultRule.map { [$0] } ?? []
            )
        )
        retireBrowserSource(hasActiveAlbum: browserAlbumID != nil)
        retirePlaylistSource(hasSelection: playlistID != nil)
        retireCatalogSearchSource(hasQuery: searchQuery != nil)
        retirePlaybackQueueSource(ids: playbackQueueIDs)
        retireSmartCollectionSources()

        return SemanticTrackSourceRefresh(
            browserAlbumID: browserAlbumID,
            browserSort: browserSort,
            browserGeneration: browserTrackGeneration,
            playlistID: playlistID,
            playlistGeneration: selectedPlaylistTracksGeneration,
            catalogSearchQuery: searchQuery,
            catalogSearchGeneration: catalogSearchGeneration,
            playbackQueueIDs: playbackQueueIDs,
            playbackQueueGeneration: playbackQueueProjectionGeneration,
            smartResultRule: smartResultRule,
            smartResultGeneration: smartCollectionResultGeneration,
            smartSummaryRules: smartSummaryRules,
            smartSummaryGeneration: smartCollectionSummaryGeneration
        )
    }

    var activeCatalogSearchQuery: String? {
        guard !SearchNormalizer.normalize(catalogSearchQuery).isEmpty else {
            return nil
        }
        return catalogSearchQuery
    }

    private func retireBrowserSource(hasActiveAlbum: Bool) {
        browserTrackGeneration &+= 1
        browserTrackCursor = nil
        isLoadingNextBrowserTracks = false
        guard hasActiveAlbum else {
            return
        }
        replaceBrowserTracksContent(with: [])
        browserTracksState = .loading
    }

    private func retirePlaylistSource(hasSelection: Bool) {
        selectedPlaylistTracksGeneration &+= 1
        guard hasSelection else {
            return
        }
        retireSelectedPlaylistTracksContent()
        selectedPlaylistTracksState = .loading
    }

    private func retireCatalogSearchSource(hasQuery: Bool) {
        catalogSearchGeneration &+= 1
        loadingCatalogSearchGroups = []
        guard hasQuery else {
            return
        }
        replaceCatalogSearchResults(with: .empty)
    }

    private func retirePlaybackQueueSource(ids: [UUID]) {
        playbackQueueProjectionGeneration &+= 1
        guard !ids.isEmpty else {
            return
        }
        playbackQueueTracks = ids.map {
            PlaybackQueueTrackProjection(id: $0, state: .loading)
        }
        playbackQueueProjectionError = nil
        isLoadingPlaybackQueueTracks = true
    }

    private func retireSmartCollectionSources() {
        smartCollectionSummaryGeneration &+= 1
        smartCollectionResultGeneration &+= 1
        smartCollectionSummaries = [:]
        smartCollectionResults = [:]
        isLoadingNextSmartCollectionResult = false
    }

    func reloadActiveTrackSources(
        after refresh: SemanticTrackSourceRefresh,
        context: LibraryStoreContext
    ) async {
        guard
            isCurrentLibraryContext(context),
            await reloadBrowserSource(after: refresh, context: context),
            await reloadPlaylistSource(after: refresh, context: context),
            await reloadCatalogSearchSource(after: refresh, context: context),
            await reloadPlaybackQueueSource(after: refresh, context: context),
            await reloadSmartSummaries(after: refresh, context: context)
        else {
            return
        }
        await reloadSmartResult(after: refresh)
    }

    private func reloadBrowserSource(
        after refresh: SemanticTrackSourceRefresh,
        context: LibraryStoreContext
    ) async -> Bool {
        guard
            let albumID = refresh.browserAlbumID,
            refresh.browserGeneration == browserTrackGeneration,
            albumID == browserAlbumID,
            refresh.browserSort == browserTrackSort
        else {
            return true
        }
        await browseTracks(albumID: albumID, sort: refresh.browserSort)
        return isCurrentLibraryContext(context)
    }

    private func reloadPlaylistSource(
        after refresh: SemanticTrackSourceRefresh,
        context: LibraryStoreContext
    ) async -> Bool {
        guard
            let playlistID = refresh.playlistID,
            refresh.playlistGeneration == selectedPlaylistTracksGeneration,
            playlistID == selectedPlaylistID
        else {
            return true
        }
        await loadSelectedPlaylistTracks()
        return isCurrentLibraryContext(context)
    }

    private func reloadCatalogSearchSource(
        after refresh: SemanticTrackSourceRefresh,
        context: LibraryStoreContext
    ) async -> Bool {
        guard
            let query = refresh.catalogSearchQuery,
            refresh.catalogSearchGeneration == catalogSearchGeneration,
            query == catalogSearchQuery
        else {
            return true
        }
        await searchCatalog(query)
        return isCurrentLibraryContext(context)
    }

    private func reloadPlaybackQueueSource(
        after refresh: SemanticTrackSourceRefresh,
        context: LibraryStoreContext
    ) async -> Bool {
        guard
            !refresh.playbackQueueIDs.isEmpty,
            refresh.playbackQueueGeneration
            == playbackQueueProjectionGeneration
        else {
            return true
        }
        await loadPlaybackQueueTracks(ids: refresh.playbackQueueIDs)
        return isCurrentLibraryContext(context)
    }

    private func reloadSmartSummaries(
        after refresh: SemanticTrackSourceRefresh,
        context: LibraryStoreContext
    ) async -> Bool {
        guard
            refresh.smartSummaryGeneration == smartCollectionSummaryGeneration
        else {
            return true
        }
        await loadSmartCollectionSummaries(rules: refresh.smartSummaryRules)
        return isCurrentLibraryContext(context)
    }

    private func reloadSmartResult(after refresh: SemanticTrackSourceRefresh) async {
        guard
            let rule = refresh.smartResultRule,
            refresh.smartResultGeneration == smartCollectionResultGeneration
        else {
            return
        }
        await loadSmartCollectionResult(rule: rule)
    }
}
