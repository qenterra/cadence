import Foundation
import GRDB
import QenTerraFoundation

struct CachedAudioInspection: Codable, Equatable, Sendable {
    let sha256: String
    let metadata: ScannedAudioMetadata
}

actor AudioFeatureCache {
    static let shared = AudioFeatureCache()
    private var database: DatabaseQueue?
    private static let inspectionVersion = "2:"

    nonisolated static func inspect(
        _ url: URL,
        stamp: AudioFileStamp,
        reader: MetadataReader = MetadataReader(),
        hasher: ContentHasher = ContentHasher()
    ) async throws -> CachedAudioInspection {
        if let inspection = await shared.inspection(for: stamp) {
            return inspection
        }
        async let metadata = reader.read(url: url)
        async let hash = hasher.sha256(of: url)
        let inspection = try await CachedAudioInspection(sha256: hash, metadata: metadata)
        guard try AudioFileStamp(url: url) == stamp else { throw CocoaError(.fileReadCorruptFile) }
        await shared.save(inspection, for: stamp)
        return inspection
    }

    func inspection(for stamp: AudioFileStamp) -> CachedAudioInspection? {
        guard let database = try? open() else { return nil }
        let payload = try? database.read { db in
            try Data.fetchOne(db, sql: "SELECT payload FROM inspection WHERE path = ? AND stamp = ?",
                              arguments: [stamp.path, Self.inspectionVersion + stamp.key])
        }
        return payload.flatMap { try? JSONDecoder().decode(CachedAudioInspection.self, from: $0) }
    }

    func save(_ inspection: CachedAudioInspection, for stamp: AudioFileStamp) {
        guard let database = try? open(), let data = try? JSONEncoder().encode(inspection),
              data.count <= 256 * 1024 else { return }
        try? database.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO inspection (path, stamp, payload) VALUES (?, ?, ?)",
                           arguments: [stamp.path, Self.inspectionVersion + stamp.key, data])
        }
    }

    func analysis(for key: String) -> AudioFeatureAnalysis? {
        guard let database = try? open() else { return nil }
        let payload = try? database.read { db in
            try Data.fetchOne(db, sql: "SELECT payload FROM analysis WHERE key = ?", arguments: [key])
        }
        return payload.flatMap { try? JSONDecoder().decode(AudioFeatureAnalysis.self, from: $0) }
    }

    func save(_ analysis: AudioFeatureAnalysis, for key: String) {
        guard let database = try? open(), let data = try? JSONEncoder().encode(analysis) else { return }
        try? database.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO analysis (key, payload) VALUES (?, ?)", arguments: [key, data])
            try db.execute(sql: "DELETE FROM analysis WHERE rowid <= (SELECT MAX(rowid) - 1024 FROM analysis)")
        }
    }

    func fingerprint(for hash: String) -> AudioFingerprint? {
        guard let database = try? open() else { return nil }
        return try? database.read { db in
            try Row.fetchOne(db, sql: "SELECT duration, words FROM fingerprint WHERE hash = ?", arguments: [hash])
                .flatMap(Self.makeFingerprint)
        }
    }

    func save(_ fingerprint: AudioFingerprint, for hash: String) {
        guard let database = try? open(), fingerprint.duration.isFinite, fingerprint.duration > 0 else { return }
        let words = fingerprint.words.withUnsafeBytes { Data($0) }
        try? database.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO fingerprint (hash, duration, words) VALUES (?, ?, ?)",
                           arguments: [hash, fingerprint.duration, words])
        }
    }

    func acousticCandidates(for probe: ImportDuplicateProbe) -> [String] {
        guard let fingerprint = probe.fingerprint, !fingerprint.words.isEmpty, let database = try? open() else {
            return []
        }
        let duration = fingerprint.duration
        let rows = try? database.read { db in
            try Row.fetchAll(db, sql: """
            SELECT hash, duration, words FROM fingerprint
            WHERE duration BETWEEN ? AND ? AND hash != ? AND length(words) > 0
            ORDER BY ABS(duration - ?)
            LIMIT 256
            """, arguments: [duration - 2, duration + 2, probe.contentHash, duration])
        }
        return (rows ?? []).compactMap { row in
            guard let other = Self.makeFingerprint(row), fingerprint.matches(other) else { return nil }
            return row["hash"]
        }
    }

    private static func makeFingerprint(_ row: Row) -> AudioFingerprint? {
        let data: Data = row["words"]
        guard data.count <= 512 * MemoryLayout<UInt32>.size,
              data.count.isMultiple(of: MemoryLayout<UInt32>.size) else { return nil }
        let words = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: MemoryLayout<UInt32>.size).map {
                bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)
            }
        }
        return AudioFingerprint(duration: row["duration"], words: words)
    }

    private func open() throws -> DatabaseQueue {
        if let database {
            return database
        }
        let url = try AudioCacheLocation.directory("Features-v1").appending(path: "Music.sqlite")
        let database = try DatabaseQueue(path: url.path)
        try database.write { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS inspection (path TEXT PRIMARY KEY, stamp TEXT NOT NULL, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS analysis (key TEXT PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS fingerprint (hash TEXT PRIMARY KEY, duration REAL NOT NULL, words BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS fingerprint_duration ON fingerprint(duration);
            """)
        }
        self.database = database
        return database
    }
}
