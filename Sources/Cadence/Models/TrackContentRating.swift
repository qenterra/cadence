import Foundation

enum TrackContentRating {
    private nonisolated(unsafe) static let cache: NSCache<NSData, NSNumber> = {
        let cache = NSCache<NSData, NSNumber>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func isExplicit(sourceMetadata: Data?) -> Bool {
        guard let sourceMetadata else { return false }
        if sourceMetadata.starts(with: explicitPrefix) {
            return true
        }
        if sourceMetadata.starts(with: cleanPrefix) {
            return false
        }
        let key = sourceMetadata as NSData
        if let result = cache.object(forKey: key) {
            return result.boolValue
        }
        let rating = (try? JSONDecoder().decode(SourceMetadataSnapshot.self, from: sourceMetadata))
            .map { $0.contentRatingIsExplicit ?? isExplicit(items: $0.items) } ?? false
        cache.setObject(NSNumber(value: rating), forKey: key, cost: sourceMetadata.count + 64)
        return rating
    }

    // Storage encoding sorts keys so this small derived field can be read
    // before allocating or decoding the rest of the snapshot.
    private static let explicitPrefix = Data("{\"contentRatingIsExplicit\":true,".utf8)
    private static let cleanPrefix = Data("{\"contentRatingIsExplicit\":false,".utf8)

    static func isExplicit(items: [SourceMetadataItem]) -> Bool {
        items.contains { item in
            let hasRatingKey = [
                item.identifier,
                item.rawKey,
                item.canonicalKey,
            ]
            .compactMap(\.self)
            .contains(where: isExplicitRatingKey)
            guard hasRatingKey else {
                return false
            }
            let value = item.stringValue?.lowercased() ?? ""
            return value.contains("explicit")
                || value.contains("contentwarning")
                || value == "1"
                || item.numberValue == 1
        }
    }

    private static func isExplicitRatingKey(_ key: String) -> Bool {
        let normalizedKey = key.lowercased().filter(\.isLetter)
        return explicitRatingKeys.contains(normalizedKey)
            || explicitRatingKeys.contains {
                normalizedKey.hasSuffix($0)
            }
    }

    private static let explicitRatingKeys: Set<String> = [
        "advisory",
        "commonidentifiercontentrating",
        "contentrating",
        "explicit",
        "itunescontentrating",
        "itunesadvisory",
        "itunesextc",
        "rating",
        "rtng",
    ]
}
