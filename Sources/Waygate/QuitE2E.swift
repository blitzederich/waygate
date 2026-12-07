import Foundation
import AppKit

enum QuitE2E {
    static func run(arguments args: [String]) -> Never {
        var readyFile: String?
        var fakeDir: String = NSTemporaryDirectory() + "dg-quit-e2e-\(getpid())"
        var closeWindow = false
        var i = 2
        while i < args.count {
            switch args[i] {
            case "--ready-file" where i + 1 < args.count:
                readyFile = args[i + 1]; i += 2
            case "--fake-dir" where i + 1 < args.count:
                fakeDir = args[i + 1]; i += 2
            case "--close-window":
                closeWindow = true; i += 1
            default:
                i += 1
            }
        }
        try? FileManager.default.createDirectory(atPath: fakeDir, withIntermediateDirectories: true)
        let core = FakeCore(dir: fakeDir)
        core.start()

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = E2EDelegate(core: core, readyFile: readyFile, closeWindow: closeWindow)
        app.delegate = delegate
        app.run()
        _exit(0)
    }
}

private final class FakeCore: @unchecked Sendable {
    let dir: String
    private let stopPath: String
    private let statusPath: String
    private var child: Process?
    private let lock = NSLock()

    init(dir: String) {
        self.dir = dir
        self.stopPath = (dir as NSString).appendingPathComponent("stop")
        self.statusPath = (dir as NSString).appendingPathComponent("status")
    }

    func start() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["60"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { write(mode: "vpn", pid: "1"); return }
        child = p
        write(mode: "vpn", pid: String(p.processIdentifier))
        Thread { [weak self] in
            guard let self else { return }
            while true {
                if FileManager.default.fileExists(atPath: self.stopPath) {
                    Thread.sleep(forTimeInterval: 0.25)
                    self.write(mode: "off", pid: "")
                    self.child?.terminate()
                    return
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }.start()
    }

    func isAlive() -> Bool {
        guard let text = try? String(contentsOfFile: statusPath, encoding: .utf8) else { return false }
        var v: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            v[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        guard (v["mode"] ?? "off") != "off", let s = v["pid"], let pid = Int32(s), pid > 1 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    func stop() {
        FileManager.default.createFile(atPath: stopPath, contents: Data())
    }

    private func write(mode: String, pid: String) {
        let body = "mode=\(mode)\npid=\(pid)\nheartbeat=\(Int(Date().timeIntervalSince1970))\n"
        try? body.write(toFile: statusPath, atomically: true, encoding: .utf8)
    }
}

private final class E2EDelegate: NSObject, NSApplicationDelegate {
    let core: FakeCore
    let readyFile: String?
    let closeWindow: Bool
    private var window: NSWindow?

    init(core: FakeCore, readyFile: String?, closeWindow: Bool) {
        self.core = core
        self.readyFile = readyFile
        self.closeWindow = closeWindow
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let w = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 200, height: 80),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "Waygate-e2e"
        w.isReleasedWhenClosed = false
        w.orderBack(nil)
        window = w

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: w, queue: nil
        ) { _ in
            if Quit.isStopping { return }
            Quit.requestTerminate()
        }

        if let readyFile {
            try? "\(ProcessInfo.processInfo.processIdentifier)\n".write(toFile: readyFile, atomically: true, encoding: .utf8)
        }

        if closeWindow {
            let win = w
            Thread {
                Thread.sleep(forTimeInterval: 0.4)
                if Thread.isMainThread {
                    win.performClose(nil)
                } else {
                    DispatchQueue.main.sync { win.performClose(nil) }
                }
            }.start()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Quit.shouldTerminate(isAlive: { self.core.isAlive() }, stop: { self.core.stop() })
    }
}
