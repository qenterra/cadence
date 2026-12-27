import Foundation
import GRDB
import SwiftData

enum LibraryGRDBMigration {
    static func open(
        at url: URL, local: LocalLibraryCatalogLocation, fileManager: FileManager
    ) throws -> (container: ModelContainer, migrated: Bool) {
        if try LibraryGRDBDatabase.usesGRDB(at: url) || !fileManager.fileExists(atPath: url.path) {
            return try (container(at: url), false)
        }

        let guardPath = LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL)
        let recovery = "Catalog Recovery/GRDB-\(UUID().uuidString)"
        let directory = local.rootURL.appending(path: recovery, directoryHint: .isDirectory)
        try guardPath.ensureDirectoryChain(to: directory, fileManager: fileManager)
        let legacy = directory.appending(path: "Legacy.store")
        let staging = directory.appending(path: "Migrated.sqlite")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? fileManager.removeItem(at: URL(filePath: staging.path + suffix))
            }
        }

        // Open a consistent copy with the released SwiftData migration plan.
        // Leave the active catalog intact until the new storage validates.
        try CloudLibraryCatalog.copyDatabase(from: url, to: legacy)
        let database = try LibraryGRDBDatabase(url: staging)
        let expected = try autoreleasepool {
            try copyModels(from: LibraryContainerFactory.legacyPersistent(storeURL: legacy), to: database)
        }
        try autoreleasepool {
            let staged = try container(at: staging)
            try validate(staged, expected: expected)
        }

        try Task.checkCancellation()
        let target = try DatabaseQueue(path: url.path)
        try database.writer.backup(to: target)
        try target.close()
        do {
            return try (container(at: url), true)
        } catch {
            try restore(legacy, to: url, after: error)
            throw error
        }
    }

    static func container(at url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: CadenceSchemaV7.self)
        let configuration = LibraryGRDBConfiguration(url: url, schema: schema)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private static func restore(_ legacy: URL, to url: URL, after openError: Error) throws {
        do {
            try CloudLibraryCatalog.copyDatabase(from: legacy, to: url)
        } catch {
            throw LibraryContainerMigrationRollbackError(
                openFailure: openError.localizedDescription, rollbackFailure: error.localizedDescription
            )
        }
    }

    private static func copyModels(
        from legacy: ModelContainer, to destination: LibraryGRDBDatabase
    ) throws -> [String: Int] {
        let context = ModelContext(legacy)
        let types = CadenceSchemaV7.models
        var expected: [String: Int] = [:]
        var identifiers: [PersistentIdentifier] = []
        for type in types {
            try Task.checkCancellation()
            let ids = try fetchIdentifiers(of: type, in: context)
            expected[Schema.entityName(for: type)] = ids.count
            identifiers.append(contentsOf: ids)
        }
        let mapping = try LibraryGRDBStore.remap(identifiers, to: destination.identifier)
        try destination.writer.write { db in
            let encoder = LibraryGRDBStore.encoder()
            for type in types {
                try copy(type, context: context, mapping: mapping, encoder: encoder, into: db)
            }
        }
        return expected
    }

    private static func fetchIdentifiers<T: PersistentModel>(
        of _: T.Type, in context: ModelContext
    ) throws -> [PersistentIdentifier] {
        try context.fetchIdentifiers(FetchDescriptor<T>())
    }

    private static func copy<T: PersistentModel>(
        _: T.Type, context: ModelContext, mapping: [PersistentIdentifier: PersistentIdentifier],
        encoder: JSONEncoder, into db: Database
    ) throws {
        var descriptor = FetchDescriptor<T>()
        descriptor.includePendingChanges = false
        // DefaultStore faults are local to the legacy store; only resolved
        // relationship identifiers can be remapped into a portable snapshot.
        guard let entity = context.container.schema.entity(for: T.self) else {
            throw LibraryGRDBError.incompleteMigration
        }
        descriptor.relationshipKeyPathsForPrefetching = try entity.relationships.map { relationship in
            guard let path = relationship.keypath as? PartialKeyPath<T> else {
                throw LibraryGRDBError.incompleteMigration
            }
            return path
        }
        for model in try context.fetch(descriptor, batchSize: 256) {
            try Task.checkCancellation()
            guard let id = mapping[model.persistentModelID] else { throw LibraryGRDBError.incompleteMigration }
            let snapshot = portableSnapshot(
                from: model, relationships: descriptor.relationshipKeyPathsForPrefetching,
                destinationID: id, mapping: mapping
            )
            try LibraryGRDBStore.record(for: snapshot, using: encoder).write(in: db)
        }
    }

    static func portableSnapshot<T: PersistentModel>(
        from model: T, relationships: [PartialKeyPath<T>],
        destinationID: PersistentIdentifier, mapping: [PersistentIdentifier: PersistentIdentifier]
    ) -> DefaultSnapshot {
        // A prefetch hint is not a guarantee. A DefaultStore fault is meaningful only
        // to the source store and cannot be remapped into a portable GRDB snapshot.
        let resolved = relationships.map { model[keyPath: $0] }
        return withExtendedLifetime(resolved) {
            var related: [PersistentIdentifier: any BackingData] = [:]
            return DefaultSnapshot(from: model.persistentBackingData, relatedBackingDatas: &related)
                .copy(persistentIdentifier: destinationID, remappedIdentifiers: mapping)
        }
    }

    private static func validate(_ container: ModelContainer, expected: [String: Int]) throws {
        let context = ModelContext(container)
        for type in CadenceSchemaV7.models {
            let count = try countModels(of: type, in: context)
            guard count == expected[Schema.entityName(for: type)] else { throw LibraryGRDBError.incompleteMigration }
        }
    }

    private static func countModels<T: PersistentModel>(of _: T.Type, in context: ModelContext) throws -> Int {
        var sample = FetchDescriptor<T>()
        sample.fetchLimit = 1
        _ = try context.fetch(sample)
        return try context.fetchCount(FetchDescriptor<T>())
    }
}
