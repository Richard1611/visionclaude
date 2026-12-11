import Foundation

/// Mirrors every `print` of the app to the channel server (over the WebSocket)
/// so problems on the phone can be diagnosed from `server.log` on the server.
final class RemoteLog {
    static let shared = RemoteLog()

    private let lock = NSLock()
    private var buffer: [String] = []
    private var sinkFn: ((String) -> Void)?

    /// Set when the WebSocket is up; buffered lines are flushed. Set to nil on disconnect.
    func setSink(_ sink: ((String) -> Void)?) {
        lock.lock()
        sinkFn = sink
        let pending = sink == nil ? [] : buffer
        if sink != nil { buffer.removeAll() }
        lock.unlock()
        if let sink { pending.forEach(sink) }
    }

    func add(_ line: String) {
        lock.lock()
        if let sink = sinkFn {
            lock.unlock()
            sink(line)
        } else {
            buffer.append(line)
            if buffer.count > 200 { buffer.removeFirst() }
            lock.unlock()
        }
    }
}

/// Shadows Swift.print for the whole module: prints locally AND sends to the server.
func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    let line = items.map { "\($0)" }.joined(separator: separator)
    Swift.print(line, terminator: terminator)
    RemoteLog.shared.add(line)
}
