import Foundation
import QenTerraFoundation
import SwiftData

enum ManagedImportStoreError: Error, Equatable, LocalizedError, Sendable {
    case invalidManifestState(ManagedImportManifest.State)
    case duplicateImportSession(UUID)
    case duplicateTrack(UUID)
    case duplicateContent(String)

    var errorDescription: String? {
        switch self {
        case let .invalidManifestState(state):
            "SwiftData cannot commit an import in the \(state.rawValue) state."
        case let .duplicateImportSession(id):
            "Import session \(id.uuidString) is already committed."
        case let .duplicateTrack(id):
            "Track \(id.uuidString) is already committed."
        case let .duplicateContent(hash):
            "A managed track already owns SHA-256 \(hash)."
        }
    }
}

struct ManagedImportStoreResult: Equatable, Sendable {
    let importID: UUID
    let importedTrackIDs: [UUID]
    let lyricsLinked: Int
    let selectedByteCount: Int64
}

extension LibraryRepository {
    func commitLinkedMusic(
        _ candidates: [ManagedImportManifest.Entry], sourceName: String, presentPaths: Set<String>
    ) throws -> Int {
        var savedCount = 0
        for start in stride(from: 0, to: candidates.count, by: 100) {
            try Task.checkCancellation()
            let batch = candidates[start ..< min(start + 100, candidates.count)]
            let paths = batch.map(\.relativeMediaPath)
            let hashes = batch.map(\.expectedAudioHash)
            let pathPredicate = #Predicate<TrackRecord> { paths.contains($0.relativeMediaPath) }
            let hashPredicate = #Predicate<TrackRecord> { hashes.contains($0.contentHash) }
            let tracksAtPaths = try modelContext.fetch(FetchDescriptor(predicate: pathPredicate))
            let byPath = Dictionary(grouping: tracksAtPaths, by: \.relativeMediaPath)
            let tracksWithHashes = try modelContext.fetch(FetchDescriptor(predicate: hashPredicate))
            let byHash = Dictionary(grouping: tracksWithHashes, by: \.contentHash)
            var known = Set(byHash.keys)
            var additions: [ManagedImportManifest.Entry] = []
            var repairs: [ManagedMetadataRepair] = []
            for entry in batch where LinkedMediaPath(entry.relativeMediaPath) != nil {
                if let original = byPath[entry.relativeMediaPath]?.first {
                    if original.contentHash != entry.expectedAudioHash, known.insert(entry.expectedAudioHash).inserted {
                        try repairs.append(.init(
                            trackID: original.id, metadata: entry.metadata,
                            sourceMetadata: JSONEncoder().encode(entry.metadata),
                            contentHash: entry.expectedAudioHash
                        ))
                    }
                } else if known.insert(entry.expectedAudioHash).inserted {
                    additions.append(entry)
                } else if let prior = byHash[entry.expectedAudioHash]?.first,
                          let previousSource = LinkedMediaPath(prior.relativeMediaPath),
                          let newSource = LinkedMediaPath(entry.relativeMediaPath),
                          previousSource.sourceID == newSource.sourceID,
                          !presentPaths.contains(prior.relativeMediaPath) {
                    prior.relativeMediaPath = entry.relativeMediaPath
                    prior.originalFilename = entry.originalFilename
                    prior.originalExtension = entry.originalExtension
                    savedCount += 1
                }
            }
            savedCount += try applyMetadataRepairs(repairs)
            savedCount += try commitLinkedAdditions(additions, sourceName: sourceName)
        }
        return savedCount
    }

