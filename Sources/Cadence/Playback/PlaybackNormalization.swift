import Foundation

enum PlaybackNormalization {
    static func gain(
        mode: VolumeNormalizationMode,
        trackGainDecibels: Double?,
        trackPeak: Double?,
        albumGainDecibels: Double? = nil,
        albumPeak: Double? = nil
    ) -> Float {
        let (gain, peak): (Double?, Double?) = switch mode {
        case .off: (nil, nil)
        case .track: (trackGainDecibels, trackPeak)
        case .album: (albumGainDecibels, albumPeak)
        }
        guard let gain, gain.isFinite else { return 1 }

        var linearGain = pow(10, gain / 20)
        if let peak, peak.isFinite, peak > 0 {
            linearGain = min(linearGain, 1 / peak)
        }
        return Float(min(max(linearGain, 0), 4))
    }
}
