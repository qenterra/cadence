@testable import Cadence
import Foundation
import Testing

@MainActor
struct LibraryLocationFailureScenarioTests {
    @Test(
        "An offline or revoked bookmark neither falls back nor replaces the stored selection",
        arguments: [false, true]
    )
    func unavailableBookmarkPreservesSelection(revoked: Bool) throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let resolver = LocationScenarioResolver(parent: fixture.parent, deniesAccess: revoked, cannotResolve: !revoked)
        let controller = fixture.controller(resolver: resolver)

        #expect(controller.resolveActiveLibrary(fallback: fixture.fallback) ==
            .unavailable(previousParent: revoked ? fixture.parent : nil))
        #expect(fixture.store.record == fixture.original)
        #expect(fixture.store.saveAttempts == 0)
        #expect(resolver.openLeases.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.fallback.packageURL.path))
        #expect(try fixture.package.readIdentity() == fixture.original.identity)
    }

    @Test("A saved bookmark does not reactivate or persist a package inside a nested Trash directory")
    func bookmarkFollowingMoveIntoTrashDoesNotOpen() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let fileManager = FileManager.default
        let trash = fixture.root.appending(path: ".Trash", directoryHint: .isDirectory)
        let nested = trash.appending(path: "Nested", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: nested, withIntermediateDirectories: true)
        let trashedParent = nested.appending(path: "Original", directoryHint: .isDirectory)
        try fileManager.moveItem(at: fixture.parent, to: trashedParent)
        let trashedPackage = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: trashedParent))
        let marker = trashedPackage.mediaDirectoryURL.appending(path: "fixture-marker")
        let bytes = Data("isolated fixture; no real media".utf8)
        try bytes.write(to: marker)
        let resolver = LocationScenarioResolver(parent: trashedParent, stale: true)
        let controller = LibraryLocationController(
            store: fixture.store,
            bookmarkResolver: resolver,
            trashContains: { LibraryTrashMembership.contains($0, within: trash) }
        )

        #expect(
            controller.resolveActiveLibrary(fallback: fixture.fallback) == .unavailable(previousParent: trashedParent)
        )
        #expect(fixture.store.record == fixture.original)
        #expect(fixture.store.saveAttempts == 0)
        #expect(resolver.openLeases.isEmpty)
        #expect(try Data(contentsOf: marker) == bytes)
        #expect(try trashedPackage.readIdentity() == fixture.original.identity)
        #expect(!fileManager.fileExists(atPath: fixture.fallback.packageURL.path))
    }

    @Test("A full disk during bookmark refresh preserves the selection and balances scoped access")
    func bookmarkRefreshCannotSave() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        fixture.store.writeError = POSIXError(.ENOSPC)
        let resolver = LocationScenarioResolver(parent: fixture.parent, stale: true)
        let controller = fixture.controller(resolver: resolver)

        guard case .configurationUnavailable = controller.resolveActiveLibrary(fallback: fixture.fallback) else {
            Issue.record("The app reported the library usable after the refreshed permission could not be saved.")
            return
        }
        #expect(fixture.store.record == fixture.original)
        #expect(fixture.store.saveAttempts == 1)
        #expect(resolver.openLeases.isEmpty)
        #expect(try fixture.package.readIdentity() == fixture.original.identity)
        #expect(!FileManager.default.fileExists(atPath: fixture.fallback.packageURL.path))
    }

    @Test(
        "Canceling a superseded selection does not lose the newer pending security scope",
        arguments: [false, true]
    )
    func supersededCancelCannotOrphanNewerLease(sameParent: Bool) throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let resolver = LocationScenarioResolver(parent: fixture.parent)
        let controller = fixture.controller(resolver: resolver)
        let first = try controller.prepareActivation(parentURL: fixture.parent, identity: fixture.original.identity)
        let replacement = fixture.root.appending(path: "Replacement", directoryHint: .isDirectory)
        let next = try controller.prepareActivation(
            parentURL: sameParent ? fixture.parent : replacement, identity: LibraryIdentity()
        )

        controller.cancel(first)
        #expect(resolver.openLeases == [next.parentURL: 1])
        controller.cancel(next)
        #expect(resolver.openLeases.isEmpty)
        #expect(fixture.store.record == fixture.original)
        #expect(fixture.store.saveAttempts == 0)
    }

    @Test("An outdated activation cannot save its identity over a newer prepared selection")
    func supersededCommitCannotPersist() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let resolver = LocationScenarioResolver(parent: fixture.parent)
        let controller = fixture.controller(resolver: resolver)
        let retired = try controller.prepareActivation(parentURL: fixture.parent, identity: LibraryIdentity())
        let latest = try controller.prepareActivation(parentURL: fixture.parent, identity: LibraryIdentity())

        #expect(throws: CancellationError.self) { try controller.commit(retired) }
        #expect(fixture.store.record == fixture.original)
        #expect(fixture.store.saveAttempts == 0)
        controller.cancel(latest)
        #expect(resolver.openLeases.isEmpty)
    }

    @Test("Resolving the same authorized location twice does not accumulate a scope")
    func repeatedResolutionBalancesAccess() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let resolver = LocationScenarioResolver(parent: fixture.parent)
        let controller = fixture.controller(resolver: resolver)

        #expect(controller.resolveActiveLibrary(fallback: fixture.fallback) == .available(fixture.package.location))
        #expect(controller.resolveActiveLibrary(fallback: fixture.fallback) == .available(fixture.package.location))
        #expect(resolver.openLeases == [fixture.parent: 1])
    }

    @Test("An ordinary folder named Trash is not a Finder Trash location")
    func unrelatedTrashNameIsAllowed() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let finderTrash = fixture.root.appending(path: "Volume/.Trashes/42", directoryHint: .isDirectory)
        let unrelated = fixture.root.appending(path: "ordinary/.Trash/Nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.parent, to: unrelated.appending(path: "Original"))
        let parent = unrelated.appending(path: "Original", directoryHint: .isDirectory)
        let resolver = LocationScenarioResolver(parent: parent)
        let controller = LibraryLocationController(
            store: fixture.store,
            bookmarkResolver: resolver,
            trashContains: { LibraryTrashMembership.contains($0, within: finderTrash) }
        )

        #expect(controller.resolveActiveLibrary(fallback: fixture.fallback) ==
            .available(ManagedLibraryLocation(musicDirectory: parent)))
        #expect(fixture.store.saveAttempts == 0)
        #expect(resolver.openLeases == [parent.standardizedFileURL: 1])
    }

    @Test("A package symlink into the system Trash cannot be explicitly reconnected")
    func packageSymlinkToTrashIsRejectedBeforeReconnect() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let systemTrash = fixture.root.appending(path: "Volume/.Trashes/42", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: systemTrash, withIntermediateDirectories: true)
        let archived = systemTrash.appending(path: "Archived", directoryHint: .isDirectory)
        let identityBytes = try Data(contentsOf: fixture.package.identityURL)
        try FileManager.default.moveItem(at: fixture.package.packageURL, to: archived)
        try FileManager.default.createSymbolicLink(at: fixture.package.packageURL, withDestinationURL: archived)
        let resolver = LocationScenarioResolver(parent: fixture.parent)
        let controller = LibraryLocationController(
            store: fixture.store,
            bookmarkResolver: resolver,
            trashContains: { LibraryTrashMembership.contains($0, within: systemTrash) }
        )

        #expect(throws: ManagedLibraryError.musicDirectoryUnavailable) {
            try controller.prepareReconnect(parentURL: fixture.parent)
        }
        #expect(fixture.store.record == fixture.original)
        #expect(resolver.openLeases.isEmpty)
        let identityFile = archived.appending(path: "Metadata/LibraryIdentity.json", directoryHint: .notDirectory)
        #expect(try Data(contentsOf: identityFile) == identityBytes)
    }

    @Test("An absent saved package is not recreated and does not select the default library")
    func physicallyMissingPackageIsNotRecreated() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.package.packageURL)
        let resolver = LocationScenarioResolver(parent: fixture.parent)
        let controller = fixture.controller(resolver: resolver)

        #expect(
            controller.resolveActiveLibrary(fallback: fixture.fallback) == .unavailable(previousParent: fixture.parent)
        )
        #expect(fixture.store.record == fixture.original)
        #expect(resolver.openLeases.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.package.packageURL.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.fallback.packageURL.path))
    }

    @Test("A rejected reconnect cannot unstage a different pending selection")
    func rejectedReconnectKeepsPendingActivation() throws {
        let fixture = try LocationScenarioFixture()
        defer { fixture.remove() }
        let wrongParent = fixture.root.appending(path: "Other", directoryHint: .isDirectory)
        let wrongPackage = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: wrongParent))
        try wrongPackage.writeIdentity(LibraryIdentity())
        let resolver = LocationScenarioResolver(parent: fixture.parent)
        let controller = fixture.controller(resolver: resolver)
        let prior = try controller.prepareActivation(parentURL: fixture.parent, identity: fixture.original.identity)

        #expect(throws: LibraryRelocationError.self) {
            try controller.prepareReconnect(parentURL: wrongParent)
        }
        #expect(resolver.openLeases == [fixture.parent: 1])
        try controller.commit(prior)
        #expect(fixture.store.record?.identity == fixture.original.identity)
        #expect(resolver.openLeases == [fixture.parent: 1])
    }
}

