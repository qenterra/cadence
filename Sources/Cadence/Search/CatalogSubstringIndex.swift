import Foundation
import GRDB
import QenTerraFoundation
import SwiftData

struct CatalogIndexEntry: Sendable {
    let id: UUID
    let key: String
    let identity: String
    let group: CatalogSearchGroup
    var searchText: String?
    var modelKey: String?
}

struct CatalogIndexDelta: Sendable {
    let keys: Set<String>
    let documents: [CatalogIndexEntry]
}

private final class CatalogIndexInvalidation: @unchecked Sendable {
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var changes: [PersistentIdentifier: Bool] = [:]
    private var requiresRebuild = false
    private var observer: (any NSObjectProtocol)?

    init(container: ModelContainer) {
        // Observe saves made by either the main or a background context for this store.
        observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: nil, queue: nil
        ) { [weak self] notification in
            guard !CatalogSaveContext.changesOnlyListeningHistory else { return }
            if let context = notification.object as? ModelContext, context.container !== container {
                return
            }
            self?.record(notification)
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var current: UInt64 {
        lock.withLock { revision }
    }

    func pending(at generation: UInt64) -> [PersistentIdentifier: Bool]? {
        lock.withLock { generation == revision && !requiresRebuild ? changes : nil }
    }

    func acknowledge(_ generation: UInt64) {
        lock.withLock {
            guard generation == revision else { return }
            changes.removeAll(keepingCapacity: true)
            requiresRebuild = false
        }
    }

    private func record(_ notification: Notification) {
        let keys: [ModelContext.NotificationKey] = [.insertedIdentifiers, .updatedIdentifiers, .deletedIdentifiers]
        let values = keys.map { key -> Set<PersistentIdentifier>? in
            let value = notification.userInfo?[key] ?? notification.userInfo?[key.rawValue]
            if let set = value as? Set<PersistentIdentifier> {
                return set
            }
            return (value as? [PersistentIdentifier]).map(Set.init)
        }
        let invalidated = ModelContext.NotificationKey.invalidatedAllIdentifiers
        let invalidatesAll = notification.userInfo?[invalidated] != nil
            || notification.userInfo?[invalidated.rawValue] != nil
        let identifiers = values.compactMap(\.self).reduce(into: Set<PersistentIdentifier>()) { $0.formUnion($1) }
        lock.withLock {
            revision &+= 1
            if invalidatesAll || values.allSatisfy({ $0 == nil }) || changes.count + identifiers.count > 16384 {
                requiresRebuild = true
                changes.removeAll()
            }
            guard !requiresRebuild else { return }
            let removed = values[2] ?? []
            for id in identifiers {
                changes[id] = removed.contains(id)
            }
        }
    }
}

actor CatalogSubstringIndex {
    private static let groups: [CatalogSearchGroup] = [.tracks, .albums, .artists, .tags]
    private let invalidation: CatalogIndexInvalidation
    private let container: ModelContainer
    private var ready: (generation: UInt64, database: DatabaseQueue)?
    private var building: (generation: UInt64, task: Task<Void, Never>)?
    private var canUseIndex = true

    init(container: ModelContainer) {
        self.container = container
        invalidation = CatalogIndexInvalidation(container: container)
    }

    func prepare() async {
        let generation = invalidation.current
        guard canUseIndex, ready?.generation != generation else { return }
        if let building, building.generation == generation {
            await building.task.value
            return
        }
        building?.task.cancel()
        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            guard let self else { return }
            await update(generation: generation)
        }
        building = (generation, task)
        await task.value
        if building?.generation == generation {
            building = nil
        }
    }

