import Foundation
import SwiftData

extension LibraryRepository {
    func playlistTracksWindow(
        _ playlistID: UUID, sort: LibraryTrackSort, offset: Int, limit: Int, version: TrackTableContentVersion?
    ) throws -> [LibraryTrackProjection] {
        let offset = max(offset, 0)
        let limit = min(max(limit, 1), Self.maximumPageSize)
        if let version, let cached = playlistWindowOrder,
           cached.id == playlistID, cached.version == version, cached.sort == sort {
            return try trackProjections(inOrder: Array(cached.ids.dropFirst(offset).prefix(limit)))
        }
        let ids: [UUID]
        if let version, let cached = playlistWindowMembership, cached.id == playlistID, cached.version == version {
            ids = cached.ids
        } else {
            ids = try orderedPlaylistTrackIDs(playlistID)
            if let version {
                playlistWindowMembership = PlaylistWindowMembership(id: playlistID, version: version, ids: ids)
            }
        }
        let predicate = #Predicate<TrackRecord> { ids.contains($0.id) }
        var descriptor = FetchDescriptor(predicate: predicate)
        if sort.field == .album || sort.field == .year {
            let sorted = try relationshipSortedRecords(descriptor: descriptor, sort: sort)
            if let version {
                playlistWindowOrder = PlaylistWindowOrder(
                    id: playlistID, version: version, sort: sort, ids: sorted.map(\.id)
                )
            }
            return try trackProjections(Array(sorted.dropFirst(offset).prefix(limit)))
        }
        descriptor.sortBy = sort.field == .song
            ? titleSortDescriptors(isAscending: sort.direction == .ascending)
            : scalarSortDescriptors(sort)
        descriptor.fetchOffset = offset
        descriptor.fetchLimit = limit
        descriptor.relationshipKeyPathsForPrefetching = [\.album, \.artist, \.lyrics]
        return try trackProjections(modelContext.fetch(descriptor))
    }

    func tracksWindow(
        query: LibraryTrackQuery,
        offset: Int,
        limit: Int,
        version: TrackTableContentVersion? = nil
    ) throws -> [LibraryTrackProjection] {
        let boundedOffset = max(offset, 0)
        let boundedLimit = min(max(limit, 1), Self.maximumPageSize)
        if query.sort.field == .album || query.sort.field == .year {
            if let version, query.search.isEmpty, query.scope == .all || query.scope == .favorites {
                return try relationshipSortedWindow(
                    query: query,
                    offset: boundedOffset,
                    limit: boundedLimit,
                    version: version
                )
            }
            let records = try relationshipSortedRecords(query: query)
            let pageRecords = records.dropFirst(boundedOffset)
                .prefix(boundedLimit)
            return try trackProjections(Array(pageRecords))
        }
        let sortBy = switch query.sort.field {
        case .song:
            titleSortDescriptors(
                isAscending: query.sort.direction == .ascending
            )
        case .album, .year, .duration:
            scalarSortDescriptors(query.sort)
        }
        var descriptor = trackDescriptor(
            scope: query.scope,
            search: query.search,
            sortBy: sortBy
        )
        descriptor.fetchOffset = boundedOffset
        descriptor.fetchLimit = boundedLimit
        return try trackProjections(modelContext.fetch(descriptor))
    }

    func residentTrackCatalog() throws -> ResidentTrackCatalog {
        try Task.checkCancellation()
        var descriptor = FetchDescriptor<TrackRecord>()
        descriptor.relationshipKeyPathsForPrefetching = [
            \TrackRecord.artist,
            \TrackRecord.album,
            \TrackRecord.lyrics,
        ]
        let records = try modelContext.fetch(descriptor)
        var rows: [LibraryTrackProjection] = []
        rows.reserveCapacity(records.count)
        for start in stride(from: 0, to: records.count, by: 512) {
            try Task.checkCancellation()
            let end = min(start + 512, records.count)
            try rows.append(contentsOf: trackProjections(Array(records[start ..< end])))
        }
        return ResidentTrackCatalog(rows: rows)
    }

    func residentTrackOrder(query: LibraryTrackQuery) throws -> [UUID] {
        try Task.checkCancellation()
        return switch query.sort.field {
        case .album, .year:
            try relationshipSortedRecords(query: query).map(\.id)
        case .song, .duration:
            try scalarSnapshotRecords(query: query).map(\.id)
        }
    }

    func cachedTrackWindowOrder(query: LibraryTrackQuery, version: TrackTableContentVersion) -> [UUID]? {
        guard let cached = trackWindowOrders[query], cached.version == version else {
            return nil
        }
        return cached.ids
    }

