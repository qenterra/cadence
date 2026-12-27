import AppKit
@testable import Cadence
import Foundation
import SwiftData
import SwiftUI
import Testing

// The screenshot harness is intentionally one stateful fixture: splitting its
// setup stages would make window lifetime and deterministic seed ownership vague.
// swiftlint:disable type_body_length function_body_length
import UniformTypeIdentifiers

@MainActor
final class DocumentationScreenshotFixture {
    let model: CadenceAppModel
    let albumID: UUID
    let artistID: UUID
    let tagID: UUID
    let emptyPlaylistID: UUID
    let readinessTracker: DocumentationScreenshotReadinessTracker
    private let temporaryMusicDirectory: URL

    init(
        model: CadenceAppModel,
        albumID: UUID,
        artistID: UUID,
        tagID: UUID,
        emptyPlaylistID: UUID,
        readinessTracker: DocumentationScreenshotReadinessTracker,
        temporaryMusicDirectory: URL
    ) {
        self.model = model
        self.albumID = albumID
        self.artistID = artistID
        self.tagID = tagID
        self.emptyPlaylistID = emptyPlaylistID
        self.readinessTracker = readinessTracker
        self.temporaryMusicDirectory = temporaryMusicDirectory
    }

    static func make() async throws -> DocumentationScreenshotFixture {
        let container = try LibraryContainerFactory.inMemory()
        let seeded = try await seed(container)
        let repository = LibraryRepository(modelContainer: container)
        let library = try await DocumentationScreenshotLibrary.make(
            repository: repository
        )
        let session = library.session
        let readinessTracker = DocumentationScreenshotReadinessTracker()
        session.store.catalogLookupClient = trackedCatalogClient(
            repository: repository,
            readinessTracker: readinessTracker
        )

        let resolved = seeded.tracks.map {
            ResolvedPlaybackTrack(
                track: LibraryProjectionFactory.playback($0),
                mediaURL: URL(filePath: "/tmp/\($0.id).flac")
            )
        }
        let coordinator = makePlaybackCoordinator(
            resolver: PlaybackTestResolver(tracks: resolved),
            backends: [PlaybackTestBackend(kind: .pcm)]
        )
        let model = CadenceAppModel(
            runtimeEnvironment: .preview(
                CadencePreviewFixture(
                    smartCollections: DocumentationScreenshotFixture.smartCollections,
                    importCandidates: .mockImportCandidates
                )
            ),
            importRuntimeAvailability: .preview,
            librarySession: session,
            playbackCoordinator: coordinator
        )
        let trackIDs = resolved.map(\.track.id)
        await coordinator.startQueue(
            source: .album(seeded.albumID),
            trackIDs: trackIDs,
            startingAt: session.store.recentlyPlayedTracks.first?.id
        )
        coordinator.receive(.time(89), from: .pcm)
        coordinator.pause()

        return DocumentationScreenshotFixture(
            model: model,
            albumID: seeded.albumID,
            artistID: seeded.artistID,
            tagID: seeded.tagID,
            emptyPlaylistID: seeded.emptyPlaylistID,
            readinessTracker: readinessTracker,
            temporaryMusicDirectory: library.temporaryMusicDirectory
        )
    }

    static func makeEmpty() async throws -> DocumentationScreenshotFixture {
        let container = try LibraryContainerFactory.inMemory()
        let repository = LibraryRepository(modelContainer: container)
        let library = try await DocumentationScreenshotLibrary.make(
            repository: repository
        )
        let session = library.session
        let readinessTracker = DocumentationScreenshotReadinessTracker()
        let model = CadenceAppModel(
            runtimeEnvironment: .preview(CadencePreviewFixture()),
            importRuntimeAvailability: .preview,
            librarySession: session,
            playbackCoordinator: makePlaybackCoordinator(
                resolver: PlaybackTestResolver(tracks: []),
                backends: [PlaybackTestBackend(kind: .pcm)]
            )
        )
        return DocumentationScreenshotFixture(
            model: model,
            albumID: UUID(),
            artistID: UUID(),
            tagID: UUID(),
            emptyPlaylistID: UUID(),
            readinessTracker: readinessTracker,
            temporaryMusicDirectory: library.temporaryMusicDirectory
        )
    }

