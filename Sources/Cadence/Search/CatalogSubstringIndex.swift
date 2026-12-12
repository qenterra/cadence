import Foundation
import GRDB
import QenTerraFoundation
import SwiftData

struct CatalogIndexEntry: Sendable {
    let id: UUID
    let key: String
    let identity: String
    let group: CatalogSearchGroup
}

private final class CatalogIndexInvalidation: @unchecked Sendable {
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var observer: (any NSObjectProtocol)?

    init(container: ModelContainer) {
        // Observe saves made by either the main or a background context for this store.
        observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: nil, queue: nil
        ) { [weak self] notification in
            if let context = notification.object as? ModelContext, context.container !== container { return }
            guard let self else { return }
            lock.withLock { self.revision &+= 1 }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var current: UInt64 { lock.withLock { revision } }
}

actor CatalogSubstringIndex {
    private static let groups: [CatalogSearchGroup] = [.tracks, .albums, .artists, .tags]
    private let invalidation: CatalogIndexInvalidation
    private let container: ModelContainer
    private var ready: (generation: UInt64, database: DatabaseQueue)?
    private var building = false
    private var canUseIndex = true

    init(container: ModelContainer) {
        self.container = container
        invalidation = CatalogIndexInvalidation(container: container)
    }

    func prepare() async {
        let generation = invalidation.current
        guard canUseIndex, ready?.generation != generation, !building else { return }
        building = true
        ready = nil
        defer { building = false }
        do {
            let database = try DatabaseQueue()
            do {
                try await database.write { db in
                    try db.execute(sql: """
                    CREATE VIRTUAL TABLE catalog_lookup USING fts5(
                        search_key, entity_id UNINDEXED, sort_identity UNINDEXED, category UNINDEXED,
                        tokenize='trigram case_sensitive 1'
                    )
                    """)
                }
            } catch is CancellationError {
                return
            } catch {
                canUseIndex = false
                return
            }
            let reader = LibraryRepository(modelContainer: container)
            for group in Self.groups {
                try Task.checkCancellation()
                guard generation == invalidation.current else { return }
                let documents = try await reader.catalogIndexEntries(group: group)
                try await database.write { db in
                    let statement = try db.makeStatement(sql: """
                    INSERT INTO catalog_lookup(search_key, entity_id, sort_identity, category) VALUES (?, ?, ?, ?)
                    """)
                    for (offset, document) in documents.enumerated() {
                        if offset.isMultiple(of: 512) { try Task.checkCancellation() }
                        try statement.execute(arguments: [document.key, document.id.uuidString,
                                                          document.identity, document.group.rawValue])
                    }
                }
            }
            guard !Task.isCancelled, generation == invalidation.current else { return }
            ready = (generation, database)
        } catch {
            // The index is derived and can be rebuilt after a failed preparation.
        }
    }

    func search(
        repository: LibraryRepository,
        query: String,
        limit requestedLimit: Int = 40
    ) async throws -> CatalogSearchResults? {
        let limit = min(max(requestedLimit, 1), LibraryRepository.maximumPageSize)
        let normalized = SearchNormalizer.normalize(query)
        // Short and non-ASCII queries keep the catalog's native comparison semantics.
        guard normalized.utf8.count >= 3, normalized.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }),
              let ready, ready.generation == invalidation.current else { return nil }
        try Task.checkCancellation()
        let expression = "\"" + normalized.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        let hits = try await ready.database.read { database in
            var matches: [CatalogSearchGroup: [CatalogIndexEntry]] = [:]
            for group in Self.groups {
                try Task.checkCancellation()
                let rows = try Row.fetchAll(database, sql: """
                SELECT search_key, entity_id, sort_identity FROM catalog_lookup
                WHERE catalog_lookup MATCH ? AND category = ?
                ORDER BY search_key, sort_identity
                LIMIT ?
                """, arguments: [expression, group.rawValue, limit + 1])
                matches[group] = rows.compactMap { row in
                    let rawID: String = row["entity_id"]
                    guard let id = UUID(uuidString: rawID) else { return nil }
                    return CatalogIndexEntry(id: id, key: row["search_key"],
                                             identity: row["sort_identity"], group: group)
                }
            }
            return matches
        }
        guard ready.generation == invalidation.current else { return nil }
        let result = try await repository.catalogSearch(from: hits, limit: limit)
        return ready.generation == invalidation.current ? result : nil
    }
}

