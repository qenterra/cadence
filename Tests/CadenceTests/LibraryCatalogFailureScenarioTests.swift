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
        let schema = Schema(versionedSchema: CadenceSchemaV7.self)
        let configuration = ModelConfiguration(
            "CadenceLibrary",
            schema: schema,
            url: fixture.package.metadataStoreURL,
            allowsSave: false,
            cloudKitDatabase: .none
        )
        let readOnlyContainer = try ModelContainer(
            for: schema, migrationPlan: CadenceMigrationPlan.self, configurations: [configuration]
        )
        let readOnly = LibraryRepository(modelContainer: readOnlyContainer)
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

    func remove() {
        try? FileManager.default.removeItem(at: tempRoot)
    }
}
