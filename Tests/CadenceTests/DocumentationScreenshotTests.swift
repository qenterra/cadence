import AppKit
@testable import Cadence
import SwiftData
import SwiftUI
import Testing

@MainActor
struct DocumentationScreenshotTests {
    @Test("Updates screenshots use packaged production defaults without Sparkle")
    func updatesScreenshotFixtureUsesProductionDefaults() throws {
        let updates = try DocumentationUpdateSettings()
        #expect(updates.automaticallyChecksForUpdates)
        #expect(updates.automaticallyDownloadsUpdates)
        #expect(updates.allowsAutomaticUpdates)
    }

    @Test("Render every top-level application page", .appKitExclusive)
    func renderEveryTopLevelPage() async throws {
        let navigation = NavigationScreenshotPreferences()
        navigation.install()
        defer { navigation.restore() }

        let fixture = try await DocumentationScreenshotFixture.make()
        let homePreferences = HomeScreenshotPreferences(fixture: fixture)
        homePreferences.install()
        defer { homePreferences.restore() }

        for destination in NavigationDestination.allCases {
            fixture.model.requestNavigationDestination(destination)
            if destination == .importMusic {
                fixture.model.showImportPreviewStage(.review)
            }
            try await fixture.capture(
                "qa-page-\(destination.rawValue)-ideal-dark.png",
                contentSize: .ideal
            )
        }
        fixture.model.requestNavigationDestination(.smartCollections)
        await fixture.model.loadPersistedSmartCollections()
        #expect(fixture.model.requestEditSelectedSmartCollection())
        try await fixture.capture(
            "qa-smart-collection-editor-valid-ideal-dark.png",
            contentSize: .ideal
        )
        await fixture.model.loadPersistedSmartCollections()
        #expect(fixture.model.requestEditSelectedSmartCollection())
        let draftRootID = try #require(
            fixture.model.smartCollectionDraft?.rule.id
        )
        fixture.model.addSmartCollectionCondition(
            SmartCollectionRuleCondition(
                field: .tag,
                operator: .is,
                value: .tag(id: nil, scope: .exact)
            ),
            to: draftRootID
        )
        #expect(!fixture.model.smartCollectionValidation.isValid)
        try await fixture.capture(
            "qa-smart-collection-editor-invalid-ideal-dark.png",
            contentSize: .ideal
        )
        await fixture.model.loadPersistedSmartCollections()