extension LibraryRepository {
    func catalogIndexEntries(group: CatalogSearchGroup) throws -> [CatalogIndexEntry] {
        switch group {
        case .tracks:
            var descriptor = FetchDescriptor<TrackRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedTitle, \.sortIdentity]
            return try modelContext.fetch(descriptor).map {
                CatalogIndexEntry(id: $0.id, key: $0.normalizedTitle, identity: $0.sortIdentity, group: group)
            }
        case .artists:
            var descriptor = FetchDescriptor<ArtistRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedName, \.sortIdentity]
            return try modelContext.fetch(descriptor).map {
                CatalogIndexEntry(id: $0.id, key: $0.normalizedName, identity: $0.sortIdentity, group: group)
            }
        case .albums:
            var descriptor = FetchDescriptor<AlbumRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedTitle, \.sortIdentity]
            return try modelContext.fetch(descriptor).map {
                CatalogIndexEntry(id: $0.id, key: $0.normalizedTitle, identity: $0.sortIdentity, group: group)
            }
        case .tags:
            var descriptor = FetchDescriptor<TagRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedPath]
            return try modelContext.fetch(descriptor).map {
                CatalogIndexEntry(id: $0.id, key: $0.normalizedPath, identity: $0.id.uuidString, group: group)
            }
        case .lyrics:
            return []
        }
    }

    func catalogSearch(
        from hits: [CatalogSearchGroup: [CatalogIndexEntry]],
        limit: Int
    ) throws -> CatalogSearchResults? {
        try Task.checkCancellation()
        let trackIDs = hits[.tracks, default: []].prefix(limit).map(\.id)
        let albumIDs = hits[.albums, default: []].prefix(limit).map(\.id)
        let artistIDs = hits[.artists, default: []].prefix(limit).map(\.id)
        let tagIDs = hits[.tags, default: []].prefix(limit).map(\.id)
        let tracks = try trackProjections(indexedRows(trackIDs, descriptor: FetchDescriptor<TrackRecord>(
            predicate: #Predicate<TrackRecord> { trackIDs.contains($0.id) }
        ), id: \.id))
        let albums = try albumProjections(indexedRows(albumIDs, descriptor: FetchDescriptor<AlbumRecord>(
            predicate: #Predicate<AlbumRecord> { albumIDs.contains($0.id) }
        ), id: \.id))
        let artists = try artistProjections(indexedRows(artistIDs, descriptor: FetchDescriptor<ArtistRecord>(
            predicate: #Predicate<ArtistRecord> { artistIDs.contains($0.id) }
        ), id: \.id))
        let tags = try indexedRows(tagIDs, descriptor: FetchDescriptor<TagRecord>(
            predicate: #Predicate<TagRecord> { tagIDs.contains($0.id) }
        ), id: \.id).map(LibraryProjectionFactory.tag)
        guard tracks.count == trackIDs.count, albums.count == albumIDs.count,
              artists.count == artistIDs.count, tags.count == tagIDs.count else { return nil }
        func cursor(for group: CatalogSearchGroup) -> LibraryPageCursor? {
            guard let matches = hits[group], matches.count > limit else { return nil }
            return LibraryPageCursor(sortValue: matches[limit - 1].key, identity: matches[limit - 1].identity)
        }
        return CatalogSearchResults(
            tracks: tracks, albums: albums, artists: artists, tags: tags, lyrics: [],
            trackCursor: cursor(for: .tracks), albumCursor: cursor(for: .albums),
            artistCursor: cursor(for: .artists), tagCursor: cursor(for: .tags)
        )
    }

    private func indexedRows<RowModel: PersistentModel>(
        _ ids: [UUID], descriptor: FetchDescriptor<RowModel>, id: KeyPath<RowModel, UUID>
    ) throws -> [RowModel] {
        guard !ids.isEmpty else { return [] }
        let records = try modelContext.fetch(descriptor)
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0[keyPath: id], $0) })
        return ids.compactMap { byID[$0] }
    }
}
