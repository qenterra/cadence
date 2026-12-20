import AppKit
import Foundation
import QenTerraFoundation
import UniformTypeIdentifiers

extension CadenceAppModel {
    func importPlaylistFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["m3u", "m3u8"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let scope = url.startAccessingSecurityScopedResource()
            defer {
                if scope {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                guard let location = librarySession.location else {
                    throw ManagedLibraryError.musicDirectoryUnavailable
                }
                let store = librarySession.store
                let repository = try store.requireRepository()
                let context = store.captureLibraryContext()
                let entries = try await repository.libraryMediaEntries()
                let paths = resolvedPlaylistPaths(entries, location: location)
                let (file, match) = try await PlaylistFileMatcher.shared.match(url, entries: entries, paths: paths)
                guard store.isCurrentLibraryContext(context) else { throw CancellationError() }
                let missing = match.missing.count
                guard !match.ids.isEmpty else {
                    playlistFileMessage = unmatchedPlaylistMessage(missing)
                    return
                }
                let name = file.name.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent
                let playlistID = try await repository.importPlaylist(name: name, orderedIDs: match.ids)
                await store.loadPlaylists()
                await store.selectPlaylist(playlistID)
                if missing > 0 {
                    playlistFileMessage = partialPlaylistImportMessage(matched: match.ids.count, missing: missing) +
                        "\n" + match.missing.prefix(8).joined(separator: "\n")
                } else {
                    playlistFileMessage = String(localized: "Imported \(match.ids.count) playlist tracks.")
                }
            } catch is CancellationError {
                return
            } catch {
                playlistFileMessage = error.localizedDescription
            }
        }
    }

    func exportPlaylistFile(_ playlist: LibraryPlaylistProjection) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .plainText]
        panel.nameFieldStringValue = playlist.name.replacingOccurrences(of: "/", with: "-") + ".m3u8"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let scope = url.startAccessingSecurityScopedResource()
            defer {
                if scope {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                guard let location = librarySession.location else {
                    throw ManagedLibraryError.musicDirectoryUnavailable
                }
                let repository = try librarySession.store.requireRepository()
                let entries = try await repository.playlistMediaEntries(id: playlist.id)
                let paths = resolvedPlaylistPaths(entries, location: location)
                let rows = entries.compactMap { track in paths[track.id].map { (track, $0) } }
                try PlaylistFile.encode(name: playlist.name, tracks: rows, relativeTo: url.deletingLastPathComponent())
                    .write(to: url, options: .atomic)
                if rows.count < entries.count {
                    let missing = entries.count - rows.count
                    playlistFileMessage = partialPlaylistExportMessage(exported: rows.count, missing: missing)
                }
            } catch {
                playlistFileMessage = error.localizedDescription
            }
        }
    }

    private func unmatchedPlaylistMessage(_ missing: Int) -> String {
        String(localized: "No tracks from this playlist matched your library (\(missing) unmatched).")
    }

    private func partialPlaylistImportMessage(matched: Int, missing: Int) -> String {
        String(localized: "Imported \(matched) tracks. \(missing) entries could not be matched.")
    }

    private func partialPlaylistExportMessage(exported: Int, missing: Int) -> String {
        String(localized: "Exported \(exported) tracks. \(missing) had unavailable locations.")
    }

    private func resolvedPlaylistPaths(
        _ entries: [LibraryMediaEntry], location: ManagedLibraryLocation
    ) -> [UUID: URL] {
        Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            let url = if let link = LinkedMediaPath(entry.path) {
                linkedLibrarySources.sourceURL(for: link)
            } else {
                try? location.resolve(relativePath: entry.path)
            }
            return url.map { (entry.id, $0) }
        })
    }
}

private actor PlaylistFileMatcher {
    static let shared = PlaylistFileMatcher()

    func match(
        _ url: URL, entries: [LibraryMediaEntry], paths: [UUID: URL]
    ) throws -> (PlaylistFile, (ids: [UUID], missing: [String])) {
        let file = try PlaylistFile(url: url)
        let base = url.deletingLastPathComponent()
        let byPath = Dictionary(grouping: paths, by: { $0.value.standardizedFileURL.path })
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let byHash = Dictionary(grouping: entries, by: \.contentHash)
        var matched: [UUID] = []
        var seen: Set<UUID> = []
        var missing: [String] = []
        for item in file.entries {
            try Task.checkCancellation()
            let url = PlaylistFile.fileURL(for: item.path, relativeTo: base)
            let id: UUID? = if let stored = item.cadenceID, byID[stored] != nil {
                stored
            } else if let hash = item.digest, let matches = byHash[hash], matches.count == 1 {
                matches.first?.id
            } else if let url, let matches = byPath[url.path], matches.count == 1 {
                matches.first?.key
            } else {
                nil
            }
            if let id {
                if seen.insert(id).inserted {
                    matched.append(id)
                }
            } else {
                missing.append(item.path)
            }
        }
        return (file, (matched, missing))
    }
}
