import Foundation

struct ImportDuplicateLookup: Sendable {
    private let operation: @Sendable (
        [ImportDuplicateProbe]
    ) async throws -> ImportDuplicateEvidence

    init(
        operation: @escaping @Sendable (
            [ImportDuplicateProbe]
        ) async throws -> ImportDuplicateEvidence
    ) {
        self.operation = operation
    }

    func evidence(
        for probes: [ImportDuplicateProbe]
    ) async throws -> ImportDuplicateEvidence {
        try await operation(probes)
    }
}

struct ImportInspectionService: Sendable {
    struct Result: Equatable, Sendable {
        let candidates: [ImportInspectionCandidate]
        let unsupportedFiles: [SourceScanner.UnsupportedFile]
    }

    static let defaultMaximumConcurrentFiles = 4

    private let scanner: SourceScanner
    private let inspector: any ImportFileInspecting
    private let duplicateLookup: ImportDuplicateLookup
    private let classifier: DuplicateClassifier
    let maximumConcurrentFiles: Int

    init(
        scanner: SourceScanner = SourceScanner(),
        inspector: any ImportFileInspecting = ImportFileInspector(),
        duplicateLookup: ImportDuplicateLookup,
        classifier: DuplicateClassifier = DuplicateClassifier(),
        maximumConcurrentFiles: Int = defaultMaximumConcurrentFiles
    ) {
        self.scanner = scanner
        self.inspector = inspector
        self.duplicateLookup = duplicateLookup
        self.classifier = classifier
        self.maximumConcurrentFiles = min(
            max(maximumConcurrentFiles, 1),
            Self.defaultMaximumConcurrentFiles
        )
    }

    func inspect(
        source: ImportSource,
        progress: @escaping @Sendable (
            ImportInspectionProgress
        ) async -> Void = { _ in }
    ) async throws -> [ImportInspectionCandidate] {
        try await inspectResult(source: source, progress: progress).candidates
    }

    func inspectResult(
        source: ImportSource,
        progress: @escaping @Sendable (
            ImportInspectionProgress
        ) async -> Void = { _ in }
    ) async throws -> Result {
        let scanResult = try await scanner.scanResult(source: source)
        let files = scanResult.files
        let audioFiles = files.filter {
            if case .audio = $0.kind {
                return true
            }
            return false
        }
        await progress(
            ImportInspectionProgress(
                phase: .scanning,
                completedCount: 0,
                totalCount: audioFiles.count
            )
        )

        let drafts = try await inspect(
            audioFiles: audioFiles,
            allFiles: files,
            progress: progress
        )
        let probes = drafts.compactMap(\.duplicateProbe)
        let evidence = try await duplicateLookup.evidence(for: probes)
        return Result(
            candidates: classifier.classify(drafts, evidence: evidence),
            unsupportedFiles: scanResult.unsupportedFiles
        )
    }

    private func inspect(
        audioFiles: [ScannedSourceFile],
        allFiles: [ScannedSourceFile],
        progress: @escaping @Sendable (
            ImportInspectionProgress
        ) async -> Void
    ) async throws -> [ImportInspectionDraft] {
        guard !audioFiles.isEmpty else {
            return []
        }

        try Task.checkCancellation()
        let sidecars = LyricsMatcher().batchMatches(audio: audioFiles, among: allFiles)
        return try await withThrowingTaskGroup(
            of: (Int, ImportInspectionDraft).self,
            returning: [ImportInspectionDraft].self
        ) { group in
            var nextIndex = 0
            var completedCount = 0
            var indexedDrafts: [Int: ImportInspectionDraft] = [:]
            let clock = ContinuousClock()
            var nextPublication = clock.now

            let initialTaskCount = min(
                audioFiles.count,
                maximumConcurrentFiles
            )
            while nextIndex < initialTaskCount {
                addInspectionTask(
                    at: nextIndex,
                    audioFiles: audioFiles,
                    allFiles: allFiles,
                    sidecar: sidecars[nextIndex],
                    group: &group
                )
                nextIndex += 1
            }

            while let (index, draft) = try await group.next() {
                try Task.checkCancellation()
                indexedDrafts[index] = draft
                completedCount += 1
                if nextIndex < audioFiles.count {
                    addInspectionTask(
                        at: nextIndex,
                        audioFiles: audioFiles,
                        allFiles: allFiles,
                        sidecar: sidecars[nextIndex],
                        group: &group
                    )
                    nextIndex += 1
                }
                let now = clock.now
                if now >= nextPublication || completedCount == audioFiles.count {
                    nextPublication = now + .milliseconds(100)
                    await progress(.init(
                        phase: .scanning, completedCount: completedCount, totalCount: audioFiles.count
                    ))
                }
            }

            return audioFiles.indices.compactMap {
                indexedDrafts[$0]
            }
        }
    }

    private func addInspectionTask(
        at index: Int,
        audioFiles: [ScannedSourceFile],
        allFiles: [ScannedSourceFile],
        sidecar: LyricsMatch,
        group: inout ThrowingTaskGroup<
            (Int, ImportInspectionDraft),
            any Error
        >
    ) {
        let inspector = inspector
        group.addTask {
            let draft = try await inspector.inspect(
                audio: audioFiles[index],
                among: allFiles,
                sidecar: sidecar
            )
            return (index, draft)
        }
    }
}
