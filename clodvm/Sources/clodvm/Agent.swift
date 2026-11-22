import Foundation

// Guest side of clodvm. The same executable is copied into the guest and run by launchd:
// a root daemon that shuts the guest down when the host connects, and a per-user agent that syncs the clipboard.
enum Agent {
    static let shutdownPort: UInt32 = 7100
    static let clipboardPort: UInt32 = 7101
    static let reconnectDelay: TimeInterval = 2

    static let executable = "usr/local/libexec/clodvm"
    static let shutdownLabel = "com.clodpod.clodvm.shutdown"
    static let clipboardLabel = "com.clodpod.clodvm.clipboard"

    private static var clipboardSync: ClipboardSync?

    static func shutdown() -> Never {
        let listener = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard listener >= 0 else {
            fail(CLIError("vsock socket failed: \(String(cString: strerror(errno)))"))
        }
        var address = vsockAddress(cid: UInt32.max, port: shutdownPort)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
        }
        guard bound == 0, listen(listener, 4) == 0 else {
            fail(CLIError("vsock listen on port \(shutdownPort) failed: \(String(cString: strerror(errno)))"))
        }

        while true {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else {
                fail(CLIError("vsock accept failed: \(String(cString: strerror(errno)))"))
            }
            log("Shutdown requested by host")
            do {
                try runTool("/sbin/shutdown", ["-h", "now"])
            } catch {
                log("\(error)")
            }
            close(connection)
        }
    }

    static func clipboard() -> Never {
        connectClipboard()
        dispatchMain()
    }

    // The host only listens while it shows a window, so connection attempts repeat until then.
    private static func connectClipboard() {
        let connection = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard connection >= 0 else {
            fail(CLIError("vsock socket failed: \(String(cString: strerror(errno)))"))
        }
        var address = vsockAddress(cid: UInt32(VMADDR_CID_HOST), port: clipboardPort)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(connection, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
        }
        guard connected == 0 else {
            close(connection)
            DispatchQueue.main.asyncAfter(deadline: .now() + reconnectDelay) {
                connectClipboard()
            }
            return
        }

        let sync = ClipboardSync(fileDescriptor: connection, pushesCurrent: false) {
            close(connection)
            clipboardSync = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + reconnectDelay) {
                connectClipboard()
            }
        }
        clipboardSync = sync
        sync.start()
    }

    private static func vsockAddress(cid: UInt32, port: UInt32) -> sockaddr_vm {
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_cid = cid
        address.svm_port = port
        return address
    }

    // Copies this executable into a mounted guest and registers the launchd jobs; they start on the next boot.
    static func install(on disk: GuestDisk) throws {
        let binary = try Data(contentsOf: URL(fileURLWithPath: Bundle.main.executablePath!).resolvingSymlinksInPath())
        try disk.makeDirectory("usr/local/libexec", owner: .root, mode: 0o755)
        try disk.write(binary, to: executable, owner: .root, mode: 0o755)

        let daemon: [String: Any] = [
            "Label": shutdownLabel,
            "ProgramArguments": ["/\(executable)", "agent", "shutdown"],
            "RunAtLoad": true,
            "KeepAlive": true
        ]
        try disk.makeDirectory("Library/LaunchDaemons", owner: .root, mode: 0o755)
        try disk.writePlist(daemon, to: "Library/LaunchDaemons/\(shutdownLabel).plist", owner: .root, mode: 0o644, format: .xml)

        let agent: [String: Any] = [
            "Label": clipboardLabel,
            "ProgramArguments": ["/\(executable)", "agent", "clipboard"],
            "LimitLoadToSessionType": "Aqua",
            "RunAtLoad": true,
            "KeepAlive": true
        ]
        try disk.makeDirectory("Library/LaunchAgents", owner: .root, mode: 0o755)
        try disk.writePlist(agent, to: "Library/LaunchAgents/\(clipboardLabel).plist", owner: .root, mode: 0o644, format: .xml)
    }
}