    private func commitLinkedAdditions(
        _ additions: [ManagedImportManifest.Entry], sourceName: String
    ) throws -> Int {
        guard !additions.isEmpty else {
            if modelContext.hasChanges {
                try modelContext.save()
            }
            return 0
        }
        let manifest = ManagedImportManifest(
            importID: UUID(), sourceDisplayName: sourceName, state: .filesCommitted, entries: additions
        )
        do {
            try insertImportRecords(entries: additions, manifest: manifest, sessionState: .complete)
            try modelContext.save()
            return additions.count
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    func commitImport(
        _ uncheckedManifest: ManagedImportManifest
    ) throws -> ManagedImportStoreResult {
        let manifest = try uncheckedManifest.validated()
        guard manifest.state == .filesCommitted else {
            throw ManagedImportStoreError.invalidManifestState(
                manifest.state
            )
        }

        let entries = manifest.entries.filter { $0.state == .copied }
        try assertImportIsUncommitted(
            importID: manifest.importID,
            entries: entries
        )

        do {
            try insertImportRecords(entries: entries, manifest: manifest)
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }

        return ManagedImportStoreResult(
            importID: manifest.importID,
            importedTrackIDs: entries.map(\.trackID),
            lyricsLinked: entries.count {
                $0.lyric?.contentHash != nil
            },
            selectedByteCount: entries.reduce(0) {
                $0 + $1.sizeInBytes
            }
        )
    }

    func importedTracks(
        importID: UUID,
        limit: Int = maximumPageSize
    ) throws -> [LibraryTrackProjection] {
        let boundedLimit = min(max(limit, 1), Self.maximumPageSize)
        let predicate = #Predicate<TrackRecord> { track in
            track.importSessionID == importID
        }
        var descriptor = FetchDescriptor(
            predicate: predicate,
            sortBy: [
                SortDescriptor(\.normalizedTitle),
                SortDescriptor(\.sortIdentity),
            ]
        )
        descriptor.fetchLimit = boundedLimit
        return try trackProjections(modelContext.fetch(descriptor))
    }

    func importSessionState(
        importID: UUID
    ) throws -> ImportSessionState? {
        let predicate = #Predicate<ImportSessionRecord> { session in
            session.id == importID
        }
        var descriptor = FetchDescriptor(predicate: predicate)
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first?.state
    }

