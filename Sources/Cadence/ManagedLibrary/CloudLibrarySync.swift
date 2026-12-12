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
        case failed(String)
    }

    private(set) var status: Status = .idle

    @ObservationIgnored private var package: ManagedLibraryPackage?
    @ObservationIgnored private var expectedIdentity: LibraryIdentity?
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
        status = .idle
        guard let package, let container else { return }
        saveObserver = CloudCatalogSaveObserver(container: container) { [weak self] in
            Task { @MainActor in
                guard let self, self.package?.packageURL == package.packageURL else { return }
                libraryDidChange()
                self.requestSync()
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
                    try await CloudLibraryCatalog.shared.publishAndWait(package, expectedIdentity: expectedIdentity)
                    try Task.checkCancellation()
                }
                status = .synced
                worker = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                status = .failed(error.localizedDescription)
                worker = nil
            }
        }
    }
}

private final class CloudCatalogSaveObserver {
    private let token: any NSObjectProtocol

    init(container: ModelContainer, didSave: @escaping @Sendable () -> Void) {
        token = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) {
            notification in
            guard let context = notification.object as? ModelContext, context.container === container else { return }
            didSave()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