@MainActor
private struct LocationScenarioFixture {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "CadenceLocationScenario-\(UUID().uuidString)", directoryHint: .isDirectory
    )
    let original = LibraryLocationRecord(bookmarkData: Data("original".utf8), identity: LibraryIdentity())
    let store: LocationScenarioStore

    var parent: URL {
        root.appending(path: "Original", directoryHint: .isDirectory)
    }

    var package: ManagedLibraryPackage {
        ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: parent))
    }

    var fallback: ManagedLibraryLocation {
        ManagedLibraryLocation(musicDirectory: root.appending(path: "Fallback", directoryHint: .isDirectory))
    }

    init() throws {
        store = LocationScenarioStore(record: original)
        try package.writeIdentity(original.identity)
    }

    func controller(resolver: LocationScenarioResolver) -> LibraryLocationController {
        LibraryLocationController(store: store, bookmarkResolver: resolver, trashContains: { _ in false })
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class LocationScenarioStore: LibraryLocationStoring {
    var record: LibraryLocationRecord?
    var writeError: POSIXError?
    private(set) var saveAttempts = 0

    init(record: LibraryLocationRecord) {
        self.record = record
    }

    func load() throws -> LibraryLocationRecord? {
        record
    }

    func save(_ value: LibraryLocationRecord?) throws {
        saveAttempts += 1
        if let writeError {
            throw writeError
        }
        record = value
    }
}

@MainActor
private final class LocationScenarioResolver: LibraryBookmarkResolving {
    private let parent: URL
    private let stale: Bool
    private let deniesAccess: Bool
    private let cannotResolve: Bool
    private(set) var openLeases: [URL: Int] = [:]

    init(parent: URL, stale: Bool = false, deniesAccess: Bool = false, cannotResolve: Bool = false) {
        self.parent = parent.standardizedFileURL
        self.stale = stale
        self.deniesAccess = deniesAccess
        self.cannotResolve = cannotResolve
    }

    func makeBookmark(for _: URL) throws -> Data {
        Data("refreshed".utf8)
    }

    func resolve(_: Data) throws -> ResolvedLibraryBookmark {
        if cannotResolve {
            throw CocoaError(.fileNoSuchFile)
        }
        return ResolvedLibraryBookmark(parentURL: parent, isStale: stale)
    }

    func startAccessing(_ url: URL) -> Bool {
        guard !deniesAccess else { return false }
        openLeases[url, default: 0] += 1
        return true
    }

    func stopAccessing(_ url: URL) {
        guard let count = openLeases[url] else { return }
        openLeases[url] = count > 1 ? count - 1 : nil
    }
}
