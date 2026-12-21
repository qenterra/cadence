import AVFAudio
import Foundation
import QenTerraAudioAnalysis

typealias PlaybackBassEnvelopeLoading =
    @Sendable (URL) async -> PlaybackBassEnvelope?

let defaultPlaybackBassEnvelopeLoader: PlaybackBassEnvelopeLoading = { url in
    guard !Task.isCancelled else {
        return nil
    }
    do {
        if let envelope = try RustBassEnvelope.analyze(url: url) {
            return envelope
        }
    } catch is CancellationError {
        return nil
    } catch {
        // Retry through the platform analyzer if its PCM conversion differs.
    }
    return try? PlaybackBassEnvelopeAnalyzer.analyze(url: url)
}

struct PlaybackBassPreview: Sendable {
    let startTime: TimeInterval
    let envelope: PlaybackBassEnvelope

    var endTime: TimeInterval {
        startTime + Double(envelope.levels.count - 1) / envelope.samplesPerSecond
    }

    func covers(_ time: TimeInterval) -> Bool {
        time >= startTime && time <= endTime
    }

    func level(at time: TimeInterval) -> Float {
        envelope.level(at: time - startTime)
    }
}

private enum RustBassEnvelope {
    private struct ScanBounds {
        let frameLimit: Int64
        let framesPerLevel: Int
        let levelLimit: Int
    }

    static func analyze(
        url: URL,
        onProgress: ((PlaybackBassPreview) -> Void)? = nil
    ) throws -> PlaybackBassEnvelope? {
        try analyze(url: url, start: 0, duration: 1800, onProgress: onProgress)?.envelope
    }

    static func preview(url: URL, around time: TimeInterval) throws -> PlaybackBassPreview? {
        try analyze(url: url, start: max(0, time - 2), duration: 12)
    }

    private static func analyze(
        url: URL,
        start: TimeInterval,
        duration: TimeInterval,
        onProgress: ((PlaybackBassPreview) -> Void)? = nil
    ) throws -> PlaybackBassPreview? {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate.isFinite, rate > 0, rate <= 768_000,
              start.isFinite, start >= 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let filter = cadence_bass_create(rate, Int(format.channelCount)) else {
            return nil
        }
        defer { cadence_bass_free(filter) }
        let initialFrame = min(file.length, Int64(min(start, Double(file.length) / rate) * rate))
        if initialFrame > 0 {
            file.framePosition = initialFrame
        }
        let actualStart = Double(file.framePosition) / rate
        let frameLimit = min(max(file.length - file.framePosition, 0), Int64(duration * rate))
        guard frameLimit > 0 else {
            let envelope = PlaybackBassEnvelope(samplesPerSecond: 60, levels: [])
            return PlaybackBassPreview(startTime: actualStart, envelope: envelope)
        }
        let count = min(max(Int(ceil(Double(frameLimit) / rate * 60)), 1), 108_000)
        let framesPerLevel = max(Int(ceil(Double(frameLimit) / Double(count))), 1)
        let capacity = framesPerLevel * max(65536 / framesPerLevel, 1)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)) else {
            return nil
        }
        let envelope = try read(
            file: file,
            buffer: buffer,
            filter: filter,
            bounds: ScanBounds(frameLimit: frameLimit, framesPerLevel: framesPerLevel, levelLimit: count),
            onProgress: onProgress
        )
        return PlaybackBassPreview(startTime: actualStart, envelope: envelope)
    }

    private static func read(
        file: AVAudioFile,
        buffer: AVAudioPCMBuffer,
        filter: OpaquePointer,
        bounds: ScanBounds,
        onProgress: ((PlaybackBassPreview) -> Void)?
    ) throws -> PlaybackBassEnvelope {
        var levels = [Float](repeating: 0, count: bounds.levelLimit)
        var remaining = bounds.frameLimit
        var written = 0
        let samplesPerSecond = file.processingFormat.sampleRate / Double(bounds.framesPerLevel)
        let progressInterval = max(Int(samplesPerSecond * 8), 1)
        var nextProgress = progressInterval
        while remaining > 0, written < bounds.levelLimit {
            try Task.checkCancellation()
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, Int64(buffer.frameCapacity))))
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            let frames = min(Int64(buffer.frameLength), remaining)
            written += levels.withUnsafeMutableBufferPointer { output in
                cadence_bass_levels(
                    filter,
                    UnsafeRawPointer(channels),
                    Int(frames),
                    bounds.framesPerLevel,
                    output.baseAddress?.advanced(by: written),
                    bounds.levelLimit - written
                )
            }
            remaining -= frames
            if let onProgress, written >= nextProgress, remaining > 0 {
                let envelope = PlaybackBassEnvelope(
                    samplesPerSecond: samplesPerSecond,
                    levels: Array(levels.prefix(written))
                )
                onProgress(PlaybackBassPreview(startTime: 0, envelope: envelope))
                nextProgress = written + progressInterval
            }
        }
        return PlaybackBassEnvelope(
            samplesPerSecond: samplesPerSecond,
            levels: Array(levels.prefix(written))
        )
    }
}

