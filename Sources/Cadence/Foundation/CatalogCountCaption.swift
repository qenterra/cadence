import Foundation

enum CatalogCountCaption {
    static func tracks(_ count: Int) -> String {
        String(localized: "\(count) tracks")
    }

    static func albums(_ count: Int) -> String {
        String(localized: "\(count) albums")
    }

    static func artists(_ count: Int) -> String {
        String(localized: "\(count) artists")
    }

    static func artistMetadata(albums: Int, tracks: Int) -> String {
        [Self.albums(albums), Self.tracks(tracks)].joined(separator: " · ")
    }
}
