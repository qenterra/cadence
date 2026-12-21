import Foundation

extension CadenceAppModel {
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
}
