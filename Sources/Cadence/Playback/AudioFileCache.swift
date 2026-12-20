import Foundation
import QenTerraFoundation

final class PlaybackTemporaryAudio: Hashable, Sendable {
    let url: URL

    init(_ url: URL) {
        self.url = url
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    static func == (lhs: PlaybackTemporaryAudio, rhs: PlaybackTemporaryAudio) -> Bool {
        lhs.url == rhs.url
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
}

struct AudioFileStamp: Codable, Equatable, Sendable {
    let path: String
    let size: Int64
    let modified: Date
    let inode: UInt64

    init(url: URL) throws {
        path = url.standardizedFileURL.path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else {
            throw CocoaError(.fileReadUnknown)
        }
        self.size = size
        self.modified = modified
        inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    }

    var key: String {
        let identity = "\(size):\(modified.timeIntervalSinceReferenceDate.bitPattern):\(inode):\(path)"
        return ContentHasher().sha256(of: Data(identity.utf8))
    }
}

enum AudioCacheLocation {
    private struct Entry {
        let url: URL
        let date: Date
        let size: Int64
    }

    static func directory(_ name: String) throws -> URL {
        let root = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = root.appending(path: "Cadence/Audio/" + name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func prune(
        directory: URL, fileExtension: String, keeping newest: URL, capacity: Int, bytes limit: Int64
    ) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        ) else { return }
        let files = entries.compactMap { url -> Entry? in
            guard url.pathExtension == fileExtension, let values = try? url.resourceValues(forKeys: keys) else {
                return nil
            }
            return Entry(url: url, date: values.contentModificationDate ?? .distantPast,
                         size: Int64(values.fileSize ?? 0))
        }.sorted { $0.date > $1.date }
        var used: Int64 = files.first { $0.url == newest }?.size ?? 0
        var count = 1
        for file in files where file.url != newest {
            if count >= capacity || file.size > limit - used {
                try? FileManager.default.removeItem(at: file.url)
            } else {
                used += file.size
                count += 1
            }
        }
    }
}

actor AudioRenderCache {
    static let shared = AudioRenderCache()
    private var workers: [String: Task<URL, Error>] = [:]

    func prepare(_ track: ResolvedPlaybackTrack) async throws -> ResolvedPlaybackTrack {
        guard track.needsAudioRendering else { return track }
        if track.belongsToCloudLibrary || track.cachedMedia != nil {
            return try await temporaryNativeAudio(track)
        }
        let stamp = try AudioFileStamp(url: track.playbackURL)
        let key = stamp.key
        let source = track.playbackURL
        let worker: Task<URL, Error>
        if let pending = workers[key] {
            worker = pending
        } else {
            worker = Task.detached(priority: .userInitiated) { try Self.render(source, stamp: stamp, key: key) }
            workers[key] = worker
        }
        let result = await worker.result
        workers[key] = nil
        try Task.checkCancellation()
        guard let rendered = try? result.get() else {
            throw PlaybackFailure(trackID: track.track.id, message: "Cadence could not decode this audio file.")
        }
        var resultTrack = track
        resultTrack.renderedMediaURL = rendered
        return resultTrack
    }

    private func temporaryNativeAudio(_ track: ResolvedPlaybackTrack) async throws -> ResolvedPlaybackTrack {
        let source = track.playbackURL
        let work = Task.detached(priority: .userInitiated) { () throws -> PlaybackTemporaryAudio in
            let directory = try AudioCacheLocation.directory("Native-Temporary")
            let output = directory.appending(path: UUID().uuidString + ".caf")
            let lifetime = PlaybackTemporaryAudio(output)
            let success = source.withUnsafeFileSystemRepresentation { input in
                output.withUnsafeFileSystemRepresentation { destination in
                    cadence_render_caf(input, destination) { Task.isCancelled }
                }
            }
            try Task.checkCancellation()
            guard success else { throw CocoaError(.fileReadCorruptFile) }
            return lifetime
        }
        let audio = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
        try Task.checkCancellation()
        var result = track
        result.renderedMediaURL = audio.url
        result.temporaryAudio = audio
        return result
    }

    private static func render(_ source: URL, stamp: AudioFileStamp, key: String) throws -> URL {
        let directory = try AudioCacheLocation.directory("Decoded-v1")
        let destination = directory.appending(path: key + ".caf")
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
            return destination
        }
        let temporary = directory.appending(path: UUID().uuidString + ".partial")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let success = source.withUnsafeFileSystemRepresentation { input in
            temporary.withUnsafeFileSystemRepresentation { output in
                cadence_render_caf(input, output) { Task.isCancelled }
            }
        }
        guard success, try AudioFileStamp(url: source) == stamp else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.moveItem(at: temporary, to: destination)
        AudioCacheLocation.prune(
            directory: directory,
            fileExtension: "caf",
            keeping: destination,
            capacity: 16,
            bytes: 4 * 1024 * 1024 * 1024
        )
        return destination
    }
}
