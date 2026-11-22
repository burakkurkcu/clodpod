import AppKit
import Foundation

// Mirrors plain text clipboard changes over a stream socket. Runs on both ends: the host runner and the guest agent.
// Frames are a 4 byte big endian length followed by UTF-8 text.
final class ClipboardSync {
    static let pollInterval: DispatchTimeInterval = .milliseconds(500)

    private let fileDescriptor: Int32
    private let finished: () -> Void
    private var changeCount: Int
    private var timer: DispatchSourceTimer?

    // finished runs on the main queue once the peer disconnects; the caller owns and closes the descriptor.
    init(fileDescriptor: Int32, pushesCurrent: Bool, finished: @escaping () -> Void) {
        self.fileDescriptor = fileDescriptor
        self.finished = finished
        self.changeCount = pushesCurrent ? -1 : NSPasteboard.general.changeCount
        var noSignal: Int32 = 1
        setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: ClipboardSync.pollInterval)
        timer.setEventHandler { [weak self] in
            self?.poll()
        }
        timer.resume()
        self.timer = timer

        Thread.detachNewThread { [self] in
            while let text = receive() {
                DispatchQueue.main.async {
                    self.apply(text)
                }
            }
            DispatchQueue.main.async {
                self.timer?.cancel()
                self.finished()
            }
        }
    }

    private func poll() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != changeCount else {
            return
        }
        changeCount = pasteboard.changeCount
        guard let text = pasteboard.string(forType: .string) else {
            return
        }
        send(text)
    }

    private func apply(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        changeCount = pasteboard.changeCount
    }

    private func send(_ text: String) {
        let body = Data(text.utf8)
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        // A failed write means the peer is gone; the reader thread sees the same and finishes.
        _ = frame.withUnsafeBytes { writeAll($0) }
    }

    private func writeAll(_ buffer: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset < buffer.count {
            let written = write(fileDescriptor, buffer.baseAddress! + offset, buffer.count - offset)
            if written < 0 && errno == EINTR {
                continue
            }
            guard written > 0 else {
                return false
            }
            offset += written
        }
        return true
    }

    private func receive() -> String? {
        guard let header = readExactly(4) else {
            return nil
        }
        let length = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard let body = readExactly(Int(length)) else {
            return nil
        }
        return String(decoding: body, as: UTF8.self)
    }

    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let received = data.withUnsafeMutableBytes { read(fileDescriptor, $0.baseAddress! + offset, count - offset) }
            if received < 0 && errno == EINTR {
                continue
            }
            guard received > 0 else {
                return nil
            }
            offset += received
        }
        return data
    }
}
