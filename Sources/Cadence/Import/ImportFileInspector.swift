import Foundation
import QenTerraFoundation

/// Produces the read-only Scan/Review evidence for one selected audio file.
///
/// Inspection may classify a file as unreadable, but must not create the
/// managed package, copy assets, or write SwiftData records.
protocol ImportFileInspecting: Sendable {
    func inspect(
        audio: ScannedSourceFile,
        among files: [ScannedSourceFile]
    ) async throws -> ImportInspectionDraft

    func inspect(
        audio: ScannedSourceFile,
        among files: [ScannedSourceFile],
        sidecar: LyricsMatch
    ) async throws -> ImportInspectionDraft
}

extension ImportFileInspecting {
    func inspect(
        audio: ScannedSourceFile,
        among files: [ScannedSourceFile],
        sidecar _: LyricsMatch
    ) async throws -> ImportInspectionDraft {
        try await inspect(audio: audio, among: files)
    }
}

struct ImportFileInspector: ImportFileInspecting {
    private let metadataReader: MetadataReader
    private let hasher: ContentHasher
    private let lyricsMatcher: LyricsMatcher

    init(
        metadataReader: MetadataReader = MetadataReader(),
        hasher: ContentHasher = ContentHasher(),
        lyricsMatcher: LyricsMatcher = LyricsMatcher()
    ) {
        self.metadataReader = metadataReader
        self.hasher = hasher
        self.lyricsMatcher = lyricsMatcher
    }

    func inspect(
        audio: ScannedSourceFile,
        among files: [ScannedSourceFile]
    ) async throws -> ImportInspectionDraft {
        try await inspect(
            audio: audio,
            among: files,
            sidecar: lyricsMatcher.match(audio: audio, among: files)
        )
    }

    func inspect(
        audio: ScannedSourceFile,
        among _: [ScannedSourceFile],
        sidecar: LyricsMatch
    ) async throws -> ImportInspectionDraft {
        try Task.checkCancellation()

        do {
            let stamp = try AudioFileStamp(url: audio.url)
            let inspection = try await inspection(url: audio.url, stamp: stamp)
            let metadata = inspection.metadata
            let fingerprint = try await AudioFeatureAnalyzer.fingerprint(
                url: audio.url, hash: inspection.sha256, duration: metadata.duration, stamp: stamp
            )
            guard try AudioFileStamp(url: audio.url) == stamp else { throw CocoaError(.fileReadCorruptFile) }
            let lyrics = lyricsInspection(
                sidecar: sidecar,
                embedded: metadata.embeddedLyrics
            )

            return ImportInspectionDraft(
                sourceFile: audio,
                sizeInBytes: stamp.size,
                metadata: metadata,
                contentHash: inspection.sha256,
                lyrics: lyrics,
                failure: nil,
                fingerprint: fingerprint
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ImportInspectionDraft(
                sourceFile: audio,
                sizeInBytes: 0,
                metadata: nil,
                contentHash: nil,
                lyrics: .unavailable,
                failure: .unreadableSource(error.localizedDescription)
            )
        }
    }

    private func inspection(url: URL, stamp: AudioFileStamp) async throws -> CachedAudioInspection {
        let cache = AudioFeatureCache.shared
        if let inspection = await cache.inspection(for: stamp) { return inspection }
        async let metadata = metadataReader.read(url: url)
        async let contentHash = hasher.sha256(of: url)
        let result = try await CachedAudioInspection(sha256: contentHash, metadata: metadata)
        guard try AudioFileStamp(url: url) == stamp else { throw CocoaError(.fileReadCorruptFile) }
        await cache.save(result, for: stamp)
        return result
    }

    private func lyricsInspection(
        sidecar: LyricsMatch,
        embedded: EmbeddedLyricsPayload?
    ) -> ImportLyricsInspection {
        ImportLyricsResolver().resolve(
            sidecar: sidecar,
            embedded: embedded
        ) { url in
            try String(contentsOf: url, encoding: .utf8)
        }
    }
}

struct ImportLyricsResolver: Sendable {
    func resolve(
        sidecar: LyricsMatch,
        embedded: EmbeddedLyricsPayload?,
        readSidecar: (URL) throws -> String
    ) -> ImportLyricsInspection {
        switch sidecar {
        case .none:
            return embedded.map(ImportLyricsInspection.embedded)
                ?? .unavailable
        case let .ambiguous(urls):
            return .ambiguous(urls)
        case let .matched(url):
            do {
                let source = try readSidecar(url)
                try LineLevelLRC.validate(source)
                return .linked(url)
            } catch {
                return .malformed(
                    url,
                    reason: error.localizedDescription
                )
            }
        }
    }
}
