import AppKit
import Security

/// Starts only AppKit's event loop. No application model, preference migration,
/// single-instance coordination or library is initialized by this entry point.
@main
enum CadenceTestHostEntry {
    @MainActor
    static func main() {
        let unnecessaryEntitlements = [
            "com.apple.security.assets.music.read-only",
            "com.apple.security.assets.music.read-write",
            "com.apple.security.files.user-selected.read-only",
            "com.apple.security.files.user-selected.read-write",
            "com.apple.security.files.bookmarks.app-scope",
            "com.apple.security.network.client",
            "com.apple.security.application-groups",
            "keychain-access-groups",
        ]
        guard Bundle.main.bundleIdentifier == "com.qenterra.cadence.testhost",
              let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(
                  task, "com.apple.security.app-sandbox" as CFString, nil
              ) as? Bool == true,
              let readPaths = SecTaskCopyValueForEntitlement(
                  task, "com.apple.security.temporary-exception.files.absolute-path.read-only" as CFString, nil
              ) as? [String], readPaths.count == 1,
              URL(fileURLWithPath: readPaths[0]).pathExtension == "app",
              !readPaths[0].contains(".."),
              let marker = ProcessInfo.processInfo.environment["CADENCE_ISOLATION_SENTINEL"],
              URL(fileURLWithPath: marker).lastPathComponent.hasPrefix(".cadence-sandbox-proof."),
              deniesOutsideContainerAccess(marker, O_RDONLY),
              deniesOutsideContainerAccess(marker, O_WRONLY),
              unnecessaryEntitlements.allSatisfy({
                  SecTaskCopyValueForEntitlement(task, $0 as CFString, nil) == nil
              })
        else {
            FileHandle.standardError.write(Data("Refusing to start an unisolated Cadence test host.\n".utf8))
            exit(EX_CONFIG)
        }
        guard let iconURL = Bundle.main.url(forResource: "Cadence", withExtension: "icns"),
              let icon = NSImage(contentsOf: iconURL)
        else {
            FileHandle.standardError.write(Data("The isolated Cadence test host is missing its app icon.\n".utf8))
            exit(EX_CONFIG)
        }
        // Use the authored fallback for deterministic About captures in the accessory app.
        let application = NSApplication.shared
        application.applicationIconImage = icon
        application.run()
    }

    private static func deniesOutsideContainerAccess(_ marker: String, _ flags: Int32) -> Bool {
        // Never create, truncate or write anything: this file is synthetic.
        let descriptor = open(marker, flags | O_NOFOLLOW)
        if descriptor >= 0 {
            close(descriptor)
            return false
        }
        return errno == EACCES || errno == EPERM
    }
}
