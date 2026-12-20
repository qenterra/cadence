import AVFAudio
import Foundation

enum PCMGainAutomation {
    static let silenceDecibels: Float = -96

    static func decibels(for scalar: Float) -> Float {
        let scalar = min(max(scalar, 0), 1)
        guard scalar > 0 else {
            return silenceDecibels
        }
        return max(20 * log10(scalar), silenceDecibels)
    }

    static func stepCount(for duration: Duration) -> Int {
        let components = duration.components
        let seconds = Double(components.seconds)
            + Double(components.attoseconds) / 1e18
        return max(Int(ceil(seconds * 60)), 1)
    }
}

enum PCMCrossfadeTrebleAutomation {
    static let shelfFrequency: Float = 7000
    static let closedGainDecibels: Float = -6

    static func gain(for openness: Float) -> Float {
        let openness = min(max(openness, 0), 1)
        return closedGainDecibels * (1 - openness)
    }
}

struct PCMPlaybackStartTracker {
    let generation: Int
    private var firstSample: AVAudioFramePosition?
    private var observedRenderTime = false

    mutating func observe(
        engineRunning: Bool,
        nodePlaying: Bool,
        sampleTime: AVAudioFramePosition?,
        generation: Int
    ) -> PlaybackStartObservation? {
        guard generation == self.generation else {
            return .failed(.staleGeneration)
        }
        guard engineRunning else {
            return .failed(.engineStopped)
        }
        guard nodePlaying else {
            return .failed(.nodeStopped)
        }
        guard let sampleTime else {
            return nil
        }
        observedRenderTime = true
        if let firstSample, sampleTime > firstSample {
            return .started
        }
        firstSample = firstSample ?? sampleTime
        return nil
    }

    func timedOut() -> PlaybackStartObservation {
        .failed(
            observedRenderTime
                ? .renderDidNotAdvance
                : .renderTimeUnavailable
        )
    }
}
