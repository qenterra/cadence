import Foundation

actor LibraryBackupExporter {
    func export(location: ManagedLibraryLocation, to parent: URL) async throws -> URL {
        let fm = FileManager.default
        let source = ManagedLibraryPackage(location: location)
        let identity = try await CloudLibraryCatalog.shared.downloadedIdentity(source)
        let catalog = try LocalLibraryCatalogLocation.currentUser(identity: identity)
        let canonicalSource = source.packageURL.resolvingSymlinksInPath().pathComponents
        guard !parent.resolvingSymlinksInPath().pathComponents.starts(with: canonicalSource) else {
            throw LibraryRelocationError.sameLocation
        }
        let staging = parent.appending(path: ".Cadence-backup-\(UUID().uuidString)", directoryHint: .isDirectory)
        let target = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: staging))
        let date = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        var final = parent.appending(path: "Cadence Library Backup \(date)", directoryHint: .isDirectory)
        while fm.fileExists(atPath: final.path) {
            final = parent.appending(
                path: "Cadence Library Backup \(date) \(UUID().uuidString.prefix(8))",
                directoryHint: .isDirectory
            )
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        try await copyPackage(from: source, to: target, materialize: location.usesCloudDrive)
        let catalogFiles = [
            target.metadataStoreURL,
            target.lyricsSearchDatabaseURL,
            CloudLibraryCatalog.archiveURL(target),
        ]
        for file in catalogFiles {
            for suffix in ["", "-wal", "-shm"] {
                let url = URL(filePath: file.path + suffix)
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
            }
        }
        try CloudLibraryCatalog.copyDatabase(from: catalog.storeURL, to: target.metadataStoreURL)
        try Data(identity.id.uuidString.utf8).write(
            to: target.metadataDirectoryURL.appending(path: "CadenceBackup"),
            options: .atomic
        )
        if let assets = try? fm.contentsOfDirectory(at: target.metadataDirectoryURL, includingPropertiesForKeys: nil),
           let devices = assets.first(where: { $0.lastPathComponent == "Devices" }) {
            try fm.removeItem(at: devices)
        }
        try fm.moveItem(at: staging, to: final)
        return final
    }

    func restore(from selected: URL, to parent: URL) async throws -> URL {
        let fm = FileManager.default
        let originalParent = selected.lastPathComponent == ManagedLibraryLocation.packageFilename
            ? selected.deletingLastPathComponent() : selected
        let source = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: originalParent))
        let sourceRoot = source.packageURL.resolvingSymlinksInPath().pathComponents
        guard !parent.resolvingSymlinksInPath().pathComponents.starts(with: sourceRoot) else {
            throw LibraryRelocationError.sameLocation
        }
        let sourceGuard = LocalCatalogPathGuard(trustedRoot: source.packageURL)
        guard try sourceGuard.regularFileExists(at: source.metadataDirectoryURL.appending(path: "CadenceBackup")),
              try sourceGuard.regularFileExists(at: source.metadataStoreURL)
        else { throw CloudDriveError.invalidCatalog }
        _ = try source.readIdentity()
        let id = LibraryIdentity()
        let temporary = parent.appending(path: ".Cadence-restore-\(id.id.uuidString)", directoryHint: .isDirectory)
        let destination = parent.appending(
            path: "Restored Cadence Library \(id.id.uuidString.prefix(8))",
            directoryHint: .isDirectory
        )
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        let package = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: temporary))
        try await copyPackage(from: source, to: package, materialize: source.location.usesCloudDrive)
        for file in ["LibraryIdentity.json", "LocalCatalogPointer.json", "CadenceBackup"] {
            let url = package.metadataDirectoryURL.appending(path: file, directoryHint: .notDirectory)
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
        }
        let priorRelocations = package.stagingDirectoryURL.appending(path: "Relocations", directoryHint: .isDirectory)
        if fm.fileExists(atPath: priorRelocations.path) {
            try fm.removeItem(at: priorRelocations)
        }
        try package.writeIdentity(id)
        try fm.moveItem(at: temporary, to: destination)
        return destination
    }

    private func copyPackage(
        from source: ManagedLibraryPackage, to target: ManagedLibraryPackage, materialize: Bool
    ) async throws {
        let fm = FileManager.default
        let sourceGuard = LocalCatalogPathGuard(trustedRoot: source.packageURL)
        try sourceGuard.validateDirectoryChain(to: source.packageURL)
        var enumerationError: Error?
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = fm.enumerator(
            at: source.packageURL,
            includingPropertiesForKeys: Array(keys),
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else { throw CloudDriveError.invalidCatalog }
        try fm.createDirectory(at: target.packageURL, withIntermediateDirectories: false)
        let targetGuard = LocalCatalogPathGuard(trustedRoot: target.packageURL)
        let root = source.packageURL.standardizedFileURL.pathComponents
        while let file = files.nextObject() as? URL {
            try Task.checkCancellation()
            let components = file.standardizedFileURL.pathComponents
            guard components.starts(with: root),
                  components.count > root.count else { throw CloudDriveError.invalidCatalog }
            let path = components.dropFirst(root.count).joined(separator: "/")
            let values = try file.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { throw LocalCatalogMigrationError.unsafePath(file.path) }
            let destination = target.packageURL.appending(
                path: path,
                directoryHint: values.isDirectory == true ? .isDirectory : .notDirectory
            )
            if values.isDirectory == true {
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            } else {
                if materialize {
                    try await CloudDriveAccess.live.materialize(file)
                }
                guard try sourceGuard.regularFileExists(at: file) else { throw CloudDriveError.invalidCatalog }
                try fm.copyItem(at: file, to: destination)
                guard try targetGuard.regularFileExists(at: destination) else { throw CloudDriveError.invalidCatalog }
            }
        }
        if let enumerationError {
            throw enumerationError
        }
    }
}
