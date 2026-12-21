import Foundation

/// Moves disposable test fixtures into a private directory instead of invoking Finder Trash.
final class FixtureTrashFileManager: FileManager, @unchecked Sendable {
    private let fixtureRoot: URL
    private let destinationRoot: URL

    init(root: URL) {
        fixtureRoot = root.resolvingSymlinksInPath().standardizedFileURL
        destinationRoot = fixtureRoot.appending(path: ".FixtureTrash", directoryHint: .isDirectory)
        super.init()
    }

    override func trashItem(
        at url: URL,
        resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?
    ) throws {
        let source = url.resolvingSymlinksInPath().standardizedFileURL
        let temporary = temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        guard strictlyContains(temporary, fixtureRoot), strictlyContains(fixtureRoot, source),
              !strictlyContains(destinationRoot, source), source != destinationRoot else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let container = destinationRoot.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try createDirectory(at: container, withIntermediateDirectories: true)
        let destination = container.appending(path: source.lastPathComponent)
        try moveItem(at: source, to: destination)
        resultingItemURL?.pointee = destination as NSURL
    }

    func recycledItems() throws -> [URL] {
        try contentsOfDirectory(at: destinationRoot, includingPropertiesForKeys: nil).flatMap {
            try contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
        }
    }

    private func strictlyContains(_ parent: URL, _ item: URL) -> Bool {
        let root = parent.pathComponents, parts = item.pathComponents
        return parts.count > root.count && parts.starts(with: root)
    }
}
