import Foundation
import QenTerraFoundation
import SwiftData

extension LibraryRepository {
    func catalogIndexEntries(group: CatalogSearchGroup) throws -> [CatalogIndexEntry] {
        switch group {
        case .tracks:
            return try trackIndexEntries(ids: nil)
        case .artists:
            var descriptor = FetchDescriptor<ArtistRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedName, \.sortIdentity]
            return try modelContext.fetch(descriptor).map(artistIndexEntry)
        case .albums:
            var descriptor = FetchDescriptor<AlbumRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedTitle, \.sortIdentity]
            return try modelContext.fetch(descriptor).map(albumIndexEntry)
        case .tags:
            var descriptor = FetchDescriptor<TagRecord>()
            descriptor.propertiesToFetch = [\.id, \.normalizedPath]
            return try modelContext.fetch(descriptor).map(tagIndexEntry)
        case .lyrics:
            return []
        }
    }

    func catalogIndexDelta(_ changes: [PersistentIdentifier: Bool]) throws -> CatalogIndexDelta? {
        var documents: [CatalogIndexEntry] = []
        var keys: Set<String> = []
        var trackIDs: Set<UUID> = []
        for (id, deleted) in changes {
            try Task.checkCancellation()
            switch id.entityName {
            case "TrackRecord", "AlbumRecord", "ArtistRecord", "TagRecord":
                try keys.insert(Self.catalogModelKey(id))
                if deleted {
                    if id.entityName == "AlbumRecord" || id.entityName == "ArtistRecord" {
                        return nil
                    }
                    continue
                }
            case "TrackArtistCreditRecord":
                if deleted {
                    return nil
                }
            default:
                continue
            }
            guard try appendIndexChanges(for: id, documents: &documents, trackIDs: &trackIDs) else {
                return nil
            }
        }
        let tracks = try trackIndexEntries(ids: Array(trackIDs))
        for track in tracks {
            if let key = track.modelKey {
                keys.insert(key)
            }
        }
        documents.append(contentsOf: tracks)
        return CatalogIndexDelta(keys: keys, documents: documents)
    }

    private func appendIndexChanges(
        for id: PersistentIdentifier, documents: inout [CatalogIndexEntry], trackIDs: inout Set<UUID>
    ) throws -> Bool {
        switch modelContext.model(for: id) {
        case let track as TrackRecord:
            trackIDs.insert(track.id)
        case let credit as TrackArtistCreditRecord:
            trackIDs.insert(credit.trackID)
        case let artist as ArtistRecord:
            try documents.append(artistIndexEntry(artist))
            try trackIDs.formUnion(playlistTrackIDs(artistID: artist.id))
        case let album as AlbumRecord:
            try documents.append(albumIndexEntry(album))
            try trackIDs.formUnion(playlistTrackIDs(albumID: album.id))
        case let tag as TagRecord:
            try documents.append(tagIndexEntry(tag))
        default:
            return false
        }
        return true
    }

    private func trackIndexEntries(ids: [UUID]?) throws -> [CatalogIndexEntry] {
        if ids?.isEmpty == true {
            return []
        }
        var credits = if let ids {
            FetchDescriptor(predicate: #Predicate<TrackArtistCreditRecord> { ids.contains($0.trackID) })
        } else {
            FetchDescriptor<TrackArtistCreditRecord>()
        }
        credits.propertiesToFetch = [\.trackID, \.displayArtistName]
        credits.includePendingChanges = false
        var byTrack: [UUID: [String]] = [:]
        for (offset, credit) in try modelContext.fetch(credits, batchSize: 1024).enumerated() {
            if offset.isMultiple(of: 512) {
                try Task.checkCancellation()
            }
            byTrack[credit.trackID, default: []].append(credit.displayArtistName)
        }
        var tracks = if let ids {
            FetchDescriptor(predicate: #Predicate<TrackRecord> { ids.contains($0.id) })
        } else {
            FetchDescriptor<TrackRecord>()
        }
        tracks.relationshipKeyPathsForPrefetching = [\.artist, \.album]
        tracks.includePendingChanges = false
        return try modelContext.fetch(tracks, batchSize: 1024).enumerated().map { offset, track in
            if offset.isMultiple(of: 512) {
                try Task.checkCancellation()
            }
            let names = byTrack[track.id, default: []].joined(separator: " ")
            let document = [
                track.normalizedTitle, track.artist?.normalizedName ?? "",
                track.album?.normalizedTitle ?? "", names, track.originalFilename,
            ].joined(separator: " ")
            return try CatalogIndexEntry(
                id: track.id, key: track.normalizedTitle, identity: track.sortIdentity, group: .tracks,
                searchText: SearchNormalizer.normalize(document),
                modelKey: Self.catalogModelKey(track.persistentModelID)
            )
        }
    }

    private func artistIndexEntry(_ record: ArtistRecord) throws -> CatalogIndexEntry {
        try CatalogIndexEntry(id: record.id, key: record.normalizedName, identity: record.sortIdentity,
                              group: .artists, modelKey: Self.catalogModelKey(record.persistentModelID))
    }

    private func albumIndexEntry(_ record: AlbumRecord) throws -> CatalogIndexEntry {
        try CatalogIndexEntry(id: record.id, key: record.normalizedTitle, identity: record.sortIdentity,
                              group: .albums, modelKey: Self.catalogModelKey(record.persistentModelID))
    }

    private func tagIndexEntry(_ record: TagRecord) throws -> CatalogIndexEntry {
        try CatalogIndexEntry(id: record.id, key: record.normalizedPath, identity: record.id.uuidString,
                              group: .tags, modelKey: Self.catalogModelKey(record.persistentModelID))
    }

    private static func catalogModelKey(_ id: PersistentIdentifier) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(id).base64EncodedString()
    }

    func catalogSearch(
        from hits: [CatalogSearchGroup: [CatalogIndexEntry]],
        limit: Int
    ) throws -> CatalogSearchResults? {
        try Task.checkCancellation()
        let trackIDs = hits[.tracks, default: []].prefix(limit).map(\.id)
        let albumIDs = hits[.albums, default: []].prefix(limit).map(\.id)
        let artistIDs = hits[.artists, default: []].prefix(limit).map(\.id)
        let tagIDs = hits[.tags, default: []].prefix(limit).map(\.id)
        let tracks = try trackProjections(indexedRows(trackIDs, descriptor: FetchDescriptor<TrackRecord>(
            predicate: #Predicate<TrackRecord> { trackIDs.contains($0.id) }
        ), id: \.id))
        let albums = try albumProjections(indexedRows(albumIDs, descriptor: FetchDescriptor<AlbumRecord>(
            predicate: #Predicate<AlbumRecord> { albumIDs.contains($0.id) }
        ), id: \.id))
        let artists = try artistProjections(indexedRows(artistIDs, descriptor: FetchDescriptor<ArtistRecord>(
            predicate: #Predicate<ArtistRecord> { artistIDs.contains($0.id) }
        ), id: \.id))
        let tags = try indexedRows(tagIDs, descriptor: FetchDescriptor<TagRecord>(
            predicate: #Predicate<TagRecord> { tagIDs.contains($0.id) }
        ), id: \.id).map(LibraryProjectionFactory.tag)
        guard tracks.count == trackIDs.count, albums.count == albumIDs.count,
              artists.count == artistIDs.count, tags.count == tagIDs.count else { return nil }
        func cursor(for group: CatalogSearchGroup) -> LibraryPageCursor? {
            guard let matches = hits[group], matches.count > limit else { return nil }
            return LibraryPageCursor(sortValue: matches[limit - 1].key, identity: matches[limit - 1].identity)
        }
        return CatalogSearchResults(
            tracks: tracks, albums: albums, artists: artists, tags: tags, lyrics: [],
            trackCursor: cursor(for: .tracks), albumCursor: cursor(for: .albums),
            artistCursor: cursor(for: .artists), tagCursor: cursor(for: .tags)
        )
    }

    private func indexedRows<RowModel: PersistentModel>(
        _ ids: [UUID], descriptor: FetchDescriptor<RowModel>, id: KeyPath<RowModel, UUID>
    ) throws -> [RowModel] {
        guard !ids.isEmpty else { return [] }
        let records = try modelContext.fetch(descriptor)
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0[keyPath: id], $0) })
        return ids.compactMap { byID[$0] }
    }
}
