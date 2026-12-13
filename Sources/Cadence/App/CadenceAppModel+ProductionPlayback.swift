import Foundation

extension CadenceAppModel {
    func playProductionTrack(
        _ track: LibraryTrackProjection,
        within queueTracks: [LibraryTrackProjection],
        source requestedSource: PlaybackQueueSource? = nil,
        isShuffled: Bool = false,
        startingAt time: TimeInterval? = nil
    ) {
        playProductionTrack(
            track,
            withinTrackIDs: queueTracks.map(\.id),
            source: requestedSource,
            isShuffled: isShuffled,
            startingAt: time
        )
    }

    func playProductionTrack(
        _ track: LibraryTrackProjection,
        withinTrackIDs queueTrackIDs: [UUID],
        source requestedSource: PlaybackQueueSource? = nil,
        isShuffled: Bool = false,
        startingAt time: TimeInterval? = nil
    ) {
        guard let playbackCoordinator else {
            return
        }
        let source: PlaybackQueueSource = requestedSource
            ?? track.albumID.map { .album($0) }
            ?? .adHoc
        let request = UUID()
        productionPlaybackRequestID = request
        let store = librarySession.store
        let context = store.captureLibraryContext()
        endExternalAudioSession()
        Task {
            let trackIDs: [UUID]
            do {
                switch source {
                case .allTracks:
                    trackIDs = try await librarySession.store.allTrackIDs()
                case .favorites:
                    trackIDs = try await librarySession.store
                        .orderedFavoriteTrackIDs()
                case let .playlist(id) where librarySession.store.selectedPlaylistWindow != nil:
                    trackIDs = try await librarySession.store.orderedPlaylistTrackIDs(id)
                default:
                    trackIDs = queueTrackIDs
                }
            } catch {
                if productionPlaybackRequestID == request, store.isCurrentLibraryContext(context) {
                    libraryOperationError = error.localizedDescription
                }
                return
            }
            guard productionPlaybackRequestID == request, store.isCurrentLibraryContext(context) else { return }
            let didStart = await playbackCoordinator.startQueue(
                source: source,
                trackIDs: trackIDs,
                startingAt: track.id,
                isShuffled: isShuffled
            )
            if didStart, let time, time > 0 {
                await playbackCoordinator.seek(to: time)
            }
        }
    }

    func playProductionPlaylist(_ id: UUID, shuffled: Bool) {
        guard let playbackCoordinator else { return }
        let request = UUID()
        productionPlaybackRequestID = request
        let store = librarySession.store
        let context = store.captureLibraryContext()
        endExternalAudioSession()
        Task {
            do {
                let trackIDs = try await store.orderedPlaylistTrackIDs(id)
                guard productionPlaybackRequestID == request, store.isCurrentLibraryContext(context),
                      let first = shuffled ? trackIDs.randomElement() : trackIDs.first else { return }
                _ = await playbackCoordinator.startQueue(
                    source: .playlist(id), trackIDs: trackIDs, startingAt: first, isShuffled: shuffled
                )
            } catch {
                if productionPlaybackRequestID == request, store.isCurrentLibraryContext(context) {
                    libraryOperationError = error.localizedDescription
                }
            }
        }
    }

    func isCurrentProductionTrack(
        _ trackID: UUID
    ) -> Bool {
        currentProductionTrackID == trackID
    }

    var currentProductionTrackID: UUID? {
        playbackCoordinator?.playbackIndicator.currentTrackID
    }

    var isCurrentProductionTrackPlaying: Bool {
        playbackCoordinator?.playbackIndicator.isPlaying ?? previewIsPlaying
    }

    var currentProductionTrackIsFavorite: Bool {
        guard let trackID = currentPlaybackTrack?.id else {
            return false
        }
        return librarySession.store.isTrackFavorite(trackID)
    }

