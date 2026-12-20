@testable import Cadence
import Foundation
import Testing

@MainActor
struct LibraryMovePreflightScenarioTests {
    @Test("Choosing a Trash destination does not create an empty library before the move is refused")
    func rejectsTrashBeforeCreatingLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "CadenceMovePreflight-\(UUID())",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appending(path: "MockFinderTrash", directoryHint: .isDirectory)
        let destination = trash.appending(path: "Nested", directoryHint: .isDirectory)
        let source = ManagedLibraryLocation(musicDirectory: root.appending(
            path: "Original",
            directoryHint: .isDirectory
        ))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.musicDirectory, withIntermediateDirectories: true)
        let suite = "CadenceMovePreflight.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsLibraryLocationStore(defaults: defaults)
        let controller = LibraryLocationController(
            store: store,
            trashContains: { LibraryTrashMembership.contains($0, within: trash) }
        )
        let session = LibrarySession.startup(location: source, locationController: controller)
        let model = CadenceAppModel(
            runtimeEnvironment: .production,
            importRuntimeAvailability: .available,
            librarySession: session
        )
        await model.moveLibrary(to: destination)

        #expect(model.libraryRelocationError != nil)
        #expect(!model.isMovingLibrary)
        #expect(session.location == source)
        #expect(try store.load() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: source.packageURL.path))
    }

    @Test("Moving a disconnected known library cannot silently create and switch to an empty replacement")
    func refusesToReplaceMissingConfiguredSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "CadenceDisconnectedMove-\(UUID())",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "NewDestination", directoryHint: .isDirectory)
        let source = ManagedLibraryLocation(musicDirectory: root.appending(
            path: "SimulatedVolume",
            directoryHint: .isDirectory
        ))
        let offline = root.appending(path: "Disconnected", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.musicDirectory, withIntermediateDirectories: true)
        let suite = "CadenceDisconnectedMove.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let record = LibraryLocationRecord(
            bookmarkData: Data("fixture permission".utf8),
            identity: LibraryIdentity()
        )
        let store = UserDefaultsLibraryLocationStore(defaults: defaults)
        try store.save(record)
        let controller = LibraryLocationController(store: store, trashContains: { _ in false })
        let session = LibrarySession.startup(location: source, locationController: controller)
        let package = ManagedLibraryPackage(location: source)
        try package.writeIdentity(record.identity)
        let bytes = Data("original synthetic track".utf8)
        try bytes.write(to: package.mediaDirectoryURL.appending(path: "fixture.wav"))
        session.availability = .ready
        try FileManager.default.moveItem(at: source.musicDirectory, to: offline)
        let model = CadenceAppModel(
            runtimeEnvironment: .production,
            importRuntimeAvailability: .available,
            librarySession: session
        )
        await model.moveLibrary(to: destination)

        #expect(model.libraryRelocationError != nil)
        #expect(session.location == source)
        #expect(try store.load() == record)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        let retained = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: offline))
        #expect(try retained.readIdentity() == record.identity)
        #expect(try Data(contentsOf: retained.mediaDirectoryURL.appending(path: "fixture.wav")) == bytes)
    }
}
