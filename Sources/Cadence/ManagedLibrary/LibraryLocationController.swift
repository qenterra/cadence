import Foundation

struct LibraryIdentity: Codable, Equatable, Hashable, Sendable {
    static let currentFormatVersion = 1

    let id: UUID
    let formatVersion: Int

    init(
        id: UUID = UUID(),
        formatVersion: Int = currentFormatVersion
    ) {
        self.id = id
        self.formatVersion = formatVersion
    }
}

struct LibraryLocationRecord: Codable, Equatable, Sendable {
    let bookmarkData: Data
    let identity: LibraryIdentity
}

struct PreparedLibraryLocationActivation: Sendable {
    fileprivate let token = UUID()
    let parentURL: URL
    let record: LibraryLocationRecord?
    let usesSecurityScope: Bool
}

enum LibraryLocationResolution: Equatable, Sendable {
    case available(ManagedLibraryLocation)
    case configurationUnavailable(String)
    case unavailable(previousParent: URL?)
    case staleBookmark(previousParent: URL)
    case identityMismatch(expected: LibraryIdentity, actual: LibraryIdentity)
}

/// Persists the bookmark and identity of an explicitly selected library.
///
/// A missing record means the standard Music location; corrupt records throw
/// so startup can present configuration recovery instead of silently resetting.
@MainActor
protocol LibraryLocationStoring: AnyObject {
    func load() throws -> LibraryLocationRecord?
    func save(_ record: LibraryLocationRecord?) throws
}

@MainActor
final class UserDefaultsLibraryLocationStore: LibraryLocationStoring {
    private static let key = "managedLibrary.location.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() throws -> LibraryLocationRecord? {
        guard let data = defaults.data(forKey: Self.key) else {
            return nil
        }
        return try JSONDecoder().decode(LibraryLocationRecord.self, from: data)
    }

    func save(_ record: LibraryLocationRecord?) throws {
        guard let record else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        let data = try JSONEncoder().encode(record)
        defaults.set(data, forKey: Self.key)
    }
}

struct ResolvedLibraryBookmark: Sendable {
    let parentURL: URL
    let isStale: Bool
}

/// Creates and resolves security-scoped bookmarks for a library parent folder.
///
/// The controller balances every successful `startAccessing` call with one
/// `stopAccessing` call when the location is replaced or released.
@MainActor
protocol LibraryBookmarkResolving {
    func makeBookmark(for parentURL: URL) throws -> Data
    func resolve(_ data: Data) throws -> ResolvedLibraryBookmark
    func startAccessing(_ url: URL) -> Bool
    func stopAccessing(_ url: URL)
}

