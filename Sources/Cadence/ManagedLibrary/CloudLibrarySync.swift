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

    func configure(
        package: ManagedLibraryPackage?, identity: LibraryIdentity?, container: ModelContainer?,
        libraryDidChange: @escaping @MainActor @Sendable () -> Void
    ) {
        worker?.cancel()
        worker = nil
        saveObserver = nil
        needsSync = false
        self.package = package
        expectedIdentity = identity
        let marker = identity.flatMap { id in
            (try? LocalLibraryCatalogLocation.currentUser(identity: id)).map {
                CloudCatalogDirtyMarker(url: $0.rootURL.appending(path: "CloudCatalogDirty"))
            }
        }
        dirtyMarker = marker
        status = .idle
        guard let package, let container else { return }
        saveObserver = CloudCatalogSaveObserver(container: container) { [weak self] historyOnly in
            marker?.mark()
            Task { @MainActor in
                guard let self, self.package?.packageURL == package.packageURL else { return }
                if !historyOnly { libraryDidChange() }
                if self.status != .paused, self.status != .conflict { self.requestSync() }
            }
        }
        requestSync()
    }

    func requestSync() {
        guard let package else { return }
        needsSync = true
        guard worker == nil else { return }
        let expectedIdentity = expectedIdentity
        status = .syncing
        worker = Task { [weak self] in
            guard let self else { return }
            do {
                while needsSync {
                    needsSync = false
                    try await Task.sleep(for: .milliseconds(750))
                    let generation = dirtyMarker?.generation()
                    if let dirtyMarker, let generation {
                        try await CloudLibraryCatalog.shared.publishAndWait(package, expectedIdentity: expectedIdentity)
                        dirtyMarker.remove(generation: generation)
                    } else {
                        try await CloudLibraryCatalog.shared.checkPublication(package, expectedIdentity: expectedIdentity)
                    }
                    try Task.checkCancellation()
                }
                status = .synced
                lastSyncedAt = .now
                worker = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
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
        do {
            let generation = dirtyMarker?.generation()
            try await CloudLibraryCatalog.shared.keepLocalCatalog(package, identity: expectedIdentity)
            if let generation { dirtyMarker?.remove(generation: generation) }
            lastSyncedAt = .now
            status = .synced
            if needsSync { requestSync() }
        } catch {
            status = .failed(error.localizedDescription)
        }
    }
}

private final class CloudCatalogSaveObserver {
    private let token: any NSObjectProtocol

    init(container: ModelContainer, didSave: @escaping @Sendable (Bool) -> Void) {
        token = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) {
            notification in
            guard let context = notification.object as? ModelContext, context.container === container else { return }
            didSave(CatalogSaveContext.changesOnlyListeningHistory)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

private struct CloudCatalogDirtyMarker: Sendable {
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
