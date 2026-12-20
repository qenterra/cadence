@testable import Cadence
import Foundation
import Testing

struct LibraryRelocatorTests {
    @Test("Relocation copies and verifies every file before exposing the destination")
    func verifiedRelocation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceParent = root.appending(path: "Source", directoryHint: .isDirectory)
        let destinationParent = root.appending(path: "Destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceParent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        let source = ManagedLibraryLocation(musicDirectory: sourceParent)
        let package = ManagedLibraryPackage(location: source)
        try package.bootstrapForConfirmedImport()
        try package.writeIdentity(LibraryIdentity())
        try Data("audio".utf8).write(
            to: package.mediaDirectoryURL.appending(path: "track.flac")
        )
        try Data("derived index".utf8).write(
            to: package.lyricsSearchDatabaseURL
        )

        let relocator = LibraryRelocator(
            fileManager: FixtureTrashFileManager(root: root),
            validate: { _ in try LibraryContainerFactory.inMemory() }
        )
        let prepared = try await relocator.prepare(
            source: source,
            destinationParent: destinationParent
        )

        #expect(prepared.destination.packageURL.lastPathComponent == "Cadence")
        #expect(FileManager.default.fileExists(atPath: prepared.destination.packageURL.path))
        #expect(FileManager.default.fileExists(atPath: source.packageURL.path))
        #expect(prepared.manifest.phase == .destinationValidated)
        #expect(
            FileManager.default.fileExists(
                atPath: prepared.destinationManifestURL.path
            )
        )
        #expect(!prepared.manifest.files.isEmpty)
        #expect(
            !prepared.manifest.files.contains {
                $0.relativePath.hasPrefix("Metadata/Search.sqlite")
            }
        )
        #expect(
            !FileManager.default.fileExists(
                atPath: ManagedLibraryPackage(
                    location: prepared.destination
                ).lyricsSearchDatabaseURL.path
            )
        )
    }

    @Test("An existing destination is reported and never overwritten")
    func destinationConflict() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceParent = root.appending(path: "Source", directoryHint: .isDirectory)
        let destinationParent = root.appending(path: "Destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceParent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        let source = ManagedLibraryLocation(musicDirectory: sourceParent)
        try ManagedLibraryPackage(location: source).bootstrapForConfirmedImport()
        let destination = ManagedLibraryLocation(musicDirectory: destinationParent)
        try ManagedLibraryPackage(location: destination).bootstrapForConfirmedImport()
        let marker = destination.packageURL.appending(path: "keep.txt")
        try Data("keep".utf8).write(to: marker)

        await #expect(throws: LibraryRelocationError.destinationConflict(destination.packageURL)) {
            try await LibraryRelocator(fileManager: FixtureTrashFileManager(root: root)).prepare(
                source: source,
                destinationParent: destinationParent
            )
        }
        #expect(try Data(contentsOf: marker) == Data("keep".utf8))
    }

    @Test("An inaccessible stale source manifest does not block the active destination")
    func sourceManifestFailureIsNonfatalAfterSwitch() async throws {
        let fixture = try relocationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let relocator = LibraryRelocator(
            fileManager: FixtureTrashFileManager(root: fixture.root),
            validate: { _ in try LibraryContainerFactory.inMemory() },
            manifestStore: failingManifestStore(
                phase: .switched,
                location: .source
            )
        )
        let prepared = try await relocator.prepare(
            source: fixture.source,
            destinationParent: fixture.destinationParent
        )

        try await relocator.finishSwitch(prepared)

        #expect(
            FileManager.default.fileExists(
                atPath: prepared.destination.packageURL.path
            )
        )
        #expect(!FileManager.default.fileExists(atPath: fixture.source.packageURL.path))
        let items = try FixtureTrashFileManager(root: fixture.root).recycledItems()
        let archived = try #require(items.first)
        #expect(try Data(contentsOf: archived.appending(path: "Media/track.flac")) == Data("audio".utf8))
    }

    @Test("A failed destination cleanup manifest write preserves the source")
    func destinationManifestFailurePreventsCleanup() async throws {
        let fixture = try relocationFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let relocator = LibraryRelocator(
            fileManager: FixtureTrashFileManager(root: fixture.root),
            validate: { _ in try LibraryContainerFactory.inMemory() },
            manifestStore: failingManifestStore(
                phase: .sourceCleanup,
                location: .destination
            )
        )
        let prepared = try await relocator.prepare(
            source: fixture.source,
            destinationParent: fixture.destinationParent
        )

        await #expect(
            throws: LibraryRelocationFinishError.manifestPersistenceFailed(
                phase: .sourceCleanup,
                manifestPath: prepared.manifestURL.path
            )
        ) {
            try await relocator.finishSwitch(prepared)
        }
        #expect(FileManager.default.fileExists(atPath: fixture.source.packageURL.path))
    }

    @Test("Recovery reports a corrupt relocation manifest")
    func corruptRecoveryManifest() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let location = ManagedLibraryLocation(musicDirectory: root)
        let package = ManagedLibraryPackage(location: location)
        try package.bootstrapForConfirmedImport()
        let relocationDirectory = package.stagingDirectoryURL.appending(
            path: "Relocations",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: relocationDirectory,
            withIntermediateDirectories: true
        )
        let manifestURL = relocationDirectory.appending(
            path: "corrupt.json",
            directoryHint: .notDirectory
        )
        try Data("not json".utf8).write(to: manifestURL)

        await #expect(throws: LibraryRelocationRecoveryError.self) {
            try await LibraryRelocationRecovery(fileManager: FixtureTrashFileManager(root: root)).recover(
                activeLocation: location
            )
        }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(
            path: "Cadence-Relocation-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private struct RelocationFixture {
        let root: URL
        let source: ManagedLibraryLocation
        let destinationParent: URL
    }

    private func relocationFixture() throws -> RelocationFixture {
        let root = try temporaryDirectory()
        let sourceParent = root.appending(path: "Source", directoryHint: .isDirectory)
        let destinationParent = root.appending(path: "Destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sourceParent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        let source = ManagedLibraryLocation(musicDirectory: sourceParent)
        let package = ManagedLibraryPackage(location: source)
        try package.bootstrapForConfirmedImport()
        try package.writeIdentity(LibraryIdentity())
        try Data("audio".utf8).write(
            to: package.mediaDirectoryURL.appending(path: "track.flac")
        )
        return RelocationFixture(
            root: root,
            source: source,
            destinationParent: destinationParent
        )
    }

    private enum ManifestLocation: Equatable {
        case source
        case destination
    }

    private func failingManifestStore(
        phase: LibraryRelocationPhase,
        location: ManifestLocation
    ) -> LibraryRelocationManifestStore {
        LibraryRelocationManifestStore { manifest, url in
            let isSource = url.path.contains("/Source/Cadence/Staging/Relocations")
            let shouldFail = manifest.phase == phase && (location == .source ? isSource : !isSource)
            if shouldFail {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(manifest).write(to: url, options: .atomic)
        }
    }
}

extension LibraryRelocatorTests {
    @Test("Recovery ignores an inaccessible parent when no library exists")
    func emptyLibraryRecoveryDoesNotInspectParent() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let blockedParent = root.appending(path: "Music", directoryHint: .notDirectory)
        try Data("not a directory".utf8).write(to: blockedParent)
        let location = ManagedLibraryLocation(musicDirectory: blockedParent)

        try await LibraryRelocationRecovery(fileManager: FixtureTrashFileManager(root: root)).recover(
            activeLocation: location
        )
    }

    @Test("Recovery accepts a legacy journal after the library folder is renamed")
    func legacyJournalUsesMigratedActiveLocation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let location = ManagedLibraryLocation(musicDirectory: root)
        let package = ManagedLibraryPackage(location: location)
        try package.bootstrapForConfirmedImport()
        let identity = LibraryIdentity()
        try package.writeIdentity(identity)

        let operationID = UUID()
        let relocationDirectory = package.stagingDirectoryURL.appending(
            path: "Relocations",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: relocationDirectory,
            withIntermediateDirectories: true
        )
        let manifestURL = relocationDirectory.appending(
            path: "\(operationID.uuidString).json"
        )
        let legacySource = location.legacyPackageURL
        let destination = root.appending(
            path: "Moved/Cadence",
            directoryHint: .isDirectory
        )
        let manifest = LibraryRelocationManifest(
            operationID: operationID,
            libraryIdentity: identity,
            sourcePackagePath: legacySource.path,
            destinationPackagePath: destination.path,
            phase: .copying,
            files: []
        )
        try JSONEncoder().encode(manifest).write(to: manifestURL)

        try await LibraryRelocationRecovery(fileManager: FixtureTrashFileManager(root: root)).recover(
            activeLocation: location
        )

        #expect(!FileManager.default.fileExists(atPath: manifestURL.path))
        #expect(FileManager.default.fileExists(atPath: location.packageURL.path))
    }
}
