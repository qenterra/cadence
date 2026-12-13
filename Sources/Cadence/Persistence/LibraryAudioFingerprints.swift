import Foundation
import SwiftData

struct LibraryAudioFingerprintSource: Sendable {
    let identity: String
    let contentHash: String
    let path: String
    let duration: Double
}

extension LibraryRepository {
    func audioFingerprintSources(after identity: String) throws -> [LibraryAudioFingerprintSource] {
        let predicate = #Predicate<TrackRecord> { $0.sortIdentity > identity }
        var fetch = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.sortIdentity)])
        fetch.fetchLimit = 64
        fetch.propertiesToFetch = [\.sortIdentity, \.contentHash, \.relativeMediaPath, \.duration]
        return try modelContext.fetch(fetch).map {
            LibraryAudioFingerprintSource(identity: $0.sortIdentity, contentHash: $0.contentHash,
                                          path: $0.relativeMediaPath, duration: $0.duration)
        }
    }
}

extension LibraryStore {
    func warmAcousticFingerprintCatalog() {
        let context = captureLibraryContext()
        guard fingerprintBackfill == nil, let repository = context.repository,
              let location = managedPackage?.location else { return }
        let container = repository.modelContainer
        fingerprintBackfill = startAttachmentTask(context: context) {
            let worker = Task.detached(priority: .background) {
                try await Task.sleep(for: .seconds(5))
                let reader = LibraryRepository(modelContainer: container)
                var cursor = ""
                while true {
                    try Task.checkCancellation()
                    let page = try await reader.audioFingerprintSources(after: cursor)
                    guard let last = page.last else { return }
                    for source in page where source.duration >= 10 {
                        try Task.checkCancellation()
                        guard await AudioFeatureCache.shared.fingerprint(for: source.contentHash) == nil,
                              let url = try? location.resolve(relativePath: source.path, directoryHint: .notDirectory),
                              let stamp = try? AudioFileStamp(url: url) else { continue }
                        _ = try? await AudioFeatureAnalyzer.fingerprint(
                            url: url, hash: source.contentHash, duration: source.duration, stamp: stamp
                        )
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    cursor = last.identity
                }
            }
            try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
        }
    }
}
