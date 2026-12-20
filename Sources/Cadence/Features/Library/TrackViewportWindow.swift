import Foundation
import Observation
import QenTerraFoundation

typealias LibraryTrackWindowLoader = @Sendable (
    _ query: LibraryTrackQuery,
    _ offset: Int,
    _ limit: Int
) async throws -> [LibraryTrackProjection]

typealias VersionedTrackWindowLoader = @Sendable (
    _ query: LibraryTrackQuery,
    _ offset: Int,
    _ limit: Int,
    _ version: TrackTableContentVersion?
) async throws -> [LibraryTrackProjection]

struct ResidentTrackCatalog: Sendable {
    let rows: [LibraryTrackProjection]
    let indexesByID: [UUID: Int]

    init(rows: [LibraryTrackProjection]) {
        self.rows = rows
        var indexes: [UUID: Int] = [:]
        indexes.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            indexes[row.id] = index
        }
        indexesByID = indexes
    }
}

struct ResidentTrackRows: Sendable {
    let catalog: ResidentTrackCatalog
    let order: [Int32]
    let offsetsByIndex: [Int32]
    var overrides: [UUID: LibraryTrackProjection] = [:]

    var count: Int {
        order.count
    }

    init(rows: [LibraryTrackProjection]) {
        let catalog = ResidentTrackCatalog(rows: rows)
        self.init(catalog: catalog, order: rows.indices.compactMap { Int32(exactly: $0) })
    }

    init(catalog: ResidentTrackCatalog, orderingIDs: [UUID]) {
        let order = orderingIDs.compactMap { id in catalog.indexesByID[id].flatMap { Int32(exactly: $0) } }
        self.init(catalog: catalog, order: order)
    }

    private init(catalog: ResidentTrackCatalog, order: [Int32]) {
        self.catalog = catalog
        self.order = order
        var offsets = [Int32](repeating: -1, count: catalog.rows.count)
        for (offset, index) in order.enumerated() {
            offsets[Int(index)] = Int32(offset)
        }
        offsetsByIndex = offsets
    }

    func track(at index: Int) -> LibraryTrackProjection? {
        guard order.indices.contains(index) else { return nil }
        let track = catalog.rows[Int(order[index])]
        return overrides[track.id] ?? track
    }

    func index(of id: UUID) -> Int? {
        guard let index = catalog.indexesByID[id] else { return nil }
        let offset = offsetsByIndex[index]
        return offset >= 0 ? Int(offset) : nil
    }
}

typealias TrackWindowSnapshotLoader = @MainActor @Sendable (
    LibraryTrackQuery
) async throws -> ResidentTrackRows

enum TrackViewportLoadState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case failed(String)
}

@MainActor
@Observable
final class LibraryTrackWindow {
    let pageSize: Int
    private let prefetchPages: Int
    private let loader: VersionedTrackWindowLoader
    private let snapshotLoader: TrackWindowSnapshotLoader?

    private(set) var totalCount = 0
    private(set) var query = LibraryTrackQuery.allTracks
    private(set) var contentVersion: TrackTableContentVersion?
    private(set) var revision = 0
    private(set) var orderRevision = 0
    private(set) var firstPageState = TrackViewportLoadState.idle

    @ObservationIgnored
    private var pages: PageWindow<LibraryTrackProjection>
    @ObservationIgnored
    private var requests: PageRequestTracker
    @ObservationIgnored
    private var generation = 0
    @ObservationIgnored
    private var requestedContentVersion: TrackTableContentVersion?

    @ObservationIgnored
    private var residentRows: ResidentTrackRows?
    @ObservationIgnored
    private var residentOverrides: [UUID: LibraryTrackProjection] = [:]
    @ObservationIgnored
    private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored
    private var snapshotPreparationFailed = false

    @ObservationIgnored
    private var retainRowsForOrderRefresh = false

    func preserveRowsUntilReordered() {
        retainRowsForOrderRefresh = true
    }

    convenience init(
        pageSize: Int = 64,
        pageCapacity: Int = 5,
        prefetchPages: Int = 1,
        loader: @escaping LibraryTrackWindowLoader
    ) {
        self.init(
            pageSize: pageSize,
            pageCapacity: pageCapacity,
            prefetchPages: prefetchPages,
            versionedLoader: { query, offset, limit, _ in
                try await loader(query, offset, limit)
            }
        )
    }

