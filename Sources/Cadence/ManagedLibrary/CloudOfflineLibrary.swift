import Foundation
import Observation
import QenTerraFoundation

enum CloudOfflineSelection: Codable, Hashable, Sendable {
    case track(UUID)
    case album(UUID)
    case playlist(UUID)
}

@MainActor
@Observable
final class CloudOfflineLibrary {
    private(set) var selections: Set<CloudOfflineSelection> = []
    private(set) var status: String?
    private(set) var canRetry = false
    private(set) var cacheDirectory: URL?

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
        guard let package else { return }
        do {
            let identity = try identity ?? package.readIdentity()
            let local = try LocalLibraryCatalogLocation.currentUser(identity: identity)
            let directory = local.rootURL.appending(path: "Offline", directoryHint: .isDirectory)
            try LocalCatalogPathGuard(trustedRoot: local.applicationSupportDirectoryURL)
                .ensureDirectoryChain(to: directory, fileManager: .default)
            let selectionFile = Self.selectionFile(in: directory)
            if FileManager.default.fileExists(atPath: selectionFile.path) {
                selections = try JSONDecoder().decode(Set<CloudOfflineSelection>.self, from: Data(contentsOf: selectionFile))
            }
            cacheDirectory = directory
            if !selections.isEmpty { refresh() }
        } catch {
            status = error.localizedDescription
        }
    }

    func toggle(_ selection: CloudOfflineSelection) {
        guard let cacheDirectory else { return }
        var updated = selections
        if updated.remove(selection) == nil { updated.insert(selection) }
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
        if !selections.isEmpty { refresh() }
    }

    func localCopy(for track: PlaybackTrack) -> URL? {
        guard let cacheDirectory,
              let copy = CloudOfflineCache.copyURL(for: track, in: cacheDirectory),
              FileManager.default.fileExists(atPath: copy.path) else { return nil }
        return copy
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
                    try await CloudOfflineCache.shared.update(tracks, package: package, cacheDirectory: directory) {
                        [weak self] completed, total in
                        await MainActor.run {
                            guard let self, self.generation == generation else { return }
                            if completed < total {
                                self.status = String(localized: "Downloading music for offline playback (\(completed) of \(total))")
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

    private static func selectionFile(in directory: URL) -> URL {
        directory.appending(path: "Selections.json", directoryHint: .notDirectory)
    }
}

private actor CloudOfflineCache {
    static let shared = CloudOfflineCache()

    func update(
        _ tracks: [PlaybackTrack], package: ManagedLibraryPackage, cacheDirectory: URL,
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
        for (index, asset) in missing.enumerated() {
            try Task.checkCancellation()
            let source = try package.location.resolve(relativePath: asset.value.relativeMediaPath)
            try await CloudDriveAccess.live.materialize(source)
            let staged = cacheDirectory.appending(path: ".\(UUID().uuidString).partial")
            defer { try? fileManager.removeItem(at: staged) }
            try fileManager.copyItem(at: source, to: staged)
            let stagedHash = try await ContentHasher().sha256(of: staged)
            let expectedHash: String = if let contentHash = asset.value.contentHash {
                contentHash
            } else {
                try await ContentHasher().sha256(of: source)
            }
            guard stagedHash == expectedHash else {
                throw LibraryRelocationError.verificationFailed(asset.value.relativeMediaPath)
            }
            try Task.checkCancellation()
            try fileManager.moveItem(at: staged, to: asset.key)
            await progress(index + 1, missing.count)
        }
    }

    nonisolated static func copyURL(for track: PlaybackTrack, in directory: URL) -> URL? {
        let suffix = URL(fileURLWithPath: track.relativeMediaPath).pathExtension.lowercased()
        guard SupportedAudioFormat(pathExtension: suffix) != nil else { return nil }
        let hash = track.contentHash ?? "legacy"
        guard hash == "legacy" || (hash.utf8.count == 64 && hash.utf8.allSatisfy {
            (48 ... 57).contains($0) || (97 ... 102).contains($0)
        }) else { return nil }
        return directory.appending(path: "\(track.id.uuidString)-\(hash).\(suffix)", directoryHint: .notDirectory)
    }
}
