import AppKit
import Foundation

extension CadenceAppModel {
    var libraryHealth: LibraryHealth {
        librarySession.store.libraryHealth
    }

    var linkedLibrarySources: LinkedLibrarySources {
        librarySession.store.linkedLibrarySources
    }

    func checkLibraryHealth() async {
        guard let location = librarySession.location,
              let repository = try? librarySession.store.requireRepository()
        else { return }
        await libraryHealth.refresh(
            location: location, repository: repository,
            offlineDirectory: cloudOfflineLibrary.cacheDirectory, links: linkedLibrarySources.roots
        )
    }

    func configureLinkedMusic(
        location: ManagedLibraryLocation, repository: LibraryRepository, identity: LibraryIdentity?
    ) {
        guard let identity = identity ?? (try? ManagedLibraryPackage(location: location).readIdentity()) else { return }
        libraryHealth.clear()
        linkedLibrarySources.configure(identity: identity, repository: repository) { [weak self] changed in
            guard let self, librarySession.location == location else { return }
            cloudOfflineLibrary.linkedRoots = linkedLibrarySources.roots
            if changed {
                let store = librarySession.store
                await store.refresh(.allTracks)
                await store.refresh(.albums)
                await store.refresh(.artists)
            }
            await checkLibraryHealth()
        }
        cloudOfflineLibrary.linkedRoots = linkedLibrarySources.roots
        Task { await checkLibraryHealth() }
    }

    func connectExistingLibrary() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Open Library")
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let selectedParent = selected.lastPathComponent == ManagedLibraryLocation.packageFilename
            ? selected.deletingLastPathComponent() : selected
        let cloudWrapper = selectedParent.appending(path: "Cadence Library", directoryHint: .isDirectory)
        let wrappedPackage = cloudWrapper.appending(
            path: ManagedLibraryLocation.packageFilename, directoryHint: .isDirectory
        )
        let parent = CloudDriveAccess.exists(wrappedPackage) ? cloudWrapper : selectedParent
        Task {
            let securityScope = selected.startAccessingSecurityScopedResource()
            defer {
                if securityScope {
                    selected.stopAccessingSecurityScopedResource()
                }
            }
            await openConflictingLibrary(at: parent)
        }
    }

    func restoreLibraryBackup() {
        guard !isMovingLibrary, !isResumingCloudImport, importPreviewStage != .importing else { return }
        let sourcePanel = NSOpenPanel()
        sourcePanel.canChooseDirectories = true
        sourcePanel.canChooseFiles = false
        sourcePanel.prompt = String(localized: "Choose Backup")
        guard sourcePanel.runModal() == .OK, let source = sourcePanel.url else { return }
        let destinationPanel = NSOpenPanel()
        destinationPanel.canChooseDirectories = true
        destinationPanel.canChooseFiles = false
        destinationPanel.prompt = String(localized: "Restore Here")
        guard destinationPanel.runModal() == .OK, let destination = destinationPanel.url else { return }
        Task {
            let accesses = [source, destination].filter { $0.startAccessingSecurityScopedResource() }
            defer { accesses.forEach { $0.stopAccessingSecurityScopedResource() } }
            do {
                guard !CloudDriveAccess.contains(destination) else { throw CloudDriveError.chooseLocalFolder }
                libraryRelocationState.isMoving = true
                let parent = try await LibraryBackupExporter().restore(from: source, to: destination)
                libraryRelocationState.isMoving = false
                await openConflictingLibrary(at: parent)
            } catch {
                libraryRelocationState.isMoving = false
                libraryHealthActionMessage = error.localizedDescription
            }
        }
    }

    func exportLibraryBackup() {
        guard let location = librarySession.location, !isMovingLibrary, !isResettingLibrary,
              importPreviewStage != .importing, !pendingCloudImport, !isResumingCloudImport else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Save Backup Here")
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        Task {
            let access = parent.startAccessingSecurityScopedResource()
            defer {
                if access {
                    parent.stopAccessingSecurityScopedResource()
                }
            }
            libraryRelocationState.isMoving = true
            await linkedLibrarySources.suspend()
            defer {
                libraryRelocationState.isMoving = false
                linkedLibrarySources.refresh()
            }
            do {
                let url = try await LibraryBackupExporter().export(location: location, to: parent)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                libraryHealthActionMessage = error.localizedDescription
            }
        }
    }

    func chooseLinkedFolder(replacing id: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Connect Folder")
        guard panel.runModal() == .OK, let root = panel.url else { return }
        Task {
            do {
                guard let location = librarySession.location else {
                    throw ManagedLibraryError.musicDirectoryUnavailable
                }
                let managedPath = location.packageURL.resolvingSymlinksInPath().path
                let sourcePath = root.resolvingSymlinksInPath().path
                guard managedPath != sourcePath,
                      !managedPath.hasPrefix(sourcePath + "/"),
                      !sourcePath.hasPrefix(managedPath + "/") else {
                    throw LibraryRelocationError.sameLocation
                }
                if (try? librarySession.store.requireRepository()) == nil, let importDestination {
                    _ = try await importDestination.prepareRepository()
                    await activateManagedLibraryAfterImport()
                }
                let repository = try librarySession.store.requireRepository()
                configureLinkedMusic(location: location, repository: repository, identity: nil)
                try linkedLibrarySources.connect(root, replacing: id)
            } catch {
                libraryHealthActionMessage = error.localizedDescription
            }
        }
    }

    func disconnectLinkedFolder(_ id: UUID) {
        do {
            try linkedLibrarySources.forget(id)
            Task { await checkLibraryHealth() }
        } catch {
            libraryHealthActionMessage = error.localizedDescription
        }
    }

    func useCloudCatalogAfterRestart() {
        guard let location = librarySession.location,
              let identity = try? librarySession.locationController?.activeIdentity() else { return }
        Task {
            do {
                cloudLibrarySync.pause()
                try await CloudLibraryCatalog.shared.stageCloudCatalog(
                    ManagedLibraryPackage(location: location), identity: identity
                )
                NSApplication.shared.terminate(nil)
            } catch {
                libraryHealthActionMessage = error.localizedDescription
            }
        }
    }

    func restoreMissingFile(_ entry: LibraryMediaEntry) {
        if let link = LinkedMediaPath(entry.path) {
            chooseLinkedFolder(replacing: link.sourceID)
            return
        }
        guard let location = librarySession.location else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Locate File")
        guard panel.runModal() == .OK, let source = panel.url else { return }
        Task {
            let securityScope = source.startAccessingSecurityScopedResource()
            defer {
                if securityScope {
                    source.stopAccessingSecurityScopedResource()
                }
            }
            do {
                try await LibraryMissingFileRepair.shared.repair(entry, from: source, location: location)
                await checkLibraryHealth()
            } catch {
                libraryHealthActionMessage = error.localizedDescription
            }
        }
    }
}
