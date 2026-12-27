@testable import Cadence
import Foundation
import Testing

// Keeping each screenshot identity on one line makes filename, scene, viewport,
// and appearance drift reviewable as a single catalog entry.
// swiftlint:disable line_length

struct DocumentationScreenshotCatalogEntry: Codable, Equatable, Hashable, Sendable {
    let filename: String
    let scene: String
    let viewport: String
    let appearance: String
}

enum DocumentationScreenshotCatalog {
    static let appearances = ["system", "light", "dark"]
    static let viewports = ["min", "ideal", "wide"]
    static let matrixScenes = ["home", "library", "album", "now-playing", "import-review"]
    static let settingsTabs = CadenceSettingsTab.allCases.map(\.rawValue)

    static let topLevelDestinations = NavigationDestination.allCases.map(\.rawValue)

    static let entries: [DocumentationScreenshotCatalogEntry] = {
        var result: [DocumentationScreenshotCatalogEntry] = []

        for scene in matrixScenes {
            for viewport in viewports {
                for appearance in appearances {
                    result.append(
                        .init(
                            filename: "qa-\(scene)-\(viewport)-\(appearance).png",
                            scene: scene,
                            viewport: viewport,
                            appearance: appearance
                        )
                    )
                }
            }
        }

        for appearance in appearances {
            result.append(
                .init(
                    filename: "qa-empty-home-min-\(appearance).png",
                    scene: "empty-home",
                    viewport: "min",
                    appearance: appearance
                )
            )
            for tab in settingsTabs {
                result.append(
                    .init(
                        filename: "qa-settings-\(tab)-\(appearance).png",
                        scene: "settings-\(tab)",
                        viewport: "settings",
                        appearance: appearance
                    )
                )
            }
        }

        result.append(contentsOf: [
            .init(filename: "cadence-library.png", scene: "library", viewport: "min", appearance: "dark"),
            .init(filename: "cadence-now-playing.png", scene: "now-playing", viewport: "min", appearance: "dark"),
            .init(filename: "cadence-settings.png", scene: "settings-general", viewport: "settings", appearance: "dark"),
            .init(filename: "cadence-tags.png", scene: "tags", viewport: "min", appearance: "dark"),
            .init(filename: "qa-all-tracks-min-dark.png", scene: "all-tracks", viewport: "min", appearance: "dark"),
            .init(filename: "qa-all-tracks-wide-dark.png", scene: "all-tracks", viewport: "wide", appearance: "dark"),
            .init(filename: "qa-home-min-long-copy-dark.png", scene: "home-long-copy", viewport: "min", appearance: "dark"),
            .init(filename: "qa-library-collapsed-min-dark.png", scene: "library-collapsed", viewport: "min", appearance: "dark"),
            .init(filename: "qa-now-playing-collapsed-min-dark.png", scene: "now-playing-collapsed", viewport: "min", appearance: "dark"),
            .init(filename: "qa-page-playlists-empty-ideal-dark.png", scene: "page-playlists-empty", viewport: "ideal", appearance: "dark"),
            .init(filename: "qa-cadence-mode-standard-min-dark.png", scene: "cadence-mode-standard", viewport: "min", appearance: "dark"),
            .init(filename: "qa-cadence-mode-standard-min-light.png", scene: "cadence-mode-standard", viewport: "min", appearance: "light"),
            .init(filename: "qa-cadence-mode-min-dark.png", scene: "cadence-mode", viewport: "min", appearance: "dark"),
            .init(filename: "qa-cadence-mode-min-light.png", scene: "cadence-mode", viewport: "min", appearance: "light"),
            .init(filename: "qa-cadence-mode-wide-dark.png", scene: "cadence-mode", viewport: "wide", appearance: "dark"),
            .init(filename: "qa-cadence-mode-wide-light.png", scene: "cadence-mode", viewport: "wide", appearance: "light"),
            .init(filename: "qa-cadence-mode-large-dark.png", scene: "cadence-mode", viewport: "large", appearance: "dark"),
            .init(filename: "qa-cadence-mode-grayscale-min-dark.png", scene: "cadence-mode-grayscale", viewport: "min", appearance: "dark"),
            .init(filename: "qa-cadence-mode-wide-transition-mid-dark.png", scene: "cadence-mode-transition-mid", viewport: "wide", appearance: "dark"),
            .init(filename: "qa-cadence-mode-wide-transition-settled-dark.png", scene: "cadence-mode-transition-settled", viewport: "wide", appearance: "dark"),
            .init(filename: "qa-detail-artist-ideal-dark.png", scene: "detail-artist", viewport: "ideal", appearance: "dark"),
            .init(filename: "qa-now-playing-tag-entry-ideal-dark.png", scene: "now-playing-tag-entry", viewport: "ideal", appearance: "dark"),
            .init(filename: "qa-smart-collection-editor-invalid-ideal-dark.png", scene: "smart-collection-editor-invalid", viewport: "ideal", appearance: "dark"),
            .init(filename: "qa-smart-collection-editor-valid-ideal-dark.png", scene: "smart-collection-editor-valid", viewport: "ideal", appearance: "dark"),
        ])

        result.append(contentsOf: topLevelDestinations.map {
            .init(
                filename: "qa-page-\($0)-ideal-dark.png",
                scene: "page-\($0)",
                viewport: "ideal",
                appearance: "dark"
            )
        })
        return result.sorted { $0.filename < $1.filename }
    }()

