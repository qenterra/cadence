import AppKit
import Foundation

extension CadenceAppModel {
    var isMovingLibrary: Bool {
        libraryRelocationState.isMoving
    }

    var libraryRelocationProgress: LibraryRelocationProgress? {
        libraryRelocationState.progress
    }

    var libraryRelocationError: String? {
        libraryRelocationState.error
    }

    var pendingLibraryConflictParent: URL? {
        libraryRelocationState.pendingConflictParent
    }

    func chooseLibraryLocation(cloud: Bool? = nil) {
        guard importPreviewStage != .importing, !isResumingCloudImport,
              let controller = librarySession.locationController else { return }
        let panel = NSOpenPanel()
        panel.title = librarySession.location.map { _ in
            String(localized: "Move Cadence Library")
        } ?? String(localized: "Choose Library Location")
        panel.message = if cloud == true {
            String(localized: "Select iCloud Drive or your existing Cadence Library folder.")
        } else {
            String(localized: "Choose where to store the Cadence folder on this Mac or a connected drive.")
        }
        panel.prompt = String(localized: "Choose")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let selected = panel.url else {
            return
        }
        Task {
            let access = selected.startAccessingSecurityScopedResource()
            defer {
                if access {
                    selected.stopAccessingSecurityScopedResource()
                }
            }
            do {
                try controller.validateSelectedLibraryFolder(selected)
                let isCloud = CloudDriveAccess.contains(selected)
                if cloud == true, !isCloud {
                    throw CloudDriveError.chooseCloudFolder
                }
                if cloud == false, isCloud {
                    throw CloudDriveError.chooseLocalFolder
                }
                let parent = try isCloud ? cloudLibraryFolder(in: selected) : selected
                await moveLibrary(to: parent)
            } catch {
                libraryRelocationState.error = error.localizedDescription
            }
        }
    }

    func locateUnavailableLibrary() {
        guard let controller = librarySession.locationController else {
            return
        }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Locate Cadence Library")
        panel.message = String(localized: "Choose the folder that contains your existing Cadence library.")
        panel.prompt = String(localized: "Reconnect")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let selected = panel.url else {
            return
        }
        Task {
            let access = selected.startAccessingSecurityScopedResource()
            defer {
                if access {
                    selected.stopAccessingSecurityScopedResource()
                }
            }
            do {
                try await reconnectSelectedLibrary(selected, controller: controller)
            } catch {
                libraryRelocationState.error = error.localizedDescription
            }
        }
    }

    private func reconnectSelectedLibrary(_ selected: URL, controller: LibraryLocationController) async throws {
        try controller.validateSelectedLibraryFolder(selected)
        let parent = try CloudDriveAccess.contains(selected) ? cloudLibraryFolder(in: selected) : selected
        try controller.validateSelectedLibraryFolder(parent)
        let location = ManagedLibraryLocation(musicDirectory: parent)
        let package = ManagedLibraryPackage(location: location)
        if location.usesCloudDrive {
            let identity = try await CloudLibraryCatalog.shared.downloadedIdentity(package)
            // This manually selected folder has no authority over a pending startup bookmark.
            try controller.validateActiveIdentity(identity)
            try await CloudLibraryCatalog.shared.restoreIfMissing(package: package)
        }
        let activation = try controller.prepareReconnect(parentURL: parent)
        do {
            let container = try await LibraryContainerFactory.openLocal(package: package)
            let repository = LibraryRepository(modelContainer: container)
            try await librarySession.switchLocation(to: location, repository: repository)
            try controller.commit(activation)
            reconfigureImportPipeline(location: location, repository: repository)
        } catch {
            controller.cancel(activation)
            throw error
        }
    }

