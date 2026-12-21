import Foundation
import QenTerraFoundation
import SwiftData

struct PreparedLibraryRelocation: Sendable {
    let source: ManagedLibraryLocation
    let destination: ManagedLibraryLocation
    let manifestURL: URL
    let sourceManifestURL: URL
    let destinationManifestURL: URL
    let manifest: LibraryRelocationManifest
    let repository: LibraryRepository
}

private struct RelocationContext: Sendable {
    let sourcePackage: ManagedLibraryPackage
    let destination: ManagedLibraryLocation
    let destinationPackage: ManagedLibraryPackage
    let stagingURL: URL
    let manifestURL: URL
    let sourceManifestURL: URL
    let destinationManifestURL: URL
    let manifest: LibraryRelocationManifest

    var manifestURLs: [URL] {
        [manifestURL, sourceManifestURL]
    }

    var finalizedManifestURLs: [URL] {
        [manifestURL, sourceManifestURL, destinationManifestURL]
    }

    init(
        sourcePackage: ManagedLibraryPackage,
        destination: ManagedLibraryLocation,
        destinationParent: URL
    ) throws {
        self.sourcePackage = sourcePackage
        self.destination = destination
        destinationPackage = ManagedLibraryPackage(location: destination)
        let operationID = UUID()
        stagingURL = destinationParent.appending(
            path: ".Cadence-relocation-\(operationID.uuidString)",
            directoryHint: .isDirectory
        )
        manifestURL = destinationParent.appending(
            path: ".Cadence-relocation-\(operationID.uuidString).json",
            directoryHint: .notDirectory
        )
        sourceManifestURL = sourcePackage.stagingDirectoryURL
            .appending(path: "Relocations", directoryHint: .isDirectory)
            .appending(
                path: "\(operationID.uuidString).json",
                directoryHint: .notDirectory
            )
        destinationManifestURL = destinationPackage.stagingDirectoryURL
            .appending(path: "Relocations", directoryHint: .isDirectory)
            .appending(
                path: "\(operationID.uuidString).json",
                directoryHint: .notDirectory
            )
        manifest = try LibraryRelocationManifest(
            operationID: operationID,
            libraryIdentity: sourcePackage.readIdentity(),
            sourcePackagePath: sourcePackage.packageURL.path,
            destinationPackagePath: destinationPackage.packageURL.path,
            phase: .preflight,
            files: []
        )
    }
}

