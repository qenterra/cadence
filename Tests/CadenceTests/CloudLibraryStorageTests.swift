@testable import Cadence
import Foundation
import GRDB
import os
import Testing

struct CloudLibraryStorageTests {
    @Test("Restoring a backup keeps copies independent and rejects symbolic links")
    func restoresOnlySelfContainedBackupFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = ManagedLibraryPackage(
            location: ManagedLibraryLocation(musicDirectory: root.appending(path: "Backup"))
        )
        try source.bootstrapForConfirmedImport()
        let identity = LibraryIdentity()
        try source.writeIdentity(identity)
        try Data(identity.id.uuidString.utf8).write(to: source.metadataDirectoryURL.appending(path: "CadenceBackup"))
        let database = try DatabaseQueue(path: source.metadataStoreURL.path)
        try await database.write { db in try db.execute(sql: "CREATE TABLE playlist (name TEXT NOT NULL)") }
        try database.close()
        let destination = root.appending(path: "Destination")
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let exporter = LibraryBackupExporter()

        let link = source.metadataDirectoryURL.appending(path: "Linked File")
        try fm.createSymbolicLink(at: link, withDestinationURL: source.metadataStoreURL)
        await #expect(throws: LocalCatalogMigrationError.self) {
            try await exporter.restore(from: source.packageURL, to: destination)
        }
        #expect(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        try fm.removeItem(at: link)

        let parent = try await exporter.restore(from: source.packageURL, to: destination)
        let restored = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: parent))
        #expect(try restored.readIdentity().id != identity.id)
        let copy = try DatabaseQueue(path: restored.metadataStoreURL.path)
        #expect(try await copy.read { try $0.tableExists("playlist") })
    }

    @Test("An upload completes only after iCloud reports every file as uploaded")
    func waitsForAllUploads() async throws {
        let media = URL(filePath: "/media")
        let catalog = URL(filePath: "/catalog")
        let tick = OSAllocatedUnfairLock(initialState: 0)
        let responses = OSAllocatedUnfairLock(initialState: [Int]())
        let access = CloudDriveAccess(
            status: { url, _ in
                let uploaded = tick.withLock { $0 >= (url == catalog ? 2 : 1) }
                return .init(isUbiquitous: true, isUploaded: uploaded, isDownloaded: true, error: nil)
            },
            requestDownload: { _ in },
            pause: { tick.withLock { $0 += 1 } }
        )
        try await access.waitForUploads([media, catalog, media]) { completed, _ in
            responses.withLock { $0.append(completed) }
        }
        #expect(responses.withLock { $0 } == [0, 1, 2])
    }

    @Test("A local file with no iCloud provider status cannot count as uploaded")
    func unregisteredUploadDoesNotComplete() async {
        let access = CloudDriveAccess(
            status: { _, _ in
                .init(isUbiquitous: false, isUploaded: false, isDownloaded: true, error: nil)
            },
            requestDownload: { _ in },
            pause: {}
        )
        await #expect(throws: CloudDriveError.self) {
            try await access.waitForUploads([URL(filePath: "/music")], idleLimit: .zero)
        }
    }

    @Test("Pending iCloud import guidance names the screen and action used to resume")
    func pendingImportGuidance() {
        let description = CloudDriveError.pendingImport.errorDescription
        let activity = String(localized: "Library Activity")
        let resumeAction = String(localized: "Resume iCloud Import")
        #expect(description?.contains(activity) == true)
        #expect(description?.contains(resumeAction) == true)
    }

    @Test("Playback requests an iCloud download exactly once")
    func waitsForMaterialization() async throws {
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let access = CloudDriveAccess(
            status: { _, _ in
                let isDownloaded = checks.withLock { $0 >= 2 }
                return .init(isUbiquitous: true, isUploaded: true, isDownloaded: isDownloaded, error: nil)
            },
            requestDownload: { _ in requests.withLock { $0 += 1 } },
            pause: { checks.withLock { $0 += 1 } }
        )
        try await access.materialize(URL(filePath: "/music"))
        #expect(requests.withLock { $0 } == 1)
    }

    @Test("Cloud snapshots restore both catalog formats and reject conflicting revisions", arguments: [false, true])
    func cloudCatalogRoundTrip(usesGRDB: Bool) async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fileManager.removeItem(at: root) }
        let fixture = try await makeCloudCatalogFixture(in: root, usesGRDB: usesGRDB)
        let package = fixture.package
        let publisher = fixture.publisher
        let receiver = fixture.receiver
        let source = fixture.source
        try await publisher.publishAndWait(package)
        let archive = CloudLibraryCatalog.archiveURL(package)
        #expect(!fileManager.fileExists(atPath: archive.path + "-wal"))
        let firstRevision = root.appending(path: "First revision.sqlite")
        try fileManager.copyItem(at: archive, to: firstRevision)

        try await receiver.restoreIfMissing(package: package)
        let database = try DatabaseQueue(path: fixture.restored.storeURL.path)
        #expect(try LibraryGRDBDatabase.usesGRDB(at: fixture.restored.storeURL) == usesGRDB)
        #expect(try await database.read { try String.fetchOne($0, sql: "SELECT name FROM playlist") } == "Favorites")
        #expect(try await database.read { try !$0.tableExists("cadence_cloud_catalog_header") })
        try await database.write { db in
            try db.execute(sql: "UPDATE playlist SET name = 'Road trip'")
        }
        try await receiver.publishAndWait(package)
        await #expect(throws: CloudDriveError.self) {
            try await publisher.publishAndWait(package)
        }
        #expect(try await source.read { try String.fetchOne($0, sql: "SELECT name FROM playlist") } == "Favorites")
        let saved = try DatabaseQueue(path: archive.path)
        #expect(try await saved.read { try String.fetchOne($0, sql: "SELECT name FROM playlist") } == "Road trip")
        try saved.close()
        try await verifyStagedRecovery(fixture, earlierRevision: firstRevision)
    }

    private func verifyStagedRecovery(_ fixture: CloudCatalogFixture, earlierRevision: URL) async throws {
        let fileManager = FileManager.default
        let package = fixture.package
        let publisher = fixture.publisher
        let source = fixture.source
        try await publisher.stageCloudCatalog(package, identity: fixture.identity)
        let recovery = fixture.local.rootURL.appending(path: "Catalog Recovery")
        let revisions = try fileManager.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
        let revisionDirectory = try #require(revisions.first)
        let incoming = revisionDirectory.appending(path: "iCloud.sqlite")
        let selectedRevision = revisionDirectory.appending(path: "Selected revision.sqlite")
        try fileManager.moveItem(at: incoming, to: selectedRevision)
        try fileManager.copyItem(at: earlierRevision, to: incoming)
        #expect(throws: CloudDriveError.self) {
            try CloudLibraryCatalog.installStagedReplacement(
                identity: fixture.identity,
                applicationSupportDirectory: fixture.local.applicationSupportDirectoryURL
            )
        }
        #expect(try await source.read { try String.fetchOne($0, sql: "SELECT name FROM playlist") } == "Favorites")
        try fileManager.removeItem(at: incoming)
        try fileManager.moveItem(at: selectedRevision, to: incoming)
        try source.close()
        try CloudLibraryCatalog.installStagedReplacement(
            identity: fixture.identity,
            applicationSupportDirectory: fixture.local.applicationSupportDirectoryURL
        )
        try await publisher.checkPublication(package, expectedIdentity: fixture.identity)
        let replacement = try DatabaseQueue(path: fixture.local.storeURL.path)
        #expect(try await replacement.read { try String.fetchOne($0, sql: "SELECT name FROM playlist") } == "Road trip")
    }

    private struct CloudCatalogFixture {
        let package: ManagedLibraryPackage
        let identity: LibraryIdentity
        let local: LocalLibraryCatalogLocation
        let restored: LocalLibraryCatalogLocation
        let source: DatabaseQueue
        let publisher: CloudLibraryCatalog
        let receiver: CloudLibraryCatalog
    }

    private func makeCloudCatalogFixture(in root: URL, usesGRDB: Bool) async throws -> CloudCatalogFixture {
        let fileManager = FileManager.default
        let parent = root.appending(path: "Mobile Documents/com~apple~CloudDocs/Cadence Library")
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let package = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: parent))
        try package.bootstrapForConfirmedImport()
        let identity = LibraryIdentity()
        try package.writeIdentity(identity)

        let first = root.appending(path: "first")
        let second = root.appending(path: "second")
        let local = LocalLibraryCatalogLocation(applicationSupportDirectory: first, identity: identity)
        try fileManager.createDirectory(at: local.metadataDirectoryURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: second, withIntermediateDirectories: true)
        if usesGRDB {
            _ = try LibraryGRDBDatabase(url: local.storeURL)
        }
        let source = try DatabaseQueue(path: local.storeURL.path)
        try await source.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode=WAL")
        }
        try await source.write { db in
            try db.execute(sql: "CREATE TABLE playlist (name TEXT NOT NULL)")
            try db.execute(sql: "INSERT INTO playlist VALUES ('Favorites')")
        }

        let access = CloudDriveAccess(
            status: { _, _ in .init(isUbiquitous: true, isUploaded: true, isDownloaded: true, error: nil) },
            requestDownload: { _ in },
            pause: {}
        )
        let publisher = CloudLibraryCatalog(access: access, applicationSupportDirectory: first)
        let receiver = CloudLibraryCatalog(access: access, applicationSupportDirectory: second)
        let restored = LocalLibraryCatalogLocation(applicationSupportDirectory: second, identity: identity)
        return CloudCatalogFixture(
            package: package,
            identity: identity,
            local: local,
            restored: restored,
            source: source,
            publisher: publisher,
            receiver: receiver
        )
    }
}
