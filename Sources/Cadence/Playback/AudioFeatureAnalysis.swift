import AVFAudio
import Foundation
import QenTerraAudioAnalysis

struct AudioFingerprint: Codable, Hashable, Sendable {
    let duration: Double
    let words: [UInt32]

    func matches(_ other: AudioFingerprint) -> Bool {
        guard abs(duration - other.duration) <= 2, !words.isEmpty, !other.words.isEmpty else { return false }
        return cadence_fingerprints_match(words, words.count, other.words, other.words.count)
    }
}

struct AudioFeatureAnalysis: Codable, Equatable, Sendable {
    let duration: Double
    let loudnessLufs: Double?
    let truePeak: Double?
    let waveform: [Float]
    let bassLevels: [Float]
    let bassRate: Double
    let fingerprint: [UInt32]

    var bassEnvelope: PlaybackBassEnvelope? {
        guard bassRate > 0, !bassLevels.isEmpty else { return nil }
        return PlaybackBassEnvelope(samplesPerSecond: bassRate, levels: bassLevels)
    }

    func acousticFingerprint(duration fullDuration: Double) -> AudioFingerprint {
        AudioFingerprint(duration: fullDuration, words: fingerprint)
    }
}

enum AudioFeatureAnalyzer {
    static func fingerprint(url: URL, hash: String, duration: Double, stamp: AudioFileStamp) async throws
        -> AudioFingerprint? {
        let cache = AudioFeatureCache.shared
        if let existing = await cache.fingerprint(for: hash) {
            return existing
        }
        guard duration >= 10 else { return nil }
        let analysis = try? analyze(url: url, duration: duration, fingerprintOnly: true)
        try Task.checkCancellation()
        guard let analysis, try AudioFileStamp(url: url) == stamp else { return nil }
        let fingerprint = analysis.acousticFingerprint(duration: duration)
        await cache.save(fingerprint, for: hash)
        return fingerprint
    }

    static func analyze(
        url: URL, duration: Double, fingerprintOnly: Bool = false,
        onBass: ((PlaybackBassEnvelope) -> Void)? = nil
    ) throws -> AudioFeatureAnalysis {
        try Task.checkCancellation()
        if SupportedAudioFormat(pathExtension: url.pathExtension)?.usesExtendedDecoder == true {
            var count = 0
            let bytes = url.withUnsafeFileSystemRepresentation {
                cadence_analysis_file($0, duration, fingerprintOnly, &count) { Task.isCancelled }
            }
            let data = RustAudioBytes.take(bytes, count: count)
            try Task.checkCancellation()
            return try decode(data)
        }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate.isFinite, (8000 ... 768_000).contains(rate), file.length > 0,
              let state = cadence_analysis_create(UInt32(rate.rounded()), Int(format.channelCount),
                                                  UInt64(file.length), fingerprintOnly),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        defer { cadence_analysis_free(state) }
        let limit = fingerprintOnly ? min(file.length, Int64(rate * 45)) : file.length
        var nextProgress = Int64(rate * 8)
        while file.framePosition < limit {
            try Task.checkCancellation()
            buffer.frameLength = 0
            let remaining = AVAudioFrameCount(clamping: limit - file.framePosition)
            try file.read(into: buffer, frameCount: min(buffer.frameCapacity, remaining))
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            cadence_analysis_add(state, UnsafeRawPointer(channels), Int(buffer.frameLength))
            if let onBass, file.framePosition >= nextProgress, file.framePosition < limit,
               let envelope = bassPreview(state) {
                onBass(envelope)
                nextProgress = file.framePosition + Int64(rate * 8)
            }
        }
        try Task.checkCancellation()
        var count = 0
        let data = RustAudioBytes.take(cadence_analysis_finish(state, &count), count: count)
        return try decode(data)
    }

    private static func bassPreview(_ state: OpaquePointer) -> PlaybackBassEnvelope? {
        let count = cadence_analysis_bass_count(state)
        guard count > 0 else { return nil }
        var levels = [Float](repeating: 0, count: count)
        let rate = cadence_analysis_copy_bass(state, &levels, count)
        return rate > 0 ? PlaybackBassEnvelope(samplesPerSecond: rate, levels: levels) : nil
    }

    private static func decode(_ data: Data?) throws -> AudioFeatureAnalysis {
        guard let data else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(AudioFeatureAnalysis.self, from: data)
    }
}
