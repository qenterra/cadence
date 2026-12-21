import Foundation
import Observation
import QenTerraFoundation
import SwiftData

@MainActor
@Observable
final class LibraryStore {
    let cloudOfflineLibrary = CloudOfflineLibrary()
    let linkedLibrarySources = LinkedLibrarySources()
    let libraryHealth = LibraryHealth()
    var mode: LibraryStoreMode
    var repository: LibraryRepository?
    @ObservationIgnored private(set) var libraryEpoch: UInt64 = 1
    @ObservationIgnored var attachmentPhase = LibraryAttachmentPhase.detached
    @ObservationIgnored var attachmentTasks:
        [UUID: LibraryAttachmentTaskEntry] = [:]
    @ObservationIgnored var initialLibraryLoadGeneration: UInt64 = 0
    @ObservationIgnored var hasPublishedInitialCatalog = false
    var lyricsService: ManagedLyricsService?
    var artworkService: ManagedArtworkService?
    @ObservationIgnored var managedPackage: ManagedLibraryPackage?
    @ObservationIgnored var lyricsSearchIndexer: (any LyricsSearchIndexing)?
    var trackCursor: LibraryPageCursor?
    var trackRequestGeneration = 0
    var tagCursor: LibraryPageCursor?
    var tagGeneration = 0
    var isLoadingNextTags = false
    @ObservationIgnored var catalogSearchTypingTask: Task<Void, Never>?
    @ObservationIgnored var catalogIndexWarmup: Task<Void, Error>?
    @ObservationIgnored var fingerprintBackfill: Task<Void, Error>?
    @ObservationIgnored var catalogSubstringIndex: CatalogSubstringIndex?
    var catalogSearchGeneration = 0
    @ObservationIgnored var playbackQueueProjectionGeneration = 0
    @ObservationIgnored var trackPageLoader: LibraryTrackPageLoader?
    @ObservationIgnored var playlistClient: LibraryPlaylistClient?
    @ObservationIgnored var catalogLookupClient: LibraryCatalogLookupClient?
    @ObservationIgnored var allTracksWindow: LibraryTrackWindow?
    @ObservationIgnored var favoriteTracksWindow: LibraryTrackWindow?
    @ObservationIgnored var residentTrackCatalogTask: Task<ResidentTrackCatalog, Error>?
    @ObservationIgnored var residentTrackCatalogOverrides: [UUID: LibraryTrackProjection] = [:]
    @ObservationIgnored var residentTrackCatalogGeneration: UInt64 = 0
    @ObservationIgnored var residentTrackOrders:
        [LibraryTrackQuery: (TrackTableContentVersion, ResidentTrackRows)] = [:]
    @ObservationIgnored let tracksContentClock = TrackTableContentClock()
    @ObservationIgnored let favoriteTracksContentClock = TrackTableContentClock()
    @ObservationIgnored let browserTracksContentClock = TrackTableContentClock()
    @ObservationIgnored let selectedPlaylistTracksContentClock =
        TrackTableContentClock()
    @ObservationIgnored let catalogSearchTracksContentClock =
        TrackTableContentClock()
    private(set) var allTracksWindowContentVersion = TrackTableContentVersion(
        sourceID: UUID(),
        generation: 0
    )
    var favoriteTracksWindowContentVersion = TrackTableContentVersion(sourceID: UUID(), generation: 0)
    @ObservationIgnored var artworkAssetCache = ArtworkAssetCache()
    @ObservationIgnored var artworkLookupGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored var artworkMetadataResults =
        ArtworkMetadataResultCache()
    @ObservationIgnored var artworkMetadataLoads:
        [UUID: ArtworkMetadataLoadEntry] = [:]
    @ObservationIgnored var artworkDataLoads:
        [ArtworkAssetCache.Key: ArtworkDataLoadEntry] = [:]
    @ObservationIgnored var artworkPublicationGeneration: UInt64 = 0
    var artworkPublication: LibraryArtworkPublication?
    var artistCursor: LibraryPageCursor?
    var albumCursor: LibraryPageCursor?
    var isLoadingNextArtists = false
    var isLoadingNextAlbums = false
    var favoriteTrackCursor: LibraryPageCursor?
    @ObservationIgnored var favoriteTrackPageGeneration: UInt64 = 0
    @ObservationIgnored var isReplacingFavoriteTrackPage = false
    var favoriteArtistCursor: LibraryPageCursor?
    var favoriteAlbumCursor: LibraryPageCursor?
    var isLoadingNextFavoriteTracks = false
    var isLoadingNextFavoriteArtists = false
    var isLoadingNextFavoriteAlbums = false

