import Foundation

enum LineLevelLRC {
    private static let maximumBytes = 1024 * 1024
    private static let maximumLines = 100_000
    private static let maximumTimestampsPerLine = 128

    enum Error: Swift.Error, Equatable {
        case malformedLine(Int)
        case emptyDocument
        case documentTooLarge
    }

    static func parse(
        _ source: String,
        trackID: LyricTrackIdentity
    ) throws -> LyricDocument {
        let result = try parseContent(source)
        return LyricDocument(
            trackID: trackID,
            lines: result.lines,
            metadataLines: result.metadataLines
        )
    }

    static func parse(
        _ source: String,
        trackID: TrackPreview.ID
    ) throws -> LyricDocument {
        try parse(source, trackID: .preview(trackID))
    }

    static func parse(
        _ source: String,
        trackID: UUID
    ) throws -> LyricDocument {
        try parse(source, trackID: .managed(trackID))
    }

    static func validate(_ source: String) throws {
        _ = try parseContent(source)
    }

    static func read(_ url: URL) throws -> String {
        let data = try BoundedFileReader.read(url, maximumBytes: maximumBytes)
        guard let source = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return source
    }

    private struct ParsedContent {
        let lines: [LyricLine]
        let metadataLines: [String]
    }

    private static func preparedContent(_ source: String) throws -> ParsedContent? {
        let bytes = Array(source.utf8)
        var count = 0
        guard let result = cadence_prepare_lrc(bytes, bytes.count, &count) else {
            return nil
        }
        defer { cadence_free_lrc(result, count) }
        var lines: [LyricLine] = []
        var metadataLines: [String] = []
        for entry in UnsafeBufferPointer(start: result, count: count) {
            guard entry.offset >= 0, entry.offset <= bytes.count,
                  entry.length >= 0, entry.length <= bytes.count - entry.offset,
                  let text = String(bytes: bytes[entry.offset ..< entry.offset + entry.length], encoding: .utf8)
            else { return nil }
            if entry.kind == 2 {
                metadataLines.append(text)
            } else {
                lines.append(LyricLine(text: text, startTime: entry.kind == 1 ? entry.timestamp : nil))
            }
        }
        return try requireNonemptyContent(lines, metadataLines: metadataLines)
    }

    private static func parseContent(
        _ source: String
    ) throws -> ParsedContent {
        guard source.utf8.count <= maximumBytes else { throw Error.documentTooLarge }
        if let prepared = try preparedContent(source) {
            return prepared
        }
        let patterns = try LinePatterns()
        var lines: [LyricLine] = []
        var metadataLines: [String] = []

        for (index, substring) in normalizedLines(source).enumerated() {
            guard lines.count + metadataLines.count < maximumLines else { throw Error.documentTooLarge }
            let line = String(substring)
            if line.isEmpty {
                lines.append(LyricLine(text: ""))
                continue
            }

            let fullRange = NSRange(
                line.startIndex ..< line.endIndex,
                in: line
            )
            if patterns.metadata.firstMatch(
                in: line,
                range: fullRange
            ) != nil {
                metadataLines.append(line)
                continue
            }

            let (remainder, timestamps) = try parseTimestamps(
                in: line, lineNumber: index + 1,
                availableLines: maximumLines - lines.count - metadataLines.count,
                pattern: patterns.timestamp
            )

            if timestamps.isEmpty {
                if patterns.timestampLike.firstMatch(
                    in: line,
                    range: fullRange
                ) != nil {
                    throw Error.malformedLine(index + 1)
                }
                lines.append(LyricLine(text: line))
            } else {
                lines.append(contentsOf: timestamps.map {
                    LyricLine(text: remainder, startTime: $0)
                })
            }
        }

        return try requireNonemptyContent(lines, metadataLines: metadataLines)
    }

    private static func requireNonemptyContent(
        _ lines: [LyricLine], metadataLines: [String]
    ) throws -> ParsedContent {
        guard lines.contains(where: { !$0.isBlank }) else { throw Error.emptyDocument }
        return ParsedContent(lines: lines, metadataLines: metadataLines)
    }

    private struct LinePatterns {
        let timestamp: NSRegularExpression
        let metadata: NSRegularExpression
        let timestampLike: NSRegularExpression

        init() throws {
            timestamp = try NSRegularExpression(pattern: #"^\[(\d{1,3}):(\d{2})(?:[\.:](\d{1,3}))?\]"#)
            metadata = try NSRegularExpression(pattern: #"^\[[A-Za-z]+:.*\]$"#)
            timestampLike = try NSRegularExpression(pattern: #"^\[\d{1,3}:"#)
        }
    }

    private static func normalizedLines(_ source: String) -> [Substring] {
        let normalizedSource = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var sourceLines = normalizedSource.split(
            separator: "\n",
            omittingEmptySubsequences: false
        )
        if normalizedSource.hasSuffix("\n"),
           sourceLines.last?.isEmpty == true {
            sourceLines.removeLast()
        }
        return sourceLines
    }

    private static func parseTimestamps(
        in line: String, lineNumber: Int, availableLines: Int, pattern: NSRegularExpression
    ) throws -> (text: String, timestamps: [TimeInterval]) {
        var remainder = line
        var timestamps: [TimeInterval] = []
        while !remainder.isEmpty {
            let range = NSRange(remainder.startIndex ..< remainder.endIndex, in: remainder)
            guard let match = pattern.firstMatch(in: remainder, range: range), match.range.location == 0 else {
                break
            }
            guard let minutes = integerCapture(1, match: match, source: remainder),
                  let seconds = integerCapture(2, match: match, source: remainder),
                  seconds < 60, let matchedRange = Range(match.range, in: remainder) else {
                throw Error.malformedLine(lineNumber)
            }
            let fraction = fractionCapture(3, match: match, source: remainder)
            guard timestamps.count < maximumTimestampsPerLine, timestamps.count < availableLines else {
                throw Error.documentTooLarge
            }
            timestamps.append(TimeInterval(minutes * 60 + seconds) + fraction)
            remainder.removeSubrange(matchedRange)
        }
        return (remainder, timestamps)
    }

    static func generate(_ document: LyricDocument) throws -> String {
        guard document.timingStatus != .missing else {
            throw Error.emptyDocument
        }

        let lyricLines = document.lines.map { line in
            if line.isBlank {
                return ""
            }
            if let startTime = line.startTime {
                return "[\(LyricTimestampFormatter.lrc(startTime))]\(line.text)"
            }
            return line.text
        }
        return (document.metadataLines + lyricLines)
            .joined(separator: "\n") + "\n"
    }

    private static func integerCapture(
        _ index: Int,
        match: NSTextCheckingResult,
        source: String
    ) -> Int? {
        guard
            let range = Range(match.range(at: index), in: source)
        else {
            return nil
        }
        return Int(source[range])
    }

    private static func fractionCapture(
        _ index: Int,
        match: NSTextCheckingResult,
        source: String
    ) -> TimeInterval {
        guard
            let range = Range(match.range(at: index), in: source)
        else {
            return 0
        }
        let digits = String(source[range])
        guard let value = Int(digits) else {
            return 0
        }
        return TimeInterval(value) / pow(10, Double(digits.count))
    }
}
