@testable import Cadence
import Foundation
import Testing

struct ProductLanguageTests {
    @Test("Now Playing summarizes audio quality before revealing diagnostics")
    func audioQualityProgressiveDisclosure() {
        let path = AudioPathSnapshot(
            codec: "flac",
            container: "flac",
            sourceBitDepth: 24,
            sourceSampleRate: 96000,
            sourceChannelCount: 2,
            sourceSpatialFormat: .stereo,
            backend: .pcm,
            rendererSampleRate: 96000,
            rendererChannelCount: 2,
            outputRoute: AudioRouteSnapshot(
                name: "MacBook Pro Speakers",
                transport: .builtIn
            ),
            nextTransitionIsGapless: true
        )

        let presentation = AudioQualityPresentation(path: path)

        #expect(presentation.badge == "FLAC · 24-bit · 96 kHz")
        #expect(presentation.details.map(\.label) == [
            "Format",
            "Channels",
            "Renderer",
            "Output",
            "Source",
            "Next Track",
        ])
        #expect(presentation.details[0].value == "FLAC · 24-bit · 96 kHz")
        #expect(presentation.details[2].value == "Cadence PCM · 96 kHz · Stereo")
        #expect(presentation.details.last?.value == "Gapless")
    }

    @Test("Track is the only catalog noun")
    func catalogTerminology() {
        #expect(FavoriteCatalogSection.songs.title == "Tracks")
        #expect(TrackTableSortField.song.title == "Track")
    }

    @Test("The legacy .library name never appears in product flows")
    func legacyPackageNameIsAbsentFromProductFlows() throws {
        let projectRoot = try TestProjectResources.root()
        let productFlowFiles = [
            "Sources/Cadence/Features/ImportMusic",
            "Sources/Cadence/Features/SmartCollections",
        ]
        var violations: [String] = []

        for relativePath in productFlowFiles {
            let root = projectRoot.appending(path: relativePath)
            for file in try SourcePolicyFixture.swiftFiles(in: root) {
                let source = try String(contentsOf: file, encoding: .utf8)
                if source.contains("Cadence.library") {
                    violations.append(file.lastPathComponent)
                }
            }
        }

        #expect(violations.isEmpty)
    }

    @Test("Visible error titles use one conversational grammar")
    func errorTitleGrammar() throws {
        let roots = [
            "Sources/Cadence/Components",
            "Sources/Cadence/Features",
        ]
        var violations: [String] = []

        for relativePath in roots {
            let root = try TestProjectResources.root().appending(path: relativePath)
            for file in try SourcePolicyFixture.swiftFiles(in: root) {
                let source = try String(contentsOf: file, encoding: .utf8)
                if source.contains(" Could Not ")
                    || source.contains(" Failed\"") {
                    violations.append(file.lastPathComponent)
                }
            }
        }

        #expect(violations.isEmpty)
    }

    @Test("Error messages state the event, preserved state, and recovery")
    func errorMessageOrder() {
        let message = ProductErrorMessage(
            detail: "The source could not be read.",
            preservedState: "Nothing was imported.",
            recoveryAction: "Choose another folder or try again."
        )

        #expect(
            message.text == "The source could not be read.\n\n"
                + "Nothing was imported. Choose another folder or try again."
        )
    }

    @Test("Every localization key has a reviewed Russian value")
    func russianLocalizationParity() throws {
        let catalogURL = try TestProjectResources.root().appending(
            path: "Sources/Cadence/Resources/Localizable.xcstrings"
        )
        let data = try Data(contentsOf: catalogURL)
        let root = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let strings = try #require(root["strings"] as? [String: Any])
        var missing: [String] = []
        var placeholderMismatches: [String] = []

        for (key, rawEntry) in strings where !key.isEmpty {
            guard
                let entry = rawEntry as? [String: Any],
                let localizations = entry["localizations"] as? [String: Any],
                let russian = localizations["ru"] as? [String: Any],
                let values = Self.reviewedRussianValues(russian)
            else {
                missing.append(key)
                continue
            }

            if values.contains(where: { Self.placeholders(in: key) != Self.placeholders(in: $0) }) {
                placeholderMismatches.append(key)
            }
        }

        #expect(missing.isEmpty)
        #expect(placeholderMismatches.isEmpty)
    }

    @Test("Search and shortcut labels resolve in the bundled Russian localization")
    func russianSearchAndShortcutLabels() throws {
        let russianURL = try #require(Bundle.main.url(forResource: "ru", withExtension: "lproj"))
        let russian = try #require(Bundle(url: russianURL))

        let prompt = russian.localizedString(forKey: "Search Library", value: nil, table: nil)
        #expect(prompt == "Поиск по медиатеке")

        let resultTemplate = russian.localizedString(forKey: "Results for “%@”", value: nil, table: nil)
        let query = "Autechre / Живой сет"
        #expect(String(format: resultTemplate, query) == "Результаты для «\(query)»")
        let countTemplate = russian.localizedString(forKey: "Showing %@+", value: nil, table: nil)
        #expect(String(format: countTemplate, "30") == "Показано: 30+")

        for key in ["Play Selected Track", "Extend Selection", "Toggle Selection", "Remove Selected Tracks"] {
            #expect(russian.localizedString(forKey: key, value: nil, table: nil) != key)
        }
        #expect(ShortcutKey.z.glyph == "Z")
        #expect(ShortcutKey.x.glyph == "X")
    }

    @Test("Playback and appearance settings copy is available in the bundled Russian localization")
    func russianSettingsCopy() throws {
        let russianURL = try #require(Bundle.main.url(forResource: "ru", withExtension: "lproj"))
        let russian = try #require(Bundle(url: russianURL))
        let help = """
        Card size controls album and artist artwork throughout Cadence, \
        including Home. Recently Played has its own size. Text size \
        changes interface labels, headings, menus, and track-list text—not artwork.
        """
        #expect(russian.localizedString(forKey: "Playback behavior", value: nil, table: nil)
            == "Управление воспроизведением")
        #expect(russian.localizedString(forKey: help, value: nil, table: nil)
            .hasPrefix("Размер карточек меняет обложки альбомов"))
    }

    @Test("The app bundle localizes the player and Playback menu transport states")
    func russianTransportLabels() throws {
        let url = try #require(Bundle.main.url(forResource: "ru", withExtension: "lproj"))
        let russian = try #require(Bundle(url: url))
        let commands = [
            "Repeat": "Повтор", "Repeat Off": "Повтор выключен", "Repeat All": "Повторять всё",
            "Repeat One": "Повторять трек", "Play": "Воспроизвести", "Pause": "Пауза",
        ]
        for (key, value) in commands {
            #expect(russian.localizedString(forKey: key, value: nil, table: nil) == value)
        }
    }

    private static func reviewedRussianValues(_ entry: [String: Any]) -> [String]? {
        if let variants = entry["variations"] as? [String: Any],
           let plural = variants["plural"] as? [String: [String: Any]] {
            let forms = ["one", "few", "many", "other"]
            guard Set(plural.keys) == Set(forms) else { return nil }
            let values = forms.compactMap { plural[$0].flatMap(reviewedString) }
            return values.count == forms.count ? values : nil
        }
        return reviewedString(entry).map { [$0] }
    }

    private static func reviewedString(_ entry: [String: Any]) -> String? {
        guard let unit = entry["stringUnit"] as? [String: Any],
              unit["state"] as? String == "translated",
              let value = unit["value"] as? String, !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func placeholders(in value: String) -> [String] {
        let expression = try? NSRegularExpression(
            pattern: #"%(?:\d+\$)?(?:@|lld)"#
        )
        let range = NSRange(value.startIndex..., in: value)
        return expression?.matches(in: value, range: range).compactMap { match in
            guard let swiftRange = Range(match.range, in: value) else {
                return nil
            }
            return String(value[swiftRange])
                .replacingOccurrences(
                    of: #"%\d+\$"#,
                    with: "%",
                    options: .regularExpression
                )
        }.sorted() ?? []
    }
}

/// Keep source-policy tests fail-closed: unreadable descendants must not turn a
/// partial or empty enumeration into a passing audit.
enum SourcePolicyFixture {
    static func swiftFiles(in root: URL) throws -> [URL] {
        var directories = [root]
        var files: [URL] = []
        while let directory = directories.popLast() {
            let entries = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey]
            )
            for entry in entries {
                if try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    directories.append(entry)
                } else if entry.pathExtension == "swift" {
                    files.append(entry)
                }
            }
        }
        try #require(!files.isEmpty, Comment(rawValue: "No Swift sources in " + root.path))
        return files
    }
}
