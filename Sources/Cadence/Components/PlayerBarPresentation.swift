import Foundation

enum PlayerBarFavoriteRegion: Equatable, Sendable {
    case hidden
    case transport

    static func resolve(
        hasPlaybackItem: Bool,
        isExternal: Bool
    ) -> PlayerBarFavoriteRegion {
        hasPlaybackItem && !isExternal ? .transport : .hidden
    }
}

enum PlaybackTimePresentation {
    static func leadingText(
        mode: PlaybackTimeDisplayMode,
        currentTime: TimeInterval,
        duration: TimeInterval
    ) -> String {
        switch mode {
        case .elapsed:
            TrackPreview.timeText(max(currentTime, 0))
        case .remaining:
            "−" + TrackPreview.timeText(max(duration - currentTime, 0))
        }
    }
}

struct PlayerBarEmptyPresentation: Equatable, Sendable {
    let title: String
    let symbolName: String

    init(libraryTrackCount: Int) {
        if libraryTrackCount == 0 {
            title = "Open a music file"
            symbolName = "waveform"
        } else {
            title = "Choose a song to play"
            symbolName = "music.note"
        }
    }
}