actor LibraryRelocator {
    typealias Validator = @Sendable (
        ManagedLibraryPackage
    ) throws -> ModelContainer

    private let fileManager: FileManager
    private let hasher: ContentHasher
    private let validate: Validator
    private let manifestStore: LibraryRelocationManifestStore

    init(
        fileManager: FileManager = .default,
        hasher: ContentHasher = ContentHasher(),
        validate: @escaping Validator = {
            try LibraryContainerFactory.persistentLocal(package: $0)
        },
        manifestStore: LibraryRelocationManifestStore = .live
    ) {
        self.fileManager = fileManager
        self.hasher = hasher
        self.validate = validate
        self.manifestStore = manifestStore
    }

    func prepare(
        source: ManagedLibraryLocation,
        destinationParent: URL,
        progress: @escaping @Sendable (LibraryRelocationProgress) async -> Void = { _ in }
    ) async throws -> PreparedLibraryRelocation {
        if source.usesCloudDrive {
            _ = try await CloudLibraryCatalog.shared.downloadedIdentity(ManagedLibraryPackage(location: source))
        }
        let context = try makeContext(
            source: source,
            destinationParent: destinationParent
        )
        var manifest = context.manifest
        try persist(manifest, at: context.manifestURL)
        await progress(.init(phase: .preflight, completedCount: 0, totalCount: 0))

        do {
            return try await performRelocation(
                source: source,
                context: context,
                manifest: &manifest,
                progress: progress
            )
        } catch {
            if fileManager.fileExists(atPath: context.stagingURL.path) {
                try? fileManager.removeItem(at: context.stagingURL)
            }
            throw error
        }
    }

    private func performRelocation(
        source: ManagedLibraryLocation,
        context: RelocationContext,
        manifest: inout LibraryRelocationManifest,
        progress: @escaping @Sendable (LibraryRelocationProgress) async -> Void
    ) async throws -> PreparedLibraryRelocation {
        let sourceFiles = try regularFiles(in: context.sourcePackage)
        manifest.files = try await describe(
            sourceFiles,
            package: context.sourcePackage
        )
        manifest.phase = .copying
        try persist(manifest, at: context.manifestURLs)
        try await copyFiles(manifest.files, context: context, progress: progress)

        manifest.phase = .verifying
        try persist(manifest, at: context.manifestURLs)
        try await verifyFiles(
            manifest.files,
            stagingURL: context.stagingURL,
            progress: progress
        )

        try finalize(context: context)
        manifest.phase = .finalized
        try persist(manifest, at: context.finalizedManifestURLs)
        await progress(.init(phase: .finalized, completedCount: 0, totalCount: 0))

        let repository = try validatedRepository(package: context.destinationPackage)
        if source.usesCloudDrive || context.destination.usesCloudDrive {
            let copiedPaths = Set(manifest.files.map(\.relativePath))
            if let missing = try await repository.relocationAssetPaths().first(where: { !copiedPaths.contains($0) }) {
                throw LibraryRelocationError.verificationFailed(missing)
            }
        }
        if context.destination.usesCloudDrive {
            let urls = try manifest.files.map {
                try context.destination.resolve(relativePath: $0.relativePath)
            }
            try await CloudDriveAccess.live.waitForUploads(urls) { completed, total in
                await progress(.init(phase: .uploading, completedCount: completed, totalCount: total))
            }
            await progress(.init(phase: .uploading, completedCount: 0, totalCount: 0))
            try await CloudLibraryCatalog.shared.publishAndWait(context.destinationPackage)
        }
        manifest.phase = .destinationValidated
        try persist(manifest, at: context.finalizedManifestURLs)
        await progress(.init(phase: .destinationValidated, completedCount: 0, totalCount: 0))
        return PreparedLibraryRelocation(
            source: source,
            destination: context.destination,
            manifestURL: context.manifestURL,
            sourceManifestURL: context.sourceManifestURL,
            destinationManifestURL: context.destinationManifestURL,
            manifest: manifest,
            repository: repository
        )
    }

    private func makeContext(
        source: ManagedLibraryLocation,
        destinationParent: URL
    ) throws -> RelocationContext {
        let sourcePackage = ManagedLibraryPackage(location: source)
        let destination = ManagedLibraryLocation(musicDirectory: destinationParent)
        let destinationPackage = ManagedLibraryPackage(location: destination)
        guard source.packageURL != destination.packageURL else {
            throw LibraryRelocationError.sameLocation
        }
        guard fileManager.fileExists(atPath: sourcePackage.packageURL.path) else {
            throw LibraryRelocationError.sourceUnavailable(sourcePackage.packageURL)
        }
        guard !CloudDriveAccess.exists(destinationPackage.packageURL) else {
            throw LibraryRelocationError.destinationConflict(destinationPackage.packageURL)
        }
        try fileManager.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        return try RelocationContext(
            sourcePackage: sourcePackage,
            destination: destination,
            destinationParent: destinationParent
        )
    }

    private func copyFiles(
        _ files: [RelocationFile],
        context: RelocationContext,
        progress: @escaping @Sendable (LibraryRelocationProgress) async -> Void
    ) async throws {
        try fileManager.createDirectory(
            at: context.stagingURL,
            withIntermediateDirectories: true
        )
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            let sourceURL = context.sourcePackage.packageURL.appending(path: file.relativePath)
            let targetURL = context.stagingURL.appending(path: file.relativePath)
            try fileManager.createDirectory(
                at: targetURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: sourceURL, to: targetURL)
            await progress(
                .init(phase: .copying, completedCount: index + 1, totalCount: files.count)
            )
        }
    }

    private func verifyFiles(
        _ files: [RelocationFile],
        stagingURL: URL,
        progress: @escaping @Sendable (LibraryRelocationProgress) async -> Void
    ) async throws {
        for start in stride(from: 0, to: files.count, by: 256) {
            try Task.checkCancellation()
            let end = min(start + 256, files.count)
            let batch = files[start ..< end]
            try verifyFileSizes(batch, stagingURL: stagingURL)
            for (offset, file) in batch.enumerated() {
                try Task.checkCancellation()
                let copiedURL = stagingURL.appending(path: file.relativePath)
                let digest = try await hasher.sha256(of: copiedURL)
                guard digest == file.sha256 else {
                    throw LibraryRelocationError.verificationFailed(file.relativePath)
                }
                await progress(
                    .init(phase: .verifying, completedCount: start + offset + 1, totalCount: files.count)
                )
            }
        }
    }

    private func verifyFileSizes(
        _ files: ArraySlice<RelocationFile>,
        stagingURL: URL
    ) throws {
        var paths: [UInt8] = []
        let entries = files.map { file in
            let start = paths.count
            paths.append(contentsOf: file.relativePath.utf8)
            return CadenceRelocationFile(
                start: start,
                length: paths.count - start,
                byte_count: UInt64(max(file.byteCount, 0))
            )
        }
        let failed = stagingURL.withUnsafeFileSystemRepresentation { root in
            guard let root else { return 0 }
            return cadence_verify_relocation_sizes(root, paths, paths.count, entries, entries.count)
        }
        if failed < files.count {
            throw LibraryRelocationError.verificationFailed(files[files.startIndex + failed].relativePath)
        }
    }

    func finishSwitch(
        _ prepared: PreparedLibraryRelocation,
        progress: @escaping @Sendable (LibraryRelocationProgress) async -> Void = { _ in }
    ) async throws {
        var manifest = prepared.manifest
        manifest.phase = .switched
        try persistVerifiedForFinish(
            manifest,
            at: [
                prepared.manifestURL,
                prepared.destinationManifestURL,
            ]
        )
        try? persist(manifest, at: prepared.sourceManifestURL)
        await progress(.init(phase: .switched, completedCount: 0, totalCount: 0))

        manifest.phase = .sourceCleanup
        try persistVerifiedForFinish(
            manifest,
            at: [
                prepared.manifestURL,
                prepared.destinationManifestURL,
            ]
        )
        try? persist(manifest, at: prepared.sourceManifestURL)
        await progress(.init(phase: .sourceCleanup, completedCount: 0, totalCount: 0))
        do {
            var trashedURL: NSURL?
            try fileManager.trashItem(
                at: prepared.source.packageURL,
                resultingItemURL: &trashedURL
            )
        } catch {
            return
        }

        manifest.phase = .complete
        try? persistVerifiedForFinish(
            manifest,
            at: [prepared.manifestURL, prepared.destinationManifestURL]
        )
        try? fileManager.removeItem(at: prepared.manifestURL)
        try? fileManager.removeItem(at: prepared.destinationManifestURL)
        await progress(.init(phase: .complete, completedCount: 0, totalCount: 0))
    }
}

