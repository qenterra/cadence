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
                playlistWindowOrder = PlaylistWindowOrder(id: playlistID, version: version, sort: sort, ids: sorted.map(\.id))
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

private extension LibraryRepository {
    func creditedTracksPage(
        artistID: UUID,
        query: LibraryTrackQuery,
        after cursor: LibraryPageCursor?,
        limit: Int
    ) throws -> LibraryPage<LibraryTrackProjection> {
        let trackIDs = try creditedTrackIDs(artistID: artistID)
        guard !trackIDs.isEmpty else {
            return LibraryPage(items: [], nextCursor: nil)
        }

        if query.sort.field == .song {
            var descriptor = creditedTitleDescriptor(
                trackIDs: trackIDs,
                query: query,
                after: cursor
            )
            descriptor.fetchLimit = limit + 1
            return try trackPage(
                records: modelContext.fetch(descriptor),
                limit: limit,
                sortValue: \.normalizedTitle,
                identity: \.sortIdentity
            )
        }

        let offset = cursor?.offset ?? 0
        var descriptor = creditedTracksDescriptor(
            trackIDs: trackIDs,
            query: query
        )
        if query.sort.field == .album || query.sort.field == .year {
            return try slicedOffsetPage(
                records: relationshipSortedRecords(
                    descriptor: descriptor,
                    sort: query.sort
                ),
                offset: offset,
                limit: limit
            )
        }
        descriptor.sortBy = scalarSortDescriptors(query.sort)
        descriptor.fetchOffset = offset
        descriptor.fetchLimit = limit + 1
        return try offsetPage(
            records: modelContext.fetch(descriptor),
            offset: offset,
            limit: limit
        )
    }

