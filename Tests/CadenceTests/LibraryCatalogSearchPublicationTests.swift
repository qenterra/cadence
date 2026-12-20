@testable import Cadence
import Foundation
import QenTerraFoundation
import SwiftData
import Testing

@MainActor
struct LibraryCatalogSearchPublicationTests {
    @Test("Semantic refresh reloads both facet-only and track metadata matches", arguments: [false, true])
    func facetOnlySearchReloadsAfterSemanticMutation(trackBelongsToMatchingAlbum: Bool) async throws {
        let fixture = try FacetOnlyCatalogSearchFixture(linkTrack: trackBelongsToMatchingAlbum)
        defer { fixture.remove() }
        let store = LibraryStore(container: fixture.container)
        let query = "  FaCeT  "

        await store.loadInitialLibrary()
        await store.searchCatalog(query)

        #expect(SearchNormalizer.normalize(query) == "facet")
        // Tracks also match their artist and album; an unrelated title alone does not make
        // this a facet-only search. Exercise both a truly unrelated track and a linked one.
        #expect(store.catalogSearchResults.tracks.map(\.id) == (trackBelongsToMatchingAlbum ? [fixture.trackID] : []))
        #expect(store.catalogSearchResults.albums.map(\.id) == [fixture.albumID])
        #expect(store.catalogSearchResults.artists.map(\.id) == [fixture.artistID])
        #expect(store.catalogSearchResults.tags.map(\.id) == [fixture.tagID])

        try await store.moveToTrash(
            targetKind: trackBelongsToMatchingAlbum ? .album : .artist,
            targetID: trackBelongsToMatchingAlbum ? fixture.albumID : fixture.artistID,
            location: fixture.location
        )

        let repository = try #require(store.repository)
        let survivingTrack = try await repository.playbackTracks(ids: [fixture.trackID])
        #expect(survivingTrack.map(\.id) == (trackBelongsToMatchingAlbum ? [] : [fixture.trackID]))
        let authoritativeResults = try await repository.catalogSearch(
            query: query
        )
        #expect(authoritativeResults.tracks.isEmpty)
        #expect(authoritativeResults.albums.isEmpty)
        #expect(authoritativeResults.artists.isEmpty)
        #expect(authoritativeResults.tags.map(\.id) == [fixture.tagID])
        #expect(store.catalogSearchQuery == query)
        #expect(store.catalogSearchResults == authoritativeResults)
    }

    @Test("Catalog FTS matches native results and invalidates after a save")
    func catalogIndexFollowsTrackRenames() async throws {
        let fixture = try LibraryEpochFixture(title: "Signal Field")
        let repository = fixture.repository
        let store = LibraryStore()
        try await store.attach(repository: repository)
        let index = try #require(store.catalogSubstringIndex)
        let expected = try await repository.catalogSearch(query: "gna")
        async let warmup: Void = index.prepare()
        async let search = index.search(repository: repository, query: "gna")
        let (_, indexed) = try await (warmup, search)
        #expect(indexed == expected)
        let track = try #require(expected.tracks.first)
        #expect(try await index.search(repository: repository, query: "si") == nil)

        let date = Date(timeIntervalSince1970: 1000)
        _ = try await repository.recordRecentlyPlayed(trackID: track.id, at: date)
        let afterPlay = try await index.search(repository: repository, query: "gna")
        #expect(afterPlay?.tracks.first?.lastPlayedAt == date)

        _ = try await repository.renameTrack(id: track.id, title: "Different Title")
        let filenameMatches = try await index.search(repository: repository, query: "gna")
        #expect(filenameMatches?.tracks.map(\.title) == ["Different Title"])
        let newResults = try await index.search(repository: repository, query: "different")
        #expect(newResults?.tracks.map(\.id) == [track.id])
    }

    @Test("Catalog search isolates facets, literal quotes and short tokens")
    func catalogIndexScopesTermsToEachFacet() async throws {
        let fixture = try LibraryEpochFixture(title: "Café Ёж \"Pulse\"")
        let repository = fixture.repository
        let index = CatalogSubstringIndex(container: fixture.container)
        let tracks = try #require(
            try await index.search(repository: repository, query: "CAFE ёж", group: .tracks)
        )
        #expect(tracks.tracks.map(\.id) == [fixture.trackID])
        #expect(tracks.albums.isEmpty && tracks.artists.isEmpty && tracks.tags.isEmpty)

