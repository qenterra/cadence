@testable import Cadence
import Foundation
import SwiftData
import Testing

struct LibraryCatalogFailureScenarioTests {
    @Test("An empty on-disk library remains empty and usable after reopening")
    func emptyCatalogReopens() async throws {
        let fixture = try CatalogScenarioPackage()
        defer { fixture.remove() }
        let first = try LibraryRepository(modelContainer: LibraryContainerFactory.persistent(package: fixture.package))
        #expect(try await first.tracksPage().items.isEmpty)
        let second = try LibraryRepository(modelContainer: LibraryContainerFactory.persistent(package: fixture.package))
        #expect(try await second.tracksPage().items.isEmpty)
        #expect(try await second.playlists().isEmpty)
        #expect(try fixture.package.readIdentity() == fixture.identity)
    }

    @Test("The catalog refuses a corrupt store without overwriting its original bytes")
    func corruptCatalogSurvivesOpen() throws {
        let fixture = try CatalogScenarioPackage()
        defer { fixture.remove() }
        let bytes = Data("invalid SQLite file; never a real library".utf8)
        try bytes.write(to: fixture.package.metadataStoreURL, options: .atomic)

        #expect(throws: (any Error).self) {
            _ = try LibraryContainerFactory.persistent(package: fixture.package)
        }
        #expect(try Data(contentsOf: fixture.package.metadataStoreURL) == bytes)
        #expect(try fixture.package.readIdentity() == fixture.identity)
    }

    @Test("An unsuccessful read-only catalog write leaves neither a persisted nor an in-memory playlist")
    func readOnlyWriteDoesNotPublishPhantom() async throws {
        let fixture = try CatalogScenarioPackage()
        defer { fixture.remove() }
        let writable = try LibraryRepository(
            modelContainer: LibraryContainerFactory.persistent(package: fixture.package)
        )
        let trusted = try await writable.createPlaylist(name: "Confirmed fixture")
        let readOnly = try fixture.openReadOnly()
        #expect(try await readOnly.playlists().map(\.id) == [trusted.id])

        await #expect(throws: (any Error).self) {
            try await readOnly.createPlaylist(name: "Unexpected phantom")
        }
        #expect(try await readOnly.playlists().map(\.id) == [trusted.id])
        #expect(await !readOnly.hasPendingChanges)
        let reopened = try LibraryRepository(
            modelContainer: LibraryContainerFactory.persistent(package: fixture.package)
        )
        #expect(try await reopened.playlists().map(\.id) == [trusted.id])
    }

    @Test(
        "Rejected playlist edits preserve a saved playlist and its order",
        arguments: ReadOnlyPlaylistEdit.allCases
    )
    func rejectedPlaylistEditRollsBack(edit: ReadOnlyPlaylistEdit) async throws {
        let fixture = try CatalogScenarioPackage()
        defer { fixture.remove() }
        let container = try LibraryContainerFactory.persistent(package: fixture.package)
        let trackIDs = try fixture.seedThreeTracks(in: container)
        let writable = LibraryRepository(modelContainer: container)
        let playlist = try await writable.createPlaylist(name: "Saved fixture")
        let initialOrder = Array(trackIDs.prefix(2))
        try await writable.addToPlaylist(playlistID: playlist.id, trackIDs: initialOrder)

        let readOnly = try fixture.openReadOnly()
        let before = try #require(try await readOnly.playlists().first)
        let failure = await #expect(throws: CocoaError.self) {
            try await edit.apply(to: readOnly, playlistID: playlist.id, trackIDs: trackIDs)
        }
        #expect(failure?.code == .fileWriteNoPermission)
        let after = try #require(try await readOnly.playlists().first)
        #expect(after.id == before.id)
        #expect(after.name == before.name)
        #expect(after.userDescription == before.userDescription)
        #expect(after.modifiedAt == before.modifiedAt)
        #expect(after.trackCount == before.trackCount)
        #expect(try await readOnly.orderedPlaylistTrackIDs(playlist.id) == initialOrder)
        #expect(await !readOnly.hasPendingChanges)
        let reopened = try LibraryRepository(
            modelContainer: LibraryContainerFactory.persistent(package: fixture.package)
        )
        #expect(try await reopened.orderedPlaylistTrackIDs(playlist.id) == initialOrder)
    }
}

enum ReadOnlyPlaylistEdit: CaseIterable, Sendable {
    case updateMetadata
    case delete
    case addTrack
    case removeTrack
    case reorder

    func apply(to repository: LibraryRepository, playlistID: UUID, trackIDs: [UUID]) async throws {
        switch self {
        case .updateMetadata:
            try await repository.updatePlaylist(
                id: playlistID,
                name: "Rejected name",
                userDescription: "Rejected description"
            )
        case .delete:
            try await repository.deletePlaylist(id: playlistID)
        case .addTrack:
            try await repository.addToPlaylist(playlistID: playlistID, trackIDs: [trackIDs[2]])
        case .removeTrack:
            try await repository.removeFromPlaylist(playlistID: playlistID, trackIDs: [trackIDs[0]])
        case .reorder:
            try await repository.reorderPlaylist(playlistID: playlistID, orderedTrackIDs: [trackIDs[1], trackIDs[0]])
        }
    }
}

private extension LibraryRepository {
    var hasPendingChanges: Bool {
        modelContext.hasChanges
    }
}

private struct CatalogScenarioPackage {
    let identity = LibraryIdentity()
    let tempRoot = FileManager.default.temporaryDirectory.appending(
        path: "CadenceCatalogScenario-\(UUID().uuidString)", directoryHint: .isDirectory
    )
    var package: ManagedLibraryPackage {
        ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: tempRoot))
    }

    init() throws {
        try package.writeIdentity(identity)
    }

    func openReadOnly() throws -> LibraryRepository {
        let schema = Schema(versionedSchema: CadenceSchemaV7.self)
        let configuration = ModelConfiguration(
            "CadenceLibrary",
            schema: schema,
            url: package.metadataStoreURL,
            allowsSave: false,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(
            for: schema, migrationPlan: CadenceMigrationPlan.self, configurations: [configuration]
        )
        return LibraryRepository(modelContainer: container)
    }

    func seedThreeTracks(in container: ModelContainer) throws -> [UUID] {
        let context = ModelContext(container)
        let session = ImportSessionRecord(sourceDisplayName: "Playlist fixture", state: .complete, importedCount: 3)
        context.insert(session)
        let ids = (1 ... 3).map { number in
            let track = TrackRecord(
                originalFilename: "Track \(number).flac",
                title: "Track \(number)",
                duration: 180,
                codec: "FLAC",
                container: "FLAC",
                sampleRate: 48000,
                channelCount: 2,
                contentHash: String(format: "%064x", number),
                relativeMediaPath: "Media/Track-\(number).flac",
                importSessionID: session.id
            )
            context.insert(track)
            return track.id
        }
        try context.save()
        return ids
    }

    func remove() {
        try? FileManager.default.removeItem(at: tempRoot)
    }
}