        fixture.model.requestNavigationDestination(.playlists)
        await fixture.model.librarySession.store.selectPlaylist(
            fixture.emptyPlaylistID
        )
        try await fixture.capture(
            "qa-page-playlists-empty-ideal-dark.png",
            contentSize: .ideal
        )
        fixture.model.requestNavigationDestination(.artists)
        fixture.model.requestOpenProductionArtistContextually(
            id: fixture.artistID
        )
        try await fixture.capture(
            "qa-detail-artist-ideal-dark.png",
            contentSize: .ideal
        )
        fixture.model.presentNowPlaying()
        try await fixture.capture(
            "qa-now-playing-tag-entry-ideal-dark.png",
            contentSize: .ideal,
            showsNowPlayingTagEntry: true
        )
        try await fixture.cleanup()
    }

    @Test("Render the requested UI corrections", .appKitExclusive)
    func captureRequestedUICorrections() async throws {
        let fixture = try await DocumentationScreenshotFixture.make()
        let navigation = NavigationScreenshotPreferences()
        navigation.install()
        defer { navigation.restore() }
        fixture.model.librarySession.store.recentlyPlayedTracks = []
        fixture.model.selectedDestination = .home
        try await fixture.capture(
            "ui-corrections-home.png", contentSize: NSSize(width: 1440, height: 1100), recordsOnly: true
        )
        for appearance in [DocumentationScreenshotAppearance.dark, .light] {
            try await fixture.captureSettings(
                "ui-corrections-about-\(appearance).png", appearance: appearance, tab: .about, recordsOnly: true
            )
        }
        fixture.model.selectedDestination = .allTracks
        try await fixture.capture("ui-corrections-table.png", contentSize: .wide, recordsOnly: true)
        fixture.model.presentNowPlaying()
        fixture.model.selectedNowPlayingPanel = .queue
        try await fixture.capture("ui-corrections-queue.png", recordsOnly: true)
        try await fixture.cleanup()
    }

    @Test("Screenshot preferences cannot mutate another navigation profile")
    func navigationPreferencesAreIsolated() throws {
        let key = "navigationRail.expanded"
        let suite = "com.qenterra.cadence.testhost.navigation-check.\(UUID().uuidString)"
        let control = try #require(UserDefaults(suiteName: suite))
        defer { control.removePersistentDomain(forName: suite) }
        control.set(false, forKey: key)

        let preferences = NavigationScreenshotPreferences(isExpanded: true)
        preferences.install()
        defer { preferences.restore() }

        #expect(DocumentationScreenshotDefaults.userDefaults.bool(forKey: key))
        #expect(control.bool(forKey: key) == false)
    }

    @Test("Album capture cannot complete while album content is loading")
    func albumCaptureRequiresSemanticReadiness() async throws {
        let fixture = try await DocumentationScreenshotFixture.make()
        fixture.model.requestOpenProductionAlbumContextually(
            id: fixture.albumID
        )

        await #expect(throws: DocumentationScreenshotReadinessError.self) {
            try await fixture.waitUntilReady(
                for: .album(fixture.albumID),
                timeout: .milliseconds(50)
            )
        }
        try await fixture.cleanup()
    }

    @Test(
        "Render public screenshots from production projections",
        .appKitExclusive
    )
    func renderProductionScreenshots() async throws {
        let navigationPreferences = NavigationScreenshotPreferences()
        navigationPreferences.install()
        defer { navigationPreferences.restore() }

        let fixture = try await DocumentationScreenshotFixture.make()
        let homePreferences = HomeScreenshotPreferences(fixture: fixture)
        homePreferences.install()
        defer { homePreferences.restore() }

        fixture.model.selectedDestination = .home
        try await fixture.captureMatrix(prefix: "home")
        try await captureLongLocalizedHome()
        try await captureEmptyHome()

        fixture.model.selectedDestination = .library
        try await fixture.capture("cadence-library.png")
        try await fixture.captureMatrix(prefix: "library")

        fixture.model.selectedDestination = .allTracks
        try await fixture.capture("qa-all-tracks-min-dark.png")
        try await fixture.capture(
            "qa-all-tracks-wide-dark.png",
            contentSize: .wide
        )

        let nowPlayingFixture = try await DocumentationScreenshotFixture.make()
        nowPlayingFixture.model.presentNowPlaying()
        nowPlayingFixture.model.selectedNowPlayingPanel = .queue
        try await nowPlayingFixture.capture("cadence-now-playing.png")
        try await nowPlayingFixture.captureMatrix(prefix: "now-playing")

        let albumFixture = try await DocumentationScreenshotFixture.make()
        albumFixture.model.requestOpenProductionAlbumContextually(
            id: albumFixture.albumID
        )
        try await albumFixture.captureMatrix(prefix: "album")

        try await fixture.captureSettings("cadence-settings.png")
        try await fixture.captureSettingsMatrix()

        let importFixture = try await DocumentationScreenshotFixture.make()
        importFixture.model.selectedDestination = .importMusic
        importFixture.model.showImportPreviewStage(.review)
        try await importFixture.captureMatrix(prefix: "import-review")

        fixture.model.selectedDestination = .tags
        fixture.model.selectedProductionTagID = fixture.tagID
        try await fixture.capture("cadence-tags.png")

        try await importFixture.cleanup()
        try await albumFixture.cleanup()
        try await nowPlayingFixture.cleanup()
        try await fixture.cleanup()
    }

    @Test("Empty Home capture waits for completed library loading", .appKitExclusive)
    func captureEmptyHome() async throws {
        let fixture = try await DocumentationScreenshotFixture.makeEmpty()
        fixture.model.selectedDestination = .home
        for appearance in DocumentationScreenshotAppearance.allCases {
            try await fixture.capture(
                "qa-empty-home-min-\(appearance.slug).png",
                appearance: appearance
            )
        }
        try await fixture.cleanup()
    }

    private func captureLongLocalizedHome() async throws {
        let fixture = try await DocumentationScreenshotFixture.make()
        let preferences = HomeScreenshotPreferences(fixture: fixture)
        preferences.install()
        defer { preferences.restore() }

        fixture.installLongLocalizedHomeMetadata()
        fixture.model.selectedDestination = .home
        try await fixture.capture("qa-home-min-long-copy-dark.png")
        try await fixture.cleanup()
    }
}

@MainActor
struct CollapsedNavigationScreenshotTests {
    @Test(
        "Collapsed navigation preserves library and playback chrome",
        .appKitExclusive
    )
    func renderCollapsedNavigation() async throws {
        let navigationPreferences = NavigationScreenshotPreferences(
            isExpanded: false
        )
        navigationPreferences.install()
        defer { navigationPreferences.restore() }

        let libraryFixture = try await DocumentationScreenshotFixture.make()
        libraryFixture.model.selectedDestination = .library
        try await libraryFixture.capture(
            "qa-library-collapsed-min-dark.png"
        )

        let nowPlayingFixture = try await DocumentationScreenshotFixture.make()
        nowPlayingFixture.model.presentNowPlaying()
        try await nowPlayingFixture.capture(
            "qa-now-playing-collapsed-min-dark.png"
        )

        try await nowPlayingFixture.cleanup()
        try await libraryFixture.cleanup()
    }
}

@MainActor
struct AllTracksVisualAcceptanceTests {
    @Test(
        "All Tracks minimum viewport visual acceptance",
        .appKitExclusive
    )
    func renderMinimumViewport() async throws {
        try await render(
            "qa-all-tracks-min-dark.png",
            contentSize: .minimum
        )
    }

