import Foundation
import QenTerraFoundation

actor LinkedFolderScanner {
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
                  component.caseInsensitiveCompare(ManagedLibraryLocation.packageFilename) != .orderedSame
            else { return nil }
            current.append(path: String(component), directoryHint: .isDirectory)
            let values: URLResourceValues
            do {
                values = try current.resourceValues(forKeys: keys)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
            guard values.isDirectory == true, values.isHidden != true,
                  values.isSymbolicLink != true else { return nil }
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
                    metadata: .init(inspection.metadata), expectedAudioHash: inspection.sha256,
                    sizeInBytes: stamp.size,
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
