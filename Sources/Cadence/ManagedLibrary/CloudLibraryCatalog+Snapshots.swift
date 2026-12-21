import Foundation
import GRDB

extension CloudLibraryCatalog {
    func restore(
        archive: URL, package: ManagedLibraryPackage, local: LocalLibraryCatalogLocation, identity: LibraryIdentity
    ) throws {
        let fm = FileManager.default
        let guardPath = LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL)
        try guardPath.ensureDirectoryChain(to: local.metadataDirectoryURL, fileManager: fm)
        let staged = local.metadataDirectoryURL.appending(path: "CloudRestore-\(UUID().uuidString).sqlite")
        defer { try? fm.removeItem(at: staged) }
        let result = FileCoordinationResult<Header>()
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: archive, options: [], error: &coordinationError
        ) { source in
            result.capture {
                guard try LocalCatalogPathGuard(trustedRoot: package.packageURL).regularFileExists(at: source) else {
                    throw CloudDriveError.invalidCatalog
                }
                guard NSFileVersion.unresolvedConflictVersionsOfItem(at: source)?.isEmpty != false else {
                    throw CloudDriveError.conflictingCatalog
                }
                try Self.copyDatabase(from: source, to: staged, verify: false)
                let header = try Self.readHeader(staged)
                guard header.libraryID == identity.id else { throw CloudDriveError.invalidCatalog }
                return header
            }
        }
        if let coordinationError {
            throw coordinationError
        }
        let header = try result.get()
        let database = try DatabaseQueue(path: staged.path)
        try database.write { db in
            guard try String.fetchOne(db, sql: "PRAGMA quick_check") == "ok" else {
                throw CloudDriveError.invalidCatalog
            }
            try db.execute(sql: "DROP TABLE " + Self.headerTable)
        }
        try database.close()
        let publication = Publication(
            packagePath: package.packageURL.standardizedFileURL.path,
            published: header.revision
        )
        let stateURL = local.rootURL.appending(path: "CloudCatalogState.json")
        try JSONEncoder().encode(publication).write(to: stateURL, options: .atomic)
        try fm.moveItem(at: staged, to: local.storeURL)
    }

    static func makeSnapshot(from sourceURL: URL, to destination: URL, header: Header) throws {
        try copyDatabase(from: sourceURL, to: destination, verify: false)
        let target = try DatabaseQueue(path: destination.path)
        let data = try JSONEncoder().encode(header)
        try target.write { db in
            try db.execute(sql: "CREATE TABLE " + Self.headerTable + " (payload BLOB NOT NULL)")
            try db.execute(sql: "INSERT INTO " + Self.headerTable + " VALUES (?)", arguments: [data])
        }
        try target.close()
    }

    nonisolated static func copyDatabase(from sourceURL: URL, to destination: URL, verify: Bool = true) throws {
        let source = try readOnly(sourceURL)
        let target = try DatabaseQueue(path: destination.path)
        try source.backup(to: target)
        try target.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode=DELETE")
            if verify {
                guard try String.fetchOne(db, sql: "PRAGMA quick_check") == "ok" else {
                    throw CloudDriveError.invalidCatalog
                }
            }
        }
        try target.close()
        try source.close()
    }

    static func readHeader(_ url: URL) throws -> Header {
        let database = try readOnly(url)
        let header = try database.read { db in
            guard try db.tableExists(headerTable),
                  let data = try Data.fetchOne(
                      db,
                      sql: "SELECT payload FROM " + headerTable
                          + " WHERE typeof(payload) = 'blob' AND length(payload) <= 4096"
                  ),
                  let header = try? JSONDecoder().decode(Header.self, from: data),
                  try header.version == (db.tableExists("cadence_catalog") ? 2 : 1) else {
                throw CloudDriveError.invalidCatalog
            }
            return header
        }
        try database.close()
        return header
    }

    static func readOnly(_ url: URL) throws -> DatabaseQueue {
        let pathGuard = LocalCatalogPathGuard(trustedRoot: url.deletingLastPathComponent())
        guard try pathGuard.regularFileExists(at: url) else { throw CloudDriveError.invalidCatalog }
        try validateSidecars(of: url, pathGuard: pathGuard)
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.path, configuration: config)
    }

    static func validateSidecars(of url: URL, pathGuard: LocalCatalogPathGuard) throws {
        for suffix in ["-wal", "-shm", "-journal"] {
            _ = try pathGuard.regularFileExists(at: URL(filePath: url.path + suffix, directoryHint: .notDirectory))
        }
    }
}
