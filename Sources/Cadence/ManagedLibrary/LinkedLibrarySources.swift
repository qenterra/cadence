import Foundation
import Observation
import QenTerraFoundation

struct LinkedMediaPath: Sendable {
    let sourceID: UUID
    let relativePath: String

    init?(_ value: String) {
        let parts = value.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "Sources", let id = UUID(uuidString: String(parts[1])),
              !parts[2].isEmpty,
              parts[2].split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else { return nil }
        sourceID = id
        relativePath = String(parts[2])
    }

    var storedPath: String { "Sources/\(sourceID.uuidString)/\(relativePath)" }

    func resolve(in root: URL) -> URL? {
        let canonicalRoot = root.resolvingSymlinksInPath()
        let url = canonicalRoot.appending(path: relativePath, directoryHint: .notDirectory)
        guard url.resolvingSymlinksInPath().pathComponents.starts(with: canonicalRoot.pathComponents) else { return nil }
        return url
    }
}

struct LinkedMusicFolder: Codable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var bookmark: Data?
    var inspected: [String: String] = [:]
}

@MainActor
@Observable
final class LinkedLibrarySources {
    private(set) var folders: [LinkedMusicFolder] = []
    private(set) var roots: [UUID: URL] = [:]
    private(set) var errors: [UUID: String] = [:]
    private(set) var isScanning = false

    @ObservationIgnored private var identity: UUID?
    @ObservationIgnored private var settingsURL: URL?
    @ObservationIgnored private var repository: LibraryRepository?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var scanned: (@MainActor @Sendable (Bool) async -> Void)?
    @ObservationIgnored private var lastScan: ScanState?

    private struct ScanState: Equatable {
        let roots: [UUID: URL]
        let paths: Set<String>
        let failedRoots: Set<UUID>
    }

    func configure(
        identity: LibraryIdentity, repository: LibraryRepository, scanned: @escaping @MainActor @Sendable (Bool) async -> Void
    ) {
        self.repository = repository
        self.scanned = scanned
        if self.identity == identity.id {
            refresh()
            return
        }
        stop()
        self.identity = identity.id
        guard let local = try? LocalLibraryCatalogLocation.currentUser(identity: identity) else { return }
        settingsURL = local.rootURL.appending(path: "LinkedFolders.json")
        if let settingsURL, let data = try? Data(contentsOf: settingsURL),
           let saved = try? JSONDecoder().decode([LinkedMusicFolder].self, from: data) {
            folders = saved
            for folder in folders { open(folder) }
        }
        startMonitoring()
    }

    func stop() {
        worker?.cancel()
        worker = nil
        for url in roots.values { url.stopAccessingSecurityScopedResource() }
        roots = [:]
        folders = []
        errors = [:]
        isScanning = false
        identity = nil
        settingsURL = nil
        lastScan = nil
    }

    func connect(_ url: URL, replacing sourceID: UUID? = nil) throws {
        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        let id = sourceID ?? UUID()
        let old = folders
        let folder = LinkedMusicFolder(id: id, name: url.lastPathComponent, bookmark: bookmark)
        folders.removeAll { $0.id == id }
        folders.append(folder)
        do {
            try save()
        } catch {
            folders = old
            throw error
        }
        roots.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
        open(folder)
        startMonitoring()
    }

    func forget(_ id: UUID) throws {
        let old = folders
        if let index = folders.firstIndex(where: { $0.id == id }) {
            folders[index].bookmark = nil
        }
        do {
            try save()
        } catch {
            folders = old
            throw error
        }
        roots.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
        startMonitoring()
    }

    func refresh() { startMonitoring() }

    func suspend() async {
        let current = worker
        worker = nil
        current?.cancel()
        await current?.value
        isScanning = false
    }

    func sourceURL(for path: LinkedMediaPath) -> URL? {
        roots[path.sourceID].flatMap { path.resolve(in: $0) }
    }

