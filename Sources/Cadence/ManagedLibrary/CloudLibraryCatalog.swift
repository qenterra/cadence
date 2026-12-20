import Foundation
import GRDB
import Synchronization

final class FileCoordinationResult<Value: Sendable>: Sendable {
    private let result = Mutex<Result<Value, Error>?>(nil)

    func capture(_ operation: () throws -> Value) {
        let outcome = Result(catching: operation)
        result.withLock { $0 = outcome }
    }

    func get() throws -> Value {
        guard let outcome = result.withLock({ $0 }) else { throw CloudDriveError.invalidCatalog }
        return try outcome.get()
    }
}

/// Copies SQLite through its online backup API so the cloud file is a complete,
/// immutable snapshot of committed data, including pages in the local WAL.
actor CloudLibraryCatalog {
    static let shared = CloudLibraryCatalog()
    static let archiveName = "Cadence Catalog.sqlite"

    struct Header: Codable, Equatable, Sendable {
        let version: Int
        let libraryID: UUID
        let revision: UUID
    }

    struct Publication: Codable, Sendable {
        let packagePath: String
        var published: UUID?
        var pending: UUID?
    }

    static let headerTable = "cadence_cloud_catalog_header"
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
        let state = try? JSONDecoder().decode(
            Publication.self,
            from: Data(contentsOf: local.rootURL.appending(path: "CloudCatalogState.json"))
        )
        guard revision.libraryID == identity.id,
              revision.revision == state?.published || revision.revision == state?.pending else {
            throw CloudDriveError.conflictingCatalog
        }
        try await access.waitForUploads([package.identityURL, archive])
    }

    static func archiveURL(_ package: ManagedLibraryPackage) -> URL {
        package.metadataDirectoryURL.appending(path: archiveName, directoryHint: .notDirectory)
    }

    private func localCatalog(for identity: LibraryIdentity) throws -> LocalLibraryCatalogLocation {
        if let applicationSupportDirectory {
            return LocalLibraryCatalogLocation(
                applicationSupportDirectory: applicationSupportDirectory,
                identity: identity
            )
        }
        return try LocalLibraryCatalogLocation.currentUser(identity: identity)
    }

    private func archiveURL(for package: ManagedLibraryPackage) throws -> URL {
        let archive = try package.location.resolve(
            relativePath: "Metadata/" + Self.archiveName,
            directoryHint: .notDirectory
        )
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

        let result = FileCoordinationResult<Void>()
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: archive, options: .forReplacing, error: &coordinationError
        ) { destination in
            result.capture {
                let pathGuard = LocalCatalogPathGuard(trustedRoot: package.packageURL)
                let destinationExists = try pathGuard.regularFileExists(at: destination)
                let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: destination) ?? []
                if !conflicts.isEmpty, !resolvingConflict {
                    throw CloudDriveError.conflictingCatalog
                }
                if destinationExists {
                    let current = try Self.readHeader(destination)
                    guard current.libraryID == identity.id,
                          resolvingConflict || current.revision == previous?.published
                          || current.revision == previous?.pending else {
                        throw CloudDriveError.conflictingCatalog
                    }
                } else if previousState.published != nil, !resolvingConflict {
                    throw CloudDriveError.conflictingCatalog
                }
                if resolvingConflict {
                    try Self.preserveCloudVersions(destination, conflicts: conflicts, local: local)
                }
                try StagedArchive(file: staged, revision: header.revision, publicationURL: stateURL)
                    .install(at: destination, replacing: destinationExists, state: previousState)
                if resolvingConflict {
                    for version in conflicts {
                        version.isResolved = true
                    }
                }
            }
        }
        if let coordinationError {
            throw coordinationError
        }
        try result.get()
    }
}

private extension CloudLibraryCatalog {
    struct StagedArchive {
        let file: URL
        let revision: UUID
        let publicationURL: URL

        func install(at destination: URL, replacing destinationExists: Bool, state previous: Publication) throws {
            let fm = FileManager.default
            var state = previous
            let temporary = destination.deletingLastPathComponent()
                .appending(path: ".Catalog-\(UUID().uuidString).tmp", directoryHint: .notDirectory)
            defer { try? fm.removeItem(at: temporary) }
            try fm.copyItem(at: file, to: temporary)
            state.pending = revision
            try JSONEncoder().encode(state).write(to: publicationURL, options: .atomic)
            if destinationExists {
                _ = try fm.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fm.moveItem(at: temporary, to: destination)
            }
            state.published = revision
            state.pending = nil
            try JSONEncoder().encode(state).write(to: publicationURL, options: .atomic)
        }
    }
}

extension CloudLibraryCatalog {
    func keepLocalCatalog(_ package: ManagedLibraryPackage, identity: LibraryIdentity) async throws {
        guard try await downloadedIdentity(package) == identity else { throw CloudDriveError.invalidCatalog }
        let archive = try archiveURL(for: package)
        if CloudDriveAccess.exists(archive) {
            try await access.materialize(archive)
        }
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

    private static func preserveCloudVersions(
        _ archive: URL,
        conflicts: [NSFileVersion],
        local: LocalLibraryCatalogLocation
    ) throws {
        let fm = FileManager.default
        let folder = local.rootURL.appending(
            path: "Catalog Recovery/\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL).ensureDirectoryChain(
            to: folder,
            fileManager: fm
        )
        if fm.fileExists(atPath: archive.path) {
            try fm.copyItem(at: archive, to: folder.appending(path: "iCloud.sqlite"))
        }
        for (index, conflict) in conflicts.enumerated() {
            try fm.copyItem(at: conflict.url, to: folder.appending(path: "iCloud conflict \(index + 1).sqlite"))
        }
    }
}
