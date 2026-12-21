import Foundation
import Observation
import QenTerraFoundation

enum CloudOfflineSelection: Codable, Hashable, Sendable {
    case track(UUID)
    case album(UUID)
    case playlist(UUID)
}

struct CloudOfflineDownload: Identifiable, Sendable {
    let id: CloudOfflineSelection
    let title: String
    let available: Int
    let tracks: Int
}

@MainActor
@Observable
final class CloudOfflineLibrary {
    private(set) var selections: Set<CloudOfflineSelection> = []
    private(set) var status: String?
    private(set) var canRetry = false
    private(set) var cacheDirectory: URL?
    private(set) var downloadList: [CloudOfflineDownload] = []
    var linkedRoots: [UUID: URL] = [:]

    @ObservationIgnored private var package: ManagedLibraryPackage?
    @ObservationIgnored private var repository: LibraryRepository?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var needsRefresh = false

    func configure(package: ManagedLibraryPackage?, identity: LibraryIdentity?, repository: LibraryRepository?) {
        worker?.cancel()
        worker = nil
        generation = UUID()
        self.package = package
        self.repository = repository
        selections = []
        cacheDirectory = nil
        status = nil
        canRetry = false
        needsRefresh = false
        downloadList = []
        guard let package else { return }
        do {
            let identity = try identity ?? package.readIdentity()
            let local = try LocalLibraryCatalogLocation.currentUser(identity: identity)
            let directory = local.rootURL.appending(path: "Offline", directoryHint: .isDirectory)
            try LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL)
                .ensureDirectoryChain(to: directory, fileManager: .default)
            let selectionFile = Self.selectionFile(in: directory)
            if FileManager.default.fileExists(atPath: selectionFile.path) {
                selections = try JSONDecoder().decode(
                    Set<CloudOfflineSelection>.self,
                    from: Data(contentsOf: selectionFile)
                )
            }
            cacheDirectory = directory
            if !selections.isEmpty {
                refresh()
            }
        } catch {
            status = error.localizedDescription
        }
    }

    func toggle(_ selection: CloudOfflineSelection) {
        guard let cacheDirectory else { return }
        var updated = selections
        if updated.remove(selection) == nil {
            updated.insert(selection)
        }
        do {
            try JSONEncoder().encode(updated).write(to: Self.selectionFile(in: cacheDirectory), options: .atomic)
            selections = updated
            worker?.cancel()
            worker = nil
            generation = UUID()
            refresh()
        } catch {
            status = error.localizedDescription
        }
    }

    func libraryDidChange() {
        if !selections.isEmpty {
            refresh()
        }
    }

    func localCopy(for track: PlaybackTrack) -> URL? {
        guard let cacheDirectory,
              let copy = CloudOfflineCache.copyURL(for: track, in: cacheDirectory),
              FileManager.default.fileExists(atPath: copy.path) else { return nil }
        return copy
    }

    func refreshDownloadList() async {
        guard let repository, let cacheDirectory else { return }
        let generation = generation
        let files = await CloudOfflineCache.shared.downloadedFilenames(in: cacheDirectory)
        var list: [CloudOfflineDownload] = []
        for selection in selections {
            guard !Task.isCancelled, self.generation == generation else { return }
            let tracks = await (try? repository.offlinePlaybackTracks(for: [selection])) ?? []
            let title = await (try? repository.offlineSelectionName(selection)) ??
                String(localized: "Unavailable Selection")
            let available = await CloudOfflineCache.shared.availableCount(for: tracks, filenames: files)
            list.append(CloudOfflineDownload(id: selection, title: title, available: available, tracks: tracks.count))
        }
        guard self.generation == generation else { return }
        downloadList = list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func refresh() {
        guard let directory = cacheDirectory, let package, let repository else { return }
        needsRefresh = true
        guard worker == nil else { return }
        let generation = generation
        canRetry = false
        worker = Task { [weak self] in
            guard let self else { return }
            do {
                while needsRefresh {
                    needsRefresh = false
                    try await Task.sleep(for: .milliseconds(500))
                    let selections = selections
                    let tracks = try await repository.offlinePlaybackTracks(for: selections)
                    try await CloudOfflineCache.shared.update(
                        tracks,
                        package: package,
                        cacheDirectory: directory,
                        linkedRoots: linkedRoots
                    ) { [weak self] completed, total in
                        await MainActor.run {
                            guard let self, self.generation == generation else { return }
                            if completed < total {
                                self.status = String(
                                    localized: "Downloading music for offline playback (\(completed) of \(total))"
                                )
                            }
                        }
                    }
                    guard self.generation == generation else { return }
                    status = if selections.isEmpty {
                        nil
                    } else {
                        String(localized: "\(tracks.count) tracks available offline")
                    }
                }
                worker = nil
            } catch {
                guard self.generation == generation, !Task.isCancelled else { return }
                status = error.localizedDescription
                canRetry = true
                worker = nil
            }
        }
    }

    nonisolated static func filename(id: UUID, hash: String?, path: String) -> String {
        "\(id.uuidString)-\(hash ?? "legacy").\(URL(fileURLWithPath: path).pathExtension.lowercased())"
    }

    private static func selectionFile(in directory: URL) -> URL {
        directory.appending(path: "Selections.json", directoryHint: .notDirectory)
    }
}

