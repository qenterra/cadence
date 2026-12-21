import Foundation

typealias ManagedArtworkRecoveryOperation = @MainActor @Sendable (
    _ store: LibraryStore
) async throws -> ManagedArtworkRecoveryResult

enum ManagedRecoveryCheckpointPhase: Equatable, Sendable {
    case beforeAttachment
    case beforePublication
}

typealias ManagedRecoveryCheckpoint = @MainActor @Sendable (
    ManagedRecoveryCheckpointPhase
) async -> Void

typealias ManagedImportActivationFailureCheckpoint = @MainActor @Sendable () async -> Void

extension CadenceAppModel {
    func applyImportCoordinatorState(
        _ state: ImportCoordinatorState
    ) {
        switch state {
        case .empty:
            resetProductionImportState()
        case let .scanning(progress):
            importPreviewStage = .scanning
            importScanProgress = progress
        case let .review(candidates, unsupportedFiles):
            unsupportedImportFiles = unsupportedFiles
            applyReviewedCandidates(candidates)
            Task { await updatePendingCloudImport() }
        case let .importing(progress):
            managedImportProgress = progress
            importPreviewStage = .importing
            selectedImportCandidateIDs.removeAll()
            importSelectionAnchorID = nil
        case let .complete(completion):
            managedImportProgress = nil
            managedImportCompletion = completion
            importPreviewStage = .complete
            Task {
                await updatePendingCloudImport()
                await activateManagedLibraryAfterImport()
            }
        case let .importFailed(message):
            importOperationError = message
            managedImportProgress = nil
            importPreviewStage = .review
            Task { await updatePendingCloudImport() }
        case let .failed(message):
            importScanError = message
            importPreviewStage = .empty
            importScanProgress = .empty
        }
    }

    func recoverManagedLibraryIfNeeded() async {
        guard
            librarySession.availability == .recovering
        else {
            return
        }
        await openAndRecoverManagedLibrary()
    }

    func retryManagedLibrary() async {
        guard
            case let .failed(failure) = librarySession.availability,
            failure.kind != .locationUnavailable,
            failure.kind != .staleBookmark,
            failure.kind != .identityMismatch
        else {
            return
        }
        await openAndRecoverManagedLibrary()
    }

