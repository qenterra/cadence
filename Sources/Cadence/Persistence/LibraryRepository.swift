import Foundation
import QenTerraFoundation
import SwiftData

@ModelActor
actor LibraryRepository {
    static let maximumPageSize = 200
    var trackWindowOrders: [LibraryTrackQuery: TrackWindowOrder] = [:]
    var playlistWindowMembership: PlaylistWindowMembership?
    var playlistWindowOrder: PlaylistWindowOrder?

    struct PlaylistWindowMembership {
        let id: UUID
        let version: TrackTableContentVersion
        let ids: [UUID]
    }

    struct PlaylistWindowOrder {
        let id: UUID
        let version: TrackTableContentVersion
        let sort: LibraryTrackSort
        let ids: [UUID]
    }

    struct TrackWindowOrder {
        let version: TrackTableContentVersion
        let ids: [UUID]
    }

    func tracksPage(
        after cursor: LibraryPageCursor? = nil,
        search: String? = nil,
        limit: Int = maximumPageSize
    ) throws -> LibraryPage<LibraryTrackProjection> {
        try tracksPage(
            query: LibraryTrackQuery(search: search ?? ""),
            after: cursor,
            limit: limit
        )
    }

    func artistsPage(
        after cursor: LibraryPageCursor? = nil,
        search: String? = nil,
        limit: Int = maximumPageSize
    ) throws -> LibraryPage<LibraryArtistProjection> {
        let boundedLimit = min(max(limit, 1), Self.maximumPageSize)
        var descriptor = LibraryFetchDescriptors.artists(
            after: cursor,
            search: SearchNormalizer.normalize(search ?? "")
        )
        descriptor.fetchLimit = boundedLimit + 1

        let records = try modelContext.fetch(descriptor)
        let hasMore = records.count > boundedLimit
        let pageRecords = Array(records.prefix(boundedLimit))
        return try LibraryPage(
            items: artistProjections(pageRecords),
            nextCursor: hasMore
                ? pageRecords.last.map {
                    LibraryPageCursor(
                        sortValue: $0.normalizedName,
                        identity: $0.sortIdentity
                    )
                }
                : nil
        )
    }

    func albumsPage(
        after cursor: LibraryPageCursor? = nil,
        search: String? = nil,
        limit: Int = maximumPageSize
    ) throws -> LibraryPage<LibraryAlbumProjection> {
        let boundedLimit = min(max(limit, 1), Self.maximumPageSize)
        var descriptor = LibraryFetchDescriptors.albums(
            after: cursor,
            search: SearchNormalizer.normalize(search ?? "")
        )
        descriptor.fetchLimit = boundedLimit + 1

        let records = try modelContext.fetch(descriptor)
        return try albumPage(
            records: records,
            limit: boundedLimit,
            sortValue: \.normalizedTitle,
            identity: \.sortIdentity
        )
    }

    func playbackTracks(ids: [UUID]) throws -> [PlaybackTrack] {
        guard !ids.isEmpty else {
            return []
        }

        let requestedIDs = Array(Set(ids))
        let predicate = #Predicate<TrackRecord> { track in
            requestedIDs.contains(track.id)
        }
        let records = try modelContext.fetch(
            FetchDescriptor(predicate: predicate)
        )
        let recordsByID = Dictionary(
            uniqueKeysWithValues: records.map { ($0.id, $0) }
        )

        let orderedRecords = ids.compactMap { recordsByID[$0] }
        return try playbackProjections(orderedRecords)
    }

    func offlinePlaybackTracks(for selections: Set<CloudOfflineSelection>) throws -> [PlaybackTrack] {
        var ids: Set<UUID> = []
        for selection in selections {
            try Task.checkCancellation()
            switch selection {
            case let .track(trackID):
                ids.insert(trackID)
            case let .album(albumID):
                try ids.formUnion(playlistTrackIDs(albumID: albumID))
            case let .playlist(playlistID):
                let predicate = #Predicate<PlaylistEntryRecord> { $0.playlistID == playlistID }
                let entries = try modelContext.fetch(FetchDescriptor(predicate: predicate))
                ids.formUnion(entries.map(\.trackID))
            }
        }
        return try Array(ids).chunked(maximumCount: 100).flatMap { try playbackTracks(ids: $0) }
    }

    func relocationAssetPaths() throws -> [String] {
        var tracks = FetchDescriptor<TrackRecord>()
        tracks.propertiesToFetch = [\.relativeMediaPath]
        var lyrics = FetchDescriptor<LyricRecord>()
        lyrics.propertiesToFetch = [\.relativePath]
        var artwork = FetchDescriptor<ArtworkRecord>()
        artwork.propertiesToFetch = [\.relativeOriginalPath]
        return try modelContext.fetch(tracks).map(\.relativeMediaPath).filter { LinkedMediaPath($0) == nil }
            + modelContext.fetch(lyrics).map(\.relativePath)
            + modelContext.fetch(artwork).map(\.relativeOriginalPath)
    }

    func libraryMediaEntries(linkedOnly: Bool = false) throws -> [LibraryMediaEntry] {
        var descriptor = if linkedOnly {
            FetchDescriptor<TrackRecord>(predicate: #Predicate { $0.relativeMediaPath.starts(with: "Sources/") })
        } else {
            FetchDescriptor<TrackRecord>(sortBy: [SortDescriptor(\.normalizedTitle)])
        }
        descriptor.propertiesToFetch = [\.id, \.title, \.relativeMediaPath, \.contentHash]
        return try modelContext.fetch(descriptor).map {
            LibraryMediaEntry(id: $0.id, title: $0.title, path: $0.relativeMediaPath, contentHash: $0.contentHash)
        }
    }

    func existingTrackIDs(in ids: [UUID]) throws -> Set<UUID> {
        let requested = Set(ids)
        var catalog = FetchDescriptor<TrackRecord>()
        catalog.propertiesToFetch = [\.id]
        if requested.count >= 4096, !modelContext.hasChanges,
           try modelContext.fetchCount(catalog) / 2 <= requested.count {
            catalog.includePendingChanges = false
            var result: Set<UUID> = []
            for record in try modelContext.fetch(catalog, batchSize: 1024) {
                try Task.checkCancellation()
                if requested.contains(record.id) {
                    result.insert(record.id)
                }
            }
            return result
        }
        var result: Set<UUID> = []
        for chunk in Array(requested).chunked(maximumCount: 100) {
            try Task.checkCancellation()
            let predicate = #Predicate<TrackRecord> { chunk.contains($0.id) }
            var descriptor = FetchDescriptor(predicate: predicate)
            descriptor.propertiesToFetch = [\.id]
            try result.formUnion(modelContext.fetch(descriptor).map(\.id))
        }
        return result
    }

    func allTrackIDs() throws -> [UUID] {
        try modelContext.fetch(
            FetchDescriptor<TrackRecord>(
                sortBy: [
                    SortDescriptor(\.normalizedTitle),
                    SortDescriptor(\.sortIdentity),
                ]
            )
        )
        .map(\.id)
    }

    func containsExactHash(_ contentHash: String) throws -> Bool {
        let predicate = #Predicate<TrackRecord> { track in
            track.contentHash == contentHash
        }
        var descriptor = FetchDescriptor(predicate: predicate)
        descriptor.fetchLimit = 1
        return try !modelContext.fetch(descriptor).isEmpty
    }

    func importDuplicateEvidence(
        probes: [ImportDuplicateProbe]
    ) throws -> ImportDuplicateEvidence {
        guard !probes.isEmpty else {
            return .empty
        }

        let hashes = Array(Set(probes.map(\.contentHash)))
        let identities = Set(probes.map(\.identity))
        let titles = Array(Set(identities.map(\.normalizedTitle)))
        return try ImportDuplicateEvidence(
            exactHashes: committedHashes(in: hashes),
            metadataIdentities: committedMetadataIdentities(
                in: titles,
                requested: identities
            )
        )
    }

    func committedHashes(
        in hashes: [String]
    ) throws -> Set<String> {
        var matches: Set<String> = []
        for hashChunk in hashes.chunked(maximumCount: 100) {
            let predicate = #Predicate<TrackRecord> { track in
                hashChunk.contains(track.contentHash)
            }
            var descriptor = FetchDescriptor(predicate: predicate)
            descriptor.fetchLimit = hashChunk.count
            try matches.formUnion(
                modelContext.fetch(descriptor).map(\.contentHash)
            )
        }
        return matches
    }

    private func committedMetadataIdentities(
        in titles: [String],
        requested identities: Set<ImportMetadataIdentity>
    ) throws -> Set<ImportMetadataIdentity> {
        var matches: Set<ImportMetadataIdentity> = []
        for titleChunk in titles.chunked(maximumCount: 100) {
            var offset = 0
            while true {
                let predicate = #Predicate<TrackRecord> { track in
                    titleChunk.contains(track.normalizedTitle)
                }
                var descriptor = FetchDescriptor(
                    predicate: predicate,
                    sortBy: [
                        SortDescriptor(\.normalizedTitle),
                        SortDescriptor(\.sortIdentity),
                    ]
                )
                descriptor.fetchLimit = Self.maximumPageSize
                descriptor.fetchOffset = offset
                let page = try modelContext.fetch(descriptor)

                for track in page {
                    let identity = ImportMetadataIdentity(
                        normalizedArtist: track.artist?.normalizedName
                            ?? SearchNormalizer.normalize("Unknown Artist"),
                        normalizedTitle: track.normalizedTitle
                    )
                    if identities.contains(identity) {
                        matches.insert(identity)
                    }
                }

                guard page.count == Self.maximumPageSize else {
                    break
                }
                offset += page.count
            }
        }
        return matches
    }
}

private extension Array {
    func chunked(
        maximumCount: Int
    ) -> [[Element]] {
        guard !isEmpty else {
            return []
        }
        return stride(from: 0, to: count, by: maximumCount).map {
            Array(self[$0 ..< Swift.min($0 + maximumCount, count)])
        }
    }
}