    var availability: LibraryAvailability
    var tracks: [LibraryTrackProjection] = []
    var favoriteTracks: [LibraryTrackProjection] = []
    var favoriteTrackIDs: Set<UUID> = []
    var recentlyPlayedTracks: [LibraryTrackProjection] = []
    var playbackQueueTracks: [PlaybackQueueTrackProjection] = []
    var isLoadingPlaybackQueueTracks = false
    var playbackQueueProjectionError: LibraryStoreFailure?
    var artists: [LibraryArtistProjection] = []
    var favoriteArtists: [LibraryArtistProjection] = []
    var albums: [LibraryAlbumProjection] = []
    var favoriteAlbums: [LibraryAlbumProjection] = []
    var tags: [LibraryTagProjection] = []
    var playlists: [LibraryPlaylistProjection] = []
    var playlistListState = LibraryContentLoadState.idle
    var smartCollectionRuleData =
        ProductionSmartCollectionRuleData.empty
    var smartCollectionSummaries:
        [SmartCollectionRuleGroup: ProductionSmartCollectionSummary] = [:]
    var smartCollectionResults:
        [SmartCollectionRuleGroup: ProductionSmartCollectionStoreResult] = [:]
    var smartCollectionRuleDataGeneration = 0
    var smartCollectionSummaryGeneration = 0
    var smartCollectionResultGeneration = 0
    var isLoadingNextSmartCollectionResult = false
    var isLoadingSmartCollectionData = false
    @ObservationIgnored var selectedPlaylistTracksGeneration: UInt64 = 0
    var selectedPlaylistID: UUID? {
        didSet {
            if oldValue != selectedPlaylistID {
                selectedPlaylistTracksGeneration &+= 1
                retireSelectedPlaylistTracksContent()
                selectedPlaylistTracksState = .idle
            }
        }
    }

    private(set) var selectedPlaylistTracksOwnerID: UUID?
    var selectedPlaylistTracks: [LibraryTrackProjection] = []
    var selectedPlaylistWindow: LibraryTrackWindow?
    var selectedPlaylistTracksState = LibraryContentLoadState.idle
    var tagRevision = 0
    var trashOperations: [LibraryTrashProjection] = []
    var catalogCounts = LibraryCatalogCounts.empty
    private(set) var catalogSearchQuery = ""
    var catalogSearchResults = CatalogSearchResults.empty
    private(set) var isCatalogSearching = false
    var loadingCatalogSearchGroups: Set<CatalogSearchGroup> = []
    var operationFailure: LibraryOperationFailure?
    var lyricsSearchIndexState = LyricsSearchIndexState.unavailable
    var searchQuery = ""
    var trackQuery = LibraryTrackQuery.allTracks
    var isLoadingNextTracks = false
    var browserArtistID: UUID?
    var browserAlbums: [LibraryAlbumProjection] = []
    var browserAlbumsState = LibraryContentLoadState.idle
    var browserAlbumID: UUID?
    var browserTracks: [LibraryTrackProjection] = []
    var browserTracksState = LibraryContentLoadState.idle
    var browserTrackSort = LibraryTrackSort.titleAscending
    @ObservationIgnored var refreshingScopes: Set<LibraryRefreshScope> = []
    var isLoadingNextBrowserAlbums = false
    var isLoadingNextBrowserTracks = false
    @ObservationIgnored var browserAlbumCursor: LibraryPageCursor?
    @ObservationIgnored var browserTrackCursor: LibraryPageCursor?
    @ObservationIgnored var browserAlbumGeneration = 0
    @ObservationIgnored var browserTrackGeneration = 0

