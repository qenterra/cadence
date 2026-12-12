import Foundation
import GRDB
import Synchronization

/// Copies SQLite through its online backup API so the cloud file is a complete,
/// immutable snapshot of committed data, including pages in the local WAL.
actor CloudLibraryCatalog {
    static let shared = CloudLibraryCatalog()
    static let archiveName = "Cadence Catalog.sqlite"

    private struct Header: Codable, Equatable, Sendable {
        let version: Int
        let libraryID: UUID
        let revision: UUID
    }

    private struct Publication: Codable, Sendable {
        let packagePath: String
        var published: UUID?
        var pending: UUID?
    }

    private static let headerTable = "cadence_cloud_catalog_header"
    private let access: CloudDriveAccess
    private let applicationSupportDirectory: URL?

    init(access: CloudDriveAccess = .live, applicationSupportDirectory: URL? = nil) {
        self.access = access
        self.applicationSupportDirectory = applicationSupportDirectory
    }

    func restoreIfMissing(package: ManagedLibraryPackage) async throws {
        guard package.location.usesCloudDrive else { return }
        let identity = try await downloadedIdentity(package)
        let local = try localCatalog(for: identity)
        guard !FileManager.default.fileExists(atPath: local.storeURL.path) else { return }
        let archive = try archiveURL(for: package)
        if !CloudDriveAccess.exists(archive) {
            // A previously populated library without its snapshot must fail closed
            // in the existing catalog migration path.
            return
        }
        try await access.materialize(archive)
        guard !FileManager.default.fileExists(atPath: local.storeURL.path) else { return }
        try restore(archive: archive, package: package, local: local, identity: identity)
    }

    func downloadedIdentity(_ package: ManagedLibraryPackage) async throws -> LibraryIdentity {
        if package.location.usesCloudDrive {
            try await access.materialize(package.identityURL)
        }
        return try package.readIdentity()
    }

    func verifyPublishedArchive(_ package: ManagedLibraryPackage, identity: LibraryIdentity) async throws {
        guard package.location.usesCloudDrive else { return }
        let archive = try archiveURL(for: package)
        guard CloudDriveAccess.exists(archive) else { throw CloudDriveError.invalidCatalog }
        try await access.materialize(archive)
        guard try Self.readHeader(archive).libraryID == identity.id else { throw CloudDriveError.invalidCatalog }
        try await access.waitForUploads([package.identityURL, archive])
    }

    private func publish(_ package: ManagedLibraryPackage, expectedIdentity: LibraryIdentity?) async throws -> URL {
        let identity = try await downloadedIdentity(package)
        guard expectedIdentity == nil || identity == expectedIdentity else { throw CloudDriveError.invalidCatalog }
        let local = try localCatalog(for: identity)
        let archive = try archiveURL(for: package)
        if CloudDriveAccess.exists(archive) {
            try await access.materialize(archive)
        }
        try writeArchive(archive, package: package, local: local, identity: identity)
        return archive
    }

    func publishAndWait(_ package: ManagedLibraryPackage, expectedIdentity: LibraryIdentity? = nil) async throws {
        let archive = try await publish(package, expectedIdentity: expectedIdentity)
        try await access.waitForUploads([package.identityURL, archive])
    }

    static func archiveURL(_ package: ManagedLibraryPackage) -> URL {
        package.metadataDirectoryURL.appending(path: archiveName, directoryHint: .notDirectory)
    }

    private func localCatalog(for identity: LibraryIdentity) throws -> LocalLibraryCatalogLocation {
        if let applicationSupportDirectory {
            return LocalLibraryCatalogLocation(applicationSupportDirectory: applicationSupportDirectory, identity: identity)
        }
        return try LocalLibraryCatalogLocation.currentUser(identity: identity)
    }

    private func archiveURL(for package: ManagedLibraryPackage) throws -> URL {
        try package.location.resolve(relativePath: "Metadata/" + Self.archiveName, directoryHint: .notDirectory)
    }

    private func writeArchive(
        _ archive: URL, package: ManagedLibraryPackage, local: LocalLibraryCatalogLocation, identity: LibraryIdentity
    ) throws {
        let fm = FileManager.default
        let stateURL = local.rootURL.appending(path: "CloudCatalogState.json")
        let path = package.packageURL.standardizedFileURL.path
        let previous = try? JSONDecoder().decode(Publication.self, from: Data(contentsOf: stateURL))
        let previousState = previous.flatMap { $0.packagePath == path ? $0 : nil } ?? Publication(packagePath: path)
        let header = Header(version: 1, libraryID: identity.id, revision: UUID())
        let staged = local.metadataDirectoryURL.appending(path: "CloudCatalog-\(UUID().uuidString).sqlite")
        defer { try? fm.removeItem(at: staged) }
        try Self.makeSnapshot(from: local.storeURL, to: staged, header: header)

        let result = Mutex<Result<Void, Error>?>(nil)
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: archive, options: .forReplacing, error: &coordinationError
        ) { destination in
            let outcome: Result<Void, Error> = Result {
                var state = previousState
                if NSFileVersion.unresolvedConflictVersionsOfItem(at: destination)?.isEmpty == false {
                    throw CloudDriveError.conflictingCatalog
                }
                if fm.fileExists(atPath: destination.path) {
                    let current = try Self.readHeader(destination)
                    guard current.libraryID == identity.id, current.revision == previous?.published
                        || current.revision == previous?.pending else {
                        throw CloudDriveError.conflictingCatalog
                    }
                } else if state.published != nil {
                    throw CloudDriveError.conflictingCatalog
                }
                let temporary = destination.deletingLastPathComponent()
                    .appending(path: ".Catalog-\(UUID().uuidString).tmp", directoryHint: .notDirectory)
                defer { try? fm.removeItem(at: temporary) }
                try fm.copyItem(at: staged, to: temporary)
                state.pending = header.revision
                try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: temporary)
                } else {
                    try fm.moveItem(at: temporary, to: destination)
                }
                state.published = header.revision
                state.pending = nil
                try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
            }
            result.withLock { $0 = outcome }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome = result.withLock({ $0 }) else { throw CloudDriveError.invalidCatalog }
        try outcome.get()
    }

    private func restore(
        archive: URL, package: ManagedLibraryPackage, local: LocalLibraryCatalogLocation, identity: LibraryIdentity
    ) throws {
        let fm = FileManager.default
        let guardPath = LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL)
        try guardPath.ensureDirectoryChain(to: local.metadataDirectoryURL, fileManager: fm)
        let staged = local.metadataDirectoryURL.appending(path: "CloudRestore-\(UUID().uuidString).sqlite")
        defer { try? fm.removeItem(at: staged) }
        let result = Mutex<Result<Header, Error>?>(nil)
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: archive, options: [], error: &coordinationError
        ) { source in
            let outcome: Result<Header, Error> = Result {
                guard NSFileVersion.unresolvedConflictVersionsOfItem(at: source)?.isEmpty != false else {
                    throw CloudDriveError.conflictingCatalog
                }
                let header = try Self.readHeader(source)
                guard header.libraryID == identity.id else { throw CloudDriveError.invalidCatalog }
                try fm.copyItem(at: source, to: staged)
                return header
            }
            result.withLock { $0 = outcome }
        }
        if let coordinationError { throw coordinationError }
        guard let header = try result.withLock({ $0 })?.get() else { throw CloudDriveError.invalidCatalog }
        let database = try DatabaseQueue(path: staged.path)
        try database.write { db in
            guard try String.fetchOne(db, sql: "PRAGMA quick_check") == "ok" else {
                throw CloudDriveError.invalidCatalog
            }
            try db.execute(sql: "DROP TABLE " + Self.headerTable)
        }
        try database.close()
        let publication = Publication(packagePath: package.packageURL.standardizedFileURL.path, published: header.revision)
        let stateURL = local.rootURL.appending(path: "CloudCatalogState.json")
        try JSONEncoder().encode(publication).write(to: stateURL, options: .atomic)
        try fm.moveItem(at: staged, to: local.storeURL)
    }

    private static func makeSnapshot(from sourceURL: URL, to destination: URL, header: Header) throws {
        let source = try readOnly(sourceURL)
        let target = try DatabaseQueue(path: destination.path)
        try source.backup(to: target)
        try target.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode=DELETE")
        }
        let data = try JSONEncoder().encode(header)
        try target.write { db in
            try db.execute(sql: "CREATE TABLE " + Self.headerTable + " (payload BLOB NOT NULL)")
            try db.execute(sql: "INSERT INTO " + Self.headerTable + " VALUES (?)", arguments: [data])
        }
        try target.close()
        try source.close()
    }

    private static func readHeader(_ url: URL) throws -> Header {
        let database = try readOnly(url)
        let data = try database.read { db in
            try Data.fetchOne(db, sql: "SELECT payload FROM " + Self.headerTable)
        }
        try database.close()
        guard let data, let header = try? JSONDecoder().decode(Header.self, from: data),
              header.version == 1 else {
            throw CloudDriveError.invalidCatalog
        }
        return header
    }

    private static func readOnly(_ url: URL) throws -> DatabaseQueue {
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.path, configuration: config)
    }
}
