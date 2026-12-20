import Foundation
import GRDB

extension CloudLibraryCatalog {
    private struct CloudReplacement: Codable, Sendable {
        let header: Header
        let path: String
        let directoryName: String
    }

    static func stageCloudCatalog(
        _ archive: URL, package: ManagedLibraryPackage, local: LocalLibraryCatalogLocation, identity: LibraryIdentity
    ) throws {
        let fm = FileManager.default
        let name = UUID().uuidString
        let directory = local.rootURL.appending(path: "Catalog Recovery/\(name)", directoryHint: .isDirectory)
        try LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL).ensureDirectoryChain(
            to: directory,
            fileManager: fm
        )
        let localBackup = directory.appending(path: "Mac.sqlite")
        try copyDatabase(from: local.storeURL, to: localBackup)
        let header = try readStagedHeader(from: archive, package: package, identity: identity, directory: directory)
        let marker = CloudReplacement(
            header: header,
            path: package.packageURL.standardizedFileURL.path,
            directoryName: name
        )
        let replacementURL = local.rootURL.appending(path: "CloudReplacement.json")
        let marked = FileCoordinationResult<Void>()
        var writeError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: archive,
            options: .forMerging,
            error: &writeError
        ) { url in
            marked.capture {
                guard try LocalCatalogPathGuard(trustedRoot: package.packageURL).regularFileExists(at: url),
                      try readHeader(url) == header else { throw CloudDriveError.conflictingCatalog }
                for (index, conflict) in (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [])
                    .enumerated() {
                    try fm.copyItem(
                        at: conflict.url,
                        to: directory.appending(path: "iCloud resolved \(index + 1)-\(UUID().uuidString).sqlite")
                    )
                    conflict.isResolved = true
                }
                try JSONEncoder().encode(marker).write(to: replacementURL, options: .atomic)
            }
        }
        if let writeError {
            throw writeError
        }
        try marked.get()
    }

    private static func readStagedHeader(
        from archive: URL, package: ManagedLibraryPackage, identity: LibraryIdentity, directory: URL
    ) throws -> Header {
        let fm = FileManager.default
        let selected = directory.appending(path: "iCloud.sqlite")
        let outcome = FileCoordinationResult<Header>()
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: archive,
            options: [],
            error: &coordinationError
        ) { url in
            outcome.capture {
                guard try LocalCatalogPathGuard(trustedRoot: package.packageURL).regularFileExists(at: url) else {
                    throw CloudDriveError.invalidCatalog
                }
                try copyDatabase(from: url, to: selected)
                let header = try readHeader(selected)
                guard header.libraryID == identity.id else { throw CloudDriveError.invalidCatalog }
                let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
                for (index, conflict) in conflicts.enumerated() {
                    try fm.copyItem(
                        at: conflict.url,
                        to: directory.appending(path: "iCloud conflict \(index + 1).sqlite")
                    )
                }
                return header
            }
        }
        if let coordinationError {
            throw coordinationError
        }
        return try outcome.get()
    }

    /// This runs during launch, before the catalog opens a connection for this library.
    nonisolated static func installStagedReplacement(
        identity: LibraryIdentity,
        applicationSupportDirectory: URL? = nil
    ) throws {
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
        let marker = try JSONDecoder().decode(
            CloudReplacement.self,
            from: BoundedFileReader.read(markerURL, maximumBytes: 16 * 1024)
        )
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
        try installDatabase(from: staged, at: local.storeURL, recoveryDirectory: directory, pathGuard: pathGuard)
        let state = Publication(packagePath: marker.path, published: marker.header.revision)
        try JSONEncoder().encode(state).write(
            to: local.rootURL.appending(path: "CloudCatalogState.json"),
            options: .atomic
        )
        let dirty = local.rootURL.appending(path: "CloudCatalogDirty")
        if fm.fileExists(atPath: dirty.path) {
            try fm.removeItem(at: dirty)
        }
        try fm.removeItem(at: markerURL)
    }

    private static func installDatabase(
        from staged: URL, at localURL: URL, recoveryDirectory directory: URL, pathGuard: LocalCatalogPathGuard
    ) throws {
        let fm = FileManager.default
        try validateSidecars(of: localURL, pathGuard: pathGuard)
        if try pathGuard.regularFileExists(at: localURL) {
            let atLaunch = directory.appending(path: "Mac before restart.sqlite")
            if try !pathGuard.regularFileExists(at: atLaunch) {
                try copyDatabase(from: localURL, to: atLaunch)
            }
            let source = try readOnly(staged)
            let target = try DatabaseQueue(path: localURL.path)
            try source.backup(to: target)
            try target.close()
            try source.close()
        } else {
            try fm.moveItem(at: staged, to: localURL)
        }
    }
}
