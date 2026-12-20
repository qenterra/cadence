@testable import Cadence
import Foundation
import Testing

struct CatalogCountCaptionTests {
    @Test("The bundled Russian catalog applies native count forms for tracks, albums and artists")
    func catalogCountForms() throws {
        let directory = try #require(Bundle.main.url(forResource: "ru", withExtension: "lproj"))
        let bundle = try #require(Bundle(url: directory))
        let locale = Locale(identifier: "ru_RU")
        let counts = [0, 1, 2, 5, 11, 21, 22, 25]
        let suffixes = ["треков", "трек", "трека", "треков", "треков", "трек", "трека", "треков"]
        for (count, suffix) in zip(counts, suffixes) {
            let caption = String(localized: "\(count) tracks", bundle: bundle, locale: locale)
            #expect(caption == "\(count) \(suffix)")
        }
        let count = 22
        #expect(String(localized: "\(count) albums", bundle: bundle, locale: locale) == "22 альбома")
        #expect(String(localized: "\(count) artists", bundle: bundle, locale: locale) == "22 исполнителя")
    }
}
