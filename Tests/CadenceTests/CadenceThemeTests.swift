@testable import Cadence
import Foundation
import QenTerraDesignTokens
import Testing

struct CadenceThemeTests {
    @Test("Cadence compatibility aliases resolve shared semantic tokens")
    func sharedTokenContract() {
        #expect(CadenceTheme.radiusControl == GeneratedTokens.Radius.control)
        #expect(
            CadenceTheme.motionPress
                == GeneratedTokens.Motion.feedbackPress.seconds
        )
        #expect(CadenceTheme.surfaceContent == GeneratedTokens.Color.surfaceContent)
        #expect(CadenceTheme.fillSelected == GeneratedTokens.Color.fillSelected)
    }

    @Test("Primary and secondary text stay readable on the content surface")
    func contentTextContrast() throws {
        let appearances = [
            ("light", CadenceTheme.surfaceContent.light),
            ("dark", CadenceTheme.surfaceContent.dark),
        ]
        for (appearance, surfaceSource) in appearances {
            let surface = try RGBColor(source: surfaceSource)
            for token in [CadenceTheme.textPrimary, CadenceTheme.textSecondary] {
                let source = appearance == "light"
                    ? token.light
                    : token.dark
                let foreground = try RGBColor(
                    source: source
                )
                #expect(
                    foreground.contrastRatio(against: surface) >= 4.5,
                    "Text must stay readable in \(appearance)"
                )
            }
        }
    }

    @Test("The player bar gives neutral guidance without duplicating import")
    func emptyPlayerPresentation() {
        let empty = PlayerBarEmptyPresentation(libraryTrackCount: 0)
        let populated = PlayerBarEmptyPresentation(libraryTrackCount: 12)

        #expect(empty.title == "Open a music file")
        #expect(empty.symbolName == "waveform")
        #expect(populated.title == "Choose a song to play")
        #expect(populated.symbolName == "music.note")
    }
}

private struct RGBColor {
    let red: Double
    let green: Double
    let blue: Double

    init(source: String) throws {
        guard source.hasPrefix("#"), source.count == 7,
              let value = UInt64(source.dropFirst(), radix: 16)
        else {
            throw RGBColorError.unsupported(source)
        }
        red = Double((value >> 16) & 0xFF) / 255
        green = Double((value >> 8) & 0xFF) / 255
        blue = Double(value & 0xFF) / 255
    }

    func contrastRatio(against other: Self) -> Double {
        let lighter = max(relativeLuminance, other.relativeLuminance)
        let darker = min(relativeLuminance, other.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    private var relativeLuminance: Double {
        0.2126 * linearized(red)
            + 0.7152 * linearized(green)
            + 0.0722 * linearized(blue)
    }

    private func linearized(_ channel: Double) -> Double {
        channel <= 0.04045
            ? channel / 12.92
            : pow((channel + 0.055) / 1.055, 2.4)
    }
}

private enum RGBColorError: Error {
    case unsupported(String)
}