    func moveLibrary(
        to destinationParent: URL
    ) async {
        guard
            !libraryRelocationState.isMoving,
            importPreviewStage != .importing,
            !isResumingCloudImport,
            let source = librarySession.location,
            let controller = librarySession.locationController
        else {
            libraryRelocationState.error = String(
                localized: "The current library location cannot be changed in this session."
            )
            return
        }
        libraryRelocationState = LibraryRelocationWorkspaceState(
            progress: .init(
                phase: .preflight,
                completedCount: 0,
                totalCount: 0
            ),
            error: nil,
            pendingConflictParent: nil,
            isMoving: true
        )
        do {
            try await moveAvailableLibrary(from: source, to: destinationParent, controller: controller)
        } catch {
            recordLibraryRelocationFailure(error)
        }
        libraryRelocationState.isMoving = false
        if libraryRelocationState.error == nil,
           libraryRelocationState.pendingConflictParent == nil {
            libraryRelocationState.progress = nil
        }
    }

    private func recordLibraryRelocationFailure(_ error: any Error) {
        if case let .destinationConflict(url)? = error as? LibraryRelocationError {
            libraryRelocationState.pendingConflictParent = url.deletingLastPathComponent()
        } else {
            libraryRelocationState.error = error.localizedDescription
        }
    }

    func openConflictingLibrary(at parent: URL) async {
        guard
            let controller = librarySession.locationController,
            !isMovingLibrary, !isResumingCloudImport, importPreviewStage != .importing
        else {
            return
        }
        libraryRelocationState.isMoving = true
        defer { libraryRelocationState.isMoving = false }
        do {
            try controller.validateSelectedLibraryFolder(parent)
            let location = ManagedLibraryLocation(musicDirectory: parent)
            let package = ManagedLibraryPackage(location: location)
            let identity = try await CloudLibraryCatalog.shared.downloadedIdentity(package)
            try await CloudLibraryCatalog.shared.verifyPublishedArchive(package, identity: identity)
            try await CloudLibraryCatalog.shared.restoreIfMissing(package: package)
            let container = try await LibraryContainerFactory.openLocal(package: package)
            let repository = LibraryRepository(modelContainer: container)
            let activation = try controller.prepareActivation(
                parentURL: parent,
                identity: identity
            )
            shutdownPlayback()
            do {
                try await librarySession.switchLocation(
                    to: location,
                    repository: repository
                )
                try controller.commit(activation)
            } catch {
                controller.cancel(activation)
                throw error
            }
            reconfigureImportPipeline(
                location: location,
                repository: repository
            )
            libraryRelocationState = LibraryRelocationWorkspaceState()
        } catch {
            libraryRelocationState.error = error.localizedDescription
            libraryRelocationState.pendingConflictParent = nil
        }
    }

    func chooseAnotherLibraryLocation() {
        libraryRelocationState.pendingConflictParent = nil
        chooseLibraryLocation()
    }

    func dismissLibraryRelocationError() {
        libraryRelocationState.error = nil
        if !libraryRelocationState.isMoving {
            libraryRelocationState.progress = nil
        }
    }

    func configureImportPipeline(
        location: ManagedLibraryLocation,
        repository: LibraryRepository
    ) {
        reconfigureImportPipeline(
            location: location,
            repository: repository
        )
    }
}