    @Test(
        "All Tracks wide viewport visual acceptance",
        .appKitExclusive
    )
    func renderWideViewport() async throws {
        try await render(
            "qa-all-tracks-wide-dark.png",
            contentSize: .wide
        )
    }

    private func render(
        _ filename: String,
        contentSize: NSSize
    ) async throws {
        let navigationPreferences = NavigationScreenshotPreferences()
        navigationPreferences.install()
        defer { navigationPreferences.restore() }

        let fixture = try await DocumentationScreenshotFixture.make()
        fixture.model.selectedDestination = .allTracks
        do {
            try await fixture.capture(filename, contentSize: contentSize)
        } catch {
            try? await fixture.cleanup()
            throw error
        }
        try await fixture.cleanup()
    }
}

@MainActor
struct SettingsVisualAcceptanceTests {
    @Test(
        "Settings keeps one stable strip across every tab and appearance",
        .appKitExclusive
    )
    func renderSettingsMatrix() async throws {
        #expect(
            CadenceSettingsTab.allCases == [
                .general, .playback, .library, .libraryActivity, .interface,
                .shortcuts, .updates, .advanced, .about,
            ]
        )

        let fixture = try await DocumentationScreenshotFixture.make()
        do {
            try await fixture.captureSettings("cadence-settings.png", recordsOnly: true)
            try await fixture.captureSettingsMatrix(recordsOnly: true)
        } catch {
            try? await fixture.cleanup()
            throw error
        }
        try await fixture.cleanup()
    }
}

@MainActor
struct DocumentationScreenshotComparisonTests {
    @Test("A visual mismatch produces a diff at each native density", arguments: DocumentationScreenshotScale.allCases)
    func mismatchedBaselineProducesDiff(scale: DocumentationScreenshotScale) throws {
        let baseline = try DocumentationScreenshotResources.baseline("qa-home-min-dark.png", scale: scale)
        let actual = try DocumentationScreenshotResources.baseline("qa-empty-home-min-dark.png", scale: scale)
        let diff = FileManager.default.temporaryDirectory.appending(
            path: "Cadence-Screenshot-Diff-\(UUID().uuidString).png"
        )
        defer { try? FileManager.default.removeItem(at: diff) }

        do {
            try DocumentationScreenshotComparator.assertMatch(
                actual: actual, baseline: baseline, diff: diff, scale: scale
            )
            Issue.record("Different product content passed pixel comparison")
        } catch DocumentationScreenshotComparisonError.pixelsDiffer {
            #expect(FileManager.default.fileExists(atPath: diff.path))
        }
    }

    @Test("Native screen density selects a strict reference; a wrong raster size is a failure")
    func nativeReferenceSelectionAndSize() throws {
        #expect(try DocumentationScreenshotScale(backingScaleFactor: 1) == .standard)
        #expect(try DocumentationScreenshotScale(backingScaleFactor: 2) == .retina)
        #expect(throws: DocumentationScreenshotComparisonError.self) {
            try DocumentationScreenshotScale(backingScaleFactor: 1.5)
        }
        let filename = "qa-home-min-dark.png"
        let one = try DocumentationScreenshotResources.baseline(filename, scale: .standard)
        let two = try DocumentationScreenshotResources.baseline(filename, scale: .retina)
        let diff = FileManager.default.temporaryDirectory.appending(path: "Cadence-Size-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: diff) }
        do {
            try DocumentationScreenshotComparator.assertMatch(actual: one, baseline: two, diff: diff, scale: .retina)
            Issue.record("A one-pixel-per-point capture passed against a Retina reference")
        } catch let DocumentationScreenshotComparisonError.sizeMismatch(_, actual, expected) {
            #expect(actual.width * 2 == expected.width && actual.height * 2 == expected.height)
        }
    }

    @Test("System fixtures inherit a known desktop appearance; explicit preferences stay independent")
    func fixtureWindowAppearance() {
        let system = DocumentationScreenshotAppearance.system
        #expect(system.cadenceAppearance == .system)
        #expect(system.appKitName(for: .standard) == .aqua)
        #expect(system.appKitName(for: .retina) == .darkAqua)
        for scale in DocumentationScreenshotScale.allCases {
            #expect(DocumentationScreenshotAppearance.light.appKitName(for: scale) == .aqua)
            #expect(DocumentationScreenshotAppearance.dark.appKitName(for: scale) == .darkAqua)
        }
    }

    @Test("Screenshot comparison excludes only the same AppKit controls in points at both densities",
          arguments: DocumentationScreenshotScale.allCases)
    func screenshotComparisonExcludesOnlySystemWindowControls(scale: DocumentationScreenshotScale) {
        let right = 80 * scale.rawValue, bottom = 32 * scale.rawValue
        #expect(scale.ignoresSystemChrome(column: right - 1, row: bottom - 1))
        #expect(!scale.ignoresSystemChrome(column: right, row: bottom - 1))
        #expect(!scale.ignoresSystemChrome(column: right - 1, row: bottom))
        #expect(!scale.ignoresSystemChrome(column: -1, row: 0))
    }
}