        let quoted = try #require(try await index.search(repository: repository, query: "\"pulse\""))
        #expect(quoted.tracks.map(\.id) == [fixture.trackID])
        let wrongFacet = try #require(try await index.search(repository: repository, query: "flac", group: .artists))
        #expect(wrongFacet.isEmpty)
        let lyrics = try #require(try await index.search(repository: repository, query: "café", group: .lyrics))
        #expect(lyrics.isEmpty)
    }

    @Test("A stale catalog-search result cannot replace reattached results")
    func staleSearchResultCannotAffectReattachedLibrary() async throws {
        let libraryA = try LibraryEpochFixture(title: "Library A")
        let libraryB = try LibraryEpochFixture(title: "Library B")
        let staleResults = try await libraryA.repository.catalogSearch(
            query: "Library A"
        )
        let gate = LibraryEpochResultGate(
            Result<CatalogSearchResults, LibraryEpochTestError>.success(
                staleResults
            )
        )
        let store = LibraryStore()
        try await store.attach(repository: libraryA.repository)

        let staleSearch = Task { @MainActor in
            await store.searchCatalog(
                "Library A",
                loader: { _, _ in
                    try await gate.suspend().get()
                }
            )
        }
        await gate.waitUntilSuspended()

        try await store.attach(repository: libraryB.repository)
        await store.loadInitialLibrary()
        let currentResults = try await libraryB.repository.catalogSearch(
            query: "Library B"
        )
        store.replaceCatalogSearchResults(with: currentResults)

        await gate.resume()
        await staleSearch.value

        #expect(store.repository === libraryB.repository)
        #expect(store.tracks.map(\.title) == ["Library B"])
        #expect(store.catalogSearchResults == currentResults)
        #expect(store.operationFailure == nil)
    }

    @Test("A stale catalog-search error cannot fail a reattached library")
    func staleSearchErrorCannotAffectReattachedLibrary() async throws {
        let libraryA = try LibraryEpochFixture(title: "Library A")
        let libraryB = try LibraryEpochFixture(title: "Library B")
        let gate = LibraryEpochResultGate(
            Result<CatalogSearchResults, LibraryEpochTestError>.failure(
                .staleOperation
            )
        )
        let store = LibraryStore()
        try await store.attach(repository: libraryA.repository)

        let staleSearch = Task { @MainActor in
            await store.searchCatalog(
                "Library A",
                loader: { _, _ in
                    try await gate.suspend().get()
                }
            )
        }
        await gate.waitUntilSuspended()

        try await store.attach(repository: libraryB.repository)
        await store.loadInitialLibrary()
        let currentResults = try await libraryB.repository.catalogSearch(
            query: "Library B"
        )
        store.replaceCatalogSearchResults(with: currentResults)

        await gate.resume()
        await staleSearch.value

        #expect(store.repository === libraryB.repository)
        #expect(store.tracks.map(\.title) == ["Library B"])
        #expect(store.catalogSearchResults == currentResults)
        #expect(store.operationFailure == nil)
    }
}

private struct FacetOnlyCatalogSearchFixture {
    private struct Seed {
        let trackID: UUID
        let artistID: UUID
        let albumID: UUID
        let tagID: UUID
        let mediaPath: String
    }

    let root: URL
    let location: ManagedLibraryLocation
    let container: ModelContainer
    let trackID: UUID
    let artistID: UUID
    let albumID: UUID
    let tagID: UUID

    init(linkTrack: Bool) throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "Cadence-Facet-Search-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        location = ManagedLibraryLocation(musicDirectory: root)
        try ManagedLibraryPackage(location: location)
            .bootstrapForConfirmedImport()
        container = try LibraryContainerFactory.inMemory()
        let seed = try Self.seed(container: container, linkTrack: linkTrack)
        try Data("audio".utf8).write(
            to: location.resolve(relativePath: seed.mediaPath)
        )

        trackID = seed.trackID
        artistID = seed.artistID
        albumID = seed.albumID
        tagID = seed.tagID
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    private static func seed(container: ModelContainer, linkTrack: Bool) throws -> Seed {
        let context = ModelContext(container)
        let artist = ArtistRecord(
            name: "Facet Artist",
            trackCount: linkTrack ? 1 : 0,
            albumCount: 1
        )
        let album = AlbumRecord(
            title: "Facet Album",
            artist: artist,
            trackCount: linkTrack ? 1 : 0,
            totalDuration: linkTrack ? 180 : 0
        )
        let tag = TagRecord(displayPath: "facet/keep")
        let session = ImportSessionRecord(
            sourceDisplayName: "Facet Search",
            state: .complete,
            importedCount: 1
        )
        let (track, mediaPath) = makeTrack(
            artist: linkTrack ? artist : nil,
            album: linkTrack ? album : nil,
            sessionID: session.id
        )
        context.insert(artist)
        context.insert(album)
        context.insert(tag)
        context.insert(session)
        context.insert(track)
        context.insert(
            TagAssignmentRecord(
                targetKind: .album,
                targetID: album.id,
                tagID: tag.id
            )
        )
        try context.save()
        return Seed(
            trackID: track.id, artistID: artist.id,
            albumID: album.id,
            tagID: tag.id,
            mediaPath: mediaPath
        )
    }

    private static func makeTrack(
        artist: ArtistRecord?,
        album: AlbumRecord?,
        sessionID: UUID
    ) -> (TrackRecord, String) {
        let trackID = UUID()
        let mediaPath = "Media/\(trackID.uuidString).flac"
        return (
            TrackRecord(
                id: trackID,
                originalFilename: "Unrelated Track.flac",
                title: "Unrelated Track",
                duration: 180,
                codec: "FLAC",
                container: "FLAC",
                sampleRate: 48000,
                channelCount: 2,
                contentHash: String(repeating: "f", count: 64),
                relativeMediaPath: mediaPath,
                importSessionID: sessionID,
                artist: artist,
                album: album
            ),
            mediaPath
        )
    }
}