    func capture(
        _ filename: String,
        contentSize: NSSize = .minimum,
        appearance: DocumentationScreenshotAppearance = .dark,
        rhythmPulseVisualQAState: RhythmPulseVisualQAState? = nil,
        showsNowPlayingTagEntry: Bool = false,
        recordsOnly: Bool = false
    ) async throws {
        let cadenceModeSession = CadenceModeSession(automatesTiming: false)
        if let rhythmPulseVisualQAState {
            cadenceModeSession.pulseStore.prepare(
                visualQAState: rhythmPulseVisualQAState
            )
        }
        try await capture(
            filename,
            rootView: CadenceRootView(
                model: model,
                cadenceModeSession: cadenceModeSession
            ),
            contentSize: contentSize,
            appearance: appearance,
            scene: showsNowPlayingTagEntry ? .nowPlayingTagEntry : inferredScene,
            rhythmPulseVisualQAState: rhythmPulseVisualQAState,
            showsNowPlayingTagEntry: showsNowPlayingTagEntry,
            recordsOnly: recordsOnly
        )
    }

    func captureSettings(
        _ filename: String,
        contentSize: NSSize = .settings,
        appearance: DocumentationScreenshotAppearance = .dark,
        tab: CadenceSettingsTab = .general,
        recordsOnly: Bool = false
    ) async throws {
        let updateSettings = try DocumentationUpdateSettings()
        try await capture(
            filename,
            rootView: CadenceSettingsWindow(
                model: model,
                updateController: updateSettings,
                defaultAudioApplication: DefaultAudioApplicationController(
                    workspace: DocumentationDefaultAudioWorkspace()
                ),
                selection: tab
            ),
            contentSize: contentSize,
            appearance: appearance,
            scene: .settings(tab),
            recordsOnly: recordsOnly
        )
    }