    @discardableResult
    func setCurrentProductionTrackFavorite(
        _ isFavorite: Bool
    ) async -> Bool {
        guard let trackID = currentPlaybackTrack?.id else {
            return false
        }
        return await setProductionPlaybackTrackFavorite(
            id: trackID,
            isFavorite: isFavorite
        )
    }

    @discardableResult
    func setProductionPlaybackTrackFavorite(
        id trackID: UUID,
        isFavorite: Bool
    ) async -> Bool {
        do {
            _ = try await librarySession.store.setTrackFavorite(
                id: trackID,
                isFavorite: isFavorite
            )
            return true
        } catch {
            publishOperationError(error, on: .libraryOperation)
            return false
        }
    }

    var productionPlaybackQueueTracks: [PlaybackQueueTrackProjection] {
        if playbackCoordinator?.state.queue?.source == .externalFiles,
           let queue = playbackCoordinator?.state.queue {
            return PlaybackQueuePresentation.trackIDs(for: queue).map { id in
                let state = externalAudioSession?.item(id: id).map {
                    PlaybackQueueTrackState.available($0.libraryProjection)
                } ?? .unavailable
                return PlaybackQueueTrackProjection(id: id, state: state)
            }
        }
        return librarySession.store.playbackQueueTracks
    }

    func loadProductionPlaybackQueueTracks() async {
        guard playbackCoordinator?.state.queue?.source != .externalFiles else {
            return
        }
        let ids = playbackCoordinator?.state.queue.map(
            PlaybackQueuePresentation.trackIDs
        ) ?? []
        await librarySession.store.loadPlaybackQueueTracks(
            ids: ids
        )
    }

    func moveProductionQueue(
        by offset: Int
    ) {
        guard let playbackCoordinator else {
            return
        }
        Task {
            if offset < 0 {
                await playbackCoordinator.previous()
            } else {
                await playbackCoordinator.next()
            }
        }
    }

    func playProductionQueueItem(
        id trackID: UUID
    ) {
        guard let playbackCoordinator else {
            return
        }
        Task {
            _ = await playbackCoordinator.playQueueItem(id: trackID)
        }
    }

    func seekProductionPlayback(
        to time: TimeInterval
    ) {
        guard let playbackCoordinator else {
            return
        }
        Task {
            await playbackCoordinator.seek(to: time)
        }
    }

    @discardableResult
    func reorderProductionQueue(
        _ trackIDs: [UUID],
        before targetTrackID: UUID?,
        undoManager: UndoManager? = nil
    ) -> Bool {
        updateProductionQueue(
            actionName: "Reorder Queue",
            undoManager: undoManager
        ) { coordinator in
            coordinator.reorderUpNext(
                trackIDs,
                before: targetTrackID
            )
        }
    }

    @discardableResult
    func removeFromProductionQueue(
        _ trackIDs: [UUID],
        undoManager: UndoManager? = nil
    ) -> Bool {
        updateProductionQueue(
            actionName: "Remove from Queue",
            undoManager: undoManager
        ) { coordinator in
            coordinator.removeUpNext(trackIDs)
        }
    }

    @discardableResult
    func clearProductionQueue(
        undoManager: UndoManager? = nil
    ) -> Bool {
        updateProductionQueue(
            actionName: "Clear Up Next",
            undoManager: undoManager
        ) { coordinator in
            coordinator.clearUpNext()
        }
    }

    @discardableResult
    func playProductionNext(
        _ trackIDs: [UUID],
        undoManager: UndoManager? = nil
    ) -> Bool {
        updateProductionQueue(
            actionName: "Play Next",
            undoManager: undoManager
        ) { coordinator in
            coordinator.playNext(trackIDs)
        }
    }

    @discardableResult
    func addToProductionQueue(
        _ trackIDs: [UUID],
        undoManager: UndoManager? = nil
    ) -> Bool {
        updateProductionQueue(
            actionName: "Add to Queue",
            undoManager: undoManager
        ) { coordinator in
            coordinator.addToEnd(trackIDs)
        }
    }

