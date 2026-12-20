import AVFAudio
import Foundation

/// A buffer is owned by the decoder until it is handed to the player. The
/// player's data-consumed callback returns it before the decoder can reuse it.
private struct PCMStreamBuffer: @unchecked Sendable {
    let value: AVAudioPCMBuffer
}

private final class PCMStreamReader: @unchecked Sendable {
    private static let frameCapacity: AVAudioFrameCount = 8192
    private let handle: OpaquePointer
    private let format: AVAudioFormat
    private let rate: UInt32
    private let lock = NSLock()
    private var availableBuffers: [PCMStreamBuffer] = []

    init(url: URL, start: TimeInterval, format: AVAudioFormat) throws {
        guard let rate = UInt32(exactly: format.sampleRate),
              let handle = url.withUnsafeFileSystemRepresentation({ cadence_pcm_stream_open($0, start) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.handle = handle
        self.format = format
        self.rate = rate
    }

    deinit { cadence_pcm_stream_close(handle) }

    func next() async throws -> PCMStreamBuffer? {
        try await withTaskCancellationHandler {
            try await Task.detached { [self] in try read() }.value
        } onCancel: {
            cadence_pcm_stream_cancel(self.handle)
        }
    }

    func recycle(_ buffer: PCMStreamBuffer) {
        lock.withLock {
            if availableBuffers.count < 4 {
                availableBuffers.append(buffer)
            }
        }
    }

    private func read() throws -> PCMStreamBuffer? {
        let reusable = lock.withLock { availableBuffers.popLast() }
        guard let buffer = reusable?.value ?? AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.frameCapacity),
              let planes = buffer.floatChannelData, buffer.stride == 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let frames = cadence_pcm_stream_read_planar(
            handle, UnsafeRawPointer(planes), Int(buffer.frameCapacity), rate, Int(format.channelCount)
        )
        if frames == 0 {
            return nil
        }
        guard frames > 0 else { throw CocoaError(.fileReadCorruptFile) }
        buffer.frameLength = AVAudioFrameCount(frames)
        return PCMStreamBuffer(value: buffer)
    }
}

extension PCMPlaybackBackend {
    func cancelStreams() {
        streamWorkers.values.forEach { $0.cancel() }
        streamWorkers.removeAll()
        streamReady.removeAll()
        streamFinalized.removeAll()
        streamFrameCounts.removeAll()
        pendingStreamSuccessor = nil
        streamFailure = nil
    }

    func waitForStreamingStart(generation: Int) async throws {
        guard currentItem?.resolved.streamsPCM == true else { return }
        let clock = ContinuousClock()
        let start = clock.now
        while !streamReady.contains(currentSegmentTicket) {
            guard generation == scheduleGeneration else { throw CancellationError() }
            if let streamFailure {
                throw streamFailure
            }
            if clock.now - start >= .seconds(60) {
                throw CocoaError(.fileReadUnknown)
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func scheduleStream(_ item: ScheduledPCMItem, generation: Int, ticket: UInt64) {
        let (slots, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(3))
        let trackID = item.resolved.track.id
        for _ in 0 ..< 3 {
            signal.yield(())
        }
        let task = Task { [weak self] in
            defer { signal.finish() }
            do {
                let reader = try PCMStreamReader(
                    url: item.resolved.playbackURL,
                    start: Double(item.startingFrame) / item.sampleRate,
                    format: item.format
                )
                var current = try await reader.next()
                guard current != nil else { throw CocoaError(.fileReadCorruptFile) }
                for await _ in slots {
                    try Task.checkCancellation()
                    guard let self, scheduleGeneration == generation, let currentBuffer = current else { return }
                    let next = try await reader.next()
                    try Task.checkCancellation()
                    guard scheduleGeneration == generation else { return }
                    let buffer = currentBuffer.value
                    streamFrameCounts[ticket, default: 0] += AVAudioFramePosition(buffer.frameLength)
                    if next == nil {
                        scheduleLastStreamBuffer(buffer, trackID: trackID, generation: generation, ticket: ticket)
                        return
                    }
                    playerNode.scheduleBuffer(
                        buffer, at: nil, options: [], completionCallbackType: .dataConsumed
                    ) { _ in
                        reader.recycle(currentBuffer)
                        signal.yield(())
                    }
                    streamReady.insert(ticket)
                    current = next
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, scheduleGeneration == generation else { return }
                streamWorkers[ticket] = nil
                streamFailure = error
                if streamReady.contains(ticket) {
                    emitFailure(error)
                }
            }
        }
        streamWorkers[ticket] = task
    }

    private func scheduleLastStreamBuffer(
        _ buffer: AVAudioPCMBuffer, trackID: UUID, generation: Int, ticket: UInt64
    ) {
        streamReady.insert(ticket)
        playerNode.scheduleBuffer(
            buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.scheduleGeneration == generation else { return }
                self.streamWorkers[ticket] = nil
                self.handleFinished(trackID: trackID, generation: generation, segmentTicket: ticket)
            }
        }
        finishSchedulingStream(generation: generation, ticket: ticket)
    }

    private func finishSchedulingStream(generation: Int, ticket: UInt64) {
        streamFinalized.insert(ticket)
        guard currentSegmentTicket == ticket, let frames = streamFrameCounts[ticket] else { return }
        currentScheduledEndSample = currentStartSample + frames
        if let next = pendingStreamSuccessor {
            pendingStreamSuccessor = nil
            preparedItem = next
            preparedSegmentTicket = makeSegmentTicket()
            bassAnalyzer.scheduleSuccessorBoundary(
                at: currentScheduledEndSample, scheduleGeneration: UInt64(truncatingIfNeeded: generation),
                predecessorTicket: ticket
            )
            schedule(next, generation: generation, segmentTicket: preparedSegmentTicket,
                     startingSampleTime: currentScheduledEndSample)
        }
    }
}
