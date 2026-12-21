@testable import Cadence
import Foundation
import Synchronization
import Testing

struct LibraryActivityTests {
    @Test("Imported text must fit the configured read limit")
    func boundsImportedText() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data("abcd".utf8)
        try data.write(to: url)
        #expect(try BoundedFileReader.read(url, maximumBytes: 4) == data)
        #expect(throws: BoundedFileReader.ReadError.tooLarge) {
            try BoundedFileReader.read(url, maximumBytes: 3)
        }
    }

    @Test("Switching off shuffle preserves history, removals and manually queued tracks")
    func preservesQueue() {
        let playedTrack = UUID()
        let removedTrack = UUID()
        let upcomingTrack = UUID()
        let currentTrack = UUID()
        let manual = UUID()
        var queue = PlaybackQueueState(
            source: .allTracks,
            orderedTrackIDs: [playedTrack, currentTrack, upcomingTrack, removedTrack],
            startingAt: currentTrack,
            isShuffled: true
        )
        let removed = queue.removeUpNext([removedTrack])
        let queued = queue.playNext([manual])
        #expect(removed)
        #expect(queued)
        var random = SystemRandomNumberGenerator()
        queue.setShuffled(false, canonicalOrder: [playedTrack, currentTrack, manual, upcomingTrack], using: &random)
        #expect(queue.previouslyPlayedTrackIDs == [playedTrack])
        #expect(queue.upNextTrackIDs == [manual, upcomingTrack])
        #expect(queue.currentTrackID == currentTrack)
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

    @Test("Clearing temporary cache preserves active playback and nearby offline files")
    func clearTemporaryCache() async throws {
        let name = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        let temporary = root.appending(path: "Cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Offline.flac")
        let oldCopy = temporary.appending(path: "Unused.flac")
        let content = Data(repeating: 1, count: 512)
        try content.write(to: source)
        try content.write(to: oldCopy)

        let cache = CloudPlaybackCache(directory: temporary)
        let cached = try await cache.prepare(source, hash: "test")
        let active = try #require(cached)
        #expect(try await cache.bytesOnDisk() == 1024)
        #expect(try await cache.clean(clearing: true) == 512)
        #expect(!FileManager.default.fileExists(atPath: oldCopy.path))
        #expect(try Data(contentsOf: active.url) == content)
        #expect(try Data(contentsOf: source) == content)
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
