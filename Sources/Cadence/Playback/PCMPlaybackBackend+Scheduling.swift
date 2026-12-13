import AVFAudio
import Foundation
import QenTerraAudioAnalysis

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

extension PCMPlaybackBackend {
    var currentPlayerSampleTime: AVAudioFramePosition? {
        guard
            let renderTime = playerNode.lastRenderTime,
            let playerTime = playerNode.playerTime(forNodeTime: renderTime)
        else {
            return nil
        }
        return playerTime.sampleTime
    }

    var currentPlaybackTime: TimeInterval {
        guard let currentItem,
              let playerSampleTime = currentPlayerSampleTime
        else {
            return lastKnownPlaybackTime
        }
        let elapsedFrames = max(
            playerSampleTime - currentStartSample,
            0
        )
        let playbackTime = logicalStartTime
            + Double(elapsedFrames) / currentItem.sampleRate
        lastKnownPlaybackTime = playbackTime
        return playbackTime
    }

    func timelineSample(
        hostUptime: TimeInterval
    ) -> PlaybackTimelineSample {
        PlaybackTimelineSample(
            mediaTime: currentPlaybackTime,
            hostUptime: hostUptime,
            rate: isPlaying ? 1 : 0
        )
    }

    func freezePlaybackTimeline(
        at time: TimeInterval,
        playerSampleTime: AVAudioFramePosition?
    ) {
        logicalStartTime = time
        lastKnownPlaybackTime = time
        if let playerSampleTime {
            currentStartSample = playerSampleTime
        }
    }

    func configureSchedule(
        current: ResolvedPlaybackTrack,
        next: ResolvedPlaybackTrack?,
        startTime: TimeInterval,
        autoplay: Bool
    ) throws {
        scheduleGeneration &+= 1
        cancelStreams()
        let generation = scheduleGeneration
        bassAnalyzer.invalidateScheduleBoundary()
        resetBassAnalysis()
        playerNode.stop()

        let currentItem = try scheduledItem(
            current,
            startTime: startTime
        )
        matchPlayerFormat(currentItem.format)
        let wasRunning = engine.isRunning
        self.currentItem = currentItem
        applyEqualizer(sampleRate: currentItem.sampleRate)
        preparedItem = nil
        currentSegmentTicket = makeSegmentTicket()
        preparedSegmentTicket = 0
        currentStartSample = 0
        currentScheduledEndSample = AVAudioFramePosition(
            currentItem.frameCount
        )
        logicalStartTime = startTime
        lastKnownPlaybackTime = startTime
        applyGain()
        schedule(
            currentItem,
            generation: generation,
            segmentTicket: currentSegmentTicket,
            startingSampleTime: 0
        )

        if let next {
            let nextItem = try scheduledItem(next, startTime: 0)
            if isGaplessCompatible(currentItem, nextItem), currentItem.file == nil {
                pendingStreamSuccessor = nextItem
            } else if isGaplessCompatible(currentItem, nextItem) {
                preparedItem = nextItem
                preparedSegmentTicket = makeSegmentTicket()
                let successorStart = AVAudioFramePosition(
                    currentItem.frameCount
                )
                bassAnalyzer.scheduleSuccessorBoundary(
                    at: successorStart,
                    scheduleGeneration: UInt64(
                        truncatingIfNeeded: generation
                    ),
                    predecessorTicket: currentSegmentTicket
                )
                schedule(
                    nextItem,
                    generation: generation,
                    segmentTicket: preparedSegmentTicket,
                    startingSampleTime: successorStart
                )
            }
        }

        if autoplay, !wasRunning {
            try engine.start()
        }
        isPlaying = autoplay
        if autoplay {
            playerNode.play()
        }
        startProgressUpdates()
    }

    func scheduledItem(
        _ resolved: ResolvedPlaybackTrack,
        startTime: TimeInterval
    ) throws -> ScheduledPCMItem {
        if resolved.streamsPCM {
            let rate = resolved.track.sampleRate
            let count = resolved.track.channelCount
            guard rate.isFinite, rate > 0, (1 ... 2).contains(count),
                  resolved.track.duration.isFinite,
                  let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(count)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let frames = min(max(resolved.track.duration * rate, 1), Double(UInt32.max))
            let start = min(max(startTime * rate, 0), frames - 1)
            return ScheduledPCMItem(resolved: resolved, file: nil, format: format,
                                    startingFrame: AVAudioFramePosition(start), frameCount: AVAudioFrameCount(frames - start))
        }
        let file = try AVAudioFile(forReading: resolved.playbackURL)
        guard file.length > 0 else {
            throw PlaybackFailure(
                trackID: resolved.track.id,
                message: "The PCM asset contains no schedulable audio frames."
            )
        }
        let lastSchedulableFrame = file.length - 1
        let startFrame = min(
            max(
                AVAudioFramePosition(
                    startTime * file.processingFormat.sampleRate
                ),
                0
            ),
            lastSchedulableFrame
        )
        let remaining = file.length - startFrame
        guard remaining <= AVAudioFramePosition(UInt32.max) else {
            throw PlaybackFailure(
                trackID: resolved.track.id,
                message: "The PCM asset is too large to schedule safely."
            )
        }
        return ScheduledPCMItem(
            resolved: resolved,
            file: file,
            format: file.processingFormat,
            startingFrame: startFrame,
            frameCount: AVAudioFrameCount(remaining)
        )
    }

