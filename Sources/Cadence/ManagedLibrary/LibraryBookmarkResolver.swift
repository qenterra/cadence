import Foundation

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
