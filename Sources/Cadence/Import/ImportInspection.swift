import Foundation
import QenTerraFoundation

struct ImportMetadataIdentity: Hashable, Sendable {
    let normalizedArtist: String
    let normalizedTitle: String

    init(
        artist: String,
        title: String
    ) {
        normalizedArtist = SearchNormalizer.normalize(artist)
        normalizedTitle = SearchNormalizer.normalize(title)
    }

    init(
        normalizedArtist: String,
        normalizedTitle: String
    ) {
        self.normalizedArtist = normalizedArtist
        self.normalizedTitle = normalizedTitle
    }
}

struct ImportDuplicateProbe: Hashable, Sendable {
    let contentHash: String
    let identity: ImportMetadataIdentity
    var fingerprint: AudioFingerprint?
}

struct ImportDuplicateEvidence: Equatable, Sendable {
    let exactHashes: Set<String>
    let metadataIdentities: Set<ImportMetadataIdentity>
    var acousticHashes: Set<String> = []

    static let empty = ImportDuplicateEvidence(
        exactHashes: [],
        metadataIdentities: []
    )
}

enum ImportDuplicateDisposition: Equatable, Sendable {
    case unique
    case exactDuplicate
    case possibleDuplicate
    case acousticDuplicate
}

enum ImportLyricsInspection: Equatable, Sendable {
    case unavailable
    case linked(URL)
    case embedded(EmbeddedLyricsPayload)
    case malformed(URL, reason: String)
    case ambiguous([URL])
}

enum ImportInspectionFailure: Equatable, Sendable {
    case unreadableSource(String)
}

struct ImportInspectionDraft: Equatable, Sendable {
    let id: UUID
    let sourceFile: ScannedSourceFile
    let sizeInBytes: Int64
    let metadata: ScannedAudioMetadata?
    let contentHash: String?
    let lyrics: ImportLyricsInspection
    let failure: ImportInspectionFailure?
    let fingerprint: AudioFingerprint?

    init(
        id: UUID = UUID(),
        sourceFile: ScannedSourceFile,
        sizeInBytes: Int64,
        metadata: ScannedAudioMetadata?,
        contentHash: String?,
        lyrics: ImportLyricsInspection,
        failure: ImportInspectionFailure?,
        fingerprint: AudioFingerprint? = nil
    ) {
        self.id = id
        self.sourceFile = sourceFile
        self.sizeInBytes = sizeInBytes
        self.metadata = metadata
        self.contentHash = contentHash
        self.lyrics = lyrics
        self.failure = failure
        self.fingerprint = fingerprint
    }

    var duplicateProbe: ImportDuplicateProbe? {
        guard
            let metadata,
            let contentHash
        else {
            return nil
        }
        return ImportDuplicateProbe(
            contentHash: contentHash,
            identity: ImportMetadataIdentity(
                artist: metadata.artist,
                title: metadata.title
            ),
            fingerprint: fingerprint
        )
    }
}

struct ImportInspectionCandidate: Identifiable, Equatable, Sendable {
    let id: UUID
    let sourceFile: ScannedSourceFile
    let sizeInBytes: Int64
    let metadata: ScannedAudioMetadata?
    let contentHash: String?
    let lyrics: ImportLyricsInspection
    let failure: ImportInspectionFailure?
    let duplicateDisposition: ImportDuplicateDisposition

    var sourceFilename: String {
        sourceFile.url.lastPathComponent
    }

    var title: String {
        metadata?.title
            ?? sourceFile.url.deletingPathExtension().lastPathComponent
    }

    var artist: String {
        metadata?.artist ?? "Unknown Artist"
    }

    var album: String {
        metadata?.album ?? "Unknown Album"
    }

    var formatName: String {
        metadata?.container
            ?? sourceFile.url.pathExtension.uppercased()
    }
}

struct DuplicateClassifier: Sendable {
    func classify(
        _ drafts: [ImportInspectionDraft],
        evidence: ImportDuplicateEvidence
    ) -> [ImportInspectionCandidate] {
        var hashes: [String: UInt64] = [:]
        var identities: [ImportMetadataIdentity: UInt64] = [:]
        let probes = drafts.map { draft in
            guard let probe = draft.duplicateProbe else {
                return CadenceDuplicateProbe()
            }
            let hash = hashes[probe.contentHash] ?? UInt64(hashes.count)
            hashes[probe.contentHash] = hash
            let identity = identities[probe.identity] ?? UInt64(identities.count)
            identities[probe.identity] = identity
            return CadenceDuplicateProbe(
                hash: hash,
                identity: identity,
                has_probe: true,
                failed: draft.failure != nil,
                known_hash: evidence.exactHashes.contains(probe.contentHash),
                known_identity: evidence.metadataIdentities.contains(probe.identity)
            )
        }
        var dispositions = [UInt8](repeating: 0, count: probes.count)
        cadence_duplicates(probes, probes.count, &dispositions)

        var knownFingerprints: [Int: [AudioFingerprint]] = [:]
        return zip(drafts, dispositions).map { draft, result in
            let alsoInBatch = Self.matchesEarlier(draft.fingerprint, known: &knownFingerprints)
            let acoustic = draft.contentHash.map(evidence.acousticHashes.contains) == true || alsoInBatch
            let disposition: ImportDuplicateDisposition = switch result {
            case 1: .exactDuplicate
            case _ where acoustic: .acousticDuplicate
            case 2: .possibleDuplicate
            default: .unique
            }
            return ImportInspectionCandidate(
                id: draft.id,
                sourceFile: draft.sourceFile,
                sizeInBytes: draft.sizeInBytes,
                metadata: draft.metadata,
                contentHash: draft.contentHash,
                lyrics: draft.lyrics,
                failure: draft.failure,
                duplicateDisposition: disposition
            )
        }
    }

    private static func matchesEarlier(_ candidate: AudioFingerprint?, known: inout [Int: [AudioFingerprint]]) -> Bool {
        guard let candidate, (0 ... 604_800).contains(candidate.duration), !candidate.words.isEmpty else {
            return false
        }
        let bucket = Int(candidate.duration.rounded(.down))
        let found = (-2 ... 2).contains { offset in
            known[bucket + offset, default: []].suffix(64).contains(where: candidate.matches)
        }
        known[bucket, default: []].append(candidate)
        return found
    }
}

extension ImportInspectionCandidate {
    var preview: ImportCandidatePreview {
        ImportCandidatePreview(
            id: id.uuidString,
            sourceTrackID: nil,
            sourceFilename: sourceFilename,
            title: title,
            artist: artist,
            album: album,
            format: formatName,
            sizeInBytes: sizeInBytes,
            lyricStatus: previewLyricStatus,
            classification: previewClassification
        )
    }

    private var previewLyricStatus: ImportLyricStatus {
        switch lyrics {
        case .unavailable:
            .unavailable
        case .linked, .embedded:
            .linked
        case .malformed:
            .malformed
        case .ambiguous:
            .ambiguous
        }
    }

    private var previewClassification: ImportCandidateClassification {
        if failure != nil {
            return .issue(.unreadableSource)
        }

        switch duplicateDisposition {
        case .exactDuplicate:
            return .exactDuplicate
        case .possibleDuplicate:
            return .possibleDuplicate
        case .acousticDuplicate:
            return .acousticDuplicate
        case .unique:
            break
        }

        switch lyrics {
        case .malformed:
            return .issue(.malformedLyrics)
        case .ambiguous:
            return .issue(.ambiguousLyrics)
        case .unavailable, .linked, .embedded:
            return .ready
        }
    }
}
