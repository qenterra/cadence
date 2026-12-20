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
        let source = ManagedLibraryPackage(location: ManagedLibraryLocation(musicDirectory: root.appending(path: "Backup")))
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
        try await publisher.publishAndWait(package)
        let archive = CloudLibraryCatalog.archiveURL(package)
        #expect(!fileManager.fileExists(atPath: archive.path + "-wal"))
        let firstRevision = root.appending(path: "First revision.sqlite")
        try fileManager.copyItem(at: archive, to: firstRevision)

        let receiver = CloudLibraryCatalog(access: access, applicationSupportDirectory: second)
        try await receiver.restoreIfMissing(package: package)
        let restored = LocalLibraryCatalogLocation(applicationSupportDirectory: second, identity: identity)
        let database = try DatabaseQueue(path: restored.storeURL.path)
        #expect(try LibraryGRDBDatabase.usesGRDB(at: restored.storeURL) == usesGRDB)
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
        try await publisher.stageCloudCatalog(package, identity: identity)
        let recovery = local.rootURL.appending(path: "Catalog Recovery")
        let revisionDirectory = try #require(fileManager.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil).first)
        let incoming = revisionDirectory.appending(path: "iCloud.sqlite")
        let selectedRevision = revisionDirectory.appending(path: "Selected revision.sqlite")
        try fileManager.moveItem(at: incoming, to: selectedRevision)
        try fileManager.copyItem(at: firstRevision, to: incoming)
        #expect(throws: CloudDriveError.self) {
            try CloudLibraryCatalog.installStagedReplacement(identity: identity, applicationSupportDirectory: first)
        }
        #expect(try await source.read { try String.fetchOne($0, sql: "SELECT name FROM playlist") } == "Favorites")
        try fileManager.removeItem(at: incoming)
        try fileManager.moveItem(at: selectedRevision, to: incoming)
        try source.close()
        try CloudLibraryCatalog.installStagedReplacement(identity: identity, applicationSupportDirectory: first)
        try await publisher.checkPublication(package, expectedIdentity: identity)
        let replacement = try DatabaseQueue(path: local.storeURL.path)
        #expect(try await replacement.read { try String.fetchOne($0, sql: "SELECT name FROM playlist") } == "Road trip")
    }
}