private actor CloudOfflineCache {
    static let shared = CloudOfflineCache()

    func downloadedFilenames(in directory: URL) -> Set<String> {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let contents = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )
        return Set((contents ?? []).compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return url.lastPathComponent
        })
    }

    func availableCount(for tracks: [PlaybackTrack], filenames: Set<String>) -> Int {
        tracks.count { track in
            Self.copyFilename(for: track).map(filenames.contains) ?? false
        }
    }

    func update(
        _ tracks: [PlaybackTrack], package: ManagedLibraryPackage, cacheDirectory: URL, linkedRoots: [UUID: URL],
        progress: @Sendable (Int, Int) async -> Void
    ) async throws {
        let fileManager = FileManager.default
        let expected = Dictionary(uniqueKeysWithValues: tracks.compactMap { track in
            Self.copyURL(for: track, in: cacheDirectory).map { ($0, track) }
        })
        let existing = try fileManager.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
        for file in existing where file.lastPathComponent != "Selections.json" && expected[file] == nil {
            try Task.checkCancellation()
            try fileManager.removeItem(at: file)
        }

        let missing = expected.filter { !fileManager.fileExists(atPath: $0.key.path) }
        await progress(0, missing.count)
        var firstFailure: (any Error)?
        var completed = 0
        for asset in missing {
            try Task.checkCancellation()
            do {
                let path = asset.value.relativeMediaPath
                let source: URL
                if let link = LinkedMediaPath(path) {
                    guard let root = linkedRoots[link.sourceID], let url = link.resolve(in: root) else {
                        throw CloudDriveError.unavailable(asset.value.title)
                    }
                    source = url
                } else {
                    source = try package.location.resolve(relativePath: path)
                }
                if LinkedMediaPath(path) == nil || CloudDriveAccess.contains(source.deletingLastPathComponent()) {
                    try await CloudDriveAccess.live.materialize(source)
                }
                try await install(source: source, at: asset.key, track: asset.value, cacheDirectory: cacheDirectory)
                completed += 1
                await progress(completed, missing.count)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstFailure == nil {
                    firstFailure = error
                }
            }
        }
        if let firstFailure {
            throw firstFailure
        }
    }

    private func install(source: URL, at destination: URL, track: PlaybackTrack, cacheDirectory: URL) async throws {
        let fileManager = FileManager.default
        let staged = cacheDirectory.appending(path: ".\(UUID().uuidString).partial")
        defer { try? fileManager.removeItem(at: staged) }
        try fileManager.copyItem(at: source, to: staged)
        let stagedHash = try await ContentHasher().sha256(of: staged)
        let expectedHash: String = if let contentHash = track.contentHash {
            contentHash
        } else {
            try await ContentHasher().sha256(of: source)
        }
        guard stagedHash == expectedHash else {
            throw LibraryRelocationError.verificationFailed(track.relativeMediaPath)
        }
        try Task.checkCancellation()
        try fileManager.moveItem(at: staged, to: destination)
    }

    nonisolated static func copyURL(for track: PlaybackTrack, in directory: URL) -> URL? {
        copyFilename(for: track).map { directory.appending(path: $0, directoryHint: .notDirectory) }
    }

    private nonisolated static func copyFilename(for track: PlaybackTrack) -> String? {
        let suffix = URL(fileURLWithPath: track.relativeMediaPath).pathExtension.lowercased()
        guard SupportedAudioFormat(pathExtension: suffix) != nil else { return nil }
        let hash = track.contentHash ?? "legacy"
        guard hash == "legacy" || (hash.utf8.count == 64 && hash.utf8.allSatisfy {
            (48 ... 57).contains($0) || (97 ... 102).contains($0)
        }) else { return nil }
        return CloudOfflineLibrary.filename(id: track.id, hash: hash, path: track.relativeMediaPath)
    }
}
