import Darwin
import Foundation

enum LibraryTrashMembership {
    static func systemContains(_ url: URL) -> Bool {
        let item = url.resolvingSymlinksInPath().standardizedFileURL
        let fileManager = FileManager.default
        var relationship: FileManager.URLRelationship = .other
        // Let Foundation choose the system Trash appropriate to this item.
        try? fileManager.getRelationship(&relationship, of: .trashDirectory, in: [], toItemAt: item)
        if relationship == .same || relationship == .contains {
            return true
        }

        // If a relationship cannot be established, recognize only confirmed
        // system roots. Do not equate any folder named ".Trash" with Finder Trash.
        if let trash = try? fileManager.url(
            for: .trashDirectory, in: .userDomainMask, appropriateFor: item, create: false
        ), contains(item, within: trash) {
            return true
        }
        if let home = fileManager.homeDirectory(forUser: NSUserName()),
           contains(item, within: home.appending(path: ".Trash", directoryHint: .isDirectory)) {
            return true
        }
        guard let volume = try? item.resourceValues(forKeys: [.volumeURLKey]).volume else {
            return false
        }
        let volumeTrash = volume.appending(path: ".Trashes/\(getuid())", directoryHint: .isDirectory)
        return contains(item, within: volumeTrash)
    }

    static func contains(_ item: URL, within root: URL) -> Bool {
        let itemComponents = item.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let rootComponents = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard rootComponents.count > 1 else { return false }
        return itemComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
    }
}

enum LibraryMoveSelectionError: LocalizedError {
    case trashDestination
    case disconnectedSource

    var errorDescription: String? {
        switch self {
        case .trashDestination: String(localized: "Choose a library folder outside the Trash.")
        case .disconnectedSource: String(localized: "Reconnect the original library before moving it.")
        }
    }
}
