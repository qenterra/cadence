@testable import Cadence
import Foundation
import Testing

@MainActor
struct CadenceStartupTests {
    @Test("Startup navigation restores only stable destinations")
    func startupNavigationPolicy() {
        #expect(
            StartupNavigationPolicy.resolve(
                startupPage: .home,
                lastDestinationRawValue: NavigationDestination.albums.rawValue
            ) == .home
        )
        #expect(
            StartupNavigationPolicy.resolve(
                startupPage: .tracks,
                lastDestinationRawValue: NavigationDestination.albums.rawValue
            ) == .allTracks
        )
        #expect(
            StartupNavigationPolicy.resolve(
                startupPage: .lastOpened,
                lastDestinationRawValue: NavigationDestination.albums.rawValue
            ) == .albums
        )
        #expect(
            StartupNavigationPolicy.resolve(
                startupPage: .lastOpened,
                lastDestinationRawValue: NavigationDestination.trash.rawValue
            ) == .home
        )
        #expect(StartupNavigationPolicy.shouldPersist(.playlists))
        #expect(!StartupNavigationPolicy.shouldPersist(.importMusic))
        #expect(!StartupNavigationPolicy.shouldPersist(.trash))
        #expect(
            StartupNavigationPolicy.shouldApply(
                currentDestination: .home,
                isPlaybackWorkspacePresented: false
            )
        )
        #expect(
            !StartupNavigationPolicy.shouldApply(
                currentDestination: .library,
                isPlaybackWorkspacePresented: false
            )
        )
        #expect(
            !StartupNavigationPolicy.shouldApply(
                currentDestination: .home,
                isPlaybackWorkspacePresented: true
            )
        )
    }

    @Test("Launch makes the track list ready while the lyrics index is still updating")
    func initialScreenDoesNotWaitForLyricIndex() async throws {
        let fixture = try LibraryEpochFixture(title: "Visible Track")
        let indexer = LaunchLyricsIndexProbe()
        let store = LibraryStore()
        try await store.attach(repository: fixture.repository, lyricsSearchIndexer: indexer)
        await store.loadLibraryForLaunch(destination: .allTracks)
        #expect(store.hasPublishedInitialCatalog)
        #expect(store.availability == .ready)
        #expect(store.tracks.map(\.title) == ["Visible Track"])

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while await !(indexer.started), clock.now < deadline {
            await Task.yield()
        }
        #expect(await indexer.started)
        #expect(store.availability == .ready)
        await indexer.release()
        try await store.detach()
    }

    @Test("Empty startup does not report unavailable persistent features")
    func emptyStartupIsQuiet() async throws {
        let musicDirectory = FileManager.default.temporaryDirectory.appending(
            path: "CadenceStartupTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: musicDirectory,
            withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: musicDirectory)
        }
        let session = LibrarySession.startup(
            location: ManagedLibraryLocation(
                musicDirectory: musicDirectory
            )
        )
        let model = CadenceAppModel.production(
            librarySession: session
        )

        await model.loadInitialPersistentFeatures()

        #expect(session.availability == .empty)
        #expect(session.store.operationFailure == nil)
        #expect(session.store.playlistListState == .idle)
    }
}

private actor LaunchLyricsIndexProbe: LyricsSearchIndexing {
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var started = false

    func synchronize() async throws {
        started = true
        guard !released else { return }
        await withCheckedContinuation { gate = $0 }
    }

    func release() {
        released = true
        gate?.resume()
        gate = nil
    }

    func synchronize(trackIDs _: Set<UUID>) async throws {}
    func search(query _: String, limit _: Int) async throws -> [LyricsSearchMatch] {
        []
    }

    func close() async throws {}
}
