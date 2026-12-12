import Foundation

@MainActor
final class ManagedPlaybackTrackResolver: PlaybackTrackResolving {
    private let librarySession: LibrarySession
    private let fileManager: FileManager

    init(
        librarySession: LibrarySession,
        fileManager: FileManager = .default
    ) {
        self.librarySession = librarySession
        self.fileManager = fileManager
    }

    func resolve(
        trackIDs: [UUID]
    ) async throws -> [ResolvedPlaybackTrack] {
        let requestedIDs = PlaybackTrackResolution.orderedUniqueIDs(trackIDs)
        guard let location = librarySession.location else {
            throw PlaybackFailure(
                trackID: requestedIDs.first,
                message: "The Cadence library is not available."
            )
        }
        let repository: LibraryRepository
        do {
            repository = try librarySession.store.requireRepository()
        } catch {
            throw PlaybackFailure(
                trackID: requestedIDs.first,
                message: error.localizedDescription
            )
        }

        let tracks = try await repository.playbackTracks(ids: requestedIDs)
        var resolved: [ResolvedPlaybackTrack] = []
        let cloud = location.usesCloudDrive
        for track in tracks {
            if cloud, let local = librarySession.store.cloudOfflineLibrary.localCopy(for: track) {
                resolved.append(ResolvedPlaybackTrack(track: track, mediaURL: local))
                continue
            }
            if let url = try? location.resolve(
                   relativePath: track.relativeMediaPath,
                   directoryHint: .notDirectory
               ),
               cloud || fileManager.fileExists(atPath: url.path) {
                resolved.append(
                    ResolvedPlaybackTrack(track: track, mediaURL: url, needsCloudDownload: cloud)
                )
            }
        }
        let byID = PlaybackTrackResolution.index(resolved)
        return requestedIDs.compactMap { byID[$0] }
    }
}
