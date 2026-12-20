import Foundation
import QenTerraAudioAnalysis

extension PlaybackCoordinator {
    func invalidateAudioFeatureAnalysis() {
        audioAnalysisWorker?.cancel()
        audioAnalysisWorker = nil
        audioAnalysisTrackID = nil
        audioAnalysisPartialBass = nil
        currentAudioAnalysis = nil
    }

    func startAudioFeatureAnalysis(for resolved: ResolvedPlaybackTrack) {
        let track = resolved.track
        guard usesProgressiveBassAnalysis, state.currentTrack?.id == track.id,
              audioAnalysisTrackID != track.id else { return }
        invalidateAudioFeatureAnalysis()
        audioAnalysisTrackID = track.id
        let (updates, continuation) = AsyncStream<PlaybackBassEnvelope>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let needsBass = activeBackend?.bassLevelProvider == nil
        let playbackURL = resolved.playbackURL
        let worker = Task.detached(priority: .utility) {
            defer { continuation.finish() }
            guard let stamp = try? AudioFileStamp(url: playbackURL), !Task.isCancelled else {
                return nil as AudioFeatureAnalysis?
            }
            let key = track.contentHash ?? stamp.key
            let cache = AudioFeatureCache.shared
            if let cached = await cache.analysis(for: key) {
                return cached
            }
            guard let measured = try? AudioFeatureAnalyzer.analyze(
                url: playbackURL,
                duration: track.duration,
                onBass: needsBass ? { _ = continuation.yield($0) } : nil
            ), !Task.isCancelled, (try? AudioFileStamp(url: playbackURL)) == stamp else { return nil }
            await cache.save(measured, for: key)
            if let hash = track.contentHash {
                await cache.save(measured.acousticFingerprint(duration: track.duration), for: hash)
            }
            return measured
        }
        audioAnalysisWorker = worker
        Task { @MainActor [weak self] in
            for await envelope in updates {
                guard !worker.isCancelled, let self, audioAnalysisTrackID == track.id else { return }
                audioAnalysisPartialBass = envelope
            }
            let analysis = await worker.value
            guard !worker.isCancelled, let self, audioAnalysisTrackID == track.id,
                  state.currentTrack?.id == track.id else { return }
            currentAudioAnalysis = analysis
            audioAnalysisPartialBass = nil
            audioAnalysisWorker = nil
            if analysis != nil, let current = state.currentTrack {
                activeBackend?.setNormalizationGain(normalizationGain(for: current))
            }
        }
    }

    func analyzedBassLevel(at time: TimeInterval) -> Float? {
        guard audioAnalysisTrackID == state.currentTrack?.id else { return nil }
        let envelope = currentAudioAnalysis?.bassEnvelope ?? audioAnalysisPartialBass
        guard let envelope, time * envelope.samplesPerSecond <= Double(envelope.levels.count - 1) else { return nil }
        return envelope.level(at: time)
    }
}
