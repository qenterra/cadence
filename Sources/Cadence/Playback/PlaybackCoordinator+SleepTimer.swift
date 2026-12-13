import Foundation

extension PlaybackCoordinator {
    func setSleepTimer(minutes: Int) {
        cancelSleepTimer()
        let deadline = Date().addingTimeInterval(Double(minutes) * 60)
        sleepDeadline = deadline
        sleepTask = Task { [weak self] in
            do {
                while Date() < deadline {
                    try await Task.sleep(for: .seconds(min(30, max(0, deadline.timeIntervalSinceNow))))
                }
                guard let self, !Task.isCancelled, sleepDeadline == deadline else { return }
                cancelSleepTimer()
                pause()
            } catch {}
        }
    }

    func setSleepTimerForCurrentTrack() {
        cancelSleepTimer()
        sleepAtTrackEnd = state.currentTrack?.id
        if let activeBackend, sleepAtTrackEnd != nil {
            Task { try? await activeBackend.prepareNext(nil) }
        }
    }

    func cancelSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepDeadline = nil
        let restoresNext = sleepAtTrackEnd != nil
        sleepAtTrackEnd = nil
        if restoresNext {
            Task { [weak self] in await self?.prepareFollowingTrack() }
        }
    }
}
