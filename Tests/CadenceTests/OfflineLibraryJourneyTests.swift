@testable import Cadence
import Foundation
import SwiftData
import Testing

@MainActor
struct OfflineLibraryJourneyTests {
    @Test("A disconnected library survives restarts and returns with the same catalog, media and track")
    func offlineRemount() async throws {
        let env = ProcessInfo.processInfo.environment
        if let token = env["CADENCE_SCENARIO_JOURNEY_ID"], let phase = env["CADENCE_SCENARIO_JOURNEY_STEP"] {
            let id = try #require(UUID(uuidString: token))
            // Multi-launch mode is limited to the independent test host's cache, never a caller-provided path.
            try #require(Bundle.main.bundleIdentifier == "com.qenterra.cadence.testhost")
            let cache = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
            let journey = Journey(root: cache.appending(path: "CadenceTestJourney-\(id.uuidString)"))
            try await journey.run(phase: phase, distinctHosts: true)
            let pid = ProcessInfo.processInfo.processIdentifier
            print("CadenceOfflineJourney phase=\(phase) token=\(id.uuidString) pid=\(pid)")
        } else {
            let journey = Journey(root: FileManager.default.temporaryDirectory
                .appending(path: "CadenceTestJourney-\(UUID())"))
            defer { try? FileManager.default.removeItem(at: journey.root) }
            for phase in ["seed", "offline", "restored"] {
                try await journey.run(phase: phase, distinctHosts: false)
            }
        }
    }
}

@MainActor
private struct Journey {
    struct Receipt: Codable {
        var processes: [Int32]
        let record: LibraryLocationRecord
        let trackID: UUID
        let catalogID: String
    }

    let root: URL
    private let manager = FileManager.default
    private var mounted: URL {
        root.appending(path: "Mounted", directoryHint: .isDirectory)
    }

    private var offline: URL {
        root.appending(path: "OfflineVolume", directoryHint: .isDirectory)
    }

    private var fallback: ManagedLibraryLocation {
        .init(musicDirectory: root.appending(path: "Fallback"))
    }

    private var package: ManagedLibraryPackage {
        .init(location: ManagedLibraryLocation(musicDirectory: mounted))
    }

    private var support: URL {
        root.appending(path: "SyntheticSupport", directoryHint: .isDirectory)
    }

    private var receipt: URL {
        root.appending(path: "receipt.json")
    }

    private var store: JourneySelectionStore {
        .init(url: root.appending(path: "selection.json"))
    }

    private var media: Data {
        Data("Synthetic media marker; never playback input".utf8)
    }

    private var pid: Int32 {
        ProcessInfo.processInfo.processIdentifier
    }

    private func controller() -> LibraryLocationController {
        LibraryLocationController(
            store: store,
            bookmarkResolver: JourneyBookmarkResolver(parent: mounted),
            trashContains: { _ in false }
        )
    }

    func run(phase: String, distinctHosts: Bool) async throws {
        switch phase {
        case "seed": try await seed()
        case "offline": try verifyOffline(distinctHosts: distinctHosts)
        case "restored": try await verifyRestored(distinctHosts: distinctHosts)
        default: throw CocoaError(.validationMissingMandatoryProperty)
        }
    }