    func completeImport(
        importID: UUID,
        completedAt: Date = .now
    ) throws {
        let predicate = #Predicate<ImportSessionRecord> { session in
            session.id == importID
        }
        var descriptor = FetchDescriptor(predicate: predicate)
        descriptor.fetchLimit = 1
        guard let session = try modelContext.fetch(descriptor).first else {
            throw ManagedImportStoreError.duplicateImportSession(importID)
        }
        session.state = .complete
        session.completedAt = completedAt
        try modelContext.save()
    }

    private func insertImportRecords(
        entries: [ManagedImportManifest.Entry],
        manifest: ManagedImportManifest,
        sessionState: ImportSessionState = .storeCommitted
    ) throws {
        let artists = try reusableArtists(for: entries)
        let albums = try reusableAlbums(
            for: entries,
            artists: artists
        )
        insertEmbeddedArtwork(
            entries: entries,
            albums: albums
        )
        modelContext.insert(
            ImportSessionRecord(
                id: manifest.importID,
                sourceDisplayName: manifest.sourceDisplayName,
                state: sessionState,
                createdAt: manifest.createdAt,
                completedAt: sessionState == .complete ? .now : nil,
                importedCount: entries.count,
                failedCount: manifest.entries.count - entries.count,
                selectedByteCount: entries.reduce(0) {
                    $0 + $1.sizeInBytes
                },
                manifestVersion: manifest.version
            )
        )

        for entry in entries {
            insertTrack(
                entry,
                importID: manifest.importID,
                artists: artists,
                albums: albums
            )
        }
        refreshAggregateCounts(
            entries: entries,
            artists: artists,
            albums: albums
        )
    }

    private func insertEmbeddedArtwork(
        entries: [ManagedImportManifest.Entry],
        albums: [ManagedAlbumIdentity: AlbumRecord]
    ) {
        for entry in entries {
            guard let artwork = entry.artwork else {
                continue
            }
            let albumKey = ManagedAlbumIdentity(
                normalizedArtist: SearchNormalizer.normalize(
                    entry.metadata.albumArtistName
                ),
                normalizedTitle: SearchNormalizer.normalize(
                    entry.metadata.album
                )
            )
            guard
                let album = albums[albumKey],
                album.customArtworkID == nil
            else {
                continue
            }
            let record = ArtworkRecord(
                id: artwork.id,
                ownerKind: .album,
                ownerID: album.id,
                relativeOriginalPath: artwork.relativePath,
                format: artwork.format,
                pixelWidth: artwork.pixelWidth,
                pixelHeight: artwork.pixelHeight,
                contentHash: artwork.contentHash
            )
            modelContext.insert(record)
            album.customArtworkID = record.id
        }
    }

    private func insertTrack(
        _ entry: ManagedImportManifest.Entry,
        importID: UUID,
        artists: [String: ArtistRecord],
        albums: [ManagedAlbumIdentity: AlbumRecord]
    ) {
        let primaryArtistKey = SearchNormalizer.normalize(
            entry.metadata.creditArtistNames[0]
        )
        let albumArtistKey = SearchNormalizer.normalize(
            entry.metadata.albumArtistName
        )
        let albumKey = ManagedAlbumIdentity(
            normalizedArtist: albumArtistKey,
            normalizedTitle: SearchNormalizer.normalize(
                entry.metadata.album
            )
        )
        let track = makeTrack(
            entry: entry,
            importID: importID,
            artist: artists[primaryArtistKey],
            album: albums[albumKey]
        )
        modelContext.insert(track)
        for (position, name) in entry.metadata.creditArtistNames.enumerated() {
            let key = SearchNormalizer.normalize(name)
            guard let artist = artists[key] else {
                continue
            }
            modelContext.insert(
                TrackArtistCreditRecord(
                    track: track,
                    artist: artist,
                    position: position,
                    displayArtistName: name
                )
            )
        }

        guard
            let lyric = entry.lyric,
            let contentHash = lyric.contentHash
        else {
            return
        }
        modelContext.insert(
            LyricRecord(
                relativePath: lyric.relativePath,
                parsingStatus: .valid,
                contentHash: contentHash,
                timingStatus: lyricTimingStatus(
                    rawValue: lyric.timingStatus
                ),
                track: track
            )
        )
    }

    private func makeTrack(
        entry: ManagedImportManifest.Entry,
        importID: UUID,
        artist: ArtistRecord?,
        album: AlbumRecord?
    ) -> TrackRecord {
        TrackRecord(
            id: entry.trackID,
            originalFilename: entry.originalFilename,
            title: entry.metadata.title,
            duration: entry.metadata.duration,
            codec: entry.metadata.codec,
            container: entry.metadata.container,
            sampleRate: entry.metadata.sampleRate,
            channelCount: entry.metadata.channelCount,
            bitDepth: entry.metadata.bitDepth,
            bitrate: entry.metadata.bitrate,
            contentHash: entry.expectedAudioHash,
            relativeMediaPath: entry.relativeMediaPath,
            importSessionID: importID,
            artist: artist,
            album: album,
            trackNumber: entry.metadata.trackNumber,
            discNumber: entry.metadata.discNumber,
            spatialFormat: entry.metadata.spatialFormat,
            sourceMetadata: encodedSourceMetadata(entry.metadata),
            replayGainTrackGain: entry.metadata.sourceMetadata?.replayGainTrackGain,
            replayGainTrackPeak: entry.metadata.sourceMetadata?.replayGainTrackPeak
        )
    }

    private func encodedSourceMetadata(
        _ metadata: ManagedImportManifest.Metadata
    ) -> Data? {
        if let snapshot = metadata.sourceMetadata {
            return try? snapshot.encodedForStorage()
        }
        return try? JSONEncoder().encode(metadata)
    }

    private func lyricTimingStatus(
        rawValue: String?
    ) -> LyricTimingStatus {
        switch rawValue {
        case "synchronized":
            .synchronized
        case "partiallySynchronized":
            .partiallySynchronized
        case "unsynchronized":
            .unsynchronized
        default:
            .missing
        }
    }
}