    init(
        container: ModelContainer? = nil,
        package: ManagedLibraryPackage? = nil
    ) {
        mode = .unavailable
        repository = nil
        lyricsService = nil
        artworkService = nil
        availability = .empty
        if let container {
            let repository = LibraryRepository(modelContainer: container)
            installAttachment(repository: repository, package: package)
        }
    }
}

extension LibraryStore {
    func refresh(_ scope: LibraryRefreshScope) async {
        guard refreshingScopes.insert(scope).inserted else {
            return
        }
        defer { refreshingScopes.remove(scope) }

        switch scope {
        case .playlists:
            await loadPlaylists()
        case .smartCollections:
            await refreshSmartCollectionData()
        case .search:
            await searchCatalog(catalogSearchQuery)
        default:
            await refreshRepositoryProjection(scope)
        }
    }

    private func refreshRepositoryProjection(
        _ scope: LibraryRefreshScope
    ) async {
        let context = captureLibraryContext()
        do {
            let repository = try requireRepository()
            switch scope {
            case .home:
                try await refreshHome(
                    repository: repository,
                    context: context
                )
            case .library:
                try await refreshLibraryBrowser(
                    repository: repository,
                    context: context
                )
            case .allTracks:
                try await refreshAllTracks(
                    repository: repository,
                    context: context
                )
            case .albums:
                let page = try await repository.albumsPage()
                guard isCurrentLibraryContext(context) else { return }
                albums = page.items
                albumCursor = page.nextCursor
            case .artists:
                let page = try await repository.artistsPage()
                guard isCurrentLibraryContext(context) else { return }
                artists = page.items
                artistCursor = page.nextCursor
            case .favorites:
                try await refreshFavorites(
                    repository: repository,
                    context: context
                )
            case .tags:
                let page = try await repository.tagsPage()
                guard isCurrentLibraryContext(context) else { return }
                tags = page.items
                tagCursor = page.nextCursor
                tagGeneration &+= 1
            case .trash:
                let operations = try await repository.trashOperations(
                    location: managedPackage?.location
                )
                guard isCurrentLibraryContext(context) else { return }
                trashOperations = operations
            case .playlists, .smartCollections, .search:
                break
            }
        } catch {
            guard isCurrentLibraryContext(context) else {
                return
            }
            recordOperationFailure(scope.failureOperation, error: error)
        }
    }

