import CoreGraphics
import Foundation

enum AlbumsPresentation: Hashable, Sendable {
    case overview
    case shelf(AlbumShelfKind)
    case detail(AlbumPreview.ID, origin: AlbumsBrowseOrigin)
}

enum AlbumsBrowseOrigin: Hashable, Sendable {
    case overview
    case shelf(AlbumShelfKind)
    case search
    case artist(ArtistPreview.ID)
}

enum AlbumShelfKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case favorites

    var id: Self {
        self
    }
}

enum AlbumSortField: String, CaseIterable, Hashable, Identifiable, Sendable {
    case artist
    case title
    case releaseYear
    case favoriteDate

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .artist:
            String(localized: "Artist")
        case .title:
            String(localized: "Album Title")
        case .releaseYear:
            String(localized: "Release Year")
        case .favoriteDate:
            String(localized: "Recently Favorited")
        }
    }
}

enum AlbumSortDirection: Hashable, Sendable {
    case ascending
    case descending
}

struct AlbumSortDescriptor: Hashable, Sendable {
    let field: AlbumSortField
    let direction: AlbumSortDirection

    static let allAlbums = AlbumSortDescriptor(
        field: .artist,
        direction: .ascending
    )
    static let recentlyFavorited = AlbumSortDescriptor(
        field: .favoriteDate,
        direction: .descending
    )

    static func defaultDescriptor(for field: AlbumSortField) -> Self {
        let direction: AlbumSortDirection = switch field {
        case .artist, .title:
            .ascending
        case .releaseYear, .favoriteDate:
            .descending
        }
        return AlbumSortDescriptor(field: field, direction: direction)
    }
}

struct AlbumShelfProjection: Hashable, Sendable {
    let albums: [AlbumPreview]
    let totalCount: Int

    var hasOverflow: Bool {
        albums.count < totalCount
    }
}

enum AlbumTrackTagSource: Hashable, Sendable {
    case direct
    case inherited
    case excluded
}

struct AlbumTrackTagItem: Identifiable, Hashable, Sendable {
    let tag: TagPreview
    let source: AlbumTrackTagSource

    var id: TagPreview.ID {
        tag.id
    }
}

enum AlbumListeningProjection {
    static func sortedAlbums(
        _ albums: [AlbumPreview],
        by descriptor: AlbumSortDescriptor,
        favoriteDates: [AlbumPreview.ID: Date] = [:]
    ) -> [AlbumPreview] {
        albums.sorted { lhs, rhs in
            let order = comparison(
                lhs,
                rhs,
                field: descriptor.field,
                favoriteDates: favoriteDates
            )
            if order == .orderedSame {
                return lhs.id < rhs.id
            }
            return descriptor.direction == .ascending
                ? order == .orderedAscending
                : order == .orderedDescending
        }
    }

    static func shelf(
        _ albums: [AlbumPreview],
        capacity: Int
    ) -> AlbumShelfProjection {
        AlbumShelfProjection(
            albums: Array(albums.prefix(max(capacity, 0))),
            totalCount: albums.count
        )
    }

    static func canonicalTracks(
        _ tracks: [TrackPreview]
    ) -> [TrackPreview] {
        tracks.sorted { lhs, rhs in
            if lhs.discNumber != rhs.discNumber {
                return lhs.discNumber < rhs.discNumber
            }
            if lhs.trackNumber != rhs.trackNumber {
                return lhs.trackNumber < rhs.trackNumber
            }
            return lhs.id < rhs.id
        }
    }

    static func matchesSearch(
        album: AlbumPreview,
        query: String,
        assignedTags: [TagPreview]
    ) -> Bool {
        let normalizedQuery = query.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalizedQuery.isEmpty else {
            return true
        }

        return album.title.localizedStandardContains(normalizedQuery)
            || album.artist.localizedStandardContains(normalizedQuery)
            || assignedTags.contains { tag in
                tag.id.localizedStandardContains(normalizedQuery)
                    || tag.displayPath.localizedStandardContains(normalizedQuery)
            }
    }

    private static func comparison(
        _ lhs: AlbumPreview,
        _ rhs: AlbumPreview,
        field: AlbumSortField,
        favoriteDates: [AlbumPreview.ID: Date]
    ) -> ComparisonResult {
        switch field {
        case .artist:
            let artistOrder = compare(lhs.artist, rhs.artist)
            return artistOrder == .orderedSame
                ? compare(lhs.title, rhs.title)
                : artistOrder
        case .title:
            return compare(lhs.title, rhs.title)
        case .releaseYear:
            return compare(lhs.year, rhs.year)
        case .favoriteDate:
            return compare(
                favoriteDates[lhs.id] ?? .distantPast,
                favoriteDates[rhs.id] ?? .distantPast
            )
        }
    }

    private static func compare(
        _ lhs: String,
        _ rhs: String
    ) -> ComparisonResult {
        let locale = Locale(identifier: "en_US_POSIX")
        let options: String.CompareOptions = [
            .caseInsensitive,
            .diacriticInsensitive,
            .widthInsensitive,
        ]
        let normalizedLHS = lhs.folding(options: options, locale: locale)
        let normalizedRHS = rhs.folding(options: options, locale: locale)
        return normalizedLHS.compare(
            normalizedRHS,
            options: .literal,
            locale: locale
        )
    }

    private static func compare<T: Comparable>(
        _ lhs: T,
        _ rhs: T
    ) -> ComparisonResult {
        if lhs < rhs {
            return .orderedAscending
        }
        if lhs > rhs {
            return .orderedDescending
        }
        return .orderedSame
    }
}