    static let expectedFilenames = entries.map(\.filename)
}

/// Select the reference by the window's native density, never the candidate PNG's dimensions.
/// Geometry regressions must fail the size check rather than select another fixture.
enum DocumentationScreenshotScale: Int, CaseIterable, Sendable {
    case standard = 1
    case retina = 2

    init(backingScaleFactor: CGFloat) throws {
        switch backingScaleFactor {
        case 1: self = .standard
        case 2: self = .retina
        default: throw DocumentationScreenshotComparisonError.unsupportedDensity(backingScaleFactor)
        }
    }

    var referenceDirectory: String {
        switch self {
        case .standard: "images/native-1x"
        case .retina: "images"
        }
    }

    /// Only the system-owned traffic lights: the original 160 × 64 Retina pixels are 80 × 32 points.
    func ignoresSystemChrome(column: Int, row: Int) -> Bool {
        column >= 0 && column < 80 * rawValue && row >= 0 && row < 32 * rawValue
    }
}

enum DocumentationScreenshotResources {
    static var captureID: String? {
        ProcessInfo.processInfo.environment["CADENCE_SCREENSHOT_CAPTURE_ID"]
    }

    static func baseline(_ filename: String, scale: DocumentationScreenshotScale) throws -> URL {
        try #require(TestProjectResources.bundle.url(forResource: filename, withExtension: nil, subdirectory: scale.referenceDirectory))
    }
}

@MainActor
struct DocumentationScreenshotCatalogTests {
    @Test("The screenshot catalog names every top-level destination and has unique outputs")
    func catalogCoversEveryTopLevelDestination() {
        #expect(Set(DocumentationScreenshotCatalog.expectedFilenames).count == DocumentationScreenshotCatalog.entries.count)
        for destination in NavigationDestination.allCases {
            #expect(
                DocumentationScreenshotCatalog.expectedFilenames.contains(
                    "qa-page-\(destination.rawValue)-ideal-dark.png"
                )
            )
        }
        #expect(Set(DocumentationScreenshotCatalog.appearances) == Set(["system", "light", "dark"]))
        #expect(Set(DocumentationScreenshotCatalog.viewports) == Set(["min", "ideal", "wide"]))
    }

    @Test("The JSON screenshot manifest exactly matches the Swift catalog")
    func manifestMatchesCatalog() throws {
        let manifestURL = try #require(TestProjectResources.bundle.url(
            forResource: "documentation-screenshot-manifest", withExtension: "json"
        ))
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(
            DocumentationScreenshotManifest.self,
            from: data
        )
        #expect(manifest.files == DocumentationScreenshotCatalog.expectedFilenames)
    }
}

private struct DocumentationScreenshotManifest: Decodable {
    let files: [String]
}

// swiftlint:enable line_length
