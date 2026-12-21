import Foundation
import QenTerraFoundation
import SwiftData

enum PlaylistRepositoryError: Error, Equatable, LocalizedError, Sendable {
    case playlistNotFound(UUID)
    case playlistNameEmpty
    case playlistNameTooLong(maximumLength: Int)
    case duplicatePlaylistName

    var errorDescription: String? {
        switch self {
        case .playlistNotFound:
            "The playlist is no longer in the library."
        case .playlistNameEmpty:
            "Enter a playlist name."
        case let .playlistNameTooLong(maximumLength):
            "Playlist names can contain up to \(maximumLength) characters."
        case .duplicatePlaylistName:
            "A playlist with this name already exists."
        }
    }
}

enum PlaylistNameValidation: Equatable, Sendable {
    case valid(String)
    case empty
    case tooLong(maximumLength: Int)
    case duplicate

    var normalizedName: String? {
        guard case let .valid(name) = self else {
            return nil
        }
        return name
    }

    var errorMessage: String? {
        switch self {
        case .valid:
            nil
        case .empty:
            String(localized: "Enter a playlist name.")
        case let .tooLong(maximumLength):
            String(
                localized: "Playlist names can contain up to \(maximumLength) characters."
            )
        case .duplicate:
            String(localized: "A playlist with this name already exists.")
        }
    }
}

enum PlaylistNamePolicy {
    static let maximumLength = 80

    static func normalizedName(_ requestedName: String) -> String {
        requestedName
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    static func validation(
        _ requestedName: String,
        existingPlaylists: [(id: UUID, name: String)],
        excludingID: UUID? = nil
    ) -> PlaylistNameValidation {
        let name = normalizedName(requestedName)
        guard !name.isEmpty else {
            return .empty
        }
        guard name.count <= maximumLength else {
            return .tooLong(maximumLength: maximumLength)
        }

        let normalizedSearchName = SearchNormalizer.normalize(name)
        let isDuplicate = existingPlaylists.contains { playlist in
            playlist.id != excludingID
                && SearchNormalizer.normalize(playlist.name) == normalizedSearchName
        }
        guard !isDuplicate else {
            return .duplicate
        }
        return .valid(name)
    }
}

enum CatalogDescriptionPolicy {
    static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension LibraryRepository {
    func offlineSelectionName(_ selection: CloudOfflineSelection) throws -> String? {
        switch selection {
        case let .track(id): try trackRecord(id: id)?.title
        case let .album(id): try albumRecord(id: id)?.title
        case let .playlist(id): try playlistRecord(id: id)?.name
        }
    }

    func importPlaylist(name proposedName: String, orderedIDs: [UUID]) throws -> UUID {
        let occupied = try Set(modelContext.fetch(FetchDescriptor<PlaylistRecord>()).map(\.normalizedName))
        let base = String(proposedName.prefix(72))
        var candidate = base
        var sequence = 2
        while occupied.contains(SearchNormalizer.normalize(candidate)) {
            candidate = "\(base) (\(sequence))"
            sequence += 1
        }
        let record = try PlaylistRecord(name: validatedPlaylistName(candidate))
        modelContext.insert(record)
        var inserted: Set<UUID> = []
        var position = 0
        for start in stride(from: 0, to: orderedIDs.count, by: 100) {
            let batch = Array(orderedIDs[start ..< min(start + 100, orderedIDs.count)])
            let valid = try Set(trackRecords(ids: batch).map(\.id))
            for id in batch where valid.contains(id) && inserted.insert(id).inserted {
                modelContext.insert(PlaylistEntryRecord(playlistID: record.id, trackID: id, position: position))
                position += 1
            }
        }
        do {
            try modelContext.save()
            return record.id
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    func playlistMediaEntries(id: UUID) throws -> [LibraryMediaEntry] {
        _ = try requiredPlaylistRecord(id: id)
        let predicate = #Predicate<PlaylistEntryRecord> { $0.playlistID == id }
        let descriptor = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.position)])
        let order = try modelContext.fetch(descriptor).map(\.trackID)
        var media: [LibraryMediaEntry] = []
        for start in stride(from: 0, to: order.count, by: 100) {
            let batch = Array(order[start ..< min(start + 100, order.count)])
            let tracks = try Dictionary(uniqueKeysWithValues: trackRecords(ids: batch).map { ($0.id, $0) })
            media.append(contentsOf: batch.compactMap { id in
                tracks[id].map {
                    LibraryMediaEntry(
                        id: $0.id, title: $0.title, path: $0.relativeMediaPath, contentHash: $0.contentHash
                    )
                }
            })
        }
        return media
    }