private extension CadenceAppModel {
    func cloudLibraryFolder(in selected: URL) throws -> URL {
        let package = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: selected))
        if selected.lastPathComponent == "Cadence Library" || CloudDriveAccess.exists(package.packageURL) {
            return selected
        }
        if selected.lastPathComponent == ManagedLibraryLocation.packageFilename {
            let parent = selected.deletingLastPathComponent()
            if CloudDriveAccess.contains(parent) {
                return parent
            }
        }
        let folder = selected.appending(path: "Cadence Library", directoryHint: .isDirectory)
        if !CloudDriveAccess.exists(folder) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            _ = NSWorkspace.shared.setIcon(NSApplication.shared.applicationIconImage, forFile: folder.path, options: [])
        } else {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw ManagedLibraryError.layoutCollision(folder.path)
            }
        }
        return folder
    }

    func moveAvailableLibrary(
        from source: ManagedLibraryLocation,
        to destinationParent: URL,
        controller: LibraryLocationController
    ) async throws {
        let sourceAccess = controller.retainActiveAccess()
        defer {
            if let sourceAccess {
                controller.releaseRetainedAccess(sourceAccess)
            }
        }
        try controller.validateSelectedLibraryFolder(destinationParent)
        if try await importRecovery?.hasPendingCloudImport() == true {
            throw CloudDriveError.pendingImport
        }
        if !source.usesCloudDrive, !FileManager.default.fileExists(atPath: source.packageURL.path) {
            guard librarySession.availability == .empty, try controller.activeIdentity() == nil else {
                throw LibraryMoveSelectionError.disconnectedSource
            }
            shutdownPlayback()
            try await activateEmptyLibrary(
                at: destinationParent,
                controller: controller
            )
        } else {
            shutdownPlayback()
            try await relocateExistingLibrary(
                from: source,
                to: destinationParent,
                controller: controller
            )
        }
    }

    func relocateExistingLibrary(
        from source: ManagedLibraryLocation,
        to destinationParent: URL,
        controller: LibraryLocationController
    ) async throws {
        let prepared = try await libraryRelocator.prepare(
            source: source,
            destinationParent: destinationParent,
            progress: updateLibraryRelocationProgress
        )
        let activation = try controller.prepareActivation(
            parentURL: destinationParent,
            identity: prepared.manifest.libraryIdentity
        )
        do {
            try await librarySession.switchLocation(
                to: prepared.destination,
                repository: prepared.repository
            )
            try controller.commit(activation)
        } catch {
            controller.cancel(activation)
            throw error
        }
        reconfigureImportPipeline(
            location: prepared.destination,
            repository: prepared.repository
        )
        try await libraryRelocator.finishSwitch(
            prepared,
            progress: updateLibraryRelocationProgress
        )
    }

    var updateLibraryRelocationProgress: @Sendable (LibraryRelocationProgress) async -> Void {
        { [weak self] progress in
            await MainActor.run {
                self?.libraryRelocationState.progress = progress
            }
        }
    }

    func activateEmptyLibrary(
        at destinationParent: URL,
        controller: LibraryLocationController
    ) async throws {
        let location = ManagedLibraryLocation(
            musicDirectory: destinationParent
        )
        let package = ManagedLibraryPackage(location: location)
        guard !CloudDriveAccess.exists(package.packageURL) else {
            throw LibraryRelocationError.destinationConflict(package.packageURL)
        }
        try package.bootstrapForConfirmedImport()
        let identity = LibraryIdentity()
        try package.writeIdentity(identity)
        let container = try await LibraryContainerFactory.openLocal(package: package)
        let repository = LibraryRepository(modelContainer: container)
        if location.usesCloudDrive {
            await updateLibraryRelocationProgress(.init(phase: .uploading, completedCount: 0, totalCount: 0))
            try await CloudLibraryCatalog.shared.publishAndWait(package)
        }
        let activation = try controller.prepareActivation(
            parentURL: destinationParent,
            identity: identity
        )
        do {
            try await librarySession.switchLocation(
                to: location,
                repository: repository
            )
            try controller.commit(activation)
        } catch {
            controller.cancel(activation)
            throw error
        }
        reconfigureImportPipeline(
            location: location,
            repository: repository
        )
    }

    func reconfigureImportPipeline(
        location: ManagedLibraryLocation,
        repository: LibraryRepository
    ) {
        let destination = ManagedLibraryImportDestination(
            package: ManagedLibraryPackage(location: location),
            repository: repository
        )
        let duplicateLookup = ImportDuplicateLookup { probes in
            try await destination.duplicateEvidence(probes: probes)
        }
        let coordinator = ImportCoordinator(
            service: ImportInspectionService(
                duplicateLookup: duplicateLookup
            ),
            importer: ManagedLibraryImporter(destination: destination)
        )
        coordinator.onStateChange = { [weak self] state in
            self?.applyImportCoordinatorState(state)
        }
        importDestination = destination
        importRecovery = ManagedLibraryImportRecovery(destination: destination)
        importCoordinator = coordinator
        configureCloudLibrarySync(location: location, repository: repository)
    }
}
