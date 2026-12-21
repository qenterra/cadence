import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class CloudLibrarySync {
    enum Status: Equatable {
        case idle
        case syncing
        case synced
        case paused
        case conflict
        case failed(String)
    }

    private(set) var status: Status = .idle
    private(set) var lastSyncedAt: Date?

    @ObservationIgnored private var package: ManagedLibraryPackage?
    @ObservationIgnored private var expectedIdentity: LibraryIdentity?
    @ObservationIgnored private var dirtyMarker: CloudCatalogDirtyMarker?
    @ObservationIgnored private var saveObserver: CloudCatalogSaveObserver?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var needsSync = false
    @ObservationIgnored private var libraryGeneration = UUID()

    func configure(
        package: ManagedLibraryPackage?, identity: LibraryIdentity?, container: ModelContainer?,
        libraryDidChange: @escaping @MainActor @Sendable () -> Void
    ) {
        let changedLibrary = self.package?.packageURL != package?.packageURL || expectedIdentity != identity
        worker?.cancel()
        worker = nil
        saveObserver = nil
        needsSync = false
        let generation = UUID()
        libraryGeneration = generation
        self.package = package
        expectedIdentity = identity
        let marker = identity.flatMap { id in
            (try? LocalLibraryCatalogLocation.currentUser(identity: id)).map {
                CloudCatalogDirtyMarker(url: $0.rootURL.appending(path: "CloudCatalogDirty"))
            }
        }
        dirtyMarker = marker
        status = .idle
        if changedLibrary {
            lastSyncedAt = nil
        }
        guard package != nil, let container else { return }
        saveObserver = CloudCatalogSaveObserver(container: container) { [weak self] historyOnly in
            marker?.mark()
            Task { @MainActor in
                guard let self, self.libraryGeneration == generation else { return }
                if !historyOnly {
                    libraryDidChange()
                }
                if self.status != .paused, self.status != .conflict {
                    self.requestSync()
                }
            }
        }
        requestSync()
    }

    func requestSync() {
        guard let package else { return }
        needsSync = true
        guard worker == nil else { return }
        let expectedIdentity = expectedIdentity
        let dirtyMarker = dirtyMarker
        let generation = libraryGeneration
        status = .syncing
        worker = Task { [weak self] in
            guard let self else { return }
            do {
                while needsSync {
                    needsSync = false
                    try await Task.sleep(for: .milliseconds(750))
                    if let dirtyMarker, let revision = dirtyMarker.generation() {
                        try await CloudLibraryCatalog.shared.publishAndWait(
                            package,
                            expectedIdentity: expectedIdentity
                        )
                        guard isCurrentSync(generation) else { return }
                        dirtyMarker.remove(generation: revision)
                    } else {
                        try await CloudLibraryCatalog.shared.checkPublication(
                            package,
                            expectedIdentity: expectedIdentity
                        )
                        guard isCurrentSync(generation) else { return }
                    }
                }
                status = .synced
                lastSyncedAt = .now
                worker = nil
            } catch {
                guard isCurrentSync(generation) else { return }
                if let cloudError = error as? CloudDriveError, case .conflictingCatalog = cloudError {
                    status = .conflict
                } else {
                    status = .failed(error.localizedDescription)
                }
                worker = nil
            }
        }
    }

    func pause() {
        worker?.cancel()
        worker = nil
        status = .paused
    }

    func keepLocalCatalog() async {
        guard let package, let expectedIdentity, worker == nil else { return }
        status = .syncing
        let dirtyMarker = dirtyMarker
        let generation = libraryGeneration
        let task = Task { [weak self] in
            do {
                let revision = dirtyMarker?.generation()
                try await CloudLibraryCatalog.shared.keepLocalCatalog(package, identity: expectedIdentity)
                guard let self, isCurrentSync(generation) else { return }
                if let revision {
                    dirtyMarker?.remove(generation: revision)
                }
                worker = nil
                lastSyncedAt = .now
                status = .synced
                if needsSync {
                    requestSync()
                }
            } catch {
                guard let self, isCurrentSync(generation) else { return }
                worker = nil
                status = .failed(error.localizedDescription)
            }
        }
        worker = task
        await task.value
    }

    private func isCurrentSync(_ generation: UUID) -> Bool {
        !Task.isCancelled && libraryGeneration == generation
    }
}

private final class CloudCatalogSaveObserver {
    private let token: any NSObjectProtocol

    init(container: ModelContainer, didSave: @escaping @Sendable (Bool) -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: nil,
            queue: nil
        ) { notification in
            guard let context = notification.object as? ModelContext, context.container === container else { return }
            didSave(CatalogSaveContext.changesOnlyListeningHistory)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

struct CloudCatalogDirtyMarker: Sendable {
    private static let lock = NSLock()
    let url: URL

    func mark() {
        Self.lock.withLock {
            try? Data(UUID().uuidString.utf8).write(to: url, options: .atomic)
        }
    }

    func generation() -> Data? {
        Self.lock.withLock { try? Data(contentsOf: url) }
    }

    func remove(generation: Data) {
        Self.lock.withLock {
            guard (try? Data(contentsOf: url)) == generation else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
