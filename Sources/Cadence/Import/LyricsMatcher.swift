import Foundation

enum LyricsMatch: Equatable, Sendable {
    case none
    case matched(URL)
    case ambiguous([URL])
}

struct LyricsMatcher: Sendable {
    func match(
        audio: ScannedSourceFile,
        among files: [ScannedSourceFile]
    ) -> LyricsMatch {
        guard case .audio = audio.kind else {
            return .none
        }

        let audioDirectory = audio.url
            .deletingLastPathComponent()
            .standardizedFileURL
        let normalizedAudioName = normalizedBasename(audio.url)
        let matches = files.compactMap { file -> URL? in
            guard
                file.kind == .lyrics,
                file.url.deletingLastPathComponent().standardizedFileURL
                == audioDirectory,
                normalizedBasename(file.url) == normalizedAudioName
            else {
                return nil
            }
            return file.url.standardizedFileURL
        }
        .sorted { $0.path < $1.path }

        switch matches.count {
        case 0:
            return .none
        case 1:
            return .matched(matches[0])
        default:
            return .ambiguous(matches)
        }
    }

    func batchMatches(
        audio: [ScannedSourceFile],
        among files: [ScannedSourceFile]
    ) -> [LyricsMatch] {
        let lyricURLs = files.filter { $0.kind == .lyrics }
            .map(\.url)
            .sorted { $0.standardizedFileURL.path < $1.standardizedFileURL.path }
        guard !lyricURLs.isEmpty else {
            return [LyricsMatch](repeating: .none, count: audio.count)
        }
        var keys: [SidecarKey: UInt64] = [:]
        let lyricKeys = lyricURLs.map { url in
            let key = sidecarKey(for: url)
            let value = keys[key] ?? UInt64(keys.count)
            keys[key] = value
            return value
        }
        let standardizedLyrics = lyricURLs.map(\.standardizedFileURL)
        let audioKeys = audio.map { keys[sidecarKey(for: $0.url)] ?? UInt64.max }
        var order = [Int](repeating: 0, count: lyricURLs.count)
        var ranges = [CadenceSidecarRange](repeating: CadenceSidecarRange(), count: audio.count)
        cadence_sidecars(audioKeys, audioKeys.count, lyricKeys, lyricKeys.count, &order, &ranges)
        return ranges.map { range in
            switch range.end - range.start {
            case 0: .none
            case 1: .matched(standardizedLyrics[order[range.start]])
            default: .ambiguous(order[range.start ..< range.end].map { standardizedLyrics[$0] })
            }
        }
    }

    private struct SidecarKey: Hashable {
        let directory: URL
        let basename: String
    }

    private func sidecarKey(for url: URL) -> SidecarKey {
        SidecarKey(
            directory: url.deletingLastPathComponent().standardizedFileURL,
            basename: normalizedBasename(url)
        )
    }

    private func normalizedBasename(
        _ url: URL
    ) -> String {
        url.deletingPathExtension()
            .lastPathComponent
            .precomposedStringWithCanonicalMapping
            .folding(
                options: [.caseInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
    }
}
