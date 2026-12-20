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

    var storedPath: String {
        "Sources/\(sourceID.uuidString)/\(relativePath)"
    }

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
    var pendingDirectories: Set<String>?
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
    @ObservationIgnored private var knownPaths: [UUID: Set<String>] = [:]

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
            for folder in folders {
                open(folder)
            }
        }
        startMonitoring()
    }

    func stop() {
        worker?.cancel()
        worker = nil
        for url in roots.values {
            url.stopAccessingSecurityScopedResource()
        }
        roots = [:]
        folders = []
        errors = [:]
        isScanning = false
        identity = nil
        settingsURL = nil
        lastScan = nil
        knownPaths.removeAll()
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
        knownPaths.removeValue(forKey: id)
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
        knownPaths.removeValue(forKey: id)
        startMonitoring()
    }

    func refresh() {
        startMonitoring()
    }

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
}

extension LinkedLibrarySources {
    private func startMonitoring() {
        worker?.cancel()
        worker = nil
        guard let repository, let identity else { return }
        let monitor = LinkedFolderEvents(roots: Array(roots.values))
        worker = Task { [weak self] in
            let interval: Duration = monitor.isWatching ? .seconds(600) : .seconds(30)
            let fallback = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { return }
                    monitor.requestFullScan()
                }
            }
            defer {
                fallback.cancel()
                monitor.stop()
            }
            await self?.scan(repository, identity: identity, changes: LinkedFolderChangeBatch(requiresFullScan: true))
            guard self?.roots.isEmpty == false else { return }
            for await _ in monitor.events {
                let changes = monitor.takeChanges()
                if Task.isCancelled || self?.identity != identity {
                    return
                }
                if !changes.isEmpty {
                    await self?.scan(repository, identity: identity, changes: changes)
                }
            }
        }
    }

    private func scan(_ repository: LibraryRepository, identity: UUID, changes: LinkedFolderChangeBatch) async {
        isScanning = true
        defer {
            if !Task.isCancelled, self.identity == identity {
                isScanning = false
            }
        }
        var catalogChanged = false
        var failedRoots = lastScan?.failedRoots ?? []
        do {
            var settingsChanged = false
            if changes.requiresFullScan {
                let entries = try await repository.libraryMediaEntries(linkedOnly: true)
                try requireCurrentLibrary(identity)
                settingsChanged = registerMissingFolders(entries)
            }
            for folder in folders {
                guard let url = roots[folder.id] else { continue }
                do {
                    var scopes = changes.requiresFullScan ? nil : changedDirectories(in: url, from: changes.directories)
                    scopes?.formUnion(folder.pendingDirectories ?? [])
                    if scopes?.isEmpty == true {
                        continue
                    }
                    let outcome = try await scanFolder(folder, at: url, scopes: scopes, repository: repository, identity: identity)
                    catalogChanged = catalogChanged || outcome.catalogChanged
                    settingsChanged = settingsChanged || outcome.settingsChanged
                    failedRoots.remove(folder.id)
                } catch is CancellationError {
                    return
                } catch {
                    try requireCurrentLibrary(identity)
                    failedRoots.insert(folder.id)
                    errors[folder.id] = error.localizedDescription
                }
            }
            if settingsChanged {
                try save()
            }
            try requireCurrentLibrary(identity)
            await publishScan(catalogChanged: catalogChanged, failedRoots: failedRoots)
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled, self.identity == identity {
                for id in roots.keys {
                    errors[id] = error.localizedDescription
                }
            }
        }
    }

    private func requireCurrentLibrary(_ identity: UUID) throws {
        try Task.checkCancellation()
        guard self.identity == identity else { throw CancellationError() }
    }

    private func registerMissingFolders(_ entries: [LibraryMediaEntry]) -> Bool {
        let sourceIDs = Set(entries.compactMap { LinkedMediaPath($0.path)?.sourceID })
        let missingIDs = sourceIDs.subtracting(folders.map(\.id))
        for id in missingIDs {
            folders.append(LinkedMusicFolder(id: id, name: String(localized: "Linked music folder"), bookmark: nil))
        }
        return !missingIDs.isEmpty
    }

    private func scanFolder(
        _ folder: LinkedMusicFolder, at url: URL, scopes: Set<String>?, repository: LibraryRepository, identity: UUID
    ) async throws -> (catalogChanged: Bool, settingsChanged: Bool) {
        try requireCurrentLibrary(identity)
        if let scopes, let index = folders.firstIndex(where: { $0.id == folder.id }),
           scopes != folders[index].pendingDirectories {
            folders[index].pendingDirectories = scopes
            try save()
        }
        let result = try await LinkedFolderScanner.shared.scan(folder, root: url, directories: scopes)
        try requireCurrentLibrary(identity)
        let paths = updatedPaths(for: folder.id, in: scopes, scanned: result.paths)
        var count = 0
        if !result.entries.isEmpty {
            count = try await repository.commitLinkedMusic(result.entries, sourceName: folder.name, presentPaths: paths)
        }
        try requireCurrentLibrary(identity)
        knownPaths[folder.id] = paths
        errors[folder.id] = result.failedCount == 0
            ? nil : String(localized: "\(result.failedCount) files could not be indexed.")
        return (count > 0, updateFolder(folder.id, with: result, isFullScan: scopes == nil))
    }

    private func updatedPaths(for id: UUID, in scopes: Set<String>?, scanned: Set<String>) -> Set<String> {
        guard let scopes else { return scanned }
        let prefixes = scopes.map { "Sources/\(id.uuidString)/\($0)/" }
        let untouched = knownPaths[id, default: []].filter { path in !prefixes.contains(where: path.hasPrefix) }
        return scanned.union(untouched)
    }

    private func updateFolder(_ id: UUID, with result: LinkedFolderScanner.Result, isFullScan: Bool) -> Bool {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        let previousCount = folders[index].inspected.count
        if isFullScan, result.failedCount == 0, previousCount > 0 {
            let prefix = "Sources/\(id.uuidString)/"
            folders[index].inspected = folders[index].inspected.filter { path, _ in
                result.paths.contains(prefix + path)
            }
        }
        let removedStamps = folders[index].inspected.count != previousCount
        folders[index].inspected.merge(result.stamps) { _, latest in latest }
        let completedPendingScan = result.failedCount == 0 && folders[index].pendingDirectories != nil
        if completedPendingScan {
            folders[index].pendingDirectories = nil
        }
        return removedStamps || completedPendingScan || !result.stamps.isEmpty
    }

    private func publishScan(catalogChanged: Bool, failedRoots: Set<UUID>) async {
        let paths = knownPaths.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        let state = ScanState(roots: roots, paths: paths, failedRoots: failedRoots.intersection(roots.keys))
        guard catalogChanged || lastScan != state else { return }
        lastScan = state
        await scanned?(catalogChanged)
    }

    private func changedDirectories(in root: URL, from paths: Set<String>) -> Set<String>? {
        let path = root.resolvingSymlinksInPath().path
        let prefix = path.hasSuffix("/") ? path : path + "/"
        if paths.contains(path) {
            return nil
        }
        let relative = paths.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.sorted()
        var scopes: Set<String> = []
        for directory in relative where !directory.isEmpty {
            if !scopes.contains(where: { directory.hasPrefix($0 + "/") }) {
                scopes.insert(directory)
            }
        }
        return scopes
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

    func scan(_ folder: LinkedMusicFolder, root: URL, directories: Set<String>?) async throws -> Result {
        var result = Result()
        let scanner = SourceScanner()
        for directory in directories?.sorted() ?? [""] {
            let scanRoot: URL
            if directory.isEmpty {
                scanRoot = root
            } else {
                guard let url = try scopedDirectory(directory, under: root) else { continue }
                scanRoot = url
            }
            let files = try await scanner.scan(source: ImportSource(urls: [scanRoot]))
            let prefix = directory.isEmpty ? "" : directory + "/"
            try await collect(files, prefix: prefix, folder: folder, result: &result)
        }
        return result
    }

    private func scopedDirectory(_ relativePath: String, under root: URL) throws -> URL? {
        var current = root
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isHiddenKey, .isSymbolicLinkKey]
        for component in relativePath.split(separator: "/", omittingEmptySubsequences: false) {
            guard !component.isEmpty, component != ".", component != "..", !component.hasPrefix("."),
                  component.caseInsensitiveCompare(ManagedLibraryLocation.packageFilename) != .orderedSame else { return nil }
            current.append(path: String(component), directoryHint: .isDirectory)
            let values: URLResourceValues
            do {
                values = try current.resourceValues(forKeys: keys)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
            guard values.isDirectory == true, values.isHidden != true, values.isSymbolicLink != true else { return nil }
        }
        return current
    }

    private func collect(
        _ files: [ScannedSourceFile], prefix: String, folder: LinkedMusicFolder, result: inout Result
    ) async throws {
        for file in files {
            try Task.checkCancellation()
            let relative = "Sources/\(folder.id.uuidString)/\(prefix)\(file.relativePath)"
            guard case .audio = file.kind,
                  let path = LinkedMediaPath(relative) else { continue }
            result.paths.insert(path.storedPath)
            guard let stamp = try? AudioFileStamp(url: file.url) else {
                result.failedCount += 1
                continue
            }
            guard folder.inspected[path.relativePath] != stamp.key else { continue }
            do {
                let inspection = try await AudioFeatureCache.inspect(file.url, stamp: stamp)
                guard try AudioFileStamp(url: file.url) == stamp else {
                    result.failedCount += 1
                    continue
                }
                let ext = file.url.pathExtension.lowercased()
                result.entries.append(.init(
                    trackID: UUID(), sourceAudioPath: file.url.path, sourceLyricPath: nil,
                    originalFilename: file.url.lastPathComponent, originalExtension: ext,
                    metadata: .init(inspection.metadata), expectedAudioHash: inspection.sha256, sizeInBytes: stamp.size,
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
    }
}
