@testable import Cadence
import Foundation
import GRDB
import SwiftData
import Testing

@MainActor
struct LibraryGRDBStoreIdentityTests {
    @Test("Reopening an existing catalog preserves store identity across edits, relationships and deletes")
    func reopensCatalogWithoutLosingStoreIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ids = try fixture.seed()
        let catalogID = try LibraryGRDBDatabase(url: fixture.url).identifier
        // Recreate the preceding release schema without rewriting the existing record blobs.
        try fixture.withDB { db in
            try db.execute(sql: "DROP INDEX cadence_store_identity")
            try db
                .execute(
                    sql: "DELETE FROM grdb_migrations WHERE identifier = 'catalog-stable-store-identifiers'"
                )
        }
        let before = try fixture.encodedPlaylistKey()
        do {
            let container = try LibraryGRDBMigration.container(at: fixture.url)
            let model = ModelContext(container)
            let playlist = try #require(try model.fetch(FetchDescriptor<PlaylistRecord>()).first)
            try #require(playlist.id == ids.playlist)
            playlist.rename(to: "Edited after restart")
            try model.save()
        }
        #expect(try fixture.encodedPlaylistKey() == before)
        #expect(try LibraryGRDBDatabase(url: fixture.url).identifier == catalogID)
        do {
            let container = try LibraryGRDBMigration.container(at: fixture.url)
            let model = ModelContext(container)
            let playlist = try #require(try model.fetch(FetchDescriptor<PlaylistRecord>()).first)
            #expect(playlist.name == "Edited after restart")
            let artistID = ids.artist
            var tracks = FetchDescriptor<TrackRecord>(predicate: #Predicate { $0.artist?.id == artistID })
            tracks.relationshipKeyPathsForPrefetching = [\.artist]
            let track = try #require(try model.fetch(tracks).first)
            #expect(track.id == ids.track)
            #expect(track.artist?.name == "Fixture artist")
            model.delete(playlist)
            try model.save()
        }
        let container = try LibraryGRDBMigration.container(at: fixture.url)
        let model = ModelContext(container)
        #expect(try model.fetchCount(FetchDescriptor<PlaylistRecord>()) == 0)
        #expect(try model.fetchCount(FetchDescriptor<TrackRecord>()) == 1)
    }

    @Test("Different store identities cannot overwrite one another by reusing a product UUID")
    func independentDuplicateIsStillRejected() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ids = try fixture.seed()
        let original = try fixture.encodedPlaylistKey()
        do {
            let container = try LibraryGRDBMigration.container(at: fixture.url)
            let model = ModelContext(container)
            model.insert(PlaylistRecord(id: ids.playlist, name: "Must never replace the original"))
            #expect(throws: (any Error).self) { try model.save() }
            model.rollback()
        }
        let container = try LibraryGRDBMigration.container(at: fixture.url)
        let model = ModelContext(container)
        let records = try model.fetch(FetchDescriptor<PlaylistRecord>())
        #expect(records.map(\.name) == ["Original playlist"])
        #expect(try fixture.encodedPlaylistKey() == original)
    }
}

@MainActor
private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "CadenceStoreIdentity-\(UUID())",
        directoryHint: .isDirectory
    )
    var url: URL {
        root.appending(path: "Catalog.sqlite")
    }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    struct SeedIDs {
        let playlist: UUID
        let artist: UUID
        let track: UUID
    }

    func seed() throws -> SeedIDs {
        let model = try ModelContext(LibraryGRDBMigration.container(at: url))
        let playlist = PlaylistRecord(name: "Original playlist"), artist = ArtistRecord(name: "Fixture artist")
        let track = TrackRecord(
            originalFilename: "Fixture.wav",
            title: "Fixture",
            duration: 1,
            codec: "PCM",
            container: "WAV",
            sampleRate: 44100,
            channelCount: 1,
            contentHash: String(repeating: "a", count: 64),
            relativeMediaPath: "Media/Fixture.wav",
            importSessionID: UUID(),
            artist: artist
        )
        model.insert(playlist)
        model.insert(artist)
        model.insert(track)
        try model.save()
        return SeedIDs(playlist: playlist.id, artist: artist.id, track: track.id)
    }

    func withDB(_ body: (Database) throws -> Void) throws {
        let db = try DatabaseQueue(path: url.path)
        try db.write(body)
        try db.close()
    }

    func encodedPlaylistKey() throws -> Data {
        let db = try DatabaseQueue(path: url.path)
        let key = try db.read { db in try Data.fetchOne(
            db,
            sql: "SELECT identifier FROM cadence_records WHERE entity='PlaylistRecord'"
        ) }
        try db.close()
        return try #require(key)
    }
}