struct PlaybackBassMediaIdentity: Hashable, Sendable {
    let trackID: UUID
    let mediaURL: URL

    init(resolved: ResolvedPlaybackTrack) {
        trackID = resolved.track.id
        mediaURL = resolved.mediaURL.standardizedFileURL
    }
}

struct PlaybackBassEnvelopeCache {
    private let capacity: Int
    private var envelopes: [PlaybackBassMediaIdentity: PlaybackBassEnvelope]
        = [:]
    private var recency: [PlaybackBassMediaIdentity] = []

    init(capacity: Int) {
        self.capacity = max(capacity, 0)
    }

    var count: Int {
        envelopes.count
    }

    mutating func value(
        for identity: PlaybackBassMediaIdentity
    ) -> PlaybackBassEnvelope? {
        guard let envelope = envelopes[identity] else {
            return nil
        }
        markMostRecent(identity)
        return envelope
    }

    mutating func insert(
        _ envelope: PlaybackBassEnvelope,
        for identity: PlaybackBassMediaIdentity
    ) {
        guard capacity > 0 else {
            return
        }
        envelopes[identity] = envelope
        markMostRecent(identity)
        while envelopes.count > capacity, let leastRecent = recency.first {
            recency.removeFirst()
            envelopes[leastRecent] = nil
        }
    }

    private mutating func markMostRecent(
        _ identity: PlaybackBassMediaIdentity
    ) {
        recency.removeAll { $0 == identity }
        recency.append(identity)
    }
}

private struct BassWorkerAuthority {
    let generation: Int
    let media: PlaybackBassMediaIdentity
    let backend: PlaybackBackendKind
    let transport: PlaybackTransportState
}

extension PlaybackCoordinator {
    func invalidateBassState(resetBackend: Bool = true) {
        bassPresentationIsActive = false
        bassGeneration &+= 1
        bassEnvelopeWorker?.cancel()
        bassEnvelopeWorker = nil
        bassEnvelope = nil
        bassPreview = nil
        bassPartialEnvelope = nil
        bassEnvelopeTrackID = nil
        if resetBackend {
            activeBackend?.resetBassAnalysis()
        }
    }

