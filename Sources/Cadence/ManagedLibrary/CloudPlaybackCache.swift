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

    var maxBytes: Int64 {
        Int64(gigabytes) * 1_000_000_000
    }
}

final class CloudCachedMedia: Sendable, Hashable {
    let url: URL
    private let cache: CloudPlaybackCache

    fileprivate init(url: URL, cache: CloudPlaybackCache) {
        self.url = url
        self.cache = cache
    }

    deinit {
        let url = url
        let cache = cache
        Task { await cache.release(url) }
    }

    static func == (lhs: CloudCachedMedia, rhs: CloudCachedMedia) -> Bool {
        lhs.url == rhs.url
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
}

actor CloudPlaybackCache {
    static let shared = CloudPlaybackCache()

    private let directory: URL?
    private var inventory: [URL: Entry] = [:]
    private var loadedRoot: URL?
    private var usedBytes: Int64 = 0
    private var users: [URL: Int] = [:]
    private var downloads: [URL: Download] = [:]
    private var pendingClear: Set<URL> = []

    init(directory: URL? = nil) {
        self.directory = directory
    }

    func prepare(_ source: URL, hash: String?) async throws -> CloudCachedMedia? {
        guard let root = try? loadInventoryIfNeeded() else {
            try await CloudDriveAccess.live.materialize(source)
            return nil
        }
        let target = root.appending(path: Self.key(for: source, hash: hash), directoryHint: .notDirectory)
        if let entry = try? entry(at: target) {
            return retain(target, bytes: entry.bytes)
        }
        removeFromInventory(target)
        let worker: Task<Int64?, Error>
        if let download = downloads[target] {
            worker = download.task
            downloads[target]?.waiters += 1
        } else {
            worker = Task {
                try await CloudDriveAccess.live.materialize(source)
                return try? insert(source: source, target: target, root: root, policy: .current())
            }
            downloads[target] = Download(task: worker, waiters: 1)
        }
        defer {
            downloads[target]?.waiters -= 1
            if downloads[target]?.waiters == 0 {
                downloads[target] = nil
            }
            finishUse(of: target)
        }
        guard let bytes = try await worker.value else { return nil }
        try Task.checkCancellation()
        return retain(target, bytes: bytes)
    }

    fileprivate func release(_ url: URL) {
        let count = (users[url] ?? 1) - 1
        users[url] = count > 0 ? count : nil
        finishUse(of: url)
    }

    @discardableResult
    func clean(clearing: Bool = false) throws -> Int64 {
        try reloadInventory(at: cacheRoot())
        if clearing {
            pendingClear.formUnion(inventory.keys)
        }
        let policy = CloudCachePolicy.current()
        let cutoff = Date().addingTimeInterval(-Double(policy.days) * 86400)
        for (url, entry) in inventory where !isInUse(url) {
            if entry.date < cutoff || pendingClear.contains(url) {
                try remove(url)
            }
        }
        try makeRoom(upTo: policy.maxBytes)
        return usedBytes
    }

    func bytesOnDisk() throws -> Int64 {
        _ = try loadInventoryIfNeeded()
        return usedBytes
    }

    func existingKeys() throws -> Set<String> {
        _ = try loadInventoryIfNeeded()
        return Set(inventory.keys.map(\.lastPathComponent))
    }

    nonisolated static func key(for source: URL, hash: String?) -> String {
        let signature = source.standardizedFileURL.path + "\n" + (hash ?? "")
        var encoded: [UInt8] = []
        encoded.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(signature.utf8)) {
            encoded.append(hexDigits[Int(byte >> 4)])
            encoded.append(hexDigits[Int(byte & 0x0F)])
        }
        guard let digest = String(bytes: encoded, encoding: .ascii) else {
            preconditionFailure("Hex digits must be ASCII.")
        }
        return digest + "." + source.pathExtension.lowercased()
    }

    private func cacheRoot() throws -> URL {
        if let root = loadedRoot ?? directory {
            return root
        }
        return try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        .appending(path: "Cadence/CloudPlayback", directoryHint: .isDirectory)
    }

    private func loadInventoryIfNeeded() throws -> URL {
        let root = try cacheRoot()
        if loadedRoot == nil || !FileManager.default.fileExists(atPath: root.path) {
            try reloadInventory(at: root)
        }
        return root
    }

    private func retain(_ url: URL, bytes: Int64) -> CloudCachedMedia {
        users[url, default: 0] += 1
        let date = Date()
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        record(Entry(date: date, bytes: bytes), at: url)
        return CloudCachedMedia(url: url, cache: self)
    }

    private func insert(source: URL, target: URL, root: URL, policy: CloudCachePolicy) throws -> Int64? {
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, Int64(size) <= policy.maxBytes else { return nil }
        _ = try loadInventoryIfNeeded()
        let available = policy.maxBytes - Int64(size)
        try makeRoom(upTo: available)
        guard usedBytes <= available else { return nil }
        let stage = root.appending(path: ".\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: stage) }
        try FileManager.default.copyItem(at: source, to: stage)
        guard let stored = try entry(at: stage), stored.bytes <= policy.maxBytes - usedBytes else { return nil }
        try FileManager.default.moveItem(at: stage, to: target)
        record(Entry(date: .now, bytes: stored.bytes), at: target)
        return stored.bytes
    }

    private struct Download {
        let task: Task<Int64?, Error>
        var waiters: Int
    }

    private struct Entry {
        let date: Date
        let bytes: Int64
    }

    private static let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
    ]
    private static let hexDigits = Array("0123456789abcdef".utf8)

    private func entry(at url: URL) throws -> Entry? {
        let values = try url.resourceValues(forKeys: Self.resourceKeys)
        guard values.isRegularFile == true else { return nil }
        return Entry(date: values.contentModificationDate ?? .distantPast, bytes: Int64(values.fileSize ?? 0))
    }

    private func reloadInventory(at root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: Array(Self.resourceKeys), options: [.skipsHiddenFiles]
        )
        var current: [URL: Entry] = [:]
        for url in files {
            if let entry = try? entry(at: url) {
                current[url] = entry
            }
        }
        inventory = current
        usedBytes = current.values.reduce(0) { $0 + $1.bytes }
        pendingClear.formIntersection(current.keys)
        loadedRoot = root
    }

    private func isInUse(_ url: URL) -> Bool {
        users[url] != nil || downloads[url] != nil
    }

    private func finishUse(of url: URL) {
        guard !isInUse(url) else { return }
        if pendingClear.contains(url) {
            try? remove(url)
        }
        try? makeRoom(upTo: CloudCachePolicy.current().maxBytes)
    }

    private func record(_ entry: Entry, at url: URL) {
        usedBytes += entry.bytes - (inventory.updateValue(entry, forKey: url)?.bytes ?? 0)
    }

    private func removeFromInventory(_ url: URL) {
        usedBytes -= inventory.removeValue(forKey: url)?.bytes ?? 0
        pendingClear.remove(url)
    }

    private func remove(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {}
        removeFromInventory(url)
    }

    private func makeRoom(upTo budget: Int64) throws {
        guard usedBytes > budget else { return }
        let inactive = inventory.filter { !isInUse($0.key) }.sorted { $0.value.date < $1.value.date }
        for (url, _) in inactive {
            try remove(url)
            if usedBytes <= budget {
                break
            }
        }
    }
}
