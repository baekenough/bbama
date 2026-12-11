import CoreServices
import Foundation

final class FSEventsWatcher: @unchecked Sendable {
    private var streamRef: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.bbama.fsevents", qos: .utility)
    private let onPathsChanged: @Sendable ([String]) -> Void

    init(onPathsChanged: @escaping @Sendable ([String]) -> Void) {
        self.onPathsChanged = onPathsChanged
    }

    func start(rootPath: String) {
        start(rootPaths: [rootPath])
    }

    func start(rootPaths: [String]) {
        stop()
        guard !rootPaths.isEmpty else { return }

        let pathsToWatch = rootPaths as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, _, _ in
            guard let info = clientCallBackInfo else { return }
            let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            var paths: [String] = []
            paths.reserveCapacity(numEvents)
            for idx in 0..<numEvents {
                if let ptr = CFArrayGetValueAtIndex(cfArray, idx) {
                    let cfStr = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue()
                    paths.append(cfStr as String)
                }
            }
            if !paths.isEmpty {
                watcher.onPathsChanged(paths)
            }
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.5, // Kernel coalescing latency for ultra-low CPU
            flags
        ) else {
            return
        }

        self.streamRef = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream = streamRef else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        streamRef = nil
    }

    deinit {
        stop()
    }
}