@MainActor
struct SecurityScopedLibraryBookmarkResolver: LibraryBookmarkResolving {
    func makeBookmark(for parentURL: URL) throws -> Data {
        try parentURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    func resolve(_ data: Data) throws -> ResolvedLibraryBookmark {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        return ResolvedLibraryBookmark(parentURL: url, isStale: isStale)
    }

    func startAccessing(_ url: URL) -> Bool {
        url.startAccessingSecurityScopedResource()
    }

    func stopAccessing(_ url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
}

@MainActor
final class LibraryLocationController {
    private struct CloudBookmarkCheck: Sendable {
        let token = UUID()
        let record: LibraryLocationRecord
        let resolved: ResolvedLibraryBookmark
    }

    private let store: any LibraryLocationStoring
    private let bookmarkResolver: any LibraryBookmarkResolving
    private let trashContains: (URL) -> Bool
    private var accessedParentURL: URL?
    private var pendingActivation: PreparedLibraryLocationActivation?
    private var cloudBookmarkCheck: CloudBookmarkCheck?

    init(
        store: any LibraryLocationStoring = UserDefaultsLibraryLocationStore(),
        bookmarkResolver: any LibraryBookmarkResolving = SecurityScopedLibraryBookmarkResolver(),
        trashContains: @escaping (URL) -> Bool = LibraryTrashMembership.systemContains
    ) {
        self.store = store
        self.bookmarkResolver = bookmarkResolver
        self.trashContains = trashContains
    }

    func resolveActiveLibrary(fallback: ManagedLibraryLocation) -> LibraryLocationResolution {
        rejectCloudIdentityValidation(cloudBookmarkCheck?.token)
        let record: LibraryLocationRecord?
        do {
            record = try store.load()
        } catch {
            return .configurationUnavailable("The saved library location settings are unreadable.")
        }
        guard let record else {
            return locationIsInTrash(fallback)
                ? .unavailable(previousParent: fallback.musicDirectory)
                : .available(fallback)
        }
        let resolved: ResolvedLibraryBookmark
        do {
            resolved = try bookmarkResolver.resolve(record.bookmarkData)
        } catch {
            return .unavailable(previousParent: nil)
        }
        guard bookmarkResolver.startAccessing(resolved.parentURL) else {
            return .unavailable(previousParent: resolved.parentURL)
        }

        let resolution = inspectScopedBookmark(resolved, record: record)
        if case let .available(location) = resolution {
            replaceAccessedParent(with: resolved.parentURL)
            if location.usesCloudDrive {
                cloudBookmarkCheck = CloudBookmarkCheck(record: record, resolved: resolved)
            }
        } else {
            bookmarkResolver.stopAccessing(resolved.parentURL)
        }
        return resolution
    }

    private func inspectScopedBookmark(
        _ resolved: ResolvedLibraryBookmark,
        record: LibraryLocationRecord
    ) -> LibraryLocationResolution {
        let location = ManagedLibraryLocation(musicDirectory: resolved.parentURL)
        guard !locationIsInTrash(location) else {
            return .unavailable(previousParent: resolved.parentURL)
        }
        do {
            try location.migrateLegacyPackageIfNeeded()
        } catch {
            return .configurationUnavailable(error.localizedDescription)
        }
        // A cloud placeholder has not proved its identity yet.
        guard !location.usesCloudDrive else { return .available(location) }
        guard let actualIdentity = try? ManagedLibraryPackage(location: location).readIdentity() else {
            return .unavailable(previousParent: resolved.parentURL)
        }
        guard actualIdentity == record.identity else {
            return .identityMismatch(expected: record.identity, actual: actualIdentity)
        }
        if resolved.isStale {
            do {
                try refreshBookmark(resolved, for: record)
            } catch {
                return .configurationUnavailable("The saved library permission could not be refreshed.")
            }
        }
        return .available(location)
    }

    /// The caller captures this token before an async identity download. A
    /// location switch or another resolution makes the previous token inert.
    func beginCloudIdentityValidation(at location: ManagedLibraryLocation) throws -> UUID? {
        if let prior = cloudBookmarkCheck {
            guard matches(prior.resolved.parentURL, location.musicDirectory) else { throw CancellationError() }
            let check = CloudBookmarkCheck(record: prior.record, resolved: prior.resolved)
            cloudBookmarkCheck = check
            return check.token
        }
        if let accessedParentURL {
            guard matches(accessedParentURL, location.musicDirectory) else { throw CancellationError() }
            return nil
        }
        guard let record = try store.load() else { return nil }
        let resolved = try bookmarkResolver.resolve(record.bookmarkData)
        guard matches(resolved.parentURL, location.musicDirectory),
              bookmarkResolver.startAccessing(resolved.parentURL) else {
            throw ManagedLibraryError.musicDirectoryUnavailable
        }
        guard !locationIsInTrash(location) else {
            bookmarkResolver.stopAccessing(resolved.parentURL)
            throw ManagedLibraryError.musicDirectoryUnavailable
        }
        replaceAccessedParent(with: resolved.parentURL)
        let check = CloudBookmarkCheck(record: record, resolved: resolved)
        cloudBookmarkCheck = check
        return check.token
    }

    func validateActiveIdentity(_ identity: LibraryIdentity, cloudToken: UUID? = nil) throws {
        if let cloudToken, cloudBookmarkCheck?.token != cloudToken {
            throw CancellationError()
        }
        do {
            let record = try store.load()
            if let expected = record?.identity, expected != identity {
                throw LibraryRelocationError.invalidDestination("This folder contains a different Cadence library.")
            }
            guard cloudToken != nil, let check = cloudBookmarkCheck else { return }
            guard record == check.record else { throw CancellationError() }
            if check.resolved.isStale {
                try refreshBookmark(check.resolved, for: check.record)
            }
            cloudBookmarkCheck = nil
        } catch {
            rejectCloudIdentityValidation(cloudToken)
            throw error
        }
    }

    func rejectCloudIdentityValidation(_ token: UUID?) {
        guard let token, let check = cloudBookmarkCheck, check.token == token else { return }
        cloudBookmarkCheck = nil
        guard let accessedParentURL, matches(accessedParentURL, check.resolved.parentURL) else { return }
        bookmarkResolver.stopAccessing(accessedParentURL)
        self.accessedParentURL = nil
    }

    private func refreshBookmark(_ resolved: ResolvedLibraryBookmark, for record: LibraryLocationRecord) throws {
        let data = try bookmarkResolver.makeBookmark(for: resolved.parentURL)
        try store.save(LibraryLocationRecord(bookmarkData: data, identity: record.identity))
    }

    private func matches(_ left: URL, _ right: URL) -> Bool {
        left.standardizedFileURL.pathComponents == right.standardizedFileURL.pathComponents
    }

    func activeIdentity() throws -> LibraryIdentity? {
        try store.load()?.identity
    }

    func retainActiveAccess() -> URL? {
        guard let accessedParentURL, bookmarkResolver.startAccessing(accessedParentURL) else { return nil }
        return accessedParentURL
    }

    func releaseRetainedAccess(_ url: URL) {
        bookmarkResolver.stopAccessing(url)
    }

    func prepareActivation(
        parentURL: URL,
        identity: LibraryIdentity
    ) throws -> PreparedLibraryLocationActivation {
        let activation = try makeScopedActivation(parentURL: parentURL, identity: identity)
        replacePendingActivation(with: activation)
        return activation
    }

    private func makeScopedActivation(
        parentURL: URL,
        identity: LibraryIdentity
    ) throws -> PreparedLibraryLocationActivation {
        let parentURL = parentURL.standardizedFileURL
        let bookmark = try bookmarkResolver.makeBookmark(for: parentURL)
        let scopedURL: URL
        if bookmarkResolver.startAccessing(parentURL) {
            scopedURL = parentURL
        } else {
            scopedURL = try bookmarkResolver.resolve(bookmark).parentURL
            guard bookmarkResolver.startAccessing(scopedURL) else {
                throw ManagedLibraryError.musicDirectoryUnavailable
            }
        }
        guard !locationIsInTrash(ManagedLibraryLocation(musicDirectory: scopedURL)) else {
            bookmarkResolver.stopAccessing(scopedURL)
            throw ManagedLibraryError.musicDirectoryUnavailable
        }
        return PreparedLibraryLocationActivation(
            parentURL: scopedURL,
            record: LibraryLocationRecord(bookmarkData: bookmark, identity: identity),
            usesSecurityScope: true
        )
    }

    /// Prepares a replacement without inventing a bookmark for the standard
    /// Music location. A missing persisted record is the canonical marker for
    /// that location; resets must preserve it.
    func prepareReplacementForCurrentLocation(
        parentURL: URL,
        identity: LibraryIdentity
    ) throws -> PreparedLibraryLocationActivation {
        guard try store.load() != nil else {
            guard !locationIsInTrash(ManagedLibraryLocation(musicDirectory: parentURL)) else {
                throw ManagedLibraryError.musicDirectoryUnavailable
            }
            let activation = PreparedLibraryLocationActivation(
                parentURL: parentURL.standardizedFileURL,
                record: nil,
                usesSecurityScope: false
            )
            replacePendingActivation(with: activation)
            return activation
        }
        return try prepareActivation(parentURL: parentURL, identity: identity)
    }

    func prepareReconnect(parentURL: URL) throws -> PreparedLibraryLocationActivation {
        guard let expected = try activeIdentity() else { throw ManagedLibraryError.musicDirectoryUnavailable }
        let activation = try makeScopedActivation(parentURL: parentURL, identity: expected)
        do {
            let location = ManagedLibraryLocation(musicDirectory: activation.parentURL)
            try location.migrateLegacyPackageIfNeeded()
            let actual = try ManagedLibraryPackage(location: location).readIdentity()
            guard actual == expected else {
                throw LibraryRelocationError.invalidDestination("This folder contains a different Cadence library.")
            }
            replacePendingActivation(with: activation)
            return activation
        } catch {
            bookmarkResolver.stopAccessing(activation.parentURL)
            throw error
        }
    }

    func commit(_ activation: PreparedLibraryLocationActivation) throws {
        guard pendingActivation?.token == activation.token else {
            throw CancellationError()
        }
        try store.save(activation.record)
        if activation.usesSecurityScope {
            replaceAccessedParent(with: activation.parentURL)
        } else if let accessedParentURL {
            bookmarkResolver.stopAccessing(accessedParentURL)
            self.accessedParentURL = nil
        }
        pendingActivation = nil
        cloudBookmarkCheck = nil
    }

    func cancel(_ activation: PreparedLibraryLocationActivation) {
        guard pendingActivation?.token == activation.token else { return }
        replacePendingActivation(with: nil)
    }

    private func replacePendingActivation(with activation: PreparedLibraryLocationActivation?) {
        if let pendingActivation, pendingActivation.usesSecurityScope {
            bookmarkResolver.stopAccessing(pendingActivation.parentURL)
        }
        pendingActivation = activation
    }

    private func replaceAccessedParent(with parentURL: URL) {
        if let accessedParentURL {
            bookmarkResolver.stopAccessing(accessedParentURL)
        }
        accessedParentURL = parentURL
    }

    private func locationIsInTrash(_ location: ManagedLibraryLocation) -> Bool {
        trashContains(location.musicDirectory) || trashContains(location.packageURL)
    }
}
