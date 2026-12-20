import Foundation

actor ManagedLibraryImportDestination {
    let package: ManagedLibraryPackage
    private var repository: LibraryRepository?
    private var expectedCloudIdentity: LibraryIdentity?

    init(
        package: ManagedLibraryPackage,
        repository: LibraryRepository?
    ) {
        self.package = package
        self.repository = repository
    }

    func prepareRepository() async throws -> LibraryRepository {
        if let repository {
            return repository
        }
        try package.bootstrapForConfirmedImport()
        try package.createIdentityIfNeeded()
        if package.location.usesCloudDrive {
            try await CloudLibraryCatalog.shared.restoreIfMissing(package: package)
            if let repository {
                return repository
            }
        }
        let container = try LibraryContainerFactory.persistentLocal(
            package: package
        )
        let repository = LibraryRepository(modelContainer: container)
        self.repository = repository
        return repository
    }

    func currentRepository() -> LibraryRepository? {
        repository
    }

    func prepareCachedCloudRepository(identity: LibraryIdentity) throws -> LibraryRepository? {
        expectedCloudIdentity = identity
        if let repository {
            return repository
        }
        guard let container = try LibraryContainerFactory.cachedCloudCatalog(identity: identity) else { return nil }
        let repository = LibraryRepository(modelContainer: container)
        self.repository = repository
        return repository
    }

    func validateCloudIdentity() async throws {
        guard package.location.usesCloudDrive else { return }
        let identity = try await CloudLibraryCatalog.shared.downloadedIdentity(package)
        if let expectedCloudIdentity, identity != expectedCloudIdentity {
            throw CloudDriveError.invalidCatalog
        }
    }

    func duplicateEvidence(
        probes: [ImportDuplicateProbe]
    ) async throws -> ImportDuplicateEvidence {
        guard let repository else {
            return .empty
        }
        var evidence = try await repository.importDuplicateEvidence(probes: probes)
        var matches: [String: [String]] = [:]
        for probe in probes where !evidence.exactHashes.contains(probe.contentHash) {
            try Task.checkCancellation()
            let candidates = await AudioFeatureCache.shared.acousticCandidates(for: probe)
            if !candidates.isEmpty {
                matches[probe.contentHash] = candidates
            }
        }
        let committed = try await repository.committedHashes(in: Array(Set(matches.values.joined())))
        evidence.acousticHashes = Set(matches.compactMap { hash, candidates in
            candidates.contains(where: committed.contains) ? hash : nil
        })
        return evidence
    }
}
