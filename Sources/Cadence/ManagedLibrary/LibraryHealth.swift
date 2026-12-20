import Foundation
import Observation
import QenTerraFoundation

struct LibraryMediaEntry: Identifiable, Sendable {
    let id: UUID
    let title: String
    let path: String
    let contentHash: String
}

struct LibraryDeviceStatus: Codable, Equatable, Identifiable, Sendable {
    let version: Int
    let id: UUID
    let libraryID: UUID
    let name: String
    let indexed: Int
    let available: Int
    let lastSeen: Date
}

struct LibraryHealthSnapshot: Sendable {
    var checkedAt: Date?
    var indexed = 0
    var onDevice = 0
    var pinned = 0
    var inCloud = 0
    var pending = 0
    var unavailable = 0
    var missing: [LibraryMediaEntry] = []
    var devices: [LibraryDeviceStatus] = []
    var currentDeviceID: UUID?
}

@MainActor
@Observable
final class LibraryHealth {
    private(set) var snapshot = LibraryHealthSnapshot()
    private(set) var missingIDs: Set<UUID> = []
    private(set) var running = false
    private(set) var error: String?
    @ObservationIgnored private var request = UUID()

    func clear() {
        request = UUID()
        snapshot = LibraryHealthSnapshot()
        missingIDs = []
        running = false
        error = nil
    }

    func refresh(
        location: ManagedLibraryLocation, repository: LibraryRepository, offlineDirectory: URL?,
        links: [UUID: URL] = [:]
    ) async {
        guard !running else { return }
        let token = UUID()
        request = token
        running = true
        error = nil
        defer {
            if request == token {
                running = false
            }
        }
        do {
            let entries = try await repository.libraryMediaEntries()
            let deviceID = Self.deviceID()
            let name = Host.current().localizedName ?? String(localized: "Mac")
            let value = try await LibraryHealthScanner.shared.scan(
                entries, location: location, offlineDirectory: offlineDirectory,
                links: links, device: (deviceID, name)
            )
            guard request == token, !Task.isCancelled else { return }
            snapshot = value
            missingIDs = Set(value.missing.map(\.id))
        } catch is CancellationError {
            return
        } catch {
            if request == token {
                self.error = error.localizedDescription
            }
        }
    }

    private static func deviceID() -> UUID {
        let key = "libraryPresence.deviceID"
        if let value = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: value) {
            return id
        }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }
}

