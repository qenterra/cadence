import Foundation

/// Reads source metadata without mutating the selected audio file.
///
/// Metadata and artwork calls may run independently. Implementations must keep
/// both results tied to the exact URL and surface unreadable audio as an error.
protocol AudioMetadataReading: Sendable {
    func read(url: URL) async throws -> ScannedAudioMetadata
    func readEmbeddedArtwork(url: URL) async throws -> EmbeddedArtworkPayload?
}

struct EmbeddedArtworkMetadata: Codable, Equatable, Sendable {
    let contentHash: String
    let format: String
    let pixelWidth: Int
    let pixelHeight: Int
}

struct EmbeddedArtworkPayload: Sendable {
    let metadata: EmbeddedArtworkMetadata
    let data: Data
}

struct ScannedAudioMetadata: Codable, Equatable, Sendable {
    let title: String
    let artist: String
    let album: String
    let artists: [String]
    let albumArtist: String?
    let year: Int?
    let trackNumber: Int?
    let discNumber: Int?
    let duration: TimeInterval
    let codec: String
    let container: String
    let sampleRate: Double
    let channelCount: Int
    let bitrate: Int?
    let bitDepth: Int?
    let spatialFormat: StoredSpatialFormat
    var embeddedArtwork: EmbeddedArtworkMetadata?
    let embeddedLyrics: EmbeddedLyricsPayload?
    let sourceMetadata: SourceMetadataSnapshot?

    init(
        title: String,
        artist: String,
        album: String,
        artists: [String]? = nil,
        albumArtist: String? = nil,
        year: Int?,
        trackNumber: Int?,
        discNumber: Int?,
        duration: TimeInterval,
        codec: String,
        container: String,
        sampleRate: Double,
        channelCount: Int,
        bitrate: Int?,
        bitDepth: Int?,
        spatialFormat: StoredSpatialFormat,
        embeddedArtwork: EmbeddedArtworkMetadata? = nil,
        embeddedLyrics: EmbeddedLyricsPayload? = nil,
        sourceMetadata: SourceMetadataSnapshot? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.artists = ArtistCreditParser().parse(
            values: artists ?? [artist],
            fallback: artist
        )
        self.albumArtist = albumArtist
        self.year = year
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.duration = duration
        self.codec = codec
        self.container = container
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitrate = bitrate
        self.bitDepth = bitDepth
        self.spatialFormat = spatialFormat
        self.embeddedArtwork = embeddedArtwork
        self.embeddedLyrics = embeddedLyrics
        self.sourceMetadata = sourceMetadata
    }
}

enum MetadataReaderError: Error, LocalizedError, Sendable {
    case noAudioTrack(String)
    case unavailableAudioFormat(String)
    case unreadableMetadata(String, detail: String)
    case unreadableEmbeddedArtwork(String, detail: String)

    var errorDescription: String? {
        switch self {
        case let .noAudioTrack(path):
            "No audio track was found in \(path)."
        case let .unavailableAudioFormat(path):
            "Audio properties are unavailable for \(path)."
        case let .unreadableMetadata(path, detail):
            "Metadata could not be read from \(path): \(detail)"
        case let .unreadableEmbeddedArtwork(path, detail):
            "Embedded artwork could not be read from \(path): \(detail)"
        }
    }
}