    private func update(generation: UInt64) async {
        if let ready, let changes = invalidation.pending(at: generation) {
            do {
                let reader = LibraryRepository(modelContainer: container)
                let delta = try await reader.catalogIndexDelta(changes)
                if let delta {
                    try await ready.database.write { db in
                        try Task.checkCancellation()
                        for key in delta.keys {
                            try db.execute(sql: """
                            DELETE FROM catalog_lookup WHERE rowid = (SELECT rowid FROM catalog_keys WHERE key = ?)
                            """, arguments: [key])
                            try db.execute(sql: "DELETE FROM catalog_keys WHERE key = ?", arguments: [key])
                        }
                        try Self.write(delta.documents, in: db)
                    }
                    guard !Task.isCancelled, generation == invalidation.current else { return }
                    self.ready = (generation, ready.database)
                    invalidation.acknowledge(generation)
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                // The complete rebuild also repairs an inconsistent derived index.
            }
        }
        await rebuild(generation: generation)
    }

    private func rebuild(generation: UInt64) async {
        guard !Task.isCancelled, generation == invalidation.current else { return }
        ready = nil
        do {
            let database = try DatabaseQueue()
            do {
                try await database.write { db in
                    try db.execute(sql: """
                    CREATE VIRTUAL TABLE catalog_lookup USING fts5(
                        search_key, sort_key UNINDEXED, entity_id UNINDEXED, sort_identity UNINDEXED, category UNINDEXED,
                        tokenize='trigram case_sensitive 1'
                    );
                    CREATE TABLE catalog_keys (key TEXT PRIMARY KEY, rowid INTEGER NOT NULL);
                    """)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, generation == invalidation.current else { return }
                canUseIndex = false
                return
            }
            let reader = LibraryRepository(modelContainer: container)
            for group in Self.groups {
                try Task.checkCancellation()
                guard generation == invalidation.current else { return }
                let documents = try await reader.catalogIndexEntries(group: group)
                try await database.write { db in try Self.write(documents, in: db) }
            }
            guard !Task.isCancelled, generation == invalidation.current else { return }
            ready = (generation, database)
            invalidation.acknowledge(generation)
        } catch {
            // The index is derived and can be rebuilt after a failed preparation.
        }
    }

    private static func write(_ documents: [CatalogIndexEntry], in db: Database) throws {
        let insert = try db.makeStatement(sql: """
        INSERT INTO catalog_lookup(search_key, sort_key, entity_id, sort_identity, category) VALUES (?, ?, ?, ?, ?)
        """)
        let map = try db.makeStatement(sql: "INSERT INTO catalog_keys (key, rowid) VALUES (?, ?)")
        for (offset, document) in documents.enumerated() {
            if offset.isMultiple(of: 512) {
                try Task.checkCancellation()
            }
            try insert.execute(arguments: [document.searchText ?? document.key, document.key, document.id.uuidString,
                                           document.identity, document.group.rawValue])
            if let key = document.modelKey {
                try map.execute(arguments: [key, db.lastInsertedRowID])
            }
        }
    }

    func search(
        repository: LibraryRepository,
        query: String,
        limit requestedLimit: Int = 40,
        group: CatalogSearchGroup? = nil,
        after cursor: LibraryPageCursor? = nil
    ) async throws -> CatalogSearchResults? {
        let limit = min(max(requestedLimit, 1), LibraryRepository.maximumPageSize)
        let normalized = SearchNormalizer.normalize(query)
        let tokens = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
        let indexed = tokens.filter { $0.unicodeScalars.count >= 3 }
        guard !indexed.isEmpty else { return nil }
        if ready?.generation != invalidation.current {
            await prepare()
        }
        guard let ready, ready.generation == invalidation.current else { return nil }
        try Task.checkCancellation()
        let expression = indexed.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")
        let short = tokens.filter { $0.unicodeScalars.count < 3 }
        let groups = group.map { [$0] } ?? Self.groups
        let hits = try await ready.database.read { database in
            var matches: [CatalogSearchGroup: [CatalogIndexEntry]] = [:]
            for group in groups {
                try Task.checkCancellation()
                var clauses = ["catalog_lookup MATCH ?", "category = ?"]
                var arguments: StatementArguments = [expression, group.rawValue]
                for token in short {
                    clauses.append("instr(search_key, ?) > 0")
                    arguments += [token]
                }
                if let cursor {
                    clauses.append("(sort_key > ? OR (sort_key = ? AND sort_identity > ?))")
                    arguments += [cursor.sortValue, cursor.sortValue, cursor.identity]
                }
                arguments += [limit + 1]
                let rows = try Row.fetchAll(database, sql: """
                SELECT sort_key, entity_id, sort_identity FROM catalog_lookup
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY sort_key, sort_identity
                LIMIT ?
                """, arguments: arguments)
                matches[group] = rows.compactMap { row in
                    let rawID: String = row["entity_id"]
                    guard let id = UUID(uuidString: rawID) else { return nil }
                    return CatalogIndexEntry(id: id, key: row["sort_key"],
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
            return try trackIndexEntries(ids: nil)
        case .artists:
            var descriptor = FetchDescriptor<ArtistRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedName, \.sortIdentity]
            return try modelContext.fetch(descriptor).map(artistIndexEntry)
        case .albums:
            var descriptor = FetchDescriptor<AlbumRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedTitle, \.sortIdentity]
            return try modelContext.fetch(descriptor).map(albumIndexEntry)
        case .tags:
            var descriptor = FetchDescriptor<TagRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedPath]
            return try modelContext.fetch(descriptor).map(tagIndexEntry)
        case .lyrics:
            return []
        }
    }

    func catalogIndexDelta(_ changes: [PersistentIdentifier: Bool]) throws -> CatalogIndexDelta? {
        var documents: [CatalogIndexEntry] = []
        var keys: Set<String> = []
        var trackIDs: Set<UUID> = []
        for (id, deleted) in changes {
            try Task.checkCancellation()
            switch id.entityName {
            case "TrackRecord", "AlbumRecord", "ArtistRecord", "TagRecord":
                try keys.insert(Self.catalogModelKey(id))
                if deleted {
                    if id.entityName == "AlbumRecord" || id.entityName == "ArtistRecord" {
                        return nil
                    }
                    continue
                }
            case "TrackArtistCreditRecord":
                if deleted {
                    return nil
                }
            default:
                continue
            }
            switch modelContext.model(for: id) {
            case let track as TrackRecord:
                trackIDs.insert(track.id)
            case let credit as TrackArtistCreditRecord:
                trackIDs.insert(credit.trackID)
            case let artist as ArtistRecord:
                try documents.append(artistIndexEntry(artist))
                try trackIDs.formUnion(playlistTrackIDs(artistID: artist.id))
            case let album as AlbumRecord:
                try documents.append(albumIndexEntry(album))
                try trackIDs.formUnion(playlistTrackIDs(albumID: album.id))
            case let tag as TagRecord:
                try documents.append(tagIndexEntry(tag))
            default:
                return nil
            }
        }
        let tracks = try trackIndexEntries(ids: Array(trackIDs))
        for track in tracks {
            if let key = track.modelKey {
                keys.insert(key)
            }
        }
        documents.append(contentsOf: tracks)
        return CatalogIndexDelta(keys: keys, documents: documents)
    }

    private func trackIndexEntries(ids: [UUID]?) throws -> [CatalogIndexEntry] {
        if ids?.isEmpty == true {
            return []
        }
        var credits = if let ids {
            FetchDescriptor(predicate: #Predicate<TrackArtistCreditRecord> { ids.contains($0.trackID) })
        } else {
            FetchDescriptor<TrackArtistCreditRecord>()
        }
        credits.propertiesToFetch = [\.trackID, \.displayArtistName]
        credits.includePendingChanges = false
        var byTrack: [UUID: [String]] = [:]
        for (offset, credit) in try modelContext.fetch(credits, batchSize: 1024).enumerated() {
            if offset.isMultiple(of: 512) {
                try Task.checkCancellation()
            }
            byTrack[credit.trackID, default: []].append(credit.displayArtistName)
        }
        var tracks = if let ids {
            FetchDescriptor(predicate: #Predicate<TrackRecord> { ids.contains($0.id) })
        } else {
            FetchDescriptor<TrackRecord>()
        }
        tracks.relationshipKeyPathsForPrefetching = [\.artist, \.album]
        tracks.includePendingChanges = false
        return try modelContext.fetch(tracks, batchSize: 1024).enumerated().map { offset, track in
            if offset.isMultiple(of: 512) {
                try Task.checkCancellation()
            }
            let names = byTrack[track.id, default: []].joined(separator: " ")
            let document = [track.normalizedTitle, track.artist?.normalizedName ?? "",
                            track.album?.normalizedTitle ?? "", names, track.originalFilename]
                .joined(separator: " ")
            return try CatalogIndexEntry(
                id: track.id, key: track.normalizedTitle, identity: track.sortIdentity, group: .tracks,
                searchText: SearchNormalizer.normalize(document),
                modelKey: Self.catalogModelKey(track.persistentModelID)
            )
        }
    }

    private func artistIndexEntry(_ record: ArtistRecord) throws -> CatalogIndexEntry {
        try CatalogIndexEntry(id: record.id, key: record.normalizedName, identity: record.sortIdentity,
                              group: .artists, modelKey: Self.catalogModelKey(record.persistentModelID))
    }

    private func albumIndexEntry(_ record: AlbumRecord) throws -> CatalogIndexEntry {
        try CatalogIndexEntry(id: record.id, key: record.normalizedTitle, identity: record.sortIdentity,
                              group: .albums, modelKey: Self.catalogModelKey(record.persistentModelID))
    }

    private func tagIndexEntry(_ record: TagRecord) throws -> CatalogIndexEntry {
        try CatalogIndexEntry(id: record.id, key: record.normalizedPath, identity: record.id.uuidString,
                              group: .tags, modelKey: Self.catalogModelKey(record.persistentModelID))
    }

    private static func catalogModelKey(_ id: PersistentIdentifier) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(id).base64EncodedString()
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