    func activateSystemMediaSession() {
        playbackCoordinator?.activateSystemMediaSession()
    }

    func refreshPlaybackPreferences() {
        playbackCoordinator?.refreshPreferences()
    }

    func refreshEqualizer() {
        playbackCoordinator?.refreshEqualizer()
    }

    var isEqualizerBypassedByPlayback: Bool {
        playbackCoordinator?.state.activeBackend == .native
    }

    func restorePlaybackSessionIfNeeded() async {
        let store = librarySession.store
        let context = store.captureLibraryContext()
        guard let playbackCoordinator, !isCurrentPlaybackExternal,
              playbackCoordinator.state.queue?.currentTrackID == nil,
              let repository = try? store.requireRepository(),
              let snapshot = playbackCoordinator.playbackSessionStore.load() else { return }
        let requested = snapshot.orderedTrackIDs + snapshot.canonicalTrackIDs
        guard let valid = try? await repository.existingTrackIDs(in: requested),
              store.isCurrentLibraryContext(context), !isCurrentPlaybackExternal,
              playbackCoordinator.state.queue?.currentTrackID == nil else { return }
        _ = await playbackCoordinator.restorePersistedSession(validTrackIDs: valid, snapshot: snapshot)
    }

    var playbackOutputRoute: AudioRouteSnapshot {
        playbackCoordinator?.state.audioPath?.outputRoute
            ?? playbackCoordinator?.outputRoute
            ?? .unknown
    }

    func retryPlaybackFailure() {
        Task {
            _ = await playbackCoordinator?.retryFailedCurrent()
        }
    }

    func skipPlaybackFailure() {
        Task {
            await playbackCoordinator?.skipFailedTrack()
        }
    }

    func shutdownPlayback() {
        endExternalAudioSession()
        playbackCoordinator?.shutdown()
    }

    func loadProductionLyrics(
        for track: PlaybackTrack
    ) async -> LyricDocument? {
        guard !isCurrentPlaybackExternal else {
            return nil
        }
        do {
            return try await librarySession.store.lyricsDocument(
                trackID: track.id
            )
        } catch {
            publishOperationError(error, on: .libraryOperation)
            return nil
        }
    }

    func updateProductionLyricLine(
        in document: LyricDocument,
        lineID: LyricLine.ID,
        text: String
    ) async -> LyricDocument? {
        guard let updated = document.replacingText(for: lineID, with: text) else {
            return nil
        }
        do {
            try await librarySession.store.saveLyrics(updated)
            lyricsRevision += 1
            return updated
        } catch {
            publishOperationError(error, on: .libraryOperation)
            return nil
        }
    }

    private func updateProductionQueue(
        actionName: String,
        undoManager: UndoManager?,
        mutation: (PlaybackCoordinator) -> Bool
    ) -> Bool {
        guard
            let playbackCoordinator,
            let previous = playbackCoordinator.state.queue,
            mutation(playbackCoordinator)
        else {
            return false
        }
        registerProductionQueueUndo(
            restoring: previous,
            actionName: actionName,
            undoManager: undoManager
        )
        return true
    }

    private func registerProductionQueueUndo(
        restoring snapshot: PlaybackQueueState,
        actionName: String,
        undoManager: UndoManager?
    ) {
        guard let undoManager else {
            return
        }
        undoManager.registerUndo(withTarget: self) { [weak undoManager] model in
            guard
                let undoManager,
                let coordinator = model.playbackCoordinator,
                let redoSnapshot = coordinator.state.queue,
                coordinator.restoreQueueSnapshot(snapshot)
            else {
                return
            }
            model.registerProductionQueueUndo(
                restoring: redoSnapshot,
                actionName: actionName,
                undoManager: undoManager
            )
        }
        undoManager.setActionName(actionName)
    }
}