    private func open(_ folder: LinkedMusicFolder) {
        guard let bookmark = folder.bookmark else { return }
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale, url.startAccessingSecurityScopedResource() else {
                throw ManagedLibraryError.musicDirectoryUnavailable
            }
            errors[folder.id] = nil
            roots[folder.id] = url
        } catch {
            errors[folder.id] = error.localizedDescription
        }
    }

    private func save() throws {
        guard let settingsURL else { throw ManagedLibraryError.musicDirectoryUnavailable }
        try JSONEncoder().encode(folders).write(to: settingsURL, options: .atomic)
    }

    private func startMonitoring() {
        worker?.cancel()
        worker = nil
        guard let repository, let identity else { return }
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.identity == identity else { return }
                await scan(repository, identity: identity)
                guard !roots.isEmpty else { return }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private func scan(_ repository: LibraryRepository, identity: UUID) async {
        isScanning = true
        defer { if !Task.isCancelled, self.identity == identity { isScanning = false } }
        var changed = false
        var paths: Set<String> = []
        var failedRoots: Set<UUID> = []
        do {
            let entries = try await repository.libraryMediaEntries(linkedOnly: true)
            let sourceIDs = Set(entries.compactMap { LinkedMediaPath($0.path)?.sourceID })
            let knownIDs = Set(folders.map(\.id))
            for id in sourceIDs.subtracting(knownIDs) {
                folders.append(LinkedMusicFolder(id: id, name: String(localized: "Linked music folder"), bookmark: nil))
            }
            var changedFolderState = false
            for folder in folders {
                try Task.checkCancellation()
                guard let url = roots[folder.id] else { continue }
                do {
                    let result = try await LinkedFolderScanner.shared.scan(folder, root: url)
                    try Task.checkCancellation()
                    guard self.identity == identity else { return }
                    paths.formUnion(result.paths)
                    if !result.entries.isEmpty {
                        let count = try await repository.commitLinkedMusic(
                            result.entries, sourceName: folder.name, presentPaths: result.paths
                        )
                        changed = changed || count > 0
                    }
                    guard !Task.isCancelled, self.identity == identity else { return }
                    if let index = folders.firstIndex(where: { $0.id == folder.id }), !result.stamps.isEmpty {
                        folders[index].inspected.merge(result.stamps) { _, latest in latest }
                        changedFolderState = true
                    }
                    errors[folder.id] = result.failedCount == 0 ? nil : String(localized: "\(result.failedCount) files could not be indexed.")
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.identity == identity else { return }
                    failedRoots.insert(folder.id)
                    errors[folder.id] = error.localizedDescription
                }
            }
            if folders.map(\.id).contains(where: { !knownIDs.contains($0) }) || changedFolderState {
                try save()
            }
            guard !Task.isCancelled, self.identity == identity else { return }
            let state = ScanState(roots: roots, paths: paths, failedRoots: failedRoots)
            if changed || lastScan != state {
                lastScan = state
                await scanned?(changed)
            }
        } catch {
            if !Task.isCancelled, self.identity == identity {
                for id in roots.keys { errors[id] = error.localizedDescription }
            }
        }
    }
}

private actor LinkedFolderScanner {
    static let shared = LinkedFolderScanner()

    struct Result: Sendable {
        var entries: [ManagedImportManifest.Entry] = []
        var stamps: [String: String] = [:]
        var paths: Set<String> = []
        var failedCount = 0
    }

    func scan(_ folder: LinkedMusicFolder, root: URL) async throws -> Result {
        let files = try await SourceScanner().scan(source: ImportSource(urls: [root]))
        let reader = MetadataReader()
        let hasher = ContentHasher()
        var result = Result()
        for file in files {
            try Task.checkCancellation()
            guard case .audio = file.kind,
                  let path = LinkedMediaPath("Sources/\(folder.id.uuidString)/\(file.relativePath)") else { continue }
            result.paths.insert(path.storedPath)
            guard let stamp = try? AudioFileStamp(url: file.url) else {
                result.failedCount += 1
                continue
            }
            guard folder.inspected[path.relativePath] != stamp.key else { continue }
            do {
                let metadata = try await reader.read(url: file.url)
                let hash = try await hasher.sha256(of: file.url)
                guard try AudioFileStamp(url: file.url) == stamp else { continue }
                let ext = file.url.pathExtension.lowercased()
                result.entries.append(.init(
                    trackID: UUID(), sourceAudioPath: file.url.path, sourceLyricPath: nil,
                    originalFilename: file.url.lastPathComponent, originalExtension: ext,
                    metadata: .init(metadata), expectedAudioHash: hash, sizeInBytes: stamp.size,
                    relativeMediaPath: path.storedPath, lyric: nil, artwork: nil,
                    state: .copied, failureReason: nil
                ))
                result.stamps[path.relativePath] = stamp.key
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.failedCount += 1
            }
        }
        return result
    }
}