    init(
        pageSize: Int = 64,
        pageCapacity: Int = 5,
        prefetchPages: Int = 1,
        snapshotLoader: TrackWindowSnapshotLoader? = nil,
        versionedLoader: @escaping VersionedTrackWindowLoader
    ) {
        let boundedPageSize = min(max(pageSize, 1), 200)
        self.pageSize = boundedPageSize
        self.prefetchPages = max(prefetchPages, 0)
        loader = versionedLoader
        self.snapshotLoader = snapshotLoader
        pages = PageWindow(pageCapacity: pageCapacity)
        requests = PageRequestTracker(pageSize: boundedPageSize)
    }

    var hasPreparedRows: Bool {
        residentRows != nil
    }

    var pageCount: Int {
        guard totalCount > 0 else {
            return 0
        }
        return (totalCount + pageSize - 1) / pageSize
    }

    func needsLoad(page: Int) -> Bool {
        guard residentRows == nil, page >= 0, page < pageCount else {
            return false
        }
        return requests.needsRequest(containing: page * pageSize)
    }

    func desiredPages(for visibleRows: IndexSet) -> [Int] {
        guard
            pageCount > 0,
            let firstRow = visibleRows.first,
            let lastRow = visibleRows.last
        else {
            return []
        }
        let firstPage = max(firstRow / pageSize, 0)
        let lastPage = min(lastRow / pageSize, pageCount - 1)
        guard firstPage <= lastPage else {
            return []
        }
        return Array(firstPage ... lastPage)
    }

    func prefetchCandidates(
        around page: Int,
        direction: PagePrefetchDirection
    ) -> [Int] {
        PagePrefetchPolicy.pages(
            around: page,
            pageCount: pageCount,
            prefetchPages: prefetchPages,
            direction: direction
        )
    }

    func configure(
        totalCount: Int,
        query: LibraryTrackQuery,
        contentVersion: TrackTableContentVersion
    ) async {
        let boundedCount = max(totalCount, 0)
        let replacesSource = self.contentVersion?.sourceID != contentVersion.sourceID
        let changesScope = query != self.query || boundedCount != self.totalCount || replacesSource
        let canReorderPreparedRows = residentRows != nil && query.sort != self.query.sort
            && !replacesSource && requestedContentVersion == contentVersion && boundedCount == self.totalCount
            && query.scope == self.query.scope && query.search == self.query.search
        if canReorderPreparedRows {
            resetSnapshot(keepingRows: true)
            generation &+= 1
            requests.invalidate()
            retainRowsForOrderRefresh = false
            requestedContentVersion = contentVersion
            self.contentVersion = contentVersion
            self.query = query
            prepareSnapshot(replacingRows: true)
            return
        }
        if changesScope || requestedContentVersion != contentVersion {
            resetSnapshot(keepingRows: !changesScope && retainRowsForOrderRefresh)
            retainRowsForOrderRefresh = false
        }
        requestedContentVersion = contentVersion
        guard
            boundedCount != self.totalCount
            || query != self.query
            || replacesSource
        else {
            guard self.contentVersion != contentVersion else {
                if boundedCount == 0 {
                    firstPageState = .ready
                } else if firstPageState == .idle {
                    await retryFirstPage()
                }
                return
            }
            generation &+= 1
            let configurationGeneration = generation
            requests.invalidate()
            if residentRows != nil {
                self.contentVersion = contentVersion
                prepareSnapshot(replacingRows: true)
                return
            }
            let cachedPageIndexes = pages.cachedPageIndexes
            if cachedPageIndexes.isEmpty, boundedCount > 0 {
                await load(page: 0)
                guard generation == configurationGeneration else {
                    return
                }
                self.contentVersion = contentVersion
                return
            }
            for page in cachedPageIndexes {
                await load(
                    page: page,
                    allowsPrefetch: false,
                    prefetchDirection: .none,
                    reportsFirstPageLoading: false
                )
                guard generation == configurationGeneration else {
                    return
                }
            }
            self.contentVersion = contentVersion
            prepareSnapshot()
            if boundedCount == 0 {
                firstPageState = .ready
            }
            return
        }
        self.contentVersion = contentVersion
        self.totalCount = boundedCount
        self.query = query
        generation &+= 1
        pages.removeAll()
        requests.invalidate()
        revision &+= 1
        if boundedCount > 0 {
            firstPageState = .loading
            await load(page: 0)
        } else {
            firstPageState = .ready
        }
    }

    func retryFirstPage() async {
        guard residentRows == nil else { return }
        guard totalCount > 0 else {
            firstPageState = .ready
            return
        }
        firstPageState = .loading
        await load(page: 0)
    }

