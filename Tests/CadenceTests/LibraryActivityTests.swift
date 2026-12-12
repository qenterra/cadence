@testable import Cadence
import Foundation
import Synchronization
import Testing

struct LibraryActivityTests {
    @Test("Switching off shuffle preserves history, removals and manually queued tracks")
    func preservesQueue() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let d = UUID()
        let manual = UUID()
        var queue = PlaybackQueueState(source: .allTracks, orderedTrackIDs: [a, d, c, b], startingAt: d, isShuffled: true)
        let removed = queue.removeUpNext([b])
        let queued = queue.playNext([manual])
        #expect(removed)
        #expect(queued)
        var random = SystemRandomNumberGenerator()
        queue.setShuffled(false, canonicalOrder: [a, d, manual, c], using: &random)
        #expect(queue.previouslyPlayedTrackIDs == [a])
        #expect(queue.upNextTrackIDs == [manual, c])
        #expect(queue.currentTrackID == d)
    }

    @Test("A stuck provider cannot extend the transfer deadline")
    func stuckCloudTransfersStop() async {
        let transfer = CloudDriveAccess(
            status: { _, _ in
                .init(isUbiquitous: true, isUploaded: false, isDownloaded: false, error: nil, isTransferring: true)
            },
            requestDownload: { _ in },
            pause: { Issue.record("A zero active deadline must stop before polling again") }
        )
        let asset = URL(filePath: "/stalled")
        await #expect(throws: CloudDriveError.self) {
            try await transfer.waitForUploads([asset], idleLimit: .zero, activeLimit: .zero)
        }
        await #expect(throws: CloudDriveError.self) {
            try await transfer.materialize(asset, waitLimit: .zero, activeLimit: .zero)
        }
    }

    @Test("M3U8 preserves Unicode names, order and portable track identifiers")
    func portablePlaylist() throws {
        let base = URL(filePath: "/Music")
        let first = LibraryMediaEntry(id: UUID(), title: "Трек", path: "Media/first.flac", contentHash: "first")
        let second = LibraryMediaEntry(id: UUID(), title: "Test", path: "Media/second.opus", contentHash: "second")
        let data = PlaylistFile.encode(name: "Дорога", tracks: [
            (first, base.appending(path: "Folder/Трек.flac")),
            (second, URL(filePath: "/Volumes/Library/second.opus")),
        ], relativeTo: base)
        let file = try PlaylistFile(data: data)
        #expect(file.name == "Дорога")
        #expect(file.entries.map(\.cadenceID) == [first.id, second.id])
        #expect(file.entries.map(\.digest) == ["first", "second"])
        #expect(file.entries.map(\.path) == ["Folder/Трек.flac", "/Volumes/Library/second.opus"])
        #expect(PlaylistFile.fileURL(for: "https://example.com/song", relativeTo: base) == nil)
    }

    @Test("Linked media rejects traversal outside the bookmarked source")
    func validatesLinkedPaths() {
        let id = UUID()
        let root = URL(filePath: "/Music")
        #expect(LinkedMediaPath("Sources/\(id)/../outside.flac") == nil)
        #expect(LinkedMediaPath("Sources/\(id)/a//song.flac") == nil)
        let valid = LinkedMediaPath("Sources/\(id)/Album 1/song.flac")
        #expect(valid?.resolve(in: root)?.path == "/Music/Album 1/song.flac")
    }
}
