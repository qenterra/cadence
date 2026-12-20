import Foundation

struct PlaybackSessionSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let source: PlaybackQueueSource
    let orderedTrackIDs: [UUID]
    let currentTrackID: UUID
    let isShuffled: Bool
    let repeatMode: RepeatMode
    let canonicalTrackIDs: [UUID]
    let currentTime: TimeInterval

    init(
        queue: PlaybackQueueState,
        repeatMode: RepeatMode,
        canonicalTrackIDs: [UUID],
        currentTime: TimeInterval
    ) {
        schemaVersion = Self.currentSchemaVersion
        source = queue.source
        orderedTrackIDs = queue.orderedTrackIDs
        currentTrackID = queue.currentTrackID ?? UUID()
        isShuffled = queue.isShuffled
        self.repeatMode = repeatMode
        self.canonicalTrackIDs = canonicalTrackIDs
        self.currentTime = max(currentTime, 0)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case source
        case orderedTrackIDs
        case currentTrackID
        case isShuffled
        case repeatMode
        case canonicalTrackIDs
        case currentTime
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        source = try container.decode(PlaybackQueueSource.self, forKey: .source)
        orderedTrackIDs = try container.decode(
            [UUID].self,
            forKey: .orderedTrackIDs
        )
        currentTrackID = try container.decode(UUID.self, forKey: .currentTrackID)
        isShuffled = try container.decode(Bool.self, forKey: .isShuffled)
        repeatMode = try container.decodeIfPresent(
            RepeatMode.self,
            forKey: .repeatMode
        ) ?? .off
        canonicalTrackIDs = try container.decode(
            [UUID].self,
            forKey: .canonicalTrackIDs
        )
        currentTime = try container.decode(
            TimeInterval.self,
            forKey: .currentTime
        )
    }

    func restoredState(
        validTrackIDs: Set<UUID>
    ) -> (queue: PlaybackQueueState, canonicalTrackIDs: [UUID])? {
        guard schemaVersion == Self.currentSchemaVersion,
              source != .externalFiles,
              currentTime.isFinite,
              currentTime >= 0,
              validTrackIDs.contains(currentTrackID)
        else {
            return nil
        }
        let order = orderedTrackIDs.filter(validTrackIDs.contains)
        guard order.contains(currentTrackID) else { return nil }
        let queue = PlaybackQueueState(
            source: source,
            orderedTrackIDs: order,
            startingAt: currentTrackID,
            isShuffled: isShuffled
        )
        return (
            queue,
            unique(canonicalTrackIDs.filter(validTrackIDs.contains) + queue.orderedTrackIDs)
        )
    }

    fileprivate init(_ snapshot: Self, with checkpoint: PlaybackSessionCheckpoint) {
        schemaVersion = snapshot.schemaVersion
        source = snapshot.source
        orderedTrackIDs = snapshot.orderedTrackIDs
        currentTrackID = checkpoint.trackID
        isShuffled = checkpoint.isShuffled
        repeatMode = checkpoint.repeatMode
        canonicalTrackIDs = snapshot.canonicalTrackIDs
        currentTime = checkpoint.time
    }

    private func unique(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }
}

private struct PlaybackSessionCheckpoint: Codable, Equatable {
    let revision: UUID
    let trackID: UUID
    let isShuffled: Bool
    let repeatMode: RepeatMode
    let time: TimeInterval
}

@MainActor
final class PlaybackSessionStore {
    private struct QueueFile: Codable {
        let revision: UUID
        let snapshot: PlaybackSessionSnapshot
    }

    private struct Order: Equatable {
        let playback: UUID
        let canonical: UUID
    }

    private static let queueKey = "playback.session.queue.v2"
    private static let progressKey = "playback.session.progress.v2"
    private let defaults: UserDefaults
    private let queueURL: URL?
    private var savedOrder: Order?
    private var revision = UUID()
    private var lastCheckpoint: PlaybackSessionCheckpoint?
    private var wasCleared = false

    init(defaults: UserDefaults = .standard, queueURL: URL? = nil) {
        self.defaults = defaults
        self.queueURL = queueURL ?? (defaults === UserDefaults.standard ? Self.productionQueueURL() : nil)
    }

    func save(
        queue: PlaybackQueueState,
        canonicalTrackIDs: [UUID],
        canonicalOrderRevision: UUID,
        repeatMode: RepeatMode,
        currentTime: TimeInterval
    ) {
        guard let trackID = queue.currentTrackID else { return }
        let time = currentTime.isFinite ? max(currentTime, 0) : 0
        let order = Order(playback: queue.orderRevision, canonical: canonicalOrderRevision)
        wasCleared = false
        if savedOrder != order {
            let newRevision = UUID()
            let snapshot = PlaybackSessionSnapshot(
                queue: queue, repeatMode: repeatMode, canonicalTrackIDs: canonicalTrackIDs, currentTime: time
            )
            let file = QueueFile(revision: newRevision, snapshot: snapshot)
            guard write(file, key: Self.queueKey, at: queueURL) else { return }
            revision = newRevision
            savedOrder = order
            defaults.removeObject(forKey: CadencePreferences.Keys.playbackSession)
        }
        let checkpoint = PlaybackSessionCheckpoint(
            revision: revision, trackID: trackID, isShuffled: queue.isShuffled,
            repeatMode: repeatMode, time: time
        )
        if lastCheckpoint != checkpoint, write(checkpoint, key: Self.progressKey, at: nil) {
            lastCheckpoint = checkpoint
        }
    }

    func load() -> PlaybackSessionSnapshot? {
        let file = read(QueueFile.self, key: Self.queueKey, at: queueURL)
        guard let snapshot = file?.snapshot ?? read(
            PlaybackSessionSnapshot.self, key: CadencePreferences.Keys.playbackSession, at: nil
        ),
            snapshot.schemaVersion == PlaybackSessionSnapshot.currentSchemaVersion else {
            clear()
            return nil
        }
        wasCleared = false
        // A queue edit may reach disk before its matching progress update.
        if let file, let checkpoint = read(PlaybackSessionCheckpoint.self, key: Self.progressKey, at: nil),
           checkpoint.revision == file.revision, checkpoint.time.isFinite, checkpoint.time >= 0 {
            return PlaybackSessionSnapshot(snapshot, with: checkpoint)
        }
        return snapshot
    }

    func clear() {
        guard !wasCleared else { return }
        wasCleared = true
        savedOrder = nil
        lastCheckpoint = nil
        for key in [Self.queueKey, Self.progressKey, CadencePreferences.Keys.playbackSession] {
            defaults.removeObject(forKey: key)
        }
        if let queueURL {
            try? FileManager.default.removeItem(at: queueURL)
        }
    }

    private static func productionQueueURL() -> URL? {
        do {
            let directory = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            ).appending(path: "Cadence", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.appending(path: "PlaybackQueue.json", directoryHint: .notDirectory)
        } catch {
            return nil
        }
    }

    private func read<Value: Decodable>(_ type: Value.Type, key: String, at url: URL?) -> Value? {
        let data = if let url {
            try? Data(contentsOf: url)
        } else {
            defaults.data(forKey: key)
        }
        return data.flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func write(_ value: some Encodable, key: String, at url: URL?) -> Bool {
        do {
            let data = try JSONEncoder().encode(value)
            if let url {
                try data.write(to: url, options: .atomic)
            } else {
                defaults.set(data, forKey: key)
            }
            return true
        } catch {
            return false
        }
    }
}
