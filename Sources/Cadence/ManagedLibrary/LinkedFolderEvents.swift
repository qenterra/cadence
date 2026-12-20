import CoreServices
import Foundation

struct LinkedFolderChangeBatch: Sendable {
    var requiresFullScan = false
    var directories: Set<String> = []

    var isEmpty: Bool {
        !requiresFullScan && directories.isEmpty
    }
}

private final class LinkedFolderEventInbox: @unchecked Sendable {
    let events: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var batch = LinkedFolderChangeBatch()

    init() {
        (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func submit(paths: [String], overflow: Bool) {
        lock.withLock {
            if overflow || batch.directories.count + paths.count > 1024 {
                batch = LinkedFolderChangeBatch(requiresFullScan: true)
            } else if !batch.requiresFullScan {
                batch.directories.formUnion(paths)
            }
        }
        signal.yield(())
    }

    func take() -> LinkedFolderChangeBatch {
        lock.withLock {
            let result = batch
            batch = LinkedFolderChangeBatch()
            return result
        }
    }

    func finish() {
        signal.finish()
    }
}

@MainActor
final class LinkedFolderEvents {
    var events: AsyncStream<Void> {
        inbox.events
    }

    var isWatching: Bool {
        stream != nil
    }

    private let inbox = LinkedFolderEventInbox()
    private var stream: FSEventStreamRef?

    init(roots: [URL]) {
        guard !roots.isEmpty else { return }
        let paths = roots.map { $0.resolvingSymlinksInPath().path } as NSArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(inbox).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<LinkedFolderEventInbox>.fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                if let info {
                    Unmanaged<LinkedFolderEventInbox>.fromOpaque(info).release()
                }
            },
            copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        let created = FSEventStreamCreate(
            nil,
            { _, context, count, eventPaths, flags, _ in
                guard let context else { return }
                let inbox = Unmanaged<LinkedFolderEventInbox>.fromOpaque(context).takeUnretainedValue()
                let paths = Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                let invalid = UInt32(
                    kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                        | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
                        | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
                )
                let overflow = paths.count != count || (0 ..< count).contains { flags[$0] & invalid != 0 }
                inbox.submit(paths: paths, overflow: overflow)
            },
            &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.35, flags
        )
        guard let created else { return }
        FSEventStreamSetDispatchQueue(created, DispatchQueue(label: "com.qenterra.cadence.linked-folders"))
        if FSEventStreamStart(created) {
            stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    func requestFullScan() {
        inbox.submit(paths: [], overflow: true)
    }

    func takeChanges() -> LinkedFolderChangeBatch {
        inbox.take()
    }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        inbox.finish()
    }
}