    func waitUntilReady(
        for scene: DocumentationScreenshotScene,
        timeout: Duration = .seconds(10)
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !isReady(for: scene) {
            guard clock.now < deadline else {
                throw DocumentationScreenshotReadinessError.timedOut(
                    scene,
                    diagnostic: readinessDiagnostic(for: scene)
                )
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func capture(
        _ filename: String,
        rootView: some View,
        contentSize: NSSize,
        appearance: DocumentationScreenshotAppearance,
        scene: DocumentationScreenshotScene,
        rhythmPulseVisualQAState: RhythmPulseVisualQAState? = nil,
        showsNowPlayingTagEntry: Bool = false,
        recordsOnly: Bool = false
    ) async throws {
        let defaults = DocumentationScreenshotDefaults.userDefaults
        let previousAppearance = defaults.object(forKey: "appearance")
        defaults.set(appearance.cadenceAppearance.rawValue, forKey: "appearance")
        defer {
            if let previousAppearance {
                defaults.set(previousAppearance, forKey: "appearance")
            } else {
                defaults.removeObject(forKey: "appearance")
            }
        }

        readinessTracker.prepareForCapture(scene)
        let rootView = preparedRootView(
            rootView,
            contentSize: contentSize,
            appearance: appearance.cadenceAppearance,
            rhythmPulseVisualQAState: rhythmPulseVisualQAState,
            showsNowPlayingTagEntry: showsNowPlayingTagEntry
        )

        let hostingView = NSHostingView(rootView: rootView)
        let window = try captureWindow(
            contentSize: contentSize,
            appearance: appearance,
            contentView: hostingView
        )
        defer { window.close() }
        let capturedAppearance = window.appearance

        // Mount the SwiftUI tree before waiting for view-owned async tasks.
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        try await waitUntilReady(for: scene)
        // SwiftUI can publish the final data state one run-loop turn before
        // AppKit finishes configuring every visible reused table cell. Give
        // the native bridge a short, bounded settle window so screenshots do
        // not mix current headers with stale per-row column geometry.
        try await Task.sleep(for: .milliseconds(100))
        // The hosted Cadence app can apply its own global appearance while a
        // screenshot window is mounting. Restore the capture-owned override
        // immediately before rasterization so the frame cannot record a
        // half-transitioned mix of AppKit and SwiftUI appearances.
        if NSApp.isActive {
            NSApp.deactivate()
            await Task.yield()
        }
        window.appearance = capturedAppearance
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        await Task.yield()
        let data = if rhythmPulseVisualQAState == nil {
            try pngData(for: window)
        } else {
            try await settledPNGData(
                for: window,
                hostingView: hostingView
            )
        }
        if recordsOnly {
            Attachment.record([UInt8](data), named: filename)
        } else {
            try Self.storeScreenshot(
                data,
                filename: filename,
                scale: DocumentationScreenshotScale(backingScaleFactor: window.backingScaleFactor)
            )
        }
    }

    private func captureWindow(
        contentSize: NSSize,
        appearance: DocumentationScreenshotAppearance,
        contentView: NSView
    ) throws -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "Cadence"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        window.ignoresMouseEvents = true
        let scale = try DocumentationScreenshotScale(backingScaleFactor: window.backingScaleFactor)
        window.appearance = NSAppearance(named: appearance.appKitName(for: scale))
        window.contentView = contentView
        window.contentMinSize = contentSize
        window.contentMaxSize = contentSize
        window.setContentSize(contentSize)
        window.orderFront(nil)
        return window
    }

    private func preparedRootView(
        _ rootView: some View,
        contentSize: NSSize,
        appearance: CadenceAppearance,
        rhythmPulseVisualQAState: RhythmPulseVisualQAState?,
        showsNowPlayingTagEntry: Bool = false
    ) -> some View {
        rootView
            .frame(width: contentSize.width, height: contentSize.height)
            .designSystem(
                CadenceDesignSystemEnvironment.configuration(for: appearance)
            )
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
            .environment(
                \.rhythmPulseVisualQAState,
                rhythmPulseVisualQAState
            )
            .environment(
                \.cadenceModeVisualQABackgroundReduceMotionOverride,
                rhythmPulseVisualQAState == nil ? nil : true
            )
            .environment(
                \.albumDetailReadinessObserver,
                AlbumDetailReadinessObserver(
                    notify: readinessTracker.didRenderAlbum
                )
            )
            .environment(
                \.artistDetailReadinessObserver,
                ArtistDetailReadinessObserver(
                    notify: readinessTracker.didRenderArtist
                )
            )
            .environment(
                \.nowPlayingReadinessObserver,
                NowPlayingReadinessObserver(
                    notify: readinessTracker.didRenderNowPlaying
                )
            )
            .environment(
                \.visualRegressionUsesStableSystemControls,
                true
            )
            .environment(
                \.visualRegressionFreezesHighlights,
                true
            )
            .environment(
                \.visualRegressionShowsNowPlayingTagEntry,
                showsNowPlayingTagEntry
            )
            .environment(
                \.visualRegressionPreservesFixtureState,
                true
            )
            .environment(
                \.visualRegressionFreezesAnimatedContent,
                true
            )
            .environment(\.controlActiveState, .key)
            .defaultAppStorage(
                DocumentationScreenshotDefaults.userDefaults
            )
            .environment(\.visualRegressionHidesPreviewChrome, true)
            .tint(CadenceTheme.primaryAccent)
    }

    private func pngData(
        for window: NSWindow
    ) throws -> Data {
        guard
            let frameView = window.contentView?.superview,
            let representation = frameView.bitmapImageRepForCachingDisplay(
                in: frameView.bounds
            )
        else {
            throw DocumentationScreenshotError.captureUnavailable
        }
        frameView.cacheDisplay(in: frameView.bounds, to: representation)
        guard let data = representation.representation(
            using: .png,
            properties: [:]
        ) else {
            throw DocumentationScreenshotError.encodingFailed
        }
        return data
    }

    private func settledPNGData(
        for window: NSWindow,
        hostingView: NSView
    ) async throws -> Data {
        var previous = try pngData(for: window)
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(50))
            hostingView.layoutSubtreeIfNeeded()
            hostingView.displayIfNeeded()
            let current = try pngData(for: window)
            if current == previous {
                return current
            }
            previous = current
        }
        return previous
    }
}