    func playlists() throws -> [LibraryPlaylistProjection] {
        let records = try modelContext.fetch(
            FetchDescriptor<PlaylistRecord>(
                sortBy: [
                    SortDescriptor(\.normalizedName),
                    SortDescriptor(\.id),
                ]
            )
        )
        guard !records.isEmpty else { return [] }
        let entries = try modelContext.fetch(
            FetchDescriptor<PlaylistEntryRecord>()
        )
        let trackIDs = Array(Set(entries.map(\.trackID)))
        let durations = try Dictionary(
            uniqueKeysWithValues: trackRecords(ids: trackIDs)
                .map { ($0.id, $0.duration) }
        )
        let entriesByPlaylist = Dictionary(
            grouping: entries,
            by: \.playlistID
        )

        return records.map { record in
            let playlistEntries = entriesByPlaylist[record.id] ?? []
            return LibraryPlaylistProjection(
                id: record.id,
                name: record.name,
                userDescription: record.userDescription,
                trackCount: playlistEntries.count,
                totalDuration: playlistEntries.reduce(0) {
                    $0 + (durations[$1.trackID] ?? 0)
                },
                modifiedAt: record.modifiedAt,
                customArtworkID: record.customArtworkID
            )
        }
    }

    func playlistTracks(
        playlistID: UUID
    ) throws -> [LibraryTrackProjection] {
        _ = try requiredPlaylistRecord(id: playlistID)
        let predicate = #Predicate<PlaylistEntryRecord> {
            $0.playlistID == playlistID
        }
        let entries = try modelContext.fetch(
            FetchDescriptor(
                predicate: predicate,
                sortBy: [SortDescriptor(\.position)]
            )
        )
        let trackIDs = entries.map(\.trackID)
        let tracks = try trackRecords(ids: trackIDs)
        let tracksByID = Dictionary(
            uniqueKeysWithValues: tracks.map { ($0.id, $0) }
        )
        return try trackProjections(
            trackIDs.compactMap { tracksByID[$0] }
        )
    }

    func orderedPlaylistTrackIDs(_ playlistID: UUID) throws -> [UUID] {
        _ = try requiredPlaylistRecord(id: playlistID)
        let predicate = #Predicate<PlaylistEntryRecord> { $0.playlistID == playlistID }
        var descriptor = FetchDescriptor(
            predicate: predicate, sortBy: [SortDescriptor(\.position), SortDescriptor(\.id)]
        )
        descriptor.propertiesToFetch = [\.trackID]
        return try modelContext.fetch(descriptor).map(\.trackID)
    }

    func movePlaylistTracks(_ playlistID: UUID, moving: Set<UUID>, before anchor: UUID?) throws {
        let order = try orderedPlaylistTrackIDs(playlistID)
        let moved = order.filter(moving.contains)
        guard !moved.isEmpty, anchor.map(moving.contains) != true else { return }
        var remaining = order.filter { !moving.contains($0) }
        let index = anchor.flatMap(remaining.firstIndex) ?? remaining.endIndex
        remaining.insert(contentsOf: moved, at: index)
        if remaining != order {
            try reorderPlaylist(playlistID: playlistID, orderedTrackIDs: remaining)
        }
    }

