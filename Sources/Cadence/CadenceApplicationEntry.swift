import SwiftUI

/// Product startup. The test target excludes this file and has its own entry.
@main
enum CadenceApplicationEntry {
    @MainActor
    static func main() {
        CadenceApp.main()
    }
}
