import Foundation

extension PlaybackCoordinator {
    func refreshManagedArtwork(
        _ artworkIDsByTrackID: [UUID: UUID?]
    ) {
        guard
            !artworkIDsByTrackID.isEmpty,
            state.queue?.source != .externalFiles
        else {
            return
        }

        for (trackID, artworkID) in artworkIDsByTrackID {
            guard
                let resolved = resolvedTracks[trackID],
                resolved.track.artworkID != artworkID
            else {
                continue
            }
            resolvedTracks[trackID] = ResolvedPlaybackTrack(
                track: resolved.track.replacingArtworkID(artworkID),
                mediaURL: resolved.mediaURL,
                renderedMediaURL: resolved.renderedMediaURL,
                needsCloudDownload: resolved.needsCloudDownload,
                cachedMedia: resolved.cachedMedia,
                streamsPCM: resolved.streamsPCM,
                temporaryAudio: resolved.temporaryAudio,
                belongsToCloudLibrary: resolved.belongsToCloudLibrary
            )
        }

        guard
            let current = state.currentTrack,
            let artworkID = artworkIDsByTrackID[current.id],
            current.artworkID != artworkID
        else {
            return
        }
        state.currentTrack = current.replacingArtworkID(artworkID)
        publishState(reanchorPresentationClock: false)
    }

    func refreshManagedTrackMetadata(trackID: UUID) async {
        guard state.queue?.source != .externalFiles,
              var refreshed = try? await resolver.resolve(trackIDs: [trackID]).first else {
            return
        }
        if let current = resolvedTracks[trackID], current.mediaURL == refreshed.mediaURL,
           current.track.contentHash == refreshed.track.contentHash {
            refreshed.renderedMediaURL = current.renderedMediaURL
            refreshed.cachedMedia = current.cachedMedia
            refreshed.needsCloudDownload = current.needsCloudDownload
            refreshed.streamsPCM = current.streamsPCM
            refreshed.temporaryAudio = current.temporaryAudio
        }
        resolvedTracks[trackID] = refreshed
        guard state.currentTrack?.id == trackID else {
            return
        }
        state.currentTrack = refreshed.track
        publishState(reanchorPresentationClock: false)
    }
}
