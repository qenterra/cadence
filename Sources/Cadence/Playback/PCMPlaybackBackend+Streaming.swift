import AVFAudio
import Foundation

private struct DecodedPCMChunk: Sendable {
    let rate: UInt32
    let channels: Int
    let samples: [Float]
}

private final class PCMStreamReader: @unchecked Sendable {
    private let handle: OpaquePointer

    init(url: URL, start: TimeInterval) throws {
        guard let handle = url.withUnsafeFileSystemRepresentation({ cadence_pcm_stream_open($0, start) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.handle = handle
    }

    deinit { cadence_pcm_stream_close(handle) }

    func next() async throws -> DecodedPCMChunk? {
        try await withTaskCancellationHandler {
            try await readChunk()
        } onCancel: {
            cadence_pcm_stream_cancel(self.handle)
        }
    }

    private func readChunk() async throws -> DecodedPCMChunk? {
        try await Task.detached { [self] () throws -> DecodedPCMChunk? in
            var values = [Float](repeating: 0, count: 8192 * 8)
            var rate: UInt32 = 0
            var channels = 0
            let count = values.withUnsafeMutableBufferPointer {
                cadence_pcm_stream_read(handle, $0.baseAddress, $0.count, &rate, &channels)
            }
            if count == 0 { return nil }
            guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
            values.removeLast(values.count - Int(count))
            return DecodedPCMChunk(rate: rate, channels: channels, samples: values)
        }.value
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
            if let streamFailure { throw streamFailure }
            if clock.now - start >= .seconds(60) { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func scheduleStream(_ item: ScheduledPCMItem, generation: Int, ticket: UInt64) {
        let (slots, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(3))
        let trackID = item.resolved.track.id
        for _ in 0 ..< 3 { signal.yield(()) }
        let task = Task { [weak self] in
            defer { signal.finish() }
            do {
                let reader = try PCMStreamReader(
                    url: item.resolved.playbackURL,
                    start: Double(item.startingFrame) / item.sampleRate
                )
                var current = try await reader.next()
                guard current != nil else { throw CocoaError(.fileReadCorruptFile) }
                for await _ in slots {
                    try Task.checkCancellation()
                    guard let self, scheduleGeneration == generation, let chunk = current else { return }
                    let next = try await reader.next()
                    try Task.checkCancellation()
                    guard scheduleGeneration == generation else { return }
                    let buffer = try playbackBuffer(chunk, format: item.format)
                    streamFrameCounts[ticket, default: 0] += AVAudioFramePosition(buffer.frameLength)
                    if next == nil {
                        streamReady.insert(ticket)
                        playerNode.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                            Task { @MainActor in
                                guard let self, self.scheduleGeneration == generation else { return }
                                self.streamWorkers[ticket] = nil
                                self.handleFinished(trackID: trackID, generation: generation, segmentTicket: ticket)
                            }
                        }
                        finishSchedulingStream(generation: generation, ticket: ticket)
                        return
                    }
                    playerNode.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataConsumed) { _ in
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
                if streamReady.contains(ticket) { emitFailure(error) }
            }
        }
        streamWorkers[ticket] = task
    }

    private func finishSchedulingStream(generation: Int, ticket: UInt64) {
        streamFinalized.insert(ticket)
        guard currentSegmentTicket == ticket, let frames = streamFrameCounts[ticket] else { return }
        currentScheduledEndSample = currentStartSample + frames
        if let next = pendingStreamSuccessor {
            pendingStreamSuccessor = nil
            preparedItem = next
            preparedSegmentTicket = makeSegmentTicket()
            bassAnalyzer.scheduleSuccessorBoundary(at: currentScheduledEndSample,
                                                   scheduleGeneration: UInt64(truncatingIfNeeded: generation), predecessorTicket: ticket)
            schedule(next, generation: generation, segmentTicket: preparedSegmentTicket,
                     startingSampleTime: currentScheduledEndSample)
        }
    }

    private func playbackBuffer(_ packet: DecodedPCMChunk, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let count = packet.channels
        guard count > 0, count == Int(format.channelCount), Double(packet.rate) == format.sampleRate,
              packet.samples.count.isMultiple(of: count) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let frames = packet.samples.count / count
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0 ..< count {
            let target = channels[channel]
            for frame in 0 ..< frames {
                target[frame] = packet.samples[frame * count + channel]
            }
        }
        return buffer
    }
}
