import SwiftUI

struct CloudOfflineMenuItem: View {
    let library: CloudOfflineLibrary
    let selection: CloudOfflineSelection

    var body: some View {
        if library.cacheDirectory != nil {
            let isPinned = library.selections.contains(selection)
            Button(
                isPinned ? String(localized: "Remove Offline Download") : String(localized: "Keep on This Mac"),
                systemImage: isPinned ? "arrow.down.circle.fill" : "arrow.down.circle"
            ) {
                library.toggle(selection)
            }
        }
    }
}
