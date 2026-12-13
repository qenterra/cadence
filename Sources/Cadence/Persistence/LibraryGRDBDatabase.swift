import Foundation
import GRDB

/// The database is local. Cloud Drive only receives complete SQLite snapshots.
struct LibraryGRDBDatabase: Sendable {
    static let version = 1
    let writer: DatabasePool
    let identifier: String

    init(url: URL) throws {
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        writer = try DatabasePool(path: url.path, configuration: configuration)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("catalog-v1") { db in
            try db.execute(sql: """
            CREATE TABLE cadence_catalog (
                store_identifier TEXT NOT NULL,
                format_version INTEGER NOT NULL
            );
            CREATE TABLE cadence_records (
                entity TEXT NOT NULL,
                identifier BLOB NOT NULL,
                payload TEXT NOT NULL CHECK (json_valid(payload)),
                PRIMARY KEY (entity, identifier)
            ) WITHOUT ROWID;
            CREATE INDEX cadence_title_order ON cadence_records (
                entity, \(LibraryGRDBQuery.column("normalizedTitle")), \(LibraryGRDBQuery.column("sortIdentity"))
            );
            CREATE INDEX cadence_name_order ON cadence_records (
                entity, \(LibraryGRDBQuery.column("normalizedName")), \(LibraryGRDBQuery.column("sortIdentity"))
            );
            CREATE INDEX cadence_last_played ON cadence_records (entity, \(LibraryGRDBQuery.column("lastPlayedAt")));
            CREATE INDEX cadence_import_session ON cadence_records (
                entity, \(LibraryGRDBQuery.column("importSessionID"))
            );
            CREATE INDEX cadence_playlist_order ON cadence_records (
                entity, \(LibraryGRDBQuery.column("playlistID")), \(LibraryGRDBQuery.column("position"))
            );
            CREATE INDEX cadence_track_reference ON cadence_records (entity, \(LibraryGRDBQuery.column("trackID")));
            CREATE INDEX cadence_artist_reference ON cadence_records (entity, \(LibraryGRDBQuery.column("artistID")));
            CREATE INDEX cadence_tag_reference ON cadence_records (entity, \(LibraryGRDBQuery.column("tagID")));
            CREATE INDEX cadence_tag_target ON cadence_records (entity, \(LibraryGRDBQuery.column("targetID")));
            CREATE UNIQUE INDEX cadence_record_id ON cadence_records (entity, \(LibraryGRDBQuery.column("id")));
            CREATE UNIQUE INDEX cadence_sort_identity ON cadence_records (
                entity, \(LibraryGRDBQuery.column("sortIdentity"))
            );
            CREATE UNIQUE INDEX cadence_track_content ON cadence_records (\(LibraryGRDBQuery.column("contentHash")))
                WHERE entity = 'TrackRecord';
            CREATE UNIQUE INDEX cadence_lyric_track ON cadence_records (\(LibraryGRDBQuery.column("trackID")))
                WHERE entity = 'LyricRecord';
            CREATE UNIQUE INDEX cadence_artist_description ON cadence_records (\(LibraryGRDBQuery.column("artistID")))
                WHERE entity = 'ArtistDescriptionRecord';
            CREATE UNIQUE INDEX cadence_tag_path ON cadence_records (\(LibraryGRDBQuery.column("normalizedPath")))
                WHERE entity = 'TagRecord';
            INSERT INTO cadence_catalog (store_identifier, format_version) VALUES (?, ?);
            """, arguments: [UUID().uuidString, Self.version])
        }
        try migrator.migrate(writer)
        identifier = try writer.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM cadence_catalog"),
                  (row["format_version"] as Int) == Self.version else {
                throw LibraryGRDBError.unsupportedVersion
            }
            return row["store_identifier"]
        }
    }

    static func usesGRDB(at url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        let reader = try DatabaseQueue(path: url.path, configuration: configuration)
        return try reader.read { db in try db.tableExists("cadence_catalog") }
    }

    struct Record: Sendable {
        let entity: String
        let identifier: Data
        let payload: String

        func write(in db: Database) throws {
            try db.execute(sql: """
            INSERT INTO cadence_records (entity, identifier, payload) VALUES (?, ?, ?)
            ON CONFLICT (entity, identifier) DO UPDATE SET payload = excluded.payload
            """, arguments: [entity, identifier, payload])
        }
    }
}

enum LibraryGRDBError: LocalizedError {
    case unsupportedVersion
    case incompleteMigration

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion:
            "This library was created with an unsupported catalog version."
        case .incompleteMigration:
            "The original catalog changed during migration. Reopen the library and try again."
        }
    }
}
