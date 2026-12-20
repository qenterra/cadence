import Foundation

enum ImportReviewCopy {
    static func selectionSummary(count: Int, size: String) -> String {
        let selection = String(localized: "\(count) tracks selected")
        return "\(selection) · \(size)"
    }

    static func importAction(count: Int) -> String {
        String(localized: "Import \(count) Tracks")
    }
}
