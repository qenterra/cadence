import Foundation

private struct FollowingPreparationAuthority {
    let intent: PlaybackIntentAuthority
    let loadGeneration: Int
    let routeGeneration: Int
    let followingID: UUID?
}

extension PlaybackCoordinator {
    func prepareFollowingTrack(
        expectedIntent: PlaybackIntentAuthority? = nil
    ) async {
        let authority = FollowingPreparationAuthority(
            intent: expectedIntent ?? playbackIntent, loadGeneration: loadGeneration, routeGeneration: routeGeneration,
            followingID: followingTrackID
        )
        guard followingPreparationIsCurrent(authority), let activeBackend else {
            return
        }
        let backendKind = activeBackend.kind
        do {
            let nextID = authority.followingID
            if let nextID, resolvedTracks[nextID] == nil {
                let tracks = try await resolver.resolve(trackIDs: [nextID])
                guard followingPreparationIsCurrent(authority, backend: backendKind) else {
                    return
                }
                resolvedTracks.merge(
                    tracks.map { ($0.track.id, $0) },
                    uniquingKeysWith: { _, new in new }
                )
            }
            var next = nextID.flatMap { resolvedTracks[$0] }
            let hasMatchingBackend = next.map {
                routeBackend(for: $0.track) == activeBackend.kind
            } ?? false
            guard followingPreparationIsCurrent(authority, backend: backendKind) else {
                return
            }
            guard hasMatchingBackend else {
                try await activeBackend.prepareNext(nil)
                refreshFollowingAudioPathIfCurrent(nil, authority: authority, backend: backendKind)
                return
            }
            if let original = next, original.needsPreparation {
                let prepared = try await original.preparedForPlayback(backend: backendKind)
                guard followingTrackID == nextID,
                      followingPreparationIsCurrent(authority, backend: backendKind) else { return }
                resolvedTracks[prepared.track.id] = prepared
                next = prepared
            }
            try await activeBackend.prepareNext(followingPreparationRequest(next))
            refreshFollowingAudioPathIfCurrent(next, authority: authority, backend: backendKind)
        } catch {
            refreshFollowingAudioPathIfCurrent(nil, authority: authority, backend: backendKind)
        }
    }

    private func followingPreparationRequest(_ next: ResolvedPlaybackTrack?) -> PlaybackBackendPreparationRequest {
        PlaybackBackendPreparationRequest(
            track: next,
            normalizationGain: next.map { normalizationGain(for: $0.track) } ?? 1,
            crossfadeDuration: CadencePreferences.crossfadeDuration(in: preferences).seconds
        )
    }

    private func refreshFollowingAudioPathIfCurrent(
        _ next: ResolvedPlaybackTrack?, authority: FollowingPreparationAuthority, backend: PlaybackBackendKind
    ) {
        guard followingPreparationIsCurrent(authority, backend: backend) else { return }
        refreshAudioPath(next: next)
    }

    private func followingPreparationIsCurrent(
        _ authority: FollowingPreparationAuthority, backend: PlaybackBackendKind? = nil
    ) -> Bool {
        authority.intent == playbackIntent
            && authority.intent.currentItemID == state.currentTrack?.id
            && authority.intent.currentItemID == state.queue?.currentTrackID
            && authority.loadGeneration == loadGeneration
            && authority.routeGeneration == routeGeneration
            && authority.followingID == followingTrackID
            && (backend == nil || backend == state.activeBackend)
    }

    var followingTrackID: UUID? {
        guard repeatMode != .one, let queue = state.queue,
              sleepAtTrackEnd == nil || sleepAtTrackEnd != queue.currentTrackID else {
            return nil
        }
        let nextIndex = queue.currentIndex + 1
        if queue.orderedTrackIDs.indices.contains(nextIndex) {
            return queue.orderedTrackIDs[nextIndex]
        }
        guard repeatMode == .all,
              let wrappedID = queue.orderedTrackIDs.first,
              wrappedID != queue.currentTrackID else {
            return nil
        }
        return wrappedID
    }
}