    func createPlaylist(
        name requestedName: String
    ) throws -> LibraryPlaylistProjection {
        let name = try validatedPlaylistName(requestedName)
        let record = PlaylistRecord(name: name)
        modelContext.insert(record)
        try savePlaylistMutation()
        return LibraryPlaylistProjection(
            id: record.id,
            name: record.name,
            userDescription: record.userDescription,
            trackCount: 0,
            totalDuration: 0,
            modifiedAt: record.modifiedAt,
            customArtworkID: record.customArtworkID
        )
    }

    func renamePlaylist(
        id: UUID,
        name requestedName: String
    ) throws {
        let playlist = try requiredPlaylistRecord(id: id)
        try updatePlaylist(
            id: id,
            name: requestedName,
            userDescription: playlist.userDescription
        )
    }

    func updatePlaylist(
        id: UUID,
        name requestedName: String,
        userDescription: String?
    ) throws {
        let playlist = try requiredPlaylistRecord(id: id)
        try playlist.rename(
            to: validatedPlaylistName(
                requestedName,
                excludingID: id
            )
        )
        playlist.userDescription = CatalogDescriptionPolicy.normalized(
            userDescription
        )
        try savePlaylistMutation()
    }

    func deletePlaylist(
        id: UUID
    ) throws {
        let playlist = try requiredPlaylistRecord(id: id)
        let entryPredicate = #Predicate<PlaylistEntryRecord> {
            $0.playlistID == id
        }
        let entries = try modelContext.fetch(FetchDescriptor(predicate: entryPredicate))
        for entry in entries {
            modelContext.delete(entry)
        }
        modelContext.delete(playlist)
        try savePlaylistMutation()
    }

    func addToPlaylist(
        playlistID: UUID,
        trackIDs requestedTrackIDs: [UUID]
    ) throws {
        guard !requestedTrackIDs.isEmpty else {
            return
        }
        let playlist = try requiredPlaylistRecord(id: playlistID)
        let predicate = #Predicate<PlaylistEntryRecord> {
            $0.playlistID == playlistID
        }
        let existing = try modelContext.fetch(
            FetchDescriptor(predicate: predicate)
        )
        let liveTrackIDs = try Set(
            trackRecords(ids: requestedTrackIDs).map(\.id)
        )
        var existingIDs = Set(existing.map(\.trackID))
        var position = (existing.map(\.position).max() ?? -1) + 1
        for trackID in requestedTrackIDs
            where liveTrackIDs.contains(trackID)
            && existingIDs.insert(trackID).inserted {
            modelContext.insert(
                PlaylistEntryRecord(
                    playlistID: playlistID,
                    trackID: trackID,
                    position: position
                )
            )
            position += 1
        }
        playlist.modifiedAt = .now
        try savePlaylistMutation()
    }

    func removeFromPlaylist(
        playlistID: UUID,
        trackIDs: [UUID]
    ) throws {
        guard !trackIDs.isEmpty else {
            return
        }
        _ = try requiredPlaylistRecord(id: playlistID)
        let predicate = #Predicate<PlaylistEntryRecord> {
            $0.playlistID == playlistID
                && trackIDs.contains($0.trackID)
        }
        let entries = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        for entry in entries {
            modelContext.delete(entry)
        }
        try normalizePlaylistPositions(playlistID: playlistID)
    }

    func reorderPlaylist(
        playlistID: UUID,
        orderedTrackIDs: [UUID]
    ) throws {
        _ = try requiredPlaylistRecord(id: playlistID)
        let predicate = #Predicate<PlaylistEntryRecord> {
            $0.playlistID == playlistID
        }
        let entries = try modelContext.fetch(
            FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.position), SortDescriptor(\.id)])
        )
        let entriesByTrackID = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.trackID, $0) }
        )
        var seen: Set<UUID> = []
        let requested = orderedTrackIDs.filter {
            entriesByTrackID[$0] != nil && seen.insert($0).inserted
        }
        let remainder = entries
            .map(\.trackID)
            .filter { seen.insert($0).inserted }
        for (position, trackID) in (requested + remainder).enumerated() {
            if let entry = entriesByTrackID[trackID], entry.position != position {
                entry.position = position
            }
        }
        if modelContext.hasChanges {
            try savePlaylistMutation()
        }
    }

    func playlistTrackIDs(
        albumID: UUID
    ) throws -> [UUID] {
        let predicate = #Predicate<TrackRecord> {
            $0.album?.id == albumID
        }
        return try modelContext.fetch(
            FetchDescriptor(predicate: predicate)
        )
        .sorted(by: Self.albumTrackOrder)
        .map(\.id)
    }

    func playlistTrackIDs(
        artistID: UUID
    ) throws -> [UUID] {
        let predicate = #Predicate<TrackArtistCreditRecord> {
            $0.artistID == artistID
        }
        let creditedTrackIDs = try modelContext.fetch(
            FetchDescriptor(predicate: predicate)
        ).map(\.trackID)
        let primaryPredicate = #Predicate<TrackRecord> {
            $0.artist?.id == artistID
        }
        let primaryTrackIDs = try modelContext.fetch(
            FetchDescriptor(predicate: primaryPredicate)
        ).map(\.id)
        let trackIDs = Array(Set(creditedTrackIDs + primaryTrackIDs))
        return try trackRecords(ids: trackIDs)
            .sorted(by: Self.artistTrackOrder)
            .map(\.id)
    }
}

