import Foundation

struct RustAudioTags: Decodable, Sendable {
    let codec: String
    let duration: Double
    let sampleRate: Double?
    let channels: Int?
    let bitDepth: Int?
    let bitrate: Int?
    let title: String?
    let album: String?
    let artists: [String]
    let albumArtist: String?
    let track: Int?
    let disc: Int?
    let year: Int?
    let lyrics: [String]
    let replayGain: String?
    let replayPeak: String?
    let albumReplayGain: String?
    let albumReplayPeak: String?

    static func read(url: URL, properties: Bool, cover: Bool) throws -> (tags: Self, artwork: Data?) {
        var result = CadenceAudioProbe()
        let success = url.withUnsafeFileSystemRepresentation {
            cadence_probe_audio($0, properties, cover, &result)
        }
        let metadata = RustAudioBytes.take(result.json, count: result.json_count)
        let artwork = RustAudioBytes.take(result.artwork, count: result.artwork_count)
        guard success, let metadata else {
            throw MetadataReaderError.unavailableAudioFormat(url.lastPathComponent)
        }
        return try (JSONDecoder().decode(Self.self, from: metadata), artwork)
    }

    var sourceItems: [SourceMetadataItem] {
        let groups: [(String, [String])] = [
            ("TITLE", title.map { [$0] } ?? []),
            ("ARTIST", artists),
            ("ALBUM", album.map { [$0] } ?? []),
            ("ALBUMARTIST", albumArtist.map { [$0] } ?? []),
            ("TRACKNUMBER", track.map { [String($0)] } ?? []),
            ("DISCNUMBER", disc.map { [String($0)] } ?? []),
            ("DATE", year.map { [String($0)] } ?? []),
            ("LYRICS", lyrics),
        ]
        return groups.flatMap { key, values in values.map { Self.sourceItem(key, value: $0) } } + replayGainItems
    }

    var replayGainItems: [SourceMetadataItem] {
        var items: [SourceMetadataItem] = []
        if let replayGain {
            items.append(Self.sourceItem("REPLAYGAIN_TRACK_GAIN", value: replayGain))
        }
        if let replayPeak {
            items.append(Self.sourceItem("REPLAYGAIN_TRACK_PEAK", value: replayPeak))
        }
        if let albumReplayGain {
            items.append(Self.sourceItem("REPLAYGAIN_ALBUM_GAIN", value: albumReplayGain))
        }
        if let albumReplayPeak {
            items.append(Self.sourceItem("REPLAYGAIN_ALBUM_PEAK", value: albumReplayPeak))
        }
        return items
    }

    private static func sourceItem(_ key: String, value: String) -> SourceMetadataItem {
        SourceMetadataItem(
            identifier: nil, rawKey: key, canonicalKey: key.filter(\.isLetterOrNumber),
            keySpace: nil, localeIdentifier: nil, stringValue: value, numberValue: nil,
            dateValue: nil, binaryByteCount: nil, binaryContentHash: nil, dataType: nil
        )
    }
}

enum RustAudioBytes {
    static func take(_ buffer: UnsafeMutablePointer<UInt8>?, count: Int) -> Data? {
        guard let buffer else { return nil }
        return Data(bytesNoCopy: UnsafeMutableRawPointer(buffer), count: count, deallocator: .custom { pointer, count in
            cadence_free_bytes(pointer.assumingMemoryBound(to: UInt8.self), count)
        })
    }
}

extension SourceMetadataSnapshot {
    var replayGainTrackGain: Double? {
        replayGainNumber(key: "REPLAYGAINTRACKGAIN")
    }

    var replayGainTrackPeak: Double? {
        replayGainNumber(key: "REPLAYGAINTRACKPEAK").flatMap { $0 > 0 ? $0 : nil }
    }

    var replayGainAlbumGain: Double? {
        replayGainNumber(key: "REPLAYGAINALBUMGAIN")
    }

    var replayGainAlbumPeak: Double? {
        replayGainNumber(key: "REPLAYGAINALBUMPEAK").flatMap { $0 > 0 ? $0 : nil }
    }

    private func replayGainNumber(key: String) -> Double? {
        for item in items where item.canonicalKey.filter(\.isLetterOrNumber).uppercased().hasSuffix(key) {
            let fromText = item.stringValue?.split(whereSeparator: \.isWhitespace).first.flatMap { Double($0) }
            if let value = fromText ?? item.numberValue, value.isFinite {
                return value
            }
        }
        return nil
    }
}

private extension Character {
    var isLetterOrNumber: Bool {
        isLetter || isNumber
    }
}