private extension LibraryRelocator {
    func finalize(
        context: RelocationContext
    ) throws {
        try fileManager.moveItem(
            at: context.stagingURL,
            to: context.destinationPackage.packageURL
        )
    }

    func validatedRepository(
        package: ManagedLibraryPackage
    ) throws -> LibraryRepository {
        do {
            try package.bootstrapForConfirmedImport()
            return try LibraryRepository(
                modelContainer: validate(package)
            )
        } catch {
            throw LibraryRelocationError.invalidDestination(
                error.localizedDescription
            )
        }
    }

    func regularFiles(
        in package: ManagedLibraryPackage
    ) throws -> [URL] {
        let root = package.packageURL
        let derivedSearchPath = root
            .appending(path: "Metadata/Search.sqlite")
            .standardizedFileURL.path
        let archive = CloudLibraryCatalog.archiveURL(package)
        let isCloud = package.location.usesCloudDrive
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: isCloud ? [.skipsPackageDescendants] : [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }
        let files = try enumerator.compactMap { element -> URL? in
            guard var url = element as? URL else { return nil }
            let filename = url.lastPathComponent
            if isCloud, filename.hasPrefix("."), filename.hasSuffix(".icloud") {
                url = url.deletingLastPathComponent().appending(path: String(filename.dropFirst().dropLast(7)))
                if url != archive, !url.path.hasPrefix(derivedSearchPath) {
                    return url
                }
            }
            guard url != archive, !url.standardizedFileURL.path.hasPrefix(derivedSearchPath),
                  !url.pathComponents.dropFirst(root.pathComponents.count).contains(where: { $0.hasPrefix(".") })
            else {
                return nil
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey, .isDirectoryKey])
            return values
                .isRegularFile == true || (isCloud && values.isUbiquitousItem == true && values.isDirectory != true)
                ? url : nil
        }
        return Set(files).sorted { $0.path < $1.path }
    }

    func describe(
        _ files: [URL],
        package: ManagedLibraryPackage
    ) async throws -> [RelocationFile] {
        var result: [RelocationFile] = []
        let rootComponents = package.packageURL.resolvingSymlinksInPath().pathComponents
        let isCloud = package.location.usesCloudDrive
        for file in files {
            try Task.checkCancellation()
            if isCloud {
                try await CloudDriveAccess.live.materialize(file)
            }
            let values = try file.resourceValues(forKeys: [.fileSizeKey])
            let fileComponents = file.resolvingSymlinksInPath().pathComponents
            guard fileComponents.starts(with: rootComponents) else {
                throw LibraryRelocationError.verificationFailed(file.path)
            }
            let relativePath = fileComponents
                .dropFirst(rootComponents.count)
                .joined(separator: "/")
            try await result.append(
                RelocationFile(
                    relativePath: relativePath,
                    byteCount: Int64(values.fileSize ?? 0),
                    sha256: hasher.sha256(of: file)
                )
            )
        }
        return result
    }

    func persist(
        _ manifest: LibraryRelocationManifest,
        at url: URL
    ) throws {
        try manifestStore.write(manifest, url)
    }

    func persist(
        _ manifest: LibraryRelocationManifest,
        at urls: [URL]
    ) throws {
        for url in urls {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try persist(manifest, at: url)
        }
    }

    /// Source cleanup is destructive, so the parent and active-destination
    /// recovery records are read back before the old package moves to Trash.
    func persistVerifiedForFinish(
        _ manifest: LibraryRelocationManifest,
        at urls: [URL]
    ) throws {
        for url in urls {
            do {
                try persist(manifest, at: url)
                let persisted = try JSONDecoder().decode(
                    LibraryRelocationManifest.self,
                    from: Data(contentsOf: url)
                )
                guard persisted == manifest else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            } catch {
                throw LibraryRelocationFinishError.manifestPersistenceFailed(
                    phase: manifest.phase,
                    manifestPath: url.path
                )
            }
        }
    }
}
