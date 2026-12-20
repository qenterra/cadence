import Foundation
import GRDB
import SwiftData

struct LibraryGRDBConfiguration: DataStoreConfiguration {
    typealias Store = LibraryGRDBStore

    let name = "CadenceGRDB"
    let url: URL
    var schema: Schema?
}

/// SwiftData supplies model observation and pending edits. GRDB owns the
/// durable catalog, its queries, and its transactions.
final class LibraryGRDBStore: DataStore, Sendable {
    typealias Snapshot = DefaultSnapshot

    let configuration: LibraryGRDBConfiguration
    let schema: Schema
    let storage: LibraryGRDBDatabase
    var identifier: String {
        storage.identifier
    }

    init(_ configuration: LibraryGRDBConfiguration, migrationPlan _: (any SchemaMigrationPlan.Type)?) throws {
        self.configuration = configuration
        schema = configuration.schema ?? Schema(versionedSchema: CadenceSchemaV7.self)
        storage = try LibraryGRDBDatabase(url: configuration.url)
    }

    func fetch<T: PersistentModel>(_ request: DataStoreFetchRequest<T>) throws -> DataStoreFetchResult<T, Snapshot> {
        let selection = try Self.selection(for: request.descriptor)
        let query = Self.query
        let relations: [Relation] = request.descriptor.relationshipKeyPathsForPrefetching.compactMap { keyPath in
            guard let field = query.fields[keyPath], let entity = query.relationships[keyPath] else { return nil }
            return Relation(entity: entity, column: query.column(field))
        }
        return try storage.writer.read { db in
            let columns = (["payload"] + relations.map(\.column)).joined(separator: ", ")
            let sql = "SELECT " + columns + " " + selection.sql
            let rows = try Row.fetchCursor(db, sql: sql, arguments: selection.bindings)
            var snapshots: [Snapshot] = []
            var referenced: [String: Set<Data>] = [:]
            let decoder = JSONDecoder()
            while let row = try rows.next() {
                if snapshots.count.isMultiple(of: 512) {
                    try Task.checkCancellation()
                }
                let payload: String = row[0]
                try snapshots.append(decoder.decode(Snapshot.self, from: Data(payload.utf8)))
                for (offset, relation) in relations.enumerated() {
                    if let id: String = row[offset + 1] {
                        referenced[relation.entity, default: []].insert(Data(id.utf8))
                    }
                }
            }
            return try DataStoreFetchResult(
                descriptor: request.descriptor, fetchedSnapshots: snapshots,
                relatedSnapshots: Self.snapshots(with: referenced.mapValues(Array.init), in: db)
            )
        }
    }

    func fetchCount(_ request: DataStoreFetchRequest<some PersistentModel>) throws -> Int {
        let selection = try Self.selection(for: request.descriptor, ordered: false)
        return try storage.writer.read { db in
            let sql = "SELECT count(*) FROM (SELECT 1 " + selection.sql + ")"
            return try Int.fetchOne(db, sql: sql, arguments: selection.bindings) ?? 0
        }
    }

    func fetchIdentifiers(_ request: DataStoreFetchRequest<some PersistentModel>) throws -> [PersistentIdentifier] {
        let selection = try Self.selection(for: request.descriptor)
        return try storage.writer.read { db in
            let decoder = JSONDecoder()
            return try Data.fetchAll(db, sql: "SELECT identifier " + selection.sql, arguments: selection.bindings)
                .map { try decoder.decode(PersistentIdentifier.self, from: $0) }
        }
    }

    func save(_ request: DataStoreSaveChangesRequest<Snapshot>) throws -> DataStoreSaveChangesResult<Snapshot> {
        let remapping = try Self.remap(request.inserted.map(\.persistentIdentifier), to: identifier)
        let saved = (request.inserted + request.updated).map { snapshot in
            snapshot.copy(
                persistentIdentifier: remapping[snapshot.persistentIdentifier] ?? snapshot.persistentIdentifier,
                remappedIdentifiers: remapping
            )
        }
        try storage.writer.write { db in
            let encoder = Self.encoder()
            let key = LibraryGRDBQuery.identifierKey("identifier")
            let parameter = LibraryGRDBQuery.identifierKey("?")
            let delete = try db.cachedStatement(
                sql: "DELETE FROM cadence_records WHERE entity = ? AND \(key) = \(parameter)"
            )
            for deleted in request.deleted {
                let key = deleted.persistentIdentifier
                try delete.execute(arguments: [key.entityName, encoder.encode(key)])
            }
            for snapshot in saved {
                try Self.record(for: snapshot, using: encoder).write(in: db)
            }
        }
        let inserted = Set(remapping.values)
        return DataStoreSaveChangesResult(
            for: identifier,
            remappedIdentifiers: remapping,
            snapshotsToReregister: Dictionary(
                uniqueKeysWithValues: saved.filter { inserted.contains($0.persistentIdentifier) }
                    .map { ($0.persistentIdentifier, $0) }
            )
        )
    }

