import Foundation

struct PlaylistFile {
    struct Entry {
        let path: String
        var cadenceID: UUID?
        var digest: String?
    }

    var name: String?
    var entries: [Entry]

    init(data: Data) throws {
        guard let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        var entries: [Entry] = []
        var trackID: UUID?
        var contentHash: String?
        for line in decoded.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
            guard !text.isEmpty else { continue }
            if text.hasPrefix("#PLAYLIST:") {
                name = String(text.dropFirst(10)).trimmingCharacters(in: .whitespaces)
            } else if text.hasPrefix("#CADENCE-ID:") {
                trackID = UUID(uuidString: String(text.dropFirst(12)))
            } else if text.hasPrefix("#CADENCE-SHA256:") {
                contentHash = String(text.dropFirst(16))
            } else if !text.hasPrefix("#") {
                entries.append(Entry(path: text, cadenceID: trackID, digest: contentHash))
                trackID = nil
                contentHash = nil
            }
        }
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
        if path.hasPrefix("/") { return URL(filePath: path, directoryHint: .notDirectory).standardizedFileURL }
        return base.appending(path: path, directoryHint: .notDirectory).standardizedFileURL
    }
}