    func schedule(
        _ item: ScheduledPCMItem,
        generation: Int? = nil,
        segmentTicket: UInt64,
        startingSampleTime: AVAudioFramePosition? = nil
    ) {
        let trackID = item.resolved.track.id
        let generation = generation ?? scheduleGeneration
        guard let file = item.file else {
            scheduleStream(item, generation: generation, ticket: segmentTicket)
            return
        }
        let segmentEndSample = startingSampleTime.map {
            $0 + AVAudioFramePosition(item.frameCount)
        }
        let bassAnalyzer = bassAnalyzer
        playerNode.scheduleSegment(
            file,
            startingFrame: item.startingFrame,
            frameCount: item.frameCount,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            bassAnalyzer.resetAtSuccessorBoundary(
                segmentEndSample,
                scheduleGeneration: UInt64(
                    truncatingIfNeeded: generation
                ),
                predecessorTicket: segmentTicket
            )
            Task { @MainActor [weak self] in
                self?.handleFinished(
                    trackID: trackID,
                    generation: generation,
                    segmentTicket: segmentTicket
                )
            }
        }
    }

    func isGaplessCompatible(
        _ current: ScheduledPCMItem,
        _ next: ScheduledPCMItem
    ) -> Bool {
        current.sampleRate == next.sampleRate
            && current.format.channelCount == next.format.channelCount
    }

    func handleFinished(
        trackID: UUID,
        generation: Int? = nil,
        segmentTicket: UInt64? = nil
    ) {
        let acceptedGeneration = generation ?? scheduleGeneration
        guard acceptedGeneration == scheduleGeneration, currentItem?.resolved.track.id == trackID else {
            return
        }
        let acceptedTicket = segmentTicket ?? currentSegmentTicket
        guard acceptedTicket != 0,
              acceptedTicket == currentSegmentTicket else {
            return
        }
        streamReady.remove(acceptedTicket)
        streamFinalized.remove(acceptedTicket)
        streamFrameCounts[acceptedTicket] = nil
        if let preparedItem {
            let successorStartSample = currentScheduledEndSample
            bassAnalyzer.resetAtSuccessorBoundary(
                successorStartSample,
                scheduleGeneration: UInt64(
                    truncatingIfNeeded: acceptedGeneration
                ),
                predecessorTicket: acceptedTicket
            )
            resetBassAnalysis()
            currentItem = preparedItem
            self.preparedItem = nil
            currentSegmentTicket = preparedSegmentTicket
            preparedSegmentTicket = 0
            currentStartSample = successorStartSample
            currentScheduledEndSample = successorStartSample
                + (streamFrameCounts[currentSegmentTicket] ?? AVAudioFramePosition(preparedItem.frameCount))
            logicalStartTime = 0
            lastKnownPlaybackTime = 0
            applyGain()
            onEvent?(
                .finished(
                    trackID: trackID,
                    successorStarted: preparedItem.resolved.track.id
                )
            )
        } else {
            onEvent?(
                .finished(
                    trackID: trackID,
                    successorStarted: nil
                )
            )
        }
    }

    private func matchPlayerFormat(_ format: AVAudioFormat) {
        let old = playerNode.outputFormat(forBus: 0)
        guard old.sampleRate != format.sampleRate || old.channelCount != format.channelCount else { return }
        engine.stop()
        playerNode.removeTap(onBus: 0)
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(equalizerUnit)
        engine.disconnectNodeOutput(gainUnit)
        engine.connect(playerNode, to: equalizerUnit, format: format)
        engine.connect(equalizerUnit, to: gainUnit, format: format)
        engine.connect(gainUnit, to: engine.mainMixerNode, format: format)
        playerNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: makePCMBassTap(analyzer: bassAnalyzer))
    }

    func makeSegmentTicket() -> UInt64 {
        precondition(
            nextSegmentTicket < UInt64.max,
            "PCM schedule ticket space exhausted."
        )
        nextSegmentTicket += 1
        return nextSegmentTicket
    }

    func applyGain() {
        playerNode.volume = 1
        let targetScalar = min(
            max(userVolume * normalizationGain * presentationGain, 0),
            1
        )
        engine.mainMixerNode.outputVolume = 1
        let targetDecibels = PCMGainAutomation.decibels(
            for: targetScalar
        )
        gainUnit.globalGain = targetDecibels
        applyCrossfadeTreble()
    }

    func applyCrossfadeTreble() {
        gainUnit.bands[0].gain = PCMCrossfadeTrebleAutomation.gain(
            for: crossfadeTrebleOpenness
        )
    }

    func startProgressUpdates() {
        progressTask?.cancel()
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else {
                    return
                }
                onEvent?(
                    .timeline(
                        timelineSample(
                            hostUptime: ProcessInfo.processInfo.systemUptime
                        )
                    )
                )
            }
        }
    }

    func emitFailure(_ error: Error) {
        onEvent?(
            .failed(
                PlaybackFailure(
                    trackID: currentItem?.resolved.track.id,
                    message: error.localizedDescription
                )
            )
        )
    }
}
