import Foundation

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

enum TrackViewportPageSelection {
    static func pages(for visibleRows: IndexSet, pageCount: Int, pageSize: Int) -> [Int] {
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
}