// swiftlint:enable type_body_length function_body_length

@MainActor
final class DocumentationUpdateSettings: CadenceUpdateSettings {
    var automaticallyChecksForUpdates: Bool
    var automaticallyDownloadsUpdates: Bool
    let allowsAutomaticUpdates: Bool

    init() throws {
        // Read only the metadata copied into this test bundle, not Sparkle or user defaults.
        let source = try TestProjectResources.root().appending(
            path: "Sources/Cadence/Resources/Info.plist"
        )
        let data = try Data(contentsOf: source)
        let settings = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let checks = try #require(settings["SUEnableAutomaticChecks"] as? Bool)
        let downloads = try #require(settings["SUAutomaticallyUpdate"] as? Bool)
        let allows = settings["SUAllowsAutomaticUpdates"] as? Bool ?? checks
        automaticallyChecksForUpdates = checks
        automaticallyDownloadsUpdates = allows && downloads
        allowsAutomaticUpdates = allows
    }

    func checkForUpdates() {}

    func updateChannelPreferenceDidChange() {}
}

@MainActor
private final class DocumentationDefaultAudioWorkspace:
    DefaultAudioApplicationWorkspace {
    func defaultApplicationURL(for _: UTType) -> URL? {
        nil
    }

    func setDefaultApplication(
        at _: URL,
        for _: UTType
    ) async throws {}
}

extension DocumentationScreenshotFixture {
    /// Tears down storage in dependency order before removing the package.
    func cleanup() async throws {
        try await model.librarySession.store.detach()
        try FileManager.default.removeItem(at: temporaryMusicDirectory)
    }
}

private struct DocumentationScreenshotLibrary {
    let session: LibrarySession
    let temporaryMusicDirectory: URL

    @MainActor
    static func make(
        repository: LibraryRepository
    ) async throws -> DocumentationScreenshotLibrary {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "Cadence-Screenshot-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let location = ManagedLibraryLocation(musicDirectory: directory)
        let package = ManagedLibraryPackage(location: location)
        try package.bootstrapForConfirmedImport()

        let session = LibrarySession.preview()
        // Screenshot fixtures exercise production lyrics without exposing a
        // real library location to startup repair tasks in CadenceRootView.
        try await session.activate(repository: repository, package: package)
        return DocumentationScreenshotLibrary(
            session: session,
            temporaryMusicDirectory: directory
        )
    }
}

@MainActor
enum DocumentationScreenshotAppearance: CaseIterable {
    case system
    case dark
    case light

    /// Only the fixture window models these reference desktops. Cadence still
    /// receives .system and explicit Light/Dark are tested at both scales.
    func appKitName(for scale: DocumentationScreenshotScale) -> NSAppearance.Name {
        switch self {
        case .system: scale == .standard ? .aqua : .darkAqua
        case .dark: .darkAqua
        case .light: .aqua
        }
    }

    var cadenceAppearance: CadenceAppearance {
        switch self {
        case .system: .system
        case .dark: .dark
        case .light: .light
        }
    }

    var slug: String {
        switch self {
        case .system: "system"
        case .dark: "dark"
        case .light: "light"
        }
    }
}

enum DocumentationScreenshotViewport: CaseIterable {
    case minimum
    case ideal
    case wide

    var size: NSSize {
        switch self {
        case .minimum: .minimum
        case .ideal: .ideal
        case .wide: .wide
        }
    }

    var slug: String {
        switch self {
        case .minimum: "min"
        case .ideal: "ideal"
        case .wide: "wide"
        }
    }
}

extension NSSize {
    static let minimum = NSSize(width: 1080, height: 844)
    static let ideal = NSSize(width: 1512, height: 982)
    static let wide = NSSize(width: 1440, height: 868)
    static let large = NSSize(width: 2200, height: 1300)
    static let settings = NSSize(width: 840, height: 680)
}
