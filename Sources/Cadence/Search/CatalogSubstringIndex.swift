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
                        tracks, albums, artists, tags, sort_key UNINDEXED, entity_id UNINDEXED, sort_identity UNINDEXED,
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
        let inserts = try Dictionary(uniqueKeysWithValues: groups.map { group in
            let statement = try db.cachedStatement(sql: """
            INSERT INTO catalog_lookup(\(group.rawValue), sort_key, entity_id, sort_identity) VALUES (?, ?, ?, ?)
            """)
            return (group, statement)
        })
        let map = try db.makeStatement(sql: "INSERT INTO catalog_keys (key, rowid) VALUES (?, ?)")
        for (offset, document) in documents.enumerated() {
            if offset.isMultiple(of: 512) {
                try Task.checkCancellation()
            }
            guard let insert = inserts[document.group] else { continue }
            try insert.execute(arguments: [
                document.searchText ?? document.key, document.key, document.id.uuidString, document.identity,
            ])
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
        let expression = indexed.map {
            "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: " AND ")
        let short = tokens.filter { $0.unicodeScalars.count < 3 }
        let groups = group.map { [$0] } ?? Self.groups
        let hits = try await ready.database.read { database in
            var matches: [CatalogSearchGroup: [CatalogIndexEntry]] = [:]
            for group in groups {
                try Task.checkCancellation()
                // Match only the facet's indexed column. A shared text column forces SQLite
                // to open every matching track merely to discard it from the other facets.
                guard Self.groups.contains(group) else { continue }
                let column = group.rawValue
                var clauses = ["\(column) MATCH ?"]
                var arguments: StatementArguments = [expression]
                for token in short {
                    clauses.append("instr(\(column), ?) > 0")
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