    private func openAndRecoverManagedLibrary() async {
        guard let importRecovery, let importDestination else {
            return
        }
        do {
            try await librarySession.performTransition { transition in
                do {
                    try await self.recoverManagedLibrary(
                        importRecovery: importRecovery,
                        importDestination: importDestination,
                        transition: transition
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try self.librarySession.publishFailure(
                        kind: .recoveryFailed,
                        message: error.localizedDescription,
                        transition: transition
                    )
                    throw error
                }
            }
        } catch {
            return
        }
    }

    private func recoverManagedLibrary(
        importRecovery: ManagedLibraryImportRecovery,
        importDestination: ManagedLibraryImportDestination,
        transition: LibrarySessionTransitionToken
    ) async throws {
        let repository = try await prepareManagedRecoveryRepository(
            importDestination: importDestination,
            transition: transition
        )
        let artworkRecovery = try await recoverManagedLibraryState(
            importRecovery: importRecovery,
            repository: repository,
            transition: transition
        )
        try await publishManagedRecovery(
            artworkRecovery,
            transition: transition
        )
    }

    private func prepareManagedRecoveryRepository(
        importDestination: ManagedLibraryImportDestination,
        transition: LibrarySessionTransitionToken
    ) async throws -> LibraryRepository {
        if let location = librarySession.location {
            if location.usesCloudDrive {
                let controller = librarySession.locationController
                let expected = try controller?.activeIdentity()
                let package = importDestination.package
                if let expected,
                   let cached = try await importDestination.prepareCachedCloudRepository(identity: expected),
                   !CloudDriveAccess.live.isAvailableLocally(package.identityURL) {
                    try librarySession.requireTransitionOwnership(transition)
                    await managedRecoveryCheckpoint(.beforeAttachment)
                    return cached
                }
                try await validateCloudRecoveryIdentity(package, controller: controller, transition: transition)
            }
            try await LibraryRelocationRecovery().recover(
                activeLocation: location
            )
        }
        try librarySession.requireTransitionOwnership(transition)
        let repository = try await importDestination.prepareRepository()
        try librarySession.requireTransitionOwnership(transition)
        if let location = librarySession.location {
            _ = try await repository.reconcileTrash(location: location)
        }
        try librarySession.requireTransitionOwnership(transition)
        await managedRecoveryCheckpoint(.beforeAttachment)
        try librarySession.requireTransitionOwnership(transition)
        return repository
    }

    private func validateCloudRecoveryIdentity(
        _ package: ManagedLibraryPackage,
        controller: LibraryLocationController?,
        transition: LibrarySessionTransitionToken
    ) async throws {
        try librarySession.requireTransitionOwnership(transition)
        let token = try controller?.beginCloudIdentityValidation(at: package.location)
        do {
            let identity = try await CloudLibraryCatalog.shared.downloadedIdentity(package)
            try librarySession.requireTransitionOwnership(transition)
            try controller?.validateActiveIdentity(identity, cloudToken: token)
        } catch {
            controller?.rejectCloudIdentityValidation(token)
            throw error
        }
    }

    private func recoverManagedLibraryState(
        importRecovery: ManagedLibraryImportRecovery,
        repository: LibraryRepository,
        transition: LibrarySessionTransitionToken
    ) async throws -> ManagedArtworkRecoveryResult {
        try await librarySession.store.attach(
            repository: repository,
            package: librarySession.location.map(ManagedLibraryPackage.init)
        )
        try librarySession.requireTransitionOwnership(transition)
        if let location = librarySession.location, location.usesCloudDrive,
           !CloudDriveAccess.live.isAvailableLocally(ManagedLibraryPackage(location: location).identityURL) {
            await managedRecoveryCheckpoint(.beforePublication)
            try librarySession.requireTransitionOwnership(transition)
            return .empty
        }
        _ = try await importRecovery.recover(deferCloudTransfers: true)
        try librarySession.requireTransitionOwnership(transition)
        pendingCloudImport = try await importRecovery.hasPendingCloudImport()
        try librarySession.requireTransitionOwnership(transition)
        if let location = librarySession.location {
            _ = try await ManagedTrackMetadataTransaction(
                package: ManagedLibraryPackage(location: location)
            ).recover(repository: repository)
        }
        try librarySession.requireTransitionOwnership(transition)
        _ = try await librarySession.store.recoverLyricsEdits()
        try librarySession.requireTransitionOwnership(transition)
        let artworkRecovery = if let managedArtworkRecoveryOperation {
            try await managedArtworkRecoveryOperation(librarySession.store)
        } else {
            try await librarySession.store.recoverArtworkEdits()
        }
        try librarySession.requireTransitionOwnership(transition)
        await managedRecoveryCheckpoint(.beforePublication)
        try librarySession.requireTransitionOwnership(transition)
        return artworkRecovery
    }

    private func publishManagedRecovery(
        _ artworkRecovery: ManagedArtworkRecoveryResult,
        transition: LibrarySessionTransitionToken
    ) async throws {
        try await librarySession.finishActivationLocked(
            transition: transition,
            startupDestination: selectedDestination
        )
        try librarySession.requireTransitionOwnership(transition)
        if let location = librarySession.location, let repository = try? librarySession.store.requireRepository() {
            configureCloudLibrarySync(location: location, repository: repository)
        }
        applyManagedArtworkPublication(artworkRecovery.effects)
        try librarySession.requireTransitionOwnership(transition)
    }

    func configureCloudLibrarySync(location: ManagedLibraryLocation, repository: LibraryRepository) {
        let package = location.usesCloudDrive ? ManagedLibraryPackage(location: location) : nil
        let offline = librarySession.store.cloudOfflineLibrary
        let identity = try? librarySession.locationController?.activeIdentity()
        offline.configure(package: package, identity: identity, repository: repository)
        cloudCacheMaintenance?.cancel()
        cloudCacheMaintenance = if package == nil {
            nil
        } else {
            Task {
                while !Task.isCancelled {
                    _ = try? await CloudPlaybackCache.shared.clean()
                    do { try await Task.sleep(for: .seconds(3600)) } catch { return }
                }
            }
        }
        configureLinkedMusic(location: location, repository: repository, identity: identity)
        cloudLibrarySync.configure(
            package: package,
            identity: identity,
            container: location.usesCloudDrive ? repository.modelContainer : nil
        ) { [weak offline] in offline?.libraryDidChange() }
        Task {
            await updatePendingCloudImport()
            if pendingCloudImport {
                startPendingCloudImport()
            }
        }
    }

    func startPendingCloudImport() {
        guard resumedCloudImportTask == nil else { return }
        resumedCloudImportTask = Task { [weak self] in
            guard let self else { return }
            defer { self.resumedCloudImportTask = nil }
            await resumePendingCloudImport()
        }
    }

    func pausePendingCloudImport() {
        if let resumedCloudImportTask {
            resumedCloudImportTask.cancel()
        } else {
            cancelManagedImport()
        }
    }

    var cloudOfflineLibrary: CloudOfflineLibrary {
        librarySession.store.cloudOfflineLibrary
    }

    func updatePendingCloudImport() async {
        guard let recovery = importRecovery else {
            pendingCloudImport = false
            return
        }
        let pending = await (try? recovery.hasPendingCloudImport()) ?? false
        if importRecovery === recovery {
            pendingCloudImport = pending
        }
    }

    func resumePendingCloudImport() async {
        guard
            !isResumingCloudImport, !isMovingLibrary, importPreviewStage != .importing,
            let recovery = importRecovery
        else { return }
        isResumingCloudImport = true
        cloudImportRecoveryMessage = nil
        defer { isResumingCloudImport = false }
        do {
            let result = try await recovery.recover()
            await updatePendingCloudImport()
            if !result.recoveredImportIDs.isEmpty {
                await activateManagedLibraryAfterImport()
                cloudImportRecoveryMessage = String(localized: "iCloud import completed.")
            }
        } catch is CancellationError {
            await updatePendingCloudImport()
        } catch {
            cloudImportRecoveryMessage = error.localizedDescription
        }
    }

    func startImportScan(
        source: ImportSource
    ) {
        guard !isMovingLibrary, !isResumingCloudImport, importPreviewStage != .importing,
              !source.urls.isEmpty, let importCoordinator else {
            return
        }
        importScanError = nil
        unsupportedImportFiles = []
        importCandidates = []
        includedImportCandidateIDs.removeAll()
        selectedImportCandidateIDs.removeAll()
        importSelectionAnchorID = nil
        importScanProgress = .empty
        importCoordinator.start(source: source)
    }

    private func resetProductionImportState() {
        importPreviewStage = .empty
        importScanProgress = .empty
        importCandidates = []
        includedImportCandidateIDs.removeAll()
        selectedImportCandidateIDs.removeAll()
        importSelectionAnchorID = nil
        unsupportedImportFiles = []
    }

    private func applyReviewedCandidates(
        _ candidates: [ImportInspectionCandidate]
    ) {
        importCandidates = candidates.map(\.preview)
        includedImportCandidateIDs = Set(
            importCandidates
                .filter(\.isIncludedByDefault)
                .map(\.id)
        )
        importScanProgress = ImportInspectionProgress(
            phase: .scanning,
            completedCount: candidates.count,
            totalCount: candidates.count
        )
        importPreviewStage = .review
        importReviewCategory = .ready
        selectedImportCandidateIDs.removeAll()
        importSelectionAnchorID = nil
        selectFirstVisibleImportCandidate()
    }

    func activateManagedLibraryAfterImport(
        failureCheckpoint: ManagedImportActivationFailureCheckpoint? = nil
    ) async {
        guard
            let repository = await importDestination?.currentRepository()
        else {
            return
        }
        do {
            try await librarySession.activate(repository: repository)
        } catch is CancellationError {
            return
        } catch {
            if let failureCheckpoint {
                await failureCheckpoint()
            }
        }
    }
}