private actor LibraryHealthScanner {
    static let shared = LibraryHealthScanner()
    private let manager = FileManager.default
    private var lastPresence: [UUID: LibraryDeviceStatus] = [:]

    func scan(
        _ entries: [LibraryMediaEntry], location: ManagedLibraryLocation, offlineDirectory: URL?,
        links: [UUID: URL], device: (id: UUID, name: String)
    ) async throws -> LibraryHealthSnapshot {
        var result = LibraryHealthSnapshot()
        result.indexed = entries.count
        result.checkedAt = .now
        result.currentDeviceID = device.id
        let cloud = location.usesCloudDrive
        let package = ManagedLibraryPackage(location: location)
        let packageAvailable = manager.isReadableFile(atPath: package.mediaDirectoryURL.path)
        let offline = filenames(in: offlineDirectory)
        let cache = await (try? CloudPlaybackCache.shared.existingKeys()) ?? []
        let availableLinks = links.filter { manager.isReadableFile(atPath: $0.value.path) }
        let storage = Storage(cloud: cloud, packageAvailable: packageAvailable, cache: cache)
        for item in entries {
            try Task.checkCancellation()
            let pinned = !offline.isEmpty && offline.contains(CloudOfflineLibrary.filename(
                id: item.id,
                hash: item.contentHash,
                path: item.path
            ))
            if pinned {
                result.pinned += 1
            }
            if let linked = LinkedMediaPath(item.path) {
                recordLinked(linked, item: item, roots: availableLinks, pinned: pinned, result: &result)
                continue
            }
            recordManaged(item, location: location, pinned: pinned, storage: storage, result: &result)
        }
        if let identity = try? package.readIdentity() {
            let current = LibraryDeviceStatus(
                version: 1, id: device.id, libraryID: identity.id, name: String(device.name.prefix(100)),
                indexed: result.indexed, available: result.onDevice, lastSeen: .now
            )
            result.devices = cloud ? devices(current: current, package: package) : [current]
        }
        return result
    }

    private struct Storage {
        let cloud: Bool
        let packageAvailable: Bool
        let cache: Set<String>
    }

    private func recordLinked(
        _ linked: LinkedMediaPath, item: LibraryMediaEntry, roots: [UUID: URL],
        pinned: Bool, result: inout LibraryHealthSnapshot
    ) {
        guard let root = roots[linked.sourceID] else {
            result.unavailable += 1
            if pinned {
                result.onDevice += 1
            }
            return
        }
        let exists = linked.resolve(in: root).map { manager.fileExists(atPath: $0.path) } == true
        if exists || pinned {
            result.onDevice += 1
        }
        if !exists {
            result.missing.append(item)
        }
    }

    private func recordManaged(
        _ item: LibraryMediaEntry, location: ManagedLibraryLocation, pinned: Bool,
        storage: Storage, result: inout LibraryHealthSnapshot
    ) {
        guard let url = try? location.resolve(relativePath: item.path) else {
            result.unavailable += 1
            return
        }
        let state = storage.cloud ? try? CloudDriveAccess.live.status(url, true) : nil
        let exists = manager.fileExists(atPath: url.path) || state?.isUbiquitous == true
        let cached = storage.cloud && !storage.cache.isEmpty && storage.cache.contains(CloudPlaybackCache.key(
            for: url,
            hash: item.contentHash
        ))
        if pinned || cached || state?.isDownloaded == true || (state?.isUbiquitous != true && exists) {
            result.onDevice += 1
        }
        if state?.isUploaded == true {
            result.inCloud += 1
        } else if storage.cloud, exists {
            result.pending += 1
        }
        if !exists {
            let placeholder = url.deletingLastPathComponent()
                .appending(path: "." + url.lastPathComponent + ".icloud")
            if manager.fileExists(atPath: placeholder.path) {
                result.inCloud += 1
            } else if storage.packageAvailable {
                result.missing.append(item)
            } else {
                result.unavailable += 1
            }
        }
    }

    private func filenames(in directory: URL?) -> Set<String> {
        guard let directory else { return [] }
        return Set((try? manager.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    private func devices(current: LibraryDeviceStatus, package: ManagedLibraryPackage) -> [LibraryDeviceStatus] {
        let directory = package.metadataDirectoryURL.appending(path: "Devices", directoryHint: .isDirectory)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let previous = lastPresence[current.libraryID]
            if previous?.indexed != current.indexed || previous?.available != current.available
                || previous?.name != current.name || previous
                .map({ Date().timeIntervalSince($0.lastSeen) > 3600 }) == true {
                let url = directory.appending(path: current.id.uuidString + ".json", directoryHint: .notDirectory)
                try JSONEncoder().encode(current).write(to: url, options: .atomic)
                lastPresence[current.libraryID] = current
            }
            let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            var seen = [current.id: current]
            for file in files where file.pathExtension == "json" {
                guard CloudDriveAccess.live.isAvailableLocally(file) else {
                    try? CloudDriveAccess.live.requestDownload(file)
                    continue
                }
                guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true, (values.fileSize ?? Int.max) < 16384,
                      let bytes = try? Data(contentsOf: file),
                      let device = try? JSONDecoder().decode(LibraryDeviceStatus.self, from: bytes),
                      device.version == 1, device.libraryID == current.libraryID,
                      seen[device.id] == nil else { continue }
                seen[device.id] = device
            }
            return [current] + seen.values.filter { $0.id != current.id }.sorted { $0.lastSeen > $1.lastSeen }
        } catch {
            return [current]
        }
    }
}

actor LibraryMissingFileRepair {
    static let shared = LibraryMissingFileRepair()

    func repair(_ track: LibraryMediaEntry, from source: URL, location: ManagedLibraryLocation) async throws {
        let fileManager = FileManager.default
        let destination = try location.resolve(relativePath: track.path)
        guard !CloudDriveAccess.exists(destination)
        else { throw ManagedLibraryImportError.targetCollision(track.path) }
        let dir = destination.deletingLastPathComponent()
        let temporary = dir.appending(path: ".\(UUID().uuidString).repair")
        defer { try? fileManager.removeItem(at: temporary) }
        try fileManager.copyItem(at: source, to: temporary)
        guard try await ContentHasher().sha256(of: temporary) == track.contentHash else {
            throw LibraryRelocationError.verificationFailed(source.lastPathComponent)
        }
        try fileManager.moveItem(at: temporary, to: destination)
        if location.usesCloudDrive {
            try await CloudDriveAccess.live.waitForUploads([destination])
        }
    }
}
