import CoreServices
import Foundation

/// FSEvents のストリームの低水準の包み（設計 3.2、3.5）。
///
/// C のコールバックとストリームの参照を持つので `@unchecked Sendable` にする。
/// ストリームの操作（開始、停止、解放）とコールバックは、すべて専用の直列キューの上で行う。
final class FSEventStreamBox: @unchecked Sendable {
    typealias Handler = @Sendable (_ paths: [String], _ flags: [FSEventStreamEventFlags]) -> Void

    private let queue = DispatchQueue(label: "LocalHost.fs.events")
    private let handler: Handler
    private var stream: FSEventStreamRef?

    /// ストリームを作って始める。作れなければ nil
    init?(path: String, excluding exclusions: [String], latency: TimeInterval, handler: @escaping Handler) {
        self.handler = handler
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes
        )
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            Self.callback,
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else { return nil }

        let started: Bool = queue.sync {
            if !exclusions.isEmpty {
                // 除外は最大 8 個（仕様 10.8）。ディレクトリだけが効く
                FSEventStreamSetExclusionPaths(created, Array(exclusions.prefix(8)) as CFArray)
            }
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                return false
            }
            stream = created
            return true
        }
        guard started else { return nil }
    }

    /// ストリームを止めて解放する。何度呼んでもよい。止めた後はコールバックが来ない
    func stop() {
        queue.async { [self] in
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    private static let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
        guard let info else { return }
        let box = Unmanaged<FSEventStreamBox>.fromOpaque(info).takeUnretainedValue()
        guard box.stream != nil else { return }
        // UseCFTypes なので eventPaths は CFString の CFArray
        let paths = unsafeBitCast(eventPaths, to: NSArray.self).compactMap { $0 as? String }
        let flags = Array(UnsafeBufferPointer(start: eventFlags, count: count))
        guard paths.count == flags.count else { return }
        box.handler(paths, flags)
    }
}