    private func seed() async throws {
        try #require(!manager.fileExists(atPath: root.path))
        let identity = LibraryIdentity(), trackID = UUID(), selection = controller()
        try package.writeIdentity(identity)
        try manager.createDirectory(at: support, withIntermediateDirectories: true)
        let audio = package.mediaDirectoryURL.appending(path: "fixture.wav")
        try selection.commit(selection.prepareActivation(parentURL: mounted, identity: identity))
        let record = try #require(try store.load())
        let local = LocalLibraryCatalogLocation(applicationSupportDirectory: support, identity: identity)
        let container = try LibraryContainerFactory.persistentLocal(
            package: package,
            applicationSupportDirectory: support
        )
        // An existing media file without any catalog must be rejected; seed the catalog before import.
        try media.write(to: audio)
        let context = ModelContext(container)
        context.insert(TrackRecord(
            id: trackID,
            originalFilename: "fixture.wav",
            title: "Remount fixture",
            duration: 1,
            codec: "PCM",
            container: "WAV",
            sampleRate: 44100,
            channelCount: 1,
            contentHash: String(repeating: "a", count: 64),
            relativeMediaPath: "Media/fixture.wav",
            importSessionID: UUID()
        ))
        try context.save()
        let repository = LibraryRepository(modelContainer: container)
        #expect(try await repository.tracksPage().items.map(\.id) == [trackID])
        let state = try Receipt(
            processes: [pid],
            record: record,
            trackID: trackID,
            catalogID: LibraryGRDBDatabase(url: local.storeURL).identifier
        )
        try JSONEncoder().encode(state).write(to: receipt)
        try manager.moveItem(at: mounted, to: offline)
        #expect(!manager.fileExists(atPath: mounted.path))
    }

    private func verifyOffline(distinctHosts: Bool) throws {
        var state = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receipt))
        if distinctHosts {
            try #require(!state.processes.contains(pid))
        }
        let original = try Data(contentsOf: store.url)
        #expect(controller().resolveActiveLibrary(fallback: fallback) == .unavailable(previousParent: nil))
        #expect(try store.load() == state.record)
        #expect(try Data(contentsOf: store.url) == original)
        #expect(!manager.fileExists(atPath: fallback.packageURL.path))
        #expect(!manager.fileExists(atPath: mounted.path))
        let retained = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: offline))
        #expect(try retained.readIdentity() == state.record.identity)
        #expect(try Data(contentsOf: retained.mediaDirectoryURL.appending(path: "fixture.wav")) == media)
        try manager.moveItem(at: offline, to: mounted)
        state.processes.append(pid)
        try JSONEncoder().encode(state).write(to: receipt)
    }

    private func verifyRestored(distinctHosts: Bool) async throws {
        let state = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receipt))
        if distinctHosts {
            try #require(Set(state.processes + [pid]).count == 3)
        }
        let original = try Data(contentsOf: store.url)
        try #require(controller().resolveActiveLibrary(fallback: fallback) == .available(package.location))
        try #require(try package.readIdentity() == state.record.identity)
        let local = LocalLibraryCatalogLocation(
            applicationSupportDirectory: support,
            identity: state.record.identity
        )
        try #require(try LibraryGRDBDatabase.usesGRDB(at: local.storeURL))
        let container = try LibraryContainerFactory.persistentLocal(
            package: package,
            applicationSupportDirectory: support
        )
        let repository = LibraryRepository(modelContainer: container)
        #expect(try await repository.tracksPage().items.map(\.id) == [state.trackID])
        #expect(try LibraryGRDBDatabase(url: local.storeURL).identifier == state.catalogID)
        #expect(try store.load() == state.record)
        #expect(try Data(contentsOf: store.url) == original)
        #expect(try Data(contentsOf: package.mediaDirectoryURL.appending(path: "fixture.wav")) == media)
        #expect(!manager.fileExists(atPath: fallback.packageURL.path))
        if distinctHosts {
            try manager.removeItem(at: root)
        }
    }
}

@MainActor
private final class JourneySelectionStore: LibraryLocationStoring {
    let url: URL
    init(url: URL) {
        self.url = url
    }

    func load() throws -> LibraryLocationRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(LibraryLocationRecord.self, from: Data(contentsOf: url))
    }

    func save(_ record: LibraryLocationRecord?) throws {
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
    }
}

@MainActor
private struct JourneyBookmarkResolver: LibraryBookmarkResolving {
    let parent: URL
    func makeBookmark(for url: URL) throws -> Data {
        Data(url.path.utf8)
    }

    func resolve(_ data: Data) throws -> ResolvedLibraryBookmark {
        guard data == Data(parent.path.utf8),
              FileManager.default.fileExists(atPath: parent.path) else { throw CocoaError(.fileNoSuchFile) }
        return .init(parentURL: parent, isStale: false)
    }

    func startAccessing(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func stopAccessing(_: URL) {}
}
