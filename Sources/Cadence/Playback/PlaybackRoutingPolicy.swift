import Foundation

struct PlaybackRoutingRequest: Sendable {
    let track: PlaybackTrack
    let route: AudioRouteSnapshot
}

enum PlaybackRoutingPolicy {
    /// Native routing is mandatory when the system owns transport or spatial
    /// rendering. PCM is selected only for channel layouts and containers the
    /// AVAudioEngine backend can represent without inventing capabilities.
    static func backend(
        for request: PlaybackRoutingRequest
    ) -> PlaybackBackendKind {
        if request.route.transport == .airPlay {
            return .native
        }

        switch request.track.spatialFormat {
        case .dolbyAtmos, .multichannel:
            return .native
        case .unknown, .stereo:
            break
        }

        return supportsPCM(request.track) ? .pcm : .native
    }

    static func supportsPCM(_ track: PlaybackTrack) -> Bool {
        guard track.channelCount == 1 || track.channelCount == 2 else {
            return false
        }
        return isAppleCompressedAudio(track) || [
            "aif",
            "aiff",
            "alac",
            "flac",
            "lpcm",
            "opus",
            "pcm",
            "vorbis",
            "wav",
            "wavpack",
        ].contains(track.codec.lowercased())
            || [
                "aif",
                "aiff",
                "flac",
                "oga",
                "ogg",
                "opus",
                "wav",
                "wv",
            ].contains(track.container.lowercased())
    }

    static func isAppleCompressedAudio(_ track: PlaybackTrack) -> Bool {
        [".mp3", "mp3", "aac", "aach", "aacl", "aace", "aacp"].contains(track.codec.lowercased())
            || ["aac", "mp3"].contains(track.container.lowercased())
    }
}
