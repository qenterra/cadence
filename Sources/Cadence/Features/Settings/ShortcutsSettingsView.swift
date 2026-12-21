import QenTerraComponents
import SwiftUI

struct ShortcutReference: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let keys: [ShortcutKey]
}

enum ShortcutKey: String, Identifiable, Equatable, Sendable {
    case command
    case shift
    case space
    case leftArrow
    case rightArrow
    case upArrow
    case downArrow
    case `return`
    case delete
    case click
    // Physical key labels intentionally match the product-facing glyphs.
    // swiftlint:disable:next identifier_name
    case z
    // swiftlint:disable:next identifier_name
    case x

    var id: String {
        rawValue
    }

    var glyph: String {
        switch self {
        case .command: "⌘"
        case .shift: "⇧"
        case .space: String(localized: "Space")
        case .leftArrow: "←"
        case .rightArrow: "→"
        case .upArrow: "↑"
        case .downArrow: "↓"
        case .return: "↩"
        case .delete: "⌫"
        case .click: String(localized: "Click")
        case .z: "Z"
        case .x: "X"
        }
    }

    var symbolName: String? {
        switch self {
        case .space: "space"
        case .leftArrow: "arrow.left"
        case .rightArrow: "arrow.right"
        case .upArrow: "arrow.up"
        case .downArrow: "arrow.down"
        case .return: "return"
        case .delete: "delete.left"
        case .click: "cursorarrow.click"
        case .command, .shift, .z, .x: nil
        }
    }
}

enum ShortcutCatalog {
    static let entries = [
        ShortcutReference(
            id: "play-pause",
            title: String(localized: "Play or Pause"),
            keys: [.space]
        ),
        ShortcutReference(
            id: "cadence-mode",
            title: String(localized: "Cadence Mode"),
            keys: [.z, .x]
        ),
        ShortcutReference(
            id: "previous",
            title: String(localized: "Previous Track"),
            keys: [.command, .leftArrow]
        ),
        ShortcutReference(
            id: "next",
            title: String(localized: "Next Track"),
            keys: [.command, .rightArrow]
        ),
        ShortcutReference(
            id: "volume-up",
            title: String(localized: "Volume Up"),
            keys: [.command, .upArrow]
        ),
        ShortcutReference(
            id: "volume-down",
            title: String(localized: "Volume Down"),
            keys: [.command, .downArrow]
        ),
        ShortcutReference(
            id: "play-selection",
            title: String(localized: "Play Selected Track"),
            keys: [.return]
        ),
        ShortcutReference(
            id: "range-selection",
            title: String(localized: "Extend Selection"),
            keys: [.shift, .click]
        ),
        ShortcutReference(
            id: "toggle-selection",
            title: String(localized: "Toggle Selection"),
            keys: [.command, .click]
        ),
        ShortcutReference(
            id: "remove-selection",
            title: String(localized: "Remove Selected Tracks"),
            keys: [.delete]
        ),
    ]
}

struct ShortcutsSettingsView: View {
    var body: some View {
        SettingsCard(
            title: "Keyboard shortcuts",
            symbol: "keyboard"
        ) {
            VStack(spacing: 0) {
                ForEach(ShortcutCatalog.entries) { shortcut in
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(shortcut.title)
                        Spacer(minLength: 16)
                        ShortcutKeyGlyphs(keys: shortcut.keys)
                    }
                    .padding(.vertical, 9)

                    if shortcut.id != ShortcutCatalog.entries.last?.id {
                        DesignSeparator()
                    }
                }
            }
            .accessibilityElement(children: .contain)

            Text(
                "These shortcuts pause while you type or use a menu, sheet, or editor."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct ShortcutKeyGlyphs: View {
    let keys: [ShortcutKey]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(keys) { key in
                Keycap(
                    key.glyph,
                    symbolName: key.symbolName,
                    presentation: .cadence
                )
            }
        }
    }
}