    func cachedSnapshots(
        for persistentIdentifiers: [PersistentIdentifier], editingState _: EditingState
    ) throws -> [PersistentIdentifier: Snapshot] {
        guard !persistentIdentifiers.isEmpty else { return [:] }
        let groups = Dictionary(grouping: persistentIdentifiers, by: \.entityName)
        let encoder = Self.encoder()
        let keys = try groups.mapValues { try $0.map(encoder.encode) }
        return try storage.writer.read { db in try Self.snapshots(with: keys, in: db) }
    }

    func erase() throws {
        try storage.writer.write { db in
            try db.execute(sql: "DELETE FROM cadence_records")
        }
    }

    static func remap(
        _ identifiers: [PersistentIdentifier], to storeID: String
    ) throws -> [PersistentIdentifier: PersistentIdentifier] {
        var mapping: [PersistentIdentifier: PersistentIdentifier] = [:]
        mapping.reserveCapacity(identifiers.count)
        for id in identifiers {
            mapping[id] = try PersistentIdentifier.identifier(
                for: storeID, entityName: id.entityName, primaryKey: UUID()
            )
        }
        return mapping
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    static func record(for snapshot: Snapshot, using encoder: JSONEncoder) throws -> LibraryGRDBDatabase.Record {
        let id = snapshot.persistentIdentifier
        let identifier = try encoder.encode(id)
        guard let payload = try String(bytes: encoder.encode(snapshot), encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return LibraryGRDBDatabase.Record(entity: id.entityName, identifier: identifier, payload: payload)
    }

    private static func selection<T: PersistentModel>(
        for descriptor: FetchDescriptor<T>, ordered: Bool = true
    ) throws -> (sql: String, bindings: StatementArguments) {
        let query = Self.query
        var sql = "FROM cadence_records WHERE entity = ?"
        var bindings: StatementArguments = [Schema.entityName(for: T.self)]
        if let predicate = descriptor.predicate {
            do {
                let condition = try query.condition(predicate)
                sql += " AND " + condition.sql
                bindings += condition.arguments
            } catch LibraryGRDBQuery.TranslationError.unsupportedExpression {
                throw DataStoreError.preferInMemoryFilter
            }
        }
        if ordered, !descriptor.sortBy.isEmpty {
            do {
                sql += try " ORDER BY " + query.order(descriptor.sortBy)
            } catch LibraryGRDBQuery.TranslationError.unsupportedExpression {
                throw DataStoreError.preferInMemorySort
            }
        }
        if descriptor.fetchLimit != nil || descriptor.fetchOffset != nil {
            sql += " LIMIT ? OFFSET ?"
            bindings += [descriptor.fetchLimit ?? -1, descriptor.fetchOffset ?? 0]
        }
        return (sql, bindings)
    }

    private struct Relation: Sendable {
        let entity: String
        let column: String
    }

    private static var query: LibraryGRDBQuery {
        LibraryGRDBQuery(fields: LibraryGRDBQuery.catalogFields, relationships: LibraryGRDBQuery.catalogRelationships)
    }

    private static func snapshots(
        with keys: [String: [Data]], in db: Database
    ) throws -> [PersistentIdentifier: Snapshot] {
        let decoder = JSONDecoder()
        var snapshots: [PersistentIdentifier: Snapshot] = [:]
        for (entity, identifiers) in keys {
            for start in stride(from: 0, to: identifiers.count, by: 500) {
                try Task.checkCancellation()
                let chunk = identifiers[start ..< min(start + 500, identifiers.count)]
                let parameter = LibraryGRDBQuery.identifierKey("?")
                let placeholders = Array(repeating: parameter, count: chunk.count).joined(separator: ", ")
                let key = LibraryGRDBQuery.identifierKey("identifier")
                let query = "SELECT payload FROM cadence_records WHERE entity = ? AND \(key) IN (\(placeholders))"
                let bindings = StatementArguments([entity]) + StatementArguments(chunk)
                let cursor = try String.fetchCursor(db, sql: query, arguments: bindings)
                while let payload = try cursor.next() {
                    let snapshot = try decoder.decode(Snapshot.self, from: Data(payload.utf8))
                    snapshots[snapshot.persistentIdentifier] = snapshot
                }
            }
        }
        return snapshots
    }
}