    func track(at index: Int) -> LibraryTrackProjection? {
        _ = revision
        let track = if let residentRows {
            residentRows.track(at: index)
        } else {
            pages.item(at: index, pageSize: pageSize)
        }
        guard let track else {
            return nil
        }
        return residentOverrides[track.id] ?? track
    }

    func index(ofTrackID trackID: UUID) -> Int? {
        if let residentRows {
            return residentRows.index(of: trackID)
        }
        return pages.index(
            where: { $0.id == trackID },
            pageSize: pageSize
        )
    }

    func replace(_ track: LibraryTrackProjection) {
        replace([track])
    }

    func replace(_ tracks: [LibraryTrackProjection]) {
        var changed = false
        for track in tracks {
            if let index = index(ofTrackID: track.id), self.track(at: index) != track {
                changed = true
            }
            // An in-flight page may have started before this edit committed.
            residentOverrides[track.id] = track
        }
        if changed {
            revision &+= 1
        }
    }

    private func resetSnapshot(keepingRows: Bool) {
        snapshotTask?.cancel()
        snapshotTask = nil
        snapshotPreparationFailed = false
        if !keepingRows {
            residentRows = nil
            residentOverrides.removeAll()
        }
    }

    private func prepareSnapshot(replacingRows: Bool = false) {
        guard let snapshotLoader, (4096 ... Int(Int32.max)).contains(totalCount), snapshotTask == nil,
              !snapshotPreparationFailed, residentRows == nil || replacingRows else {
            return
        }
        let query = query
        let generation = generation
        snapshotTask = Task { [weak self] in
            let result = try? await snapshotLoader(query)
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            snapshotTask = nil
            guard let result, result.count == totalCount else {
                snapshotPreparationFailed = true
                if replacingRows {
                    residentRows = nil
                    pages.removeAll()
                    requests.invalidate()
                    revision &+= 1
                    await load(page: 0)
                }
                return
            }
            residentRows = result
            orderRevision &+= 1
            revision &+= 1
        }
    }
}

extension LibraryTrackWindow {
    func load(
        page: Int,
        allowsPrefetch: Bool = true,
        prefetchDirection: PagePrefetchDirection = .after,
        reportsFirstPageLoading: Bool = true
    ) async {
        guard
            !Task.isCancelled,
            residentRows == nil,
            page >= 0,
            page < pageCount,
            let requestedPage = requests.beginRequest(
                containing: page * pageSize
            )
        else {
            return
        }
        let requestQuery = query
        let requestGeneration = generation
        if requestedPage == 0, reportsFirstPageLoading {
            firstPageState = .loading
        }
        do {
            try Task.checkCancellation()
            let items = try await loader(
                requestQuery,
                requestedPage * pageSize,
                pageSize,
                requestedContentVersion
            )
            try Task.checkCancellation()
            guard
                requestGeneration == generation,
                requestQuery == query
            else {
                return
            }
            await acceptLoadedPage(
                items,
                page: requestedPage,
                allowsPrefetch: allowsPrefetch,
                prefetchDirection: prefetchDirection
            )
        } catch is CancellationError where Task.isCancelled {
            guard
                requestGeneration == generation,
                requestQuery == query
            else {
                return
            }
            requests.failRequest(page: requestedPage)
            if requestedPage == 0, reportsFirstPageLoading {
                firstPageState = .idle
            }
        } catch {
            guard
                requestGeneration == generation,
                requestQuery == query
            else {
                return
            }
            requests.failRequest(page: requestedPage)
            if requestedPage == 0, reportsFirstPageLoading {
                firstPageState = .failed(error.localizedDescription)
            }
        }
    }

    private func acceptLoadedPage(
        _ items: [LibraryTrackProjection],
        page: Int,
        allowsPrefetch: Bool,
        prefetchDirection: PagePrefetchDirection
    ) async {
        let evictedPage = pages.insert(items, page: page)
        requests.finishRequest(page: page)
        if page == 0 {
            firstPageState = .ready
            prepareSnapshot()
        }
        if let evictedPage {
            requests.forgetRequest(page: evictedPage)
        }
        revision &+= 1
        if allowsPrefetch {
            await prefetch(around: page, direction: prefetchDirection)
        }
    }

    private func prefetch(
        around page: Int,
        direction: PagePrefetchDirection
    ) async {
        for candidate in PagePrefetchPolicy.pages(
            around: page,
            pageCount: pageCount,
            prefetchPages: prefetchPages,
            direction: direction
        ) {
            await load(
                page: candidate,
                allowsPrefetch: false,
                prefetchDirection: .none
            )
        }
    }
}
