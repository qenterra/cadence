import CryptoKit
import Foundation

struct CloudCachePolicy: Equatable, Sendable {
    static let sizeKey = "cloudPlaybackCache.limitGB"
    static let retentionKey = "cloudPlaybackCache.retentionDays"
    static let sizeChoices = [1, 2, 5, 10, 25, 50]
    static let retentionChoices = [7, 14, 30]

    let gigabytes: Int
    let days: Int

    static func current(in defaults: UserDefaults = .standard) -> Self {
        let size = defaults.integer(forKey: sizeKey)
        let retention = defaults.integer(forKey: retentionKey)
        return Self(
            gigabytes: sizeChoices.contains(size) ? size : 5,
            days: retentionChoices.contains(retention) ? retention : 14
        )
    }

    var maxBytes: Int64 { Int64(gigabytes) * 1_000_000_000 }
}

final class CloudCachedMedia: Sendable, Hashable {
    let url: URL

    init(url: URL) { self.url = url }

    deinit {
        let url = url
        Task { await CloudPlaybackCache.shared.release(url) }
    }

    static func == (lhs: CloudCachedMedia, rhs: CloudCachedMedia) -> Bool { lhs.url == rhs.url }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

actor CloudPlaybackCache {
    static let shared = CloudPlaybackCache()

    private var users: [URL: Int] = [:]
    private var downloads: [URL: Task<Bool, Error>] = [:]

    func prepare(_ source: URL, hash: String?) async throws -> CloudCachedMedia? {
        guard let root = try? cacheRoot() else {
            try await CloudDriveAccess.live.materialize(source)
            return nil
        }
        let target = Self.cacheURL(for: source, hash: hash, root: root)
        if FileManager.default.fileExists(atPath: target.path) {
            return retain(target)
        }
        let worker: Task<Bool, Error>
        if let download = downloads[target] {
            worker = download
        } else {
            worker = Task {
                try await CloudDriveAccess.live.materialize(source)
                return (try? insert(source: source, target: target, root: root, policy: .current())) ?? false
            }
            downloads[target] = worker
        }
        defer { downloads[target] = nil }
        guard try await worker.value else { return nil }
        try Task.checkCancellation()
        return retain(target)
    }

    func release(_ url: URL) {
        let count = (users[url] ?? 1) - 1
        users[url] = count > 0 ? count : nil
        _ = try? clean()
    }

    @discardableResult
    func clean(clearing: Bool = false) throws -> Int64 {
        let root = try cacheRoot()
        return try prune(root, policy: .current(), clearing: clearing)
    }

    func bytesOnDisk() throws -> Int64 {
        try entries(cacheRoot()).reduce(0) { $0 + $1.bytes }
    }

    func existingKeys() throws -> Set<String> {
        try Set(entries(cacheRoot()).map(\.url.lastPathComponent))
    }

    nonisolated static func key(for source: URL, hash: String?) -> String {
        let signature = source.standardizedFileURL.path + "\n" + (hash ?? "")
        let digest = SHA256.hash(data: Data(signature.utf8)).map { String(format: "%02x", $0) }.joined()
        return digest + "." + source.pathExtension.lowercased()
    }

    private func cacheRoot() throws -> URL {
        let root = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Cadence/CloudPlayback", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private nonisolated static func cacheURL(for source: URL, hash: String?, root: URL) -> URL {
        root.appending(path: key(for: source, hash: hash), directoryHint: .notDirectory)
    }

    private func retain(_ url: URL) -> CloudCachedMedia {
        users[url, default: 0] += 1
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return CloudCachedMedia(url: url)
    }

    private func insert(source: URL, target: URL, root: URL, policy: CloudCachePolicy) throws -> Bool {
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, Int64(size) <= policy.maxBytes else { return false }
        let used = try prune(root, policy: policy, reserving: Int64(size))
        guard used <= policy.maxBytes - Int64(size) else { return false }
        let stage = root.appending(path: ".\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: stage) }
        try FileManager.default.copyItem(at: source, to: stage)
        try FileManager.default.moveItem(at: stage, to: target)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        return true
    }

    private struct Entry {
        let url: URL
        let date: Date
        let bytes: Int64
    }

    private func entries(_ root: URL) throws -> [Entry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]).compactMap { url in
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { return nil }
            return Entry(url: url, date: values.contentModificationDate ?? .distantPast, bytes: Int64(values.fileSize ?? 0))
        }
    }

    private func prune(_ root: URL, policy: CloudCachePolicy, reserving: Int64 = 0, clearing: Bool = false) throws -> Int64 {
        let files = try entries(root).sorted { $0.date < $1.date }
        var used = files.reduce(Int64.zero) { $0 + $1.bytes }
        let cutoff = Date().addingTimeInterval(-Double(policy.days) * 86400)
        for file in files where users[file.url] == nil && downloads[file.url] == nil {
            if clearing || file.date < cutoff || used > policy.maxBytes - reserving {
                try FileManager.default.removeItem(at: file.url)
                used -= file.bytes
            }
        }
        return used
    }
}
