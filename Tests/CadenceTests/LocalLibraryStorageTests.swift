@testable import Cadence
import Foundation
import SwiftData
import Testing

struct LocalLibraryStorageTests {
    @MainActor
    @Test("Local library writes catalog changes into Application Support")
    func applicationSupportIsCanonicalStore() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "Cadence-Local-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let musicDirectory = root.appending(
            path: "Managed",
            directoryHint: .isDirectory
        )
        let applicationSupportDirectory = root.appending(
            path: "Application Support",
            directoryHint: .isDirectory
        )
        let location = ManagedLibraryLocation(
            musicDirectory: musicDirectory
        )
        let package = ManagedLibraryPackage(location: location)
        try package.bootstrapForConfirmedImport()
        let identity = LibraryIdentity()
        try package.writeIdentity(identity)
        let localCatalog = LocalLibraryCatalogLocation(
            applicationSupportDirectory: applicationSupportDirectory,
            identity: identity
        )
        let source = try LibraryContainerFactory.persistent(package: package)
        let sourceContext = ModelContext(source)
        sourceContext.insert(TagRecord(displayPath: "Local / Canonical"))
        try sourceContext.save()

        let reopened = try LibraryContainerFactory.persistentLocal(
            package: package,
            applicationSupportDirectory: applicationSupportDirectory
        )
        let context = ModelContext(reopened)
        let tags = try context.fetch(FetchDescriptor<TagRecord>())
        #expect(tags.map(\.displayPath) == ["Local / Canonical"])
        #expect(try LibraryGRDBDatabase.usesGRDB(at: localCatalog.storeURL))
        #expect(FileManager.default.fileExists(atPath: localCatalog.storeURL.path))
        #expect(!FileManager.default.fileExists(atPath: package.metadataStoreURL.path))
        withExtendedLifetime(source) {}
    }

    @MainActor
    @Test("GRDB migration preserves track and playlist identities, relationships, and subsequent writes")
    func migratesLibraryAndReopensSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "Cadence-GRDB-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let support = directory.appending(path: "Application Support", directoryHint: .isDirectory)
        let location = ManagedLibraryLocation(musicDirectory: directory.appending(path: "Music"))
        let package = ManagedLibraryPackage(location: location)
        try package.bootstrapForConfirmedImport()
        let identity = LibraryIdentity()
        try package.writeIdentity(identity)
        let local = LocalLibraryCatalogLocation(applicationSupportDirectory: support, identity: identity)

        let old = try LibraryContainerFactory.persistent(package: package)
        let original = ModelContext(old)
        let fixture = try seedMigrationCatalog(original)

        let migrated = try LibraryContainerFactory.persistentLocal(
            package: package, applicationSupportDirectory: support
        )
        let context = ModelContext(migrated)
        let artistID = fixture.artistID
        let query = FetchDescriptor<TrackRecord>(predicate: #Predicate { $0.artist?.id == artistID })
        let restored = try #require(context.fetch(query).first)
        #expect(restored.id == fixture.trackID)
        #expect(restored.album?.id == fixture.albumID)
        #expect(restored.lyrics?.id == fixture.lyricID)
        #expect(restored.lastPlayedAt == fixture.lastPlayedAt)
        #expect(restored.isFavorite)
        #expect(try context.fetch(FetchDescriptor<TagAssignmentRecord>()).first?.tagID == fixture.tagID)
        let restoredEntry = try #require(context.fetch(FetchDescriptor<PlaylistEntryRecord>()).first)
        #expect(restoredEntry.id == fixture.entryID)
        #expect(restoredEntry.playlistID == fixture.playlistID)
        #expect(restoredEntry.trackID == fixture.trackID)
        restored.rename(to: "Updated")
        try context.save()

        let snapshot = directory.appending(path: "Backup.sqlite")
        try CloudLibraryCatalog.copyDatabase(from: local.storeURL, to: snapshot)
        let reopened = try LibraryGRDBMigration.container(at: snapshot)
        let restoredContext = ModelContext(reopened)
        let copied = try #require(restoredContext.fetch(query).first)
        #expect(copied.id == fixture.trackID)
        #expect(copied.title == "Updated")
        #expect(copied.lyrics?.track?.id == fixture.trackID)
        #expect(copied.artist?.albums.map(\.id) == [fixture.albumID])
        #expect(copied.album?.tracks.map(\.id) == [fixture.trackID])
        let detachedID = fixture.detachedAlbumID
        let detached = try #require(restoredContext.fetch(
            FetchDescriptor<AlbumRecord>(predicate: #Predicate { $0.id == detachedID })
        ).first)
        #expect(detached.artist == nil)
        #expect(detached.tracks.isEmpty)
        #expect(try restoredContext.fetch(FetchDescriptor<PlaylistRecord>()).first?.id == fixture.playlistID)
    }

    @MainActor
    @Test("Cold legacy relationships are resolved to destination identifiers, including empty and nil links")
    func migratesColdRelationshipIdentifiers() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString, directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = try LibraryContainerFactory.legacyPersistent(storeURL: root.appending(path: "Legacy.store"))
        let writer = ModelContext(legacy)
        let artist = ArtistRecord(name: "Source Artist")
        let linked = AlbumRecord(title: "Linked", artist: artist)
        let unlinked = AlbumRecord(title: "Unlinked")
        writer.insert(artist)
        writer.insert(linked)
        writer.insert(unlinked)
        try writer.save()
        let mapping = try LibraryGRDBStore.remap(
            [artist.persistentModelID, linked.persistentModelID, unlinked.persistentModelID], to: "Destination"
        )
        let reader = ModelContext(legacy)
        // Do not prefetch: this is the state a store can return even when given a prefetch hint.
        for album in try reader.fetch(FetchDescriptor<AlbumRecord>()) {
            let id = try #require(mapping[album.persistentModelID])
            let snapshot = LibraryGRDBMigration.portableSnapshot(
                from: album, relationships: [\.artist, \.tracks], destinationID: id, mapping: mapping
            )
            let decoded = try JSONDecoder().decode(MigratedAlbumLinks.self, from: JSONEncoder().encode(snapshot))
            #expect(decoded.tracks.isEmpty)
            #expect(decoded.artist == (album.id == linked.id ? mapping[artist.persistentModelID] : nil))
        }
        let artistReader = ModelContext(legacy)
        let coldArtist = try #require(artistReader.fetch(FetchDescriptor<ArtistRecord>()).first)
        let destinationArtistID = try #require(mapping[artist.persistentModelID])
        let destinationAlbumID = try #require(mapping[linked.persistentModelID])
        let snapshot = LibraryGRDBMigration.portableSnapshot(
            from: coldArtist, relationships: [\.albums, \.tracks],
            destinationID: destinationArtistID, mapping: mapping
        )
        let decoded = try JSONDecoder().decode(MigratedArtistLinks.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded.albums == [destinationAlbumID])
        #expect(decoded.tracks.isEmpty)
    }

    private struct MigratedAlbumLinks: Decodable {
        let artist: PersistentIdentifier?
        let tracks: [PersistentIdentifier]
    }

    private struct MigratedArtistLinks: Decodable {
        let albums: [PersistentIdentifier]
        let tracks: [PersistentIdentifier]
    }

    private struct MigrationCatalogFixture {
        let artistID: UUID
        let albumID: UUID
        let detachedAlbumID: UUID
        let trackID: UUID
        let lyricID: UUID
        let lastPlayedAt: Date?
        let playlistID: UUID
        let entryID: UUID
        let tagID: UUID
    }

    @MainActor
    private func seedMigrationCatalog(_ original: ModelContext) throws -> MigrationCatalogFixture {
        let artist = ArtistRecord(name: "Artist")
        let album = AlbumRecord(title: "Album", artist: artist, year: 2000)
        let session = ImportSessionRecord(sourceDisplayName: "Import", state: .complete)
        let track = TrackRecord(
            originalFilename: "Track.flac", title: "Track", duration: 180, codec: "FLAC", container: "FLAC",
            sampleRate: 44100, channelCount: 2, contentHash: String(repeating: "a", count: 64),
            relativeMediaPath: "Media/Track.flac", importSessionID: session.id, artist: artist, album: album,
            lastPlayedAt: Date(timeIntervalSinceReferenceDate: 25), isFavorite: true
        )
        let lyric = LyricRecord(
            relativePath: "Lyrics/Track.lrc", contentHash: "lyrics", timingStatus: .synchronized, track: track
        )
        track.lyrics = lyric
        let playlist = PlaylistRecord(name: "Playlist")
        let entry = PlaylistEntryRecord(playlistID: playlist.id, trackID: track.id, position: 0)
        let tag = TagRecord(displayPath: "Genre / Ambient")
        let assignment = TagAssignmentRecord(targetKind: .track, targetID: track.id, tagID: tag.id)
        let detachedAlbum = AlbumRecord(title: "Detached")
        original.insert(detachedAlbum)
        original.insert(track)
        original.insert(session)
        original.insert(playlist)
        original.insert(entry)
        original.insert(tag)
        original.insert(assignment)
        try original.save()

        return MigrationCatalogFixture(
            artistID: artist.id,
            albumID: album.id,
            detachedAlbumID: detachedAlbum.id,
            trackID: track.id,
            lyricID: lyric.id,
            lastPlayedAt: track.lastPlayedAt,
            playlistID: playlist.id,
            entryID: entry.id,
            tagID: tag.id
        )
    }
}