private extension LibraryRepository {
    func requiredPlaylistRecord(
        id: UUID
    ) throws -> PlaylistRecord {
        guard let playlist = try playlistRecord(id: id) else {
            throw PlaylistRepositoryError.playlistNotFound(id)
        }
        return playlist
    }

    func playlistRecord(
        id: UUID
    ) throws -> PlaylistRecord? {
        let predicate = #Predicate<PlaylistRecord> { $0.id == id }
        var descriptor = FetchDescriptor(predicate: predicate)
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    func trackRecords(
        ids: [UUID]
    ) throws -> [TrackRecord] {
        guard !ids.isEmpty else {
            return []
        }
        let uniqueIDs = Array(Set(ids))
        let predicate = #Predicate<TrackRecord> {
            uniqueIDs.contains($0.id)
        }
        return try modelContext.fetch(
            FetchDescriptor(predicate: predicate)
        )
    }

    func normalizePlaylistPositions(
        playlistID: UUID
    ) throws {
        let predicate = #Predicate<PlaylistEntryRecord> {
            $0.playlistID == playlistID
        }
        let entries = try modelContext.fetch(
            FetchDescriptor(
                predicate: predicate,
                sortBy: [SortDescriptor(\.position), SortDescriptor(\.id)]
            )
        )
        for (position, entry) in entries.enumerated() where entry.position != position {
            entry.position = position
        }
        if modelContext.hasChanges {
            try savePlaylistMutation()
        }
    }

    func savePlaylistMutation() throws {
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    func validatedPlaylistName(
        _ requestedName: String,
        excludingID: UUID? = nil
    ) throws -> String {
        let records = try modelContext.fetch(
            FetchDescriptor<PlaylistRecord>()
        )
        let validation = PlaylistNamePolicy.validation(
            requestedName,
            existingPlaylists: records.map { ($0.id, $0.name) },
            excludingID: excludingID
        )
        switch validation {
        case let .valid(name):
            return name
        case .empty:
            throw PlaylistRepositoryError.playlistNameEmpty
        case let .tooLong(maximumLength):
            throw PlaylistRepositoryError.playlistNameTooLong(
                maximumLength: maximumLength
            )
        case .duplicate:
            throw PlaylistRepositoryError.duplicatePlaylistName
        }
    }
}
