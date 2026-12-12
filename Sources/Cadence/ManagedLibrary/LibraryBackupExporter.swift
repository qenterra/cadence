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
            final = parent.appending(path: "Cadence Library Backup \(date) \(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        if location.usesCloudDrive, let files = fm.enumerator(
            at: source.packageURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let file as URL in files {
                try Task.checkCancellation()
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isRegularFile == true, values.isSymbolicLink != true {
                    try await CloudDriveAccess.live.materialize(file)
                }
            }
        }
        try fm.copyItem(at: source.packageURL, to: target.packageURL)
        for file in [target.metadataStoreURL, target.lyricsSearchDatabaseURL, CloudLibraryCatalog.archiveURL(target)] {
            for suffix in ["", "-wal", "-shm"] {
                let url = URL(filePath: file.path + suffix)
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            }
        }
        try CloudLibraryCatalog.copyDatabase(from: catalog.storeURL, to: target.metadataStoreURL)
        try Data(identity.id.uuidString.utf8).write(to: target.metadataDirectoryURL.appending(path: "CadenceBackup"), options: .atomic)
        if let assets = try? fm.contentsOfDirectory(at: target.metadataDirectoryURL, includingPropertiesForKeys: nil),
           let devices = assets.first(where: { $0.lastPathComponent == "Devices" }) {
            try fm.removeItem(at: devices)
        }
        try fm.moveItem(at: staging, to: final)
        return final
    }

    func restore(from selected: URL, to parent: URL) throws -> URL {
        let fm = FileManager.default
        let originalParent = selected.lastPathComponent == ManagedLibraryLocation.packageFilename
            ? selected.deletingLastPathComponent() : selected
        let source = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: originalParent))
        let sourceRoot = source.packageURL.resolvingSymlinksInPath().pathComponents
        guard !parent.resolvingSymlinksInPath().pathComponents.starts(with: sourceRoot) else {
            throw LibraryRelocationError.sameLocation
        }
        guard fm.fileExists(atPath: source.metadataDirectoryURL.appending(path: "CadenceBackup").path),
              fm.fileExists(atPath: source.metadataStoreURL.path) else { throw CloudDriveError.invalidCatalog }
        _ = try source.readIdentity()
        let id = LibraryIdentity()
        let temporary = parent.appending(path: ".Cadence-restore-\(id.id.uuidString)", directoryHint: .isDirectory)
        let destination = parent.appending(path: "Restored Cadence Library \(id.id.uuidString.prefix(8))", directoryHint: .isDirectory)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        let package = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: temporary))
        try fm.copyItem(at: source.packageURL, to: package.packageURL)
        for file in ["LibraryIdentity.json", "LocalCatalogPointer.json", "CadenceBackup"] {
            let url = package.metadataDirectoryURL.appending(path: file, directoryHint: .notDirectory)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        let priorRelocations = package.stagingDirectoryURL.appending(path: "Relocations", directoryHint: .isDirectory)
        if fm.fileExists(atPath: priorRelocations.path) { try fm.removeItem(at: priorRelocations) }
        try package.writeIdentity(id)
        try fm.moveItem(at: temporary, to: destination)
        return destination
    }
}
