import Foundation

struct PlaylistFile {
    private static let maximumBytes = 64 * 1024 * 1024
    private static let maximumEntries = 250_000

    struct Entry {
        let path: String
        var cadenceID: UUID?
        var digest: String?
    }

    var name: String?
    var entries: [Entry]

    init(url: URL) throws {
        try self.init(data: BoundedFileReader.read(url, maximumBytes: Self.maximumBytes))
    }

    init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw BoundedFileReader.ReadError.tooLarge }
        guard let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        var playlistName: String?
        var entries: [Entry] = []
        var trackID: UUID?
        var contentHash: String?
        var exceedsEntryLimit = false
        decoded.enumerateLines { line, stop in
            let text = line.trimmingCharacters(
                in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))
            )
            guard !text.isEmpty else { return }
            if text.hasPrefix("#PLAYLIST:") {
                playlistName = String(text.dropFirst(10)).trimmingCharacters(in: .whitespaces)
            } else if text.hasPrefix("#CADENCE-ID:") {
                trackID = UUID(uuidString: String(text.dropFirst(12)))
            } else if text.hasPrefix("#CADENCE-SHA256:") {
                contentHash = String(text.dropFirst(16))
            } else if !text.hasPrefix("#") {
                guard entries.count < Self.maximumEntries else {
                    exceedsEntryLimit = true
                    stop = true
                    return
                }
                entries.append(Entry(path: text, cadenceID: trackID, digest: contentHash))
                trackID = nil
                contentHash = nil
            }
        }
        guard !exceedsEntryLimit else { throw BoundedFileReader.ReadError.tooLarge }
        name = playlistName
        self.entries = entries
    }

    static func encode(name: String, tracks: [(LibraryMediaEntry, URL)], relativeTo base: URL) -> Data {
        let title = name.components(separatedBy: .newlines).joined(separator: " ")
        var lines = ["#EXTM3U", "#PLAYLIST:" + title]
        let parent = base.standardizedFileURL.path
        for (track, url) in tracks {
            let path = url.standardizedFileURL.path
            var value = path.hasPrefix(parent + "/") ? String(path.dropFirst(parent.count + 1)) : path
            if value.hasPrefix("#") || value.contains("\n") || value.contains("\r") {
                value = url.absoluteString
            }
            lines.append("#CADENCE-ID:" + track.id.uuidString)
            lines.append("#CADENCE-SHA256:" + track.contentHash)
            lines.append(value)
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    static func fileURL(for path: String, relativeTo base: URL) -> URL? {
        if path.hasPrefix("file:") {
            guard let url = URL(string: path), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
            return url.standardizedFileURL
        }
        guard !path.contains("://") else { return nil }
        if path.hasPrefix("/") {
            return URL(filePath: path, directoryHint: .notDirectory).standardizedFileURL
        }
        return base.appending(path: path, directoryHint: .notDirectory).standardizedFileURL
    }
}
