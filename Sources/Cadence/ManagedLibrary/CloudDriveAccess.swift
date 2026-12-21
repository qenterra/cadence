import Foundation

enum CloudDriveError: LocalizedError, Sendable {
    case chooseCloudFolder
    case chooseLocalFolder
    case unavailable(String)
    case transferFailed(String, String)
    case conflictingCatalog
    case invalidCatalog
    case importInProgress
    case pendingImport

    var errorDescription: String? {
        switch self {
        case .chooseCloudFolder:
            String(localized: "Choose a folder in iCloud Drive.")
        case .chooseLocalFolder:
            String(localized: "Choose a local folder outside iCloud Drive.")
        case let .unavailable(name):
            String(
                localized: "Waiting for iCloud Drive to make “\(name)” available. Check iCloud Drive and try again."
            )
        case let .transferFailed(name, reason):
            String(localized: "iCloud Drive could not transfer “\(name)”: \(reason)")
        case .conflictingCatalog:
            String(
                localized: """
                The iCloud catalog changed on another device. Cadence kept both copies. \
                Reconnect the library before making further changes.
                """
            )
        case .invalidCatalog:
            String(localized: "The iCloud catalog copy is unreadable or belongs to a different library.")
        case .importInProgress:
            String(localized: "A library import is already in progress.")
        case .pendingImport:
            String(localized: "An iCloud import is pending. Open Library Activity and choose Resume iCloud Import.")
        }
    }
}

struct CloudDriveFileState: Equatable, Sendable {
    let isUbiquitous: Bool
    let isUploaded: Bool
    let isDownloaded: Bool
    let error: String?
    var isTransferring = false
}

struct CloudDriveAccess: Sendable {
    let status: @Sendable (URL, Bool) throws -> CloudDriveFileState
    let requestDownload: @Sendable (URL) throws -> Void
    let pause: @Sendable () async throws -> Void

    static let live = Self(
        status: { url, upload in
            let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemIsUploadedKey,
                .ubiquitousItemIsUploadingKey,
                .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemUploadingErrorKey,
                .ubiquitousItemDownloadingErrorKey,
            ])
            let failure = upload ? values.ubiquitousItemUploadingError : values.ubiquitousItemDownloadingError
            return CloudDriveFileState(
                isUbiquitous: values.isUbiquitousItem == true || values.ubiquitousItemIsUploaded != nil,
                isUploaded: values.ubiquitousItemIsUploaded == true && values.ubiquitousItemIsUploading != true,
                isDownloaded: values.ubiquitousItemDownloadingStatus == .current,
                error: failure?.localizedDescription,
                isTransferring: upload ? values.ubiquitousItemIsUploading == true : values
                    .ubiquitousItemIsDownloading == true
            )
        },
        requestDownload: { url in try FileManager.default.startDownloadingUbiquitousItem(at: url) },
        pause: { try await Task.sleep(for: .seconds(1)) }
    )

    static func contains(_ directory: URL) -> Bool {
        let components = directory.standardizedFileURL.pathComponents
        if components.contains("com~apple~CloudDocs"), components.contains("Mobile Documents") {
            return true
        }
        return (try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
    }

    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
            || (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
    }

    func isAvailableLocally(_ url: URL) -> Bool {
        guard let state = try? status(url, false) else { return false }
        return state.isDownloaded || (!state.isUbiquitous && FileManager.default.fileExists(atPath: url.path))
    }

    func waitForUploads(
        _ urls: [URL], idleLimit: Duration = .seconds(300), activeLimit: Duration = .seconds(1800),
        progress: @Sendable (Int, Int) async -> Void = { _, _ in }
    ) async throws {
        var pending = Array(Set(urls)).sorted { $0.path < $1.path }
        let total = pending.count
        let clock = ContinuousClock()
        var lastCompletion = clock.now
        await progress(0, total)
        while let first = pending.first {
            try Task.checkCancellation()
            var waiting: [URL] = []
            var isTransferring = false
            for (index, url) in pending.enumerated() {
                if index.isMultiple(of: 64) {
                    try Task.checkCancellation()
                }
                let state = try status(url, true)
                isTransferring = isTransferring || state.isTransferring
                if let error = state.error {
                    throw CloudDriveError.transferFailed(url.lastPathComponent, error)
                }
                if !state.isUbiquitous || !state.isUploaded {
                    waiting.append(url)
                }
            }
            if waiting.count != pending.count {
                await progress(total - waiting.count, total)
            }
            if waiting.count != pending.count {
                lastCompletion = clock.now
            }
            pending = waiting
            guard !pending.isEmpty else { return }
            let limit = isTransferring ? max(idleLimit, activeLimit) : idleLimit
            if clock.now - lastCompletion >= limit {
                throw CloudDriveError.unavailable(first.lastPathComponent)
            }
            try await pause()
        }
    }

    func materialize(
        _ url: URL, waitLimit: Duration = .seconds(180), activeLimit: Duration = .seconds(1800)
    ) async throws {
        let clock = ContinuousClock()
        let started = clock.now
        var requested = false
        while true {
            try Task.checkCancellation()
            let state = try status(url, false)
            if let error = state.error {
                throw CloudDriveError.transferFailed(url.lastPathComponent, error)
            }
            if state.isDownloaded || (!state.isUbiquitous && FileManager.default.fileExists(atPath: url.path)) {
                return
            }
            if !requested {
                try requestDownload(url)
                requested = true
            }
            let limit = state.isTransferring ? max(waitLimit, activeLimit) : waitLimit
            if clock.now - started >= limit {
                throw CloudDriveError.unavailable(url.lastPathComponent)
            }
            try await pause()
        }
    }
}

extension ManagedLibraryLocation {
    var usesCloudDrive: Bool {
        CloudDriveAccess.contains(musicDirectory)
    }
}
