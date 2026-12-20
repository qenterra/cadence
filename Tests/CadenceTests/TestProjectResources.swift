import Foundation
import Testing

private final class TestBundleToken {}

enum TestProjectResources {
    static let bundle = Bundle(for: TestBundleToken.self)

    static func root() throws -> URL {
        try #require(bundle.resourceURL)
    }
}
