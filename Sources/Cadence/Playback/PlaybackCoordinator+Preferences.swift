import Foundation

extension PlaybackCoordinator {
    func refreshPreferences() {
        refreshEqualizer()
        let seekInterval = CadencePreferences.seekInterval(
            in: preferences
        ).seconds
        systemMediaSession.setSkipInterval(seekInterval)

        if !preferences.bool(
            forKey: CadencePreferences.Keys.restoresQueue
        ) {
            playbackSessionStore.clear()
        } else {
            persistPlaybackSession()
        }

        guard let track = state.currentTrack else {
            return
        }
        activeBackend?.setNormalizationGain(
            normalizationGain(for: track)
        )
        Task { @MainActor [weak self] in
            await self?.prepareFollowingTrack()
        }
    }

    func refreshEqualizer() {
        backends[.pcm]?.setEqualizer(PlaybackEqualizerConfiguration.read(from: preferences))
    }

    func normalizationGain(
        for track: PlaybackTrack
    ) -> Float {
        let measured = audioAnalysisTrackID == track.id ? currentAudioAnalysis : nil
        let measuredGain = measured?.loudnessLufs.map { -18 - $0 }
        return PlaybackNormalization.gain(
            mode: CadencePreferences.volumeNormalization(in: preferences),
            trackGainDecibels: track.replayGainTrackGain ?? measuredGain,
            trackPeak: track.replayGainTrackPeak ?? measured?.truePeak,
            albumGainDecibels: track.replayGainAlbumGain,
            albumPeak: track.replayGainAlbumPeak
        )
    }

    func persistPlaybackSession() {
        guard persistsPlaybackSession, state.transport != .loading else {
            return
        }
        guard preferences.bool(
                  forKey: CadencePreferences.Keys.restoresQueue
              ),
              let queue = state.queue,
              queue.source != .externalFiles,
              queue.currentTrackID != nil
        else {
            playbackSessionStore.clear()
            return
        }
        playbackSessionStore.save(
            queue: queue,
            canonicalTrackIDs: canonicalOrder,
            canonicalOrderRevision: canonicalOrderRevision,
            repeatMode: repeatMode,
            currentTime: state.currentTrack?.id == queue.currentTrackID ? state.currentTime : 0
        )
    }

    @discardableResult
    func restorePersistedSession(
        validTrackIDs: Set<UUID>,
        snapshot loadedSnapshot: PlaybackSessionSnapshot? = nil
    ) async -> Bool {
        guard !sessionRestoreAttempted else {
            return state.currentTrack != nil
        }
        sessionRestoreAttempted = true
        guard preferences.bool(
                  forKey: CadencePreferences.Keys.restoresQueue
              ),
              let snapshot = loadedSnapshot ?? playbackSessionStore.load(),
              let restored = snapshot.restoredState(
                  validTrackIDs: validTrackIDs
              )
        else {
            playbackSessionStore.clear()
            return false
        }

        activateSystemMediaSession()
        stop(resetQueue: false)
        canonicalOrder = restored.canonicalTrackIDs
        state.queue = restored.queue
        repeatMode = snapshot.repeatMode
        state.currentTime = snapshot.currentTime
        failedTrackIDs = []
        let didRestore = await loadCurrent(
            startTime: snapshot.currentTime,
            autoplay: false
        )
        if !didRestore {
            playbackSessionStore.clear()
        }
        return didRestore
    }

    func acceptedIntentForRouteRecovery(
        currentTrackID: UUID
    ) -> PlaybackIntentAuthority {
        guard visibleRouteFailureAuthority != nil,
              routeRecoveryShouldResume,
              preferences.bool(
                  forKey: CadencePreferences.Keys.resumesAfterRouteRecovery
              ),
              playbackIntent.currentItemID == currentTrackID
        else {
            return playbackIntent
        }
        routeRecoveryShouldResume = false
        return advancePlaybackIntent(
            currentItemID: currentTrackID,
            transport: .playing
        )
    }

    func finishRouteRecovery() {
        routeRecoveryShouldResume = false
    }
}