    private func scalarSnapshotRecords(query: LibraryTrackQuery) throws -> [TrackRecord] {
        var descriptor = trackDescriptor(
            scope: query.scope,
            search: query.search,
            sortBy: [SortDescriptor(\TrackRecord.sortIdentity)]
        )
        descriptor.relationshipKeyPathsForPrefetching = [
            \TrackRecord.artist,
            \TrackRecord.album,
            \TrackRecord.lyrics,
        ]
        let records = try modelContext.fetch(descriptor)
        let ascending = query.sort.direction == .ascending
        if let order = scalarSnapshotOrder(records, field: query.sort.field, ascending: ascending) {
            return order.map { records[Int($0)] }
        }
        descriptor.sortBy = query.sort.field == .song
            ? titleSortDescriptors(isAscending: ascending)
            : scalarSortDescriptors(query.sort)
        return try modelContext.fetch(descriptor)
    }

    private func scalarSnapshotOrder(
        _ records: [TrackRecord],
        field: LibraryTrackSortField,
        ascending: Bool
    ) -> [UInt32]? {
        guard records.count <= Int(UInt32.max) else { return nil }
        var order = [UInt32](repeating: 0, count: records.count)
        if field == .duration {
            guard records.allSatisfy(\.duration.isFinite) else { return nil }
            let keys = records.map { record in
                CadenceSortKey(key: 0, number: 0, duration: record.duration == 0 ? 0 : record.duration, present: true)
            }
            cadence_sort(keys, keys.count, 2, ascending, &order)
        } else {
            var text: [UInt8] = []
            var keys: [CadenceRuleSpan] = []
            keys.reserveCapacity(records.count)
            for record in records {
                let bytes = record.normalizedTitle.utf8
                // Let the store handle non-ASCII collation and preserve the cursor order.
                guard bytes.allSatisfy({ $0 > 0 && $0 < 128 }) else { return nil }
                keys.append(CadenceRuleSpan(start: text.count, length: bytes.count))
                text.append(contentsOf: bytes)
            }
            cadence_sort_titles(keys, keys.count, text, text.count, ascending, &order)
        }
        return order
    }

    private func relationshipSortedWindow(
        query: LibraryTrackQuery,
        offset: Int,
        limit: Int,
        version: TrackTableContentVersion
    ) throws -> [LibraryTrackProjection] {
        let ids = try relationshipTrackWindowIDs(query: query, version: version)
        return try trackProjections(inOrder: Array(ids.dropFirst(offset).prefix(limit)))
    }

    private func relationshipTrackWindowIDs(
        query: LibraryTrackQuery,
        version: TrackTableContentVersion
    ) throws -> [UUID] {
        if let cached = cachedTrackWindowOrder(query: query, version: version) {
            return cached
        }
        let ids = try relationshipSortedRecords(query: query).map(\.id)
        if trackWindowOrders[query] == nil, trackWindowOrders.count >= 6,
           let evicted = trackWindowOrders.keys.first {
            trackWindowOrders.removeValue(forKey: evicted)
        }
        trackWindowOrders[query] = TrackWindowOrder(version: version, ids: ids)
        return ids
    }

    private func trackProjections(inOrder windowIDs: [UUID]) throws -> [LibraryTrackProjection] {
        guard !windowIDs.isEmpty else {
            return []
        }
        let predicate = #Predicate<TrackRecord> { windowIDs.contains($0.id) }
        let byID = try Dictionary(uniqueKeysWithValues: modelContext.fetch(
            FetchDescriptor(predicate: predicate)
        ).map { ($0.id, $0) })
        return try trackProjections(windowIDs.compactMap { byID[$0] })
    }

    func tracksPage(
        query: LibraryTrackQuery,
        after cursor: LibraryPageCursor? = nil,
        limit: Int = maximumPageSize,
        windowVersion: TrackTableContentVersion? = nil
    ) throws -> LibraryPage<LibraryTrackProjection> {
        let boundedLimit = min(max(limit, 1), Self.maximumPageSize)

        if case let .artist(artistID) = query.scope {
            return try creditedTracksPage(
                artistID: artistID,
                query: query,
                after: cursor,
                limit: boundedLimit
            )
        }

        if query.sort.field == .song {
            return try titleSortedTracksPage(
                query: query,
                after: cursor,
                limit: boundedLimit
            )
        }

        if query.sort.field == .album || query.sort.field == .year {
            if let windowVersion, query.search.isEmpty, query.scope == .all || query.scope == .favorites {
                let offset = max(cursor?.offset ?? 0, 0)
                let ids = try relationshipTrackWindowIDs(query: query, version: windowVersion)
                let remaining = ids.dropFirst(offset)
                return try LibraryPage(
                    items: trackProjections(inOrder: Array(remaining.prefix(boundedLimit))),
                    nextCursor: remaining.count > boundedLimit ? .offset(offset + boundedLimit) : nil
                )
            }
            return try relationshipSortedTracksPage(
                query: query,
                after: cursor,
                limit: boundedLimit
            )
        }

        return try offsetSortedTracksPage(
            query: query,
            after: cursor,
            limit: boundedLimit,
            sortBy: scalarSortDescriptors(query.sort)
        )
    }
}