    func activateBassSource(
        for resolved: ResolvedPlaybackTrack,
        backend: any PlaybackBackend
    ) {
        invalidateBassState()
        guard state.transport == .playing,
              state.currentTrack?.id == resolved.track.id,
              state.activeBackend == backend.kind else {
            return
        }
        bassPresentationIsActive = true
        startAudioFeatureAnalysis(for: resolved)
        guard backend.bassLevelProvider == nil else {
            return
        }

        let mediaIdentity = PlaybackBassMediaIdentity(resolved: resolved)
        let cached = bassEnvelopeCache.value(for: mediaIdentity)
        let time = state.currentTime
        if usesProgressiveBassAnalysis, analyzedBassLevel(at: time) != nil {
            return
        }
        if let cached {
            bassEnvelope = cached
            bassEnvelopeTrackID = resolved.track.id
            if !usesProgressiveBassAnalysis || PlaybackBassPreview(startTime: 0, envelope: cached).covers(time) {
                return
            }
        }

        let authority = BassWorkerAuthority(
            generation: bassGeneration, media: mediaIdentity, backend: backend.kind, transport: state.transport
        )
        let loader = bassEnvelopeLoader
        let url = resolved.playbackURL
        let progressive = usesProgressiveBassAnalysis
        let (updates, continuation) = AsyncStream<PlaybackBassPreview>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let worker = Task.detached(priority: .utility) {
            defer { continuation.finish() }
            guard !Task.isCancelled else { return nil as PlaybackBassEnvelope? }
            if progressive {
                if let preview = try? RustBassEnvelope.preview(url: url, around: time), !Task.isCancelled {
                    continuation.yield(preview)
                }
                return cached
            }
            return await loader(url)
        }
        bassEnvelopeWorker = worker
        observeBassWorker(worker, updates: updates, authority: authority)
    }

    private func observeBassWorker(
        _ worker: Task<PlaybackBassEnvelope?, Never>, updates: AsyncStream<PlaybackBassPreview>,
        authority: BassWorkerAuthority
    ) {
        let trackID = authority.media.trackID
        Task { @MainActor [weak self] in
            for await preview in updates {
                guard !worker.isCancelled else { break }
                self?.publishBassPreview(
                    preview, generation: authority.generation, trackID: trackID, backend: authority.backend
                )
            }
            let envelope = await worker.value
            guard let self,
                  !worker.isCancelled,
                  authority.generation == bassGeneration,
                  state.currentTrack?.id == trackID,
                  state.activeBackend == authority.backend,
                  state.transport == authority.transport,
                  authority.transport == .playing else {
                return
            }
            if let envelope {
                bassEnvelopeCache.insert(envelope, for: authority.media)
            }
            bassEnvelope = envelope
            bassPartialEnvelope = nil
            bassEnvelopeTrackID = envelope != nil || bassPreview != nil ? trackID : nil
            bassEnvelopeWorker = nil
        }
    }

    private func publishBassPreview(
        _ preview: PlaybackBassPreview,
        generation: Int,
        trackID: UUID,
        backend: PlaybackBackendKind
    ) {
        guard generation == bassGeneration, state.currentTrack?.id == trackID,
              state.activeBackend == backend, state.isPlaying, !preview.envelope.levels.isEmpty else { return }
        if preview.startTime == 0 {
            if preview.endTime >= (bassPartialEnvelope?.endTime ?? 0) {
                bassPartialEnvelope = preview
            }
            if bassPreview == nil {
                bassPreview = preview
            }
        } else {
            bassPreview = preview
        }
        bassEnvelopeTrackID = trackID
    }

    func activateBassSourceForCurrentTrack() {
        guard state.transport == .playing,
              let trackID = state.currentTrack?.id,
              let resolved = resolvedTracks[trackID],
              let activeBackend else {
            invalidateBassState()
            return
        }
        activateBassSource(for: resolved, backend: activeBackend)
    }

    func currentBassLevel() -> Float {
        guard state.transport == .playing,
              bassPresentationIsActive else {
            return 0
        }
        if let provider = activeBackend?.bassLevelProvider {
            let level = provider.currentBassLevel()
            return level.isFinite ? min(max(level, 0), 1) : 0
        }
        let time = presentationTime()
        if let level = analyzedBassLevel(at: time) {
            return level
        }
        guard bassEnvelopeTrackID == state.currentTrack?.id else {
            return 0
        }
        if let bassEnvelope, time * bassEnvelope.samplesPerSecond <= Double(bassEnvelope.levels.count - 1) {
            return bassEnvelope.level(at: time)
        }
        if let bassPartialEnvelope, bassPartialEnvelope.covers(time) {
            return bassPartialEnvelope.level(at: time)
        }
        return bassPreview?.level(at: time) ?? 0
    }
}