    func creditedTracksDescriptor(
        trackIDs: [UUID],
        query: LibraryTrackQuery
    ) -> FetchDescriptor<TrackRecord> {
        let hasSearch = !query.search.isEmpty
        let search = query.search
        let predicate = #Predicate<TrackRecord> { record in
            trackIDs.contains(record.id)
                && (!hasSearch || record.normalizedTitle.contains(search))
        }
        return FetchDescriptor(
            predicate: predicate,
            sortBy: [SortDescriptor(\TrackRecord.sortIdentity)]
        )
    }

    func creditedTrackIDs(artistID: UUID) throws -> [UUID] {
        let creditPredicate = #Predicate<TrackArtistCreditRecord> { credit in
            credit.artistID == artistID
        }
        let credited = try modelContext.fetch(
            FetchDescriptor(predicate: creditPredicate)
        ).map(\.trackID)
        let primaryPredicate = #Predicate<TrackRecord> { track in
            track.artist?.id == artistID
        }
        let primary = try modelContext.fetch(
            FetchDescriptor(predicate: primaryPredicate)
        ).map(\.id)
        return Array(Set(credited + primary))
    }

    func creditedTitleDescriptor(
        trackIDs: [UUID],
        query: LibraryTrackQuery,
        after cursor: LibraryPageCursor?
    ) -> FetchDescriptor<TrackRecord> {
        let hasSearch = !query.search.isEmpty
        let search = query.search
        let hasCursor = cursor != nil
        let cursorValue = cursor?.sortValue ?? ""
        let cursorIdentity = cursor?.identity ?? ""
        let isAscending = query.sort.direction == .ascending
        let predicate = #Predicate<TrackRecord> { record in
            trackIDs.contains(record.id)
                && (!hasSearch || record.normalizedTitle.contains(search))
                && (
                    !hasCursor
                        || isAscending && (
                            record.normalizedTitle > cursorValue
                                || record.normalizedTitle == cursorValue
                                && record.sortIdentity > cursorIdentity
                        )
                        || !isAscending && (
                            record.normalizedTitle < cursorValue
                                || record.normalizedTitle == cursorValue
                                && record.sortIdentity > cursorIdentity
                        )
                )
        }
        return FetchDescriptor(
            predicate: predicate,
            sortBy: titleSortDescriptors(isAscending: isAscending)
        )
    }

    func titleSortedTracksPage(
        query: LibraryTrackQuery,
        after cursor: LibraryPageCursor?,
        limit: Int
    ) throws -> LibraryPage<LibraryTrackProjection> {
        var descriptor = titleSortedDescriptor(
            query: query,
            after: cursor
        )
        descriptor.fetchLimit = limit + 1
        return try trackPage(
            records: modelContext.fetch(descriptor),
            limit: limit,
            sortValue: \.normalizedTitle,
            identity: \.sortIdentity
        )
    }

    func offsetSortedTracksPage(
        query: LibraryTrackQuery,
        after cursor: LibraryPageCursor?,
        limit: Int,
        sortBy: [SortDescriptor<TrackRecord>]
    ) throws -> LibraryPage<LibraryTrackProjection> {
        let offset = cursor?.offset ?? 0
        var descriptor = trackDescriptor(
            scope: query.scope,
            search: query.search,
            sortBy: sortBy
        )
        descriptor.fetchOffset = offset
        descriptor.fetchLimit = limit + 1
        let records = try modelContext.fetch(descriptor)
        return try offsetPage(
            records: records,
            offset: offset,
            limit: limit
        )
    }

    func relationshipSortedTracksPage(
        query: LibraryTrackQuery,
        after cursor: LibraryPageCursor?,
        limit: Int
    ) throws -> LibraryPage<LibraryTrackProjection> {
        try slicedOffsetPage(
            records: relationshipSortedRecords(query: query),
            offset: cursor?.offset ?? 0,
            limit: limit
        )
    }

    func relationshipSortedRecords(
        query: LibraryTrackQuery
    ) throws -> [TrackRecord] {
        let descriptor = trackDescriptor(
            scope: query.scope,
            search: query.search,
            sortBy: [SortDescriptor(\TrackRecord.sortIdentity)]
        )
        return try relationshipSortedRecords(
            descriptor: descriptor,
            sort: query.sort
        )
    }

    func relationshipSortedRecords(
        descriptor input: FetchDescriptor<TrackRecord>,
        sort: LibraryTrackSort
    ) throws -> [TrackRecord] {
        var descriptor = input
        descriptor.relationshipKeyPathsForPrefetching = [\TrackRecord.album]
        let records = try modelContext.fetch(descriptor)
        guard records.count <= Int(UInt32.max) else {
            return records.sorted { Self.relationshipTrackOrder(lhs: $0, rhs: $1, sort: sort) }
        }
        let albumRanks: [String: UInt64]
        if sort.field == .album {
            let titles = Set(records.compactMap { $0.album?.normalizedTitle }).sorted()
            albumRanks = Dictionary(uniqueKeysWithValues: titles.enumerated().map {
                ($0.element, UInt64($0.offset))
            })
        } else {
            albumRanks = [:]
        }
        let keys = records.map { record in
            let album = record.album
            let rank = album.flatMap { albumRanks[$0.normalizedTitle] }
            return CadenceSortKey(
                key: rank ?? 0,
                number: Int64(album?.year ?? 0),
                duration: 0,
                present: sort.field == .album ? rank != nil : album?.year != nil
            )
        }
        var order = [UInt32](repeating: 0, count: keys.count)
        cadence_sort(
            keys,
            keys.count,
            sort.field == .year ? 1 : 0,
            sort.direction == .ascending,
            &order
        )
        return order.map { records[Int($0)] }
    }

    func slicedOffsetPage(
        records: [TrackRecord],
        offset: Int,
        limit: Int
    ) throws -> LibraryPage<LibraryTrackProjection> {
        let candidates = records.dropFirst(offset).prefix(limit + 1)
        return try offsetPage(
            records: Array(candidates),
            offset: offset,
            limit: limit
        )
    }

    func offsetPage(
        records: [TrackRecord],
        offset: Int,
        limit: Int
    ) throws -> LibraryPage<LibraryTrackProjection> {
        let pageRecords = Array(records.prefix(limit))
        return try LibraryPage(
            items: trackProjections(pageRecords),
            nextCursor: records.count > limit
                ? .offset(offset + pageRecords.count)
                : nil
        )
    }
}
