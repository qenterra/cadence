import Foundation

extension LibraryStore {
    var canLoadMoreFavoriteArtists: Bool {
        favoriteArtistCursor != nil
    }

    var canLoadMoreFavoriteAlbums: Bool {
        favoriteAlbumCursor != nil
    }

    func loadFavoriteCatalog() async {
        let context = captureLibraryContext()
        let generation = favoriteTrackPageGeneration
        do {
            let repository = try requireRepository()
            async let tracks = repository.favoriteTracksPage()
            async let trackIDs = repository.favoriteTrackIDs()
            async let albums = repository.favoriteAlbumsPage()
            async let artists = repository.favoriteArtistsPage()
            let snapshot = try await (tracks, trackIDs, albums, artists)
            guard isCurrentLibraryContext(context) else { return }
            if generation == favoriteTrackPageGeneration {
                let ids = Set(snapshot.1)
                if favoriteTrackIDs != ids {
                    favoriteTracksWindowContentVersion = favoriteTracksWindowContentVersion.advanced()
                }
                replaceFavoriteTracksContent(with: snapshot.0.items)
                favoriteTrackCursor = snapshot.0.nextCursor
                favoriteTrackIDs = ids
            }
            favoriteAlbums = snapshot.2.items
            favoriteAlbumCursor = snapshot.2.nextCursor
            favoriteArtists = snapshot.3.items
            favoriteArtistCursor = snapshot.3.nextCursor
        } catch {
            recordOperationFailure(.favoriteCatalog, error: error)
        }
    }

    func loadNextFavoriteTracks() async {
        guard
            !isLoadingNextFavoriteTracks,
            !isReplacingFavoriteTrackPage,
            let cursor = favoriteTrackCursor
        else {
            return
        }
        let context = captureLibraryContext()
        let generation = favoriteTrackPageGeneration
        isLoadingNextFavoriteTracks = true
        defer {
            if generation == favoriteTrackPageGeneration {
                isLoadingNextFavoriteTracks = false
            }
        }
        do {
            let repository = try requireRepository()
            let page = try await repository.favoriteTracksPage(after: cursor)
            guard generation == favoriteTrackPageGeneration, isCurrentLibraryContext(context) else { return }
            if favoriteTracks.appendUnique(contentsOf: page.items) {
                favoriteTracksContentClock.advance()
            }
            favoriteTrackCursor = page.nextCursor
        } catch {
            guard generation == favoriteTrackPageGeneration, isCurrentLibraryContext(context) else { return }
            recordOperationFailure(.favoriteCatalog, error: error)
        }
    }

    func loadNextFavoriteAlbums() async {
        guard
            !isLoadingNextFavoriteAlbums,
            let cursor = favoriteAlbumCursor
        else {
            return
        }
        isLoadingNextFavoriteAlbums = true
        defer { isLoadingNextFavoriteAlbums = false }
        do {
            let repository = try requireRepository()
            let page = try await repository.favoriteAlbumsPage(after: cursor)
            favoriteAlbums.appendUnique(contentsOf: page.items)
            favoriteAlbumCursor = page.nextCursor
        } catch {
            recordOperationFailure(.favoriteCatalog, error: error)
        }
    }

    func loadNextFavoriteArtists() async {
        guard
            !isLoadingNextFavoriteArtists,
            let cursor = favoriteArtistCursor
        else {
            return
        }
        isLoadingNextFavoriteArtists = true
        defer { isLoadingNextFavoriteArtists = false }
        do {
            let repository = try requireRepository()
            let page = try await repository.favoriteArtistsPage(after: cursor)
            favoriteArtists.appendUnique(contentsOf: page.items)
            favoriteArtistCursor = page.nextCursor
        } catch {
            recordOperationFailure(.favoriteCatalog, error: error)
        }
    }
}

private extension Array where Element: Identifiable, Element.ID == UUID {
    @discardableResult
    mutating func appendUnique(contentsOf elements: [Element]) -> Bool {
        var knownIDs = Set(map(\.id))
        let additions = elements.filter { knownIDs.insert($0.id).inserted }
        append(contentsOf: additions)
        return !additions.isEmpty
    }
}
