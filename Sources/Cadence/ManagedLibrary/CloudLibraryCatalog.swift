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
        try Task.checkCancellation()
        try writeArchive(archive, package: package, local: local, identity: identity)
        return archive
    }

    func publishAndWait(_ package: ManagedLibraryPackage, expectedIdentity: LibraryIdentity? = nil) async throws {
        let archive = try await publish(package, expectedIdentity: expectedIdentity)
        try await access.waitForUploads([package.identityURL, archive])
    }

    func checkPublication(_ package: ManagedLibraryPackage, expectedIdentity: LibraryIdentity?) async throws {
        let identity = try await downloadedIdentity(package)
        guard expectedIdentity == nil || identity == expectedIdentity else { throw CloudDriveError.invalidCatalog }
        let archive = try archiveURL(for: package)
        guard CloudDriveAccess.exists(archive) else { throw CloudDriveError.conflictingCatalog }
        try await access.materialize(archive)
        if NSFileVersion.unresolvedConflictVersionsOfItem(at: archive)?.isEmpty == false {
            throw CloudDriveError.conflictingCatalog
        }
        let revision = try Self.readHeader(archive)
        let local = try localCatalog(for: identity)
        let state = try? JSONDecoder().decode(Publication.self, from: Data(contentsOf: local.rootURL.appending(path: "CloudCatalogState.json")))
        guard revision.libraryID == identity.id, revision.revision == state?.published || revision.revision == state?.pending else {
            throw CloudDriveError.conflictingCatalog
        }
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
        let archive = try package.location.resolve(relativePath: "Metadata/" + Self.archiveName, directoryHint: .notDirectory)
        _ = try LocalCatalogPathGuard(trustedRoot: package.packageURL).regularFileExists(at: archive)
        return archive
    }

    private func writeArchive(
        _ archive: URL, package: ManagedLibraryPackage, local: LocalLibraryCatalogLocation, identity: LibraryIdentity,
        resolvingConflict: Bool = false
    ) throws {
        let fm = FileManager.default
        let stateURL = local.rootURL.appending(path: "CloudCatalogState.json")
        let path = package.packageURL.standardizedFileURL.path
        let previous = try? JSONDecoder().decode(Publication.self, from: Data(contentsOf: stateURL))
        let previousState = previous.flatMap { $0.packagePath == path ? $0 : nil } ?? Publication(packagePath: path)
        let version = try LibraryGRDBDatabase.usesGRDB(at: local.storeURL) ? 2 : 1
        let header = Header(version: version, libraryID: identity.id, revision: UUID())
        let staged = local.metadataDirectoryURL.appending(path: "CloudCatalog-\(UUID().uuidString).sqlite")
        defer { try? fm.removeItem(at: staged) }
        try Self.makeSnapshot(from: local.storeURL, to: staged, header: header)

        let result = Mutex<Result<Void, Error>?>(nil)
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: archive, options: .forReplacing, error: &coordinationError
        ) { destination in
            let outcome: Result<Void, Error> = Result {
                let pathGuard = LocalCatalogPathGuard(trustedRoot: package.packageURL)
                let destinationExists = try pathGuard.regularFileExists(at: destination)
                var state = previousState
                let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: destination) ?? []
                if !conflicts.isEmpty, !resolvingConflict {
                    throw CloudDriveError.conflictingCatalog
                }
                if destinationExists {
                    let current = try Self.readHeader(destination)
                    guard current.libraryID == identity.id, resolvingConflict || current.revision == previous?.published
                        || current.revision == previous?.pending else {
                        throw CloudDriveError.conflictingCatalog
                    }
                } else if state.published != nil, !resolvingConflict {
                    throw CloudDriveError.conflictingCatalog
                }
                if resolvingConflict {
                    try Self.preserveCloudVersions(destination, conflicts: conflicts, local: local)
                }
                let temporary = destination.deletingLastPathComponent()
                    .appending(path: ".Catalog-\(UUID().uuidString).tmp", directoryHint: .notDirectory)
                defer { try? fm.removeItem(at: temporary) }
                try fm.copyItem(at: staged, to: temporary)
                state.pending = header.revision
                try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
                if destinationExists {
                    _ = try fm.replaceItemAt(destination, withItemAt: temporary)
                } else {
                    try fm.moveItem(at: temporary, to: destination)
                }
                state.published = header.revision
                state.pending = nil
                try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
                if resolvingConflict {
                    for version in conflicts { version.isResolved = true }
                }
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

    private static func readHeader(_ url: URL) throws -> Header {
        let database = try readOnly(url)
        let header = try database.read { db in
            guard try db.tableExists(headerTable),
                  let data = try Data.fetchOne(
                      db, sql: "SELECT payload FROM " + headerTable + " WHERE typeof(payload) = 'blob' AND length(payload) <= 4096"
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

    private static func readOnly(_ url: URL) throws -> DatabaseQueue {
        let pathGuard = LocalCatalogPathGuard(trustedRoot: url.deletingLastPathComponent())
        guard try pathGuard.regularFileExists(at: url) else { throw CloudDriveError.invalidCatalog }
        try validateSidecars(of: url, pathGuard: pathGuard)
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.path, configuration: config)
    }

    private static func validateSidecars(of url: URL, pathGuard: LocalCatalogPathGuard) throws {
        for suffix in ["-wal", "-shm", "-journal"] {
            _ = try pathGuard.regularFileExists(at: URL(filePath: url.path + suffix, directoryHint: .notDirectory))
        }
    }
}

extension CloudLibraryCatalog {
    func keepLocalCatalog(_ package: ManagedLibraryPackage, identity: LibraryIdentity) async throws {
        guard try await downloadedIdentity(package) == identity else { throw CloudDriveError.invalidCatalog }
        let archive = try archiveURL(for: package)
        if CloudDriveAccess.exists(archive) { try await access.materialize(archive) }
        try Task.checkCancellation()
        let local = try localCatalog(for: identity)
        try writeArchive(archive, package: package, local: local, identity: identity, resolvingConflict: true)
        try await access.waitForUploads([archive])
    }

    func stageCloudCatalog(_ package: ManagedLibraryPackage, identity: LibraryIdentity) async throws {
        guard try await downloadedIdentity(package) == identity else { throw CloudDriveError.invalidCatalog }
        let archive = try archiveURL(for: package)
        try await access.materialize(archive)
        let local = try localCatalog(for: identity)
        try Self.stageCloudCatalog(archive, package: package, local: local, identity: identity)
    }

    private struct CloudReplacement: Codable, Sendable {
        let header: Header
        let path: String
        let directoryName: String
    }

    private static func preserveCloudVersions(_ archive: URL, conflicts: [NSFileVersion], local: LocalLibraryCatalogLocation) throws {
        let fm = FileManager.default
        let folder = local.rootURL.appending(path: "Catalog Recovery/\(UUID().uuidString)", directoryHint: .isDirectory)
        try LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL).ensureDirectoryChain(to: folder, fileManager: fm)
        if fm.fileExists(atPath: archive.path) {
            try fm.copyItem(at: archive, to: folder.appending(path: "iCloud.sqlite"))
        }
        for (index, conflict) in conflicts.enumerated() {
            try fm.copyItem(at: conflict.url, to: folder.appending(path: "iCloud conflict \(index + 1).sqlite"))
        }
    }

    private static func stageCloudCatalog(
        _ archive: URL, package: ManagedLibraryPackage, local: LocalLibraryCatalogLocation, identity: LibraryIdentity
    ) throws {
        let fm = FileManager.default
        let name = UUID().uuidString
        let directory = local.rootURL.appending(path: "Catalog Recovery/\(name)", directoryHint: .isDirectory)
        try LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL).ensureDirectoryChain(to: directory, fileManager: fm)
        let localBackup = directory.appending(path: "Mac.sqlite")
        try copyDatabase(from: local.storeURL, to: localBackup)
        let selected = directory.appending(path: "iCloud.sqlite")
        let outcome = Mutex<Result<Header, any Error>?>(nil)
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: archive, options: [], error: &coordinationError) { url in
            let result: Result<Header, any Error> = Result {
                guard try LocalCatalogPathGuard(trustedRoot: package.packageURL).regularFileExists(at: url) else {
                    throw CloudDriveError.invalidCatalog
                }
                try copyDatabase(from: url, to: selected)
                let header = try readHeader(selected)
                guard header.libraryID == identity.id else { throw CloudDriveError.invalidCatalog }
                let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
                for (index, conflict) in conflicts.enumerated() {
                    try fm.copyItem(at: conflict.url, to: directory.appending(path: "iCloud conflict \(index + 1).sqlite"))
                }
                return header
            }
            outcome.withLock { $0 = result }
        }
        if let coordinationError { throw coordinationError }
        guard let header = try outcome.withLock({ $0 })?.get() else { throw CloudDriveError.invalidCatalog }
        let marker = CloudReplacement(header: header, path: package.packageURL.standardizedFileURL.path, directoryName: name)
        let replacementURL = local.rootURL.appending(path: "CloudReplacement.json")
        let marked = Mutex<Result<Void, any Error>?>(nil)
        var writeError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: archive, options: .forMerging, error: &writeError) { url in
            let result: Result<Void, any Error> = Result {
                guard try LocalCatalogPathGuard(trustedRoot: package.packageURL).regularFileExists(at: url),
                      try readHeader(url) == header else { throw CloudDriveError.conflictingCatalog }
                for (index, conflict) in (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).enumerated() {
                    try fm.copyItem(at: conflict.url, to: directory.appending(path: "iCloud resolved \(index + 1)-\(UUID().uuidString).sqlite"))
                    conflict.isResolved = true
                }
                try JSONEncoder().encode(marker).write(to: replacementURL, options: .atomic)
            }
            marked.withLock { $0 = result }
        }
        if let writeError { throw writeError }
        guard let result = marked.withLock({ $0 }) else { throw CloudDriveError.invalidCatalog }
        try result.get()
    }

    /// This runs during launch, before the catalog opens a connection for this library.
    nonisolated static func installStagedReplacement(identity: LibraryIdentity, applicationSupportDirectory: URL? = nil) throws {
        let fm = FileManager.default
        let local = if let applicationSupportDirectory {
            LocalLibraryCatalogLocation(applicationSupportDirectory: applicationSupportDirectory, identity: identity)
        } else {
            try LocalLibraryCatalogLocation.currentUser(identity: identity)
        }
        let markerURL = local.rootURL.appending(path: "CloudReplacement.json")
        guard fm.fileExists(atPath: markerURL.path) else { return }
        let pathGuard = LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL)
        guard try pathGuard.regularFileExists(at: markerURL) else { throw CloudDriveError.invalidCatalog }
        let marker = try JSONDecoder().decode(CloudReplacement.self, from: BoundedFileReader.read(markerURL, maximumBytes: 16 * 1024))
        guard marker.header.libraryID == identity.id, UUID(uuidString: marker.directoryName) != nil else {
            throw CloudDriveError.invalidCatalog
        }
        let directory = local.rootURL.appending(path: "Catalog Recovery/" + marker.directoryName)
        let incoming = directory.appending(path: "iCloud.sqlite")
        guard try pathGuard.regularFileExists(at: incoming) else { throw CloudDriveError.invalidCatalog }
        try pathGuard.validateDirectoryChain(to: local.metadataDirectoryURL)
        let staged = local.metadataDirectoryURL.appending(path: ".Adopt-\(UUID().uuidString).sqlite")
        defer { try? fm.removeItem(at: staged) }
        try copyDatabase(from: incoming, to: staged)
        guard try readHeader(staged) == marker.header else { throw CloudDriveError.invalidCatalog }
        let clean = try DatabaseQueue(path: staged.path)
        try clean.write { db in try db.execute(sql: "DROP TABLE " + headerTable) }
        try clean.close()
        try validateSidecars(of: local.storeURL, pathGuard: pathGuard)
        if try pathGuard.regularFileExists(at: local.storeURL) {
            let atLaunch = directory.appending(path: "Mac before restart.sqlite")
            if try !pathGuard.regularFileExists(at: atLaunch) { try copyDatabase(from: local.storeURL, to: atLaunch) }
            let source = try readOnly(staged)
            let target = try DatabaseQueue(path: local.storeURL.path)
            try source.backup(to: target)
            try target.close()
            try source.close()
        } else {
            try fm.moveItem(at: staged, to: local.storeURL)
        }
        let state = Publication(packagePath: marker.path, published: marker.header.revision)
        try JSONEncoder().encode(state).write(to: local.rootURL.appending(path: "CloudCatalogState.json"), options: .atomic)
        let dirty = local.rootURL.appending(path: "CloudCatalogDirty")
        if fm.fileExists(atPath: dirty.path) { try fm.removeItem(at: dirty) }
        try fm.removeItem(at: markerURL)
    }
}
