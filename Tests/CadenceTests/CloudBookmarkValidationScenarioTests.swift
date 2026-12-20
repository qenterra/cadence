@testable import Cadence
import Foundation
import Testing

@MainActor
struct CloudBookmarkValidationScenarioTests {
    @Test("An invalid cloud identity rejects only its scope and leaves the original saved bookmark")
    func invalidIdentityCannotReplaceBookmark() throws {
        let fixture = try CloudBookmarkScenario()
        defer { fixture.remove() }
        let controller = fixture.controller
        let token = try fixture.begin()
        try fixture.checkUnchanged()
        let other = LibraryIdentity()

        #expect(throws: LibraryRelocationError.self) {
            try controller.validateActiveIdentity(other, cloudToken: token)
        }
        try fixture.checkUnchanged()
        #expect(fixture.resolver.leases.isEmpty)
    }

    @Test("A valid cloud identity refreshes the bookmark once, after validation")
    func validIdentityRefreshesOnce() throws {
        let fixture = try CloudBookmarkScenario()
        defer { fixture.remove() }
        let controller = fixture.controller
        let token = try fixture.begin()
        try fixture.checkUnchanged()

        try controller.validateActiveIdentity(fixture.saved.identity, cloudToken: token)
        #expect(fixture.store.saved?.bookmarkData == Data("refreshed".utf8))
        #expect(fixture.store.saved?.identity == fixture.saved.identity)
        #expect(fixture.store.writes == 1)
        #expect(fixture.resolver.leases == [fixture.location.musicDirectory: 1])
        #expect(throws: CancellationError.self) {
            try controller.validateActiveIdentity(fixture.saved.identity, cloudToken: token)
        }
        #expect(fixture.resolver.leases == [fixture.location.musicDirectory: 1])
    }

    @Test("A missing cloud identity releases its scope and retry opens only the still-saved location")
    func missingIdentityCanRetry() throws {
        let fixture = try CloudBookmarkScenario()
        defer { fixture.remove() }
        let token = try fixture.begin()
        fixture.controller.rejectCloudIdentityValidation(token)
        try fixture.checkUnchanged()
        #expect(fixture.resolver.leases.isEmpty)

        let retried = try #require(try fixture.controller.beginCloudIdentityValidation(at: fixture.location))
        #expect(retried != token)
        fixture.controller.rejectCloudIdentityValidation(token)
        #expect(fixture.resolver.leases == [fixture.location.musicDirectory: 1])
        try fixture.controller.validateActiveIdentity(fixture.saved.identity, cloudToken: retried)
        #expect(fixture.store.saved?.bookmarkData == Data("refreshed".utf8))
        #expect(fixture.store.writes == 1)
    }

    @Test("A manually checked identity and an obsolete async attempt cannot revoke the newer startup scope")
    func oldAttemptCannotDisplaceNewerCheck() throws {
        let fixture = try CloudBookmarkScenario()
        defer { fixture.remove() }
        let first = try fixture.begin()
        let latest = try #require(try fixture.controller.beginCloudIdentityValidation(at: fixture.location))
        #expect(first != latest)

        #expect(throws: LibraryRelocationError.self) {
            try fixture.controller.validateActiveIdentity(LibraryIdentity())
        }
        fixture.controller.rejectCloudIdentityValidation(first)
        #expect(throws: CancellationError.self) {
            try fixture.controller.validateActiveIdentity(fixture.saved.identity, cloudToken: first)
        }
        try fixture.checkUnchanged()
        #expect(fixture.resolver.leases == [fixture.location.musicDirectory: 1])
        try fixture.controller.validateActiveIdentity(fixture.saved.identity, cloudToken: latest)
        #expect(fixture.store.writes == 1)
    }

    @Test("A cloud attempt cannot refresh or release a newer committed library")
    func successfulSwitchRetiresOldValidation() throws {
        let fixture = try CloudBookmarkScenario()
        defer { fixture.remove() }
        let token = try fixture.begin()
        let current = fixture.root.appending(path: "Local destination", directoryHint: .isDirectory)
        let identity = LibraryIdentity()
        let activation = try fixture.controller.prepareActivation(parentURL: current, identity: identity)
        try fixture.controller.commit(activation)

        fixture.controller.rejectCloudIdentityValidation(token)
        #expect(throws: CancellationError.self) {
            try fixture.controller.validateActiveIdentity(fixture.saved.identity, cloudToken: token)
        }
        #expect(fixture.store.saved?.identity == identity)
        #expect(fixture.store.writes == 1)
        #expect(fixture.resolver.leases == [current.standardizedFileURL: 1])
    }
}

@MainActor
private struct CloudBookmarkScenario {
    let root = FileManager.default.temporaryDirectory.appending(path: "CloudBookmark-\(UUID().uuidString)")
    let saved = LibraryLocationRecord(bookmarkData: Data("old".utf8), identity: LibraryIdentity())
    let location: ManagedLibraryLocation
    let store: CloudBookmarkScenarioStore
    let resolver: CloudBookmarkScenarioResolver
    let controller: LibraryLocationController

    init() throws {
        let parent = root.appending(path: "Mobile Documents/com~apple~CloudDocs/fixture", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        location = ManagedLibraryLocation(musicDirectory: parent)
        store = CloudBookmarkScenarioStore(saved: saved)
        resolver = CloudBookmarkScenarioResolver(parent: location.musicDirectory)
        controller = LibraryLocationController(store: store, bookmarkResolver: resolver, trashContains: { _ in false })
    }

    func begin() throws -> UUID {
        let fallback = ManagedLibraryLocation(musicDirectory: root)
        #expect(controller.resolveActiveLibrary(fallback: fallback) == .available(location))
        return try #require(try controller.beginCloudIdentityValidation(at: location))
    }

    func checkUnchanged() throws {
        #expect(try store.load() == saved)
        #expect(store.writes == 0)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class CloudBookmarkScenarioStore: LibraryLocationStoring {
    private(set) var saved: LibraryLocationRecord?
    private(set) var writes = 0

    init(saved: LibraryLocationRecord) {
        self.saved = saved
    }

    func load() throws -> LibraryLocationRecord? {
        saved
    }

    func save(_ activation: LibraryLocationRecord?) throws {
        saved = activation
        writes += 1
    }
}

@MainActor
private final class CloudBookmarkScenarioResolver: LibraryBookmarkResolving {
    private let parent: URL
    private(set) var leases: [URL: Int] = [:]

    init(parent: URL) {
        self.parent = parent
    }

    func makeBookmark(for _: URL) throws -> Data {
        Data("refreshed".utf8)
    }

    func resolve(_: Data) throws -> ResolvedLibraryBookmark {
        .init(parentURL: parent, isStale: true)
    }

    func startAccessing(_ url: URL) -> Bool {
        leases[url, default: 0] += 1
        return true
    }

    func stopAccessing(_ url: URL) {
        guard let count = leases[url] else { return }
        leases[url] = count > 1 ? count - 1 : nil
    }
}