    private func refreshHome(
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async throws {
        async let recent = repository.recentlyPlayedTracks()
        async let favoriteTrackPage = repository.favoriteTracksPage()
        async let favoriteIDs = repository.favoriteTrackIDs()
        async let favoriteAlbumPage = repository.favoriteAlbumsPage()
        async let favoriteArtistPage = repository.favoriteArtistsPage()
        let values = try await (
            recent,
            favoriteTrackPage,
            favoriteIDs,
            favoriteAlbumPage,
            favoriteArtistPage
        )
        guard isCurrentLibraryContext(context) else { return }
        recentlyPlayedTracks = values.0
        replaceFavoriteTracksContent(with: values.1.items)
        favoriteTrackCursor = values.1.nextCursor
        favoriteTrackIDs = Set(values.2)
        favoriteAlbums = values.3.items
        favoriteAlbumCursor = values.3.nextCursor
        favoriteArtists = values.4.items
        favoriteArtistCursor = values.4.nextCursor
    }

    private func refreshLibraryBrowser(
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async throws {
        async let trackPage = repository.tracksPage(query: trackQuery)
        async let artistPage = repository.artistsPage()
        async let albumPage = repository.albumsPage()
        let values = try await (trackPage, artistPage, albumPage)
        guard isCurrentLibraryContext(context) else { return }
        replaceTracksContent(with: values.0.items)
        trackCursor = values.0.nextCursor
        artists = values.1.items
        artistCursor = values.1.nextCursor
        albums = values.2.items
        albumCursor = values.2.nextCursor
        advanceAllTracksWindowContentVersion()
    }

    private func refreshAllTracks(
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async throws {
        async let trackPage = repository.tracksPage(query: trackQuery)
        async let counts = repository.catalogCounts()
        let values = try await (trackPage, counts)
        guard isCurrentLibraryContext(context) else { return }
        replaceTracksContent(with: values.0.items)
        trackCursor = values.0.nextCursor
        catalogCounts = values.1
        advanceAllTracksWindowContentVersion()
        await allTracksWindow?.configure(
            totalCount: catalogCounts.liveTrackCount,
            query: trackQuery,
            contentVersion: allTracksWindowContentVersion
        )
    }

    private func refreshFavorites(
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async throws {
        async let trackPage = repository.favoriteTracksPage()
        async let ids = repository.favoriteTrackIDs()
        async let albumPage = repository.favoriteAlbumsPage()
        async let artistPage = repository.favoriteArtistsPage()
        let values = try await (trackPage, ids, albumPage, artistPage)
        guard isCurrentLibraryContext(context) else { return }
        replaceFavoriteTracksContent(with: values.0.items)
        favoriteTrackCursor = values.0.nextCursor
        favoriteTrackIDs = Set(values.1)
        favoriteAlbums = values.2.items
        favoriteAlbumCursor = values.2.nextCursor
        favoriteArtists = values.3.items
        favoriteArtistCursor = values.3.nextCursor
    }

    private func refreshSmartCollectionData() async {
        await loadSmartCollectionRuleData()
        let rules = Array(
            Set(smartCollectionSummaries.keys)
                .union(smartCollectionResults.keys)
        )
        await loadSmartCollectionSummaries(rules: rules)
        for rule in rules where smartCollectionResults[rule] != nil {
            await loadSmartCollectionResult(rule: rule)
        }
    }
}

private extension LibraryRefreshScope {
    var failureOperation: LibraryOperationFailure.Operation {
        switch self {
        case .albums: .albumPage
        case .artists: .artistPage
        case .favorites, .home: .favoriteCatalog
        case .playlists: .playlistList
        case .tags: .tagPage
        case .smartCollections: .smartCollections
        case .search: .catalogSearch
        case .library, .allTracks, .trash: .trackPage
        }
    }
}

extension LibraryStore {
    func advanceAllTracksWindowContentVersion() {
        allTracksWindowContentVersion = allTracksWindowContentVersion.advanced()
        favoriteTracksWindowContentVersion = favoriteTracksWindowContentVersion.advanced()
        resetResidentTrackCatalog()
    }

    func invalidateRenamedTrackOrder(includingFavorites: Bool) {
        residentTrackOrders = residentTrackOrders.filter { query, _ in
            query.search.isEmpty && (query.sort.field != .song || (query.scope == .favorites && !includingFavorites))
        }
        if let window = allTracksWindow, window.query.sort.field == .song || !window.query.search.isEmpty {
            window.preserveRowsUntilReordered()
            allTracksWindowContentVersion = allTracksWindowContentVersion.advanced()
        }
        if includingFavorites, let window = favoriteTracksWindow, window.query.sort.field == .song {
            window.preserveRowsUntilReordered()
            favoriteTracksWindowContentVersion = favoriteTracksWindowContentVersion.advanced()
        }
    }

    func resetResidentTrackCatalog() {
        residentTrackCatalogGeneration &+= 1
        residentTrackCatalogTask?.cancel()
        residentTrackCatalogTask = nil
        residentTrackCatalogOverrides.removeAll()
        residentTrackOrders.removeAll()
    }

    func advanceLibraryEpoch() {
        libraryEpoch &+= 1
    }

    func enqueueCatalogSearch(_ query: String) {
        catalogSearchTypingTask?.cancel()
        if SearchNormalizer.normalize(query).isEmpty {
            clearCatalogSearch()
            catalogSearchQuery = query
            return
        }
        let context = captureLibraryContext()
        catalogSearchGeneration &+= 1
        let generation = catalogSearchGeneration
        catalogSearchQuery = query
        loadingCatalogSearchGroups.removeAll()
        isCatalogSearching = true
        catalogSearchTypingTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
            guard let self, generation == catalogSearchGeneration, isCurrentLibraryContext(context) else { return }
            await searchCatalog(query)
        }
    }

    func warmCatalogSubstringIndex() {
        guard let index = catalogSubstringIndex, catalogIndexWarmup == nil else { return }
        let context = captureLibraryContext()
        catalogIndexWarmup = startAttachmentTask(context: context) { [weak self] in
            defer {
                if let self, self.isCurrentLibraryContext(context) {
                    self.catalogIndexWarmup = nil
                }
            }
            let worker = Task.detached(priority: .utility) { await index.prepare() }
            await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
        }
    }

    func searchCatalog(
        _ query: String,
        loader: LibraryCatalogSearchLoader? = nil
    ) async {
        let context = captureLibraryContext()
        catalogSearchGeneration += 1
        let generation = catalogSearchGeneration
        catalogSearchQuery = query
        loadingCatalogSearchGroups.removeAll()

        guard !SearchNormalizer.normalize(query).isEmpty else {
            replaceCatalogSearchResults(with: .empty)
            isCatalogSearching = false
            return
        }

        isCatalogSearching = true
        do {
            let repository = try requireRepository()
            let loader = loader ?? fallbackCatalogSearchLoader()
            warmCatalogSubstringIndex()
            async let catalog = loader(repository, query)
            async let lyricMatches = lyricsCatalogResults(
                query: query,
                limit: 40
            )
            let results = try await catalog
            guard
                generation == catalogSearchGeneration,
                !Task.isCancelled,
                isCurrentLibraryContext(context)
            else {
                return
            }
            replaceCatalogSearchResults(with: results)
            isCatalogSearching = false
            let lyrics = await lyricMatches
            guard generation == catalogSearchGeneration, !Task.isCancelled,
                  isCurrentLibraryContext(context) else { return }
            catalogSearchResults.lyrics = lyrics
        } catch {
            guard
                generation == catalogSearchGeneration,
                !Task.isCancelled,
                isCurrentLibraryContext(context)
            else {
                return
            }
            isCatalogSearching = false
            recordOperationFailure(
                .catalogSearch,
                error: error
            )
        }
    }

    private func fallbackCatalogSearchLoader() -> LibraryCatalogSearchLoader {
        let index = catalogSubstringIndex
        return { repository, query in
            try Task.checkCancellation()
            if let indexed = try? await index?.search(repository: repository, query: query) {
                return indexed
            }
            try Task.checkCancellation()
            return try await repository.catalogSearch(query: query)
        }
    }

    func clearCatalogSearch() {
        catalogSearchTypingTask?.cancel()
        catalogSearchTypingTask = nil
        catalogSearchGeneration += 1
        catalogSearchQuery = ""
        replaceCatalogSearchResults(with: .empty)
        isCatalogSearching = false
    }

    func retireCatalogSearchForArtworkPublication() {
        catalogSearchGeneration &+= 1
        isCatalogSearching = false
        loadingCatalogSearchGroups = []
    }

    func restoreCatalogSearch(
        _ query: String,
        loader: LibraryCatalogSearchLoader? = nil
    ) {
        catalogSearchGeneration += 1
        let generation = catalogSearchGeneration
        catalogSearchQuery = query
        replaceCatalogSearchResults(with: .empty)
        isCatalogSearching = false

        guard
            mode == .production,
            !SearchNormalizer.normalize(query).isEmpty
        else {
            return
        }
        let context = captureLibraryContext()
        _ = startAttachmentTask(context: context) { [weak self] in
            guard
                let self,
                catalogSearchGeneration == generation,
                catalogSearchQuery == query
            else {
                return
            }
            await searchCatalog(query, loader: loader)
        }
    }

    func attach(
        repository: LibraryRepository,
        package: ManagedLibraryPackage? = nil,
        lyricsSearchIndexer injectedLyricsSearchIndexer:
        (any LyricsSearchIndexing)? = nil
    ) async throws {
        try await retireCurrentAttachment()
        installAttachment(
            repository: repository,
            package: package,
            lyricsSearchIndexer: injectedLyricsSearchIndexer
        )
    }

    func detach() async throws {
        try await retireCurrentAttachment()
        clearAttachment()
    }
}

private extension LibraryStore {
    func installAttachment(
        repository: LibraryRepository,
        package: ManagedLibraryPackage?,
        lyricsSearchIndexer injectedLyricsSearchIndexer:
        (any LyricsSearchIndexing)? = nil
    ) {
        resetAttachmentPublishedState(availability: .ready)
        mode = .production
        managedPackage = package
        self.repository = repository
        catalogSubstringIndex = CatalogSubstringIndex(container: repository.modelContainer)
        playlistClient = LibraryPlaylistClient(repository: repository)
        catalogLookupClient = LibraryCatalogLookupClient(
            repository: repository
        )
        trackPageLoader = { [weak self] query, cursor in
            let version = await self?.contentVersionForTrackWindow(scope: query.scope)
            return try await repository.tracksPage(query: query, after: cursor, windowVersion: version)
        }
        let windowLoader: VersionedTrackWindowLoader = { query, offset, limit, version in
            try await repository.tracksWindow(
                query: query,
                offset: offset,
                limit: limit,
                version: version
            )
        }
        let snapshotLoader: TrackWindowSnapshotLoader = { [weak self] query in
            guard let self else { throw CancellationError() }
            return try await residentTrackWindow(query: query, repository: repository)
        }
        allTracksWindow = LibraryTrackWindow(snapshotLoader: snapshotLoader, versionedLoader: windowLoader)
        favoriteTracksWindow = LibraryTrackWindow(snapshotLoader: snapshotLoader, versionedLoader: windowLoader)
        lyricsService = package.map {
            ManagedLyricsService(package: $0, repository: repository)
        }
        artworkService = package.map {
            ManagedArtworkService(package: $0, repository: repository)
        }
        if let injectedLyricsSearchIndexer {
            lyricsSearchIndexer = injectedLyricsSearchIndexer
            lyricsSearchIndexState = .idle
        } else {
            configureLyricsSearch(package: package, repository: repository)
        }
        attachmentPhase = .active
    }

    func contentVersionForTrackWindow(scope: LibraryTrackScope) -> TrackTableContentVersion {
        scope == .favorites ? favoriteTracksWindowContentVersion : allTracksWindowContentVersion
    }

    func residentTrackWindow(
        query: LibraryTrackQuery,
        repository: LibraryRepository
    ) async throws -> ResidentTrackRows {
        let context = captureLibraryContext()
        let generation = residentTrackCatalogGeneration
        let version = contentVersionForTrackWindow(scope: query.scope)
        guard context.repository === repository else { throw CancellationError() }
        if let (cachedVersion, rows) = residentTrackOrders[query], cachedVersion == version {
            var result = rows
            result.overrides = residentTrackCatalogOverrides
            return result
        }
        let catalog = try await sharedResidentTrackCatalog(repository: repository, context: context)
        try Task.checkCancellation()
        let order = try await residentOrderingIDs(
            query: query,
            version: version,
            repository: repository,
            context: context
        )
        let worker = Task.detached(priority: .utility) { ResidentTrackRows(catalog: catalog, orderingIDs: order) }
        var result = await worker.value
        try Task.checkCancellation()
        let currentVersion = contentVersionForTrackWindow(scope: query.scope)
        guard generation == residentTrackCatalogGeneration,
              version == currentVersion, isCurrentLibraryContext(context) else {
            throw CancellationError()
        }
        if residentTrackOrders[query] == nil, residentTrackOrders.count >= 4,
           let evicted = residentTrackOrders.keys.first {
            residentTrackOrders.removeValue(forKey: evicted)
        }
        residentTrackOrders[query] = (version, result)
        result.overrides = residentTrackCatalogOverrides
        return result
    }

    func sharedResidentTrackCatalog(
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async throws -> ResidentTrackCatalog {
        if let task = residentTrackCatalogTask {
            return try await task.value
        }
        let generation = residentTrackCatalogGeneration
        let container = repository.modelContainer
        guard let task = startAttachmentTask(context: context, operation: {
            let worker = Task.detached(priority: .utility) {
                let reader = LibraryRepository(modelContainer: container)
                return try await reader.residentTrackCatalog()
            }
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
        }) else { throw CancellationError() }
        residentTrackCatalogTask = task
        do { return try await task.value } catch {
            if generation == residentTrackCatalogGeneration {
                residentTrackCatalogTask = nil
            }
            throw error
        }
    }

    func residentOrderingIDs(
        query: LibraryTrackQuery,
        version: TrackTableContentVersion,
        repository: LibraryRepository,
        context: LibraryStoreContext
    ) async throws -> [UUID] {
        if let cached = await repository.cachedTrackWindowOrder(query: query, version: version) {
            return cached
        }
        let container = repository.modelContainer
        guard let task = startAttachmentTask(context: context, operation: {
            let worker = Task.detached(priority: .utility) {
                let reader = LibraryRepository(modelContainer: container)
                return try await reader.residentTrackOrder(query: query)
            }
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
        }) else { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    func clearAttachment() {
        resetAttachmentPublishedState(availability: .empty)
        mode = .unavailable
        repository = nil
        playlistClient = nil
        catalogLookupClient = nil
        catalogSubstringIndex = nil
        trackPageLoader = nil
        allTracksWindow = nil
        favoriteTracksWindow = nil
        lyricsService = nil
        artworkService = nil
        managedPackage = nil
        lyricsSearchIndexer = nil
        lyricsSearchIndexState = .unavailable
        attachmentPhase = .detached
    }

    func resetAttachmentPublishedState(
        availability: LibraryAvailability
    ) {
        resetResidentTrackCatalog()
        catalogSearchGeneration &+= 1
        catalogSearchQuery = ""
        isCatalogSearching = false
        loadingCatalogSearchGroups = []
        operationFailure = nil
        resetLibraryContent(availability: availability)
    }
}

extension LibraryStore {
    @discardableResult
    func replaceTracksContent(
        with rows: [LibraryTrackProjection]
    ) -> Bool {
        guard tracks != rows else {
            return false
        }
        tracks = rows
        tracksContentClock.advance()
        return true
    }

    @discardableResult
    func replaceFavoriteTracksContent(
        with rows: [LibraryTrackProjection]
    ) -> Bool {
        guard favoriteTracks != rows else {
            return false
        }
        favoriteTracks = rows
        favoriteTracksContentClock.advance()
        return true
    }

    @discardableResult
    func replaceBrowserTracksContent(
        with rows: [LibraryTrackProjection]
    ) -> Bool {
        guard browserTracks != rows else {
            return false
        }
        browserTracks = rows
        browserTracksContentClock.advance()
        return true
    }

    @discardableResult
    func replaceSelectedPlaylistTracksContent(
        with rows: [LibraryTrackProjection],
        ownerID: UUID?
    ) -> Bool {
        guard selectedPlaylistTracks != rows
            || selectedPlaylistTracksOwnerID != ownerID else {
            return false
        }
        selectedPlaylistTracks = rows
        selectedPlaylistTracksOwnerID = ownerID
        selectedPlaylistTracksContentClock.advance()
        return true
    }

    func retireSelectedPlaylistTracksContent() {
        selectedPlaylistWindow = nil
        replaceSelectedPlaylistTracksContent(with: [], ownerID: nil)
    }

    func replaceCatalogSearchResults(
        with results: CatalogSearchResults
    ) {
        let tracksChanged = catalogSearchResults.tracks != results.tracks
        catalogSearchResults = results
        if tracksChanged {
            catalogSearchTracksContentClock.advance()
        }
    }
}
