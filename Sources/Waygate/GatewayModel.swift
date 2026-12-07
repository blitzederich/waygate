import Foundation
import AppKit
import ServiceManagement
import CryptoKit
import Darwin

actor CommandLimiter {
    static let shared = CommandLimiter()
    static let maxConcurrent = 4
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        while running >= Self.maxConcurrent {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                waiters.append(c)
            }
        }
        running += 1
    }

    func release() {
        running -= 1
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        }
    }
}

enum Proc {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var exited = false
    }

    static func run(_ path: String, _ args: [String], timeout: TimeInterval? = nil) async -> (code: Int32, output: String) {
        await CommandLimiter.shared.acquire()
        let result = await withCheckedContinuation { (cont: CheckedContinuation<(Int32, String), Never>) in
            DispatchQueue.global().async {
                var fds: [Int32] = [-1, -1]
                guard pipe(&fds) == 0 else {
                    cont.resume(returning: (-1, "pipe: errno \(errno)"))
                    return
                }
                var actions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
                posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO)
                posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO)
                posix_spawn_file_actions_addclose(&actions, fds[0])
                posix_spawn_file_actions_addclose(&actions, fds[1])

                var attr: posix_spawnattr_t?
                posix_spawnattr_init(&attr)
                defer { posix_spawnattr_destroy(&attr) }
                posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
                posix_spawnattr_setpgroup(&attr, 0)

                let argv = ([path] + args).map { strdup($0) } + [nil]
                let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
                defer {
                    for p in argv { if let p { free(p) } }
                    for p in envp { if let p { free(p) } }
                }

                var pid: pid_t = 0
                let rc = posix_spawn(&pid, path, &actions, &attr, argv, envp)
                close(fds[1])
                guard rc == 0, pid > 0 else {
                    close(fds[0])
                    cont.resume(returning: (-1, "posix_spawn: \(String(cString: strerror(rc)))"))
                    return
                }

                let state = State()
                let killWork = DispatchWorkItem { Self.stop(pid: pid, state: state) }
                if let t = timeout, t > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + t, execute: killWork)
                }

                let fh = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
                let data = fh.readDataToEndOfFile()
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                state.lock.lock()
                state.exited = true
                state.lock.unlock()
                killWork.cancel()

                let sig = status & 0x7f
                let exitCode: Int32 = (sig == 0) ? ((status >> 8) & 0xff) : sig
                cont.resume(returning: (exitCode, String(decoding: data, as: UTF8.self)))
            }
        }
        await CommandLimiter.shared.release()
        return result
    }

    private static func stop(pid: pid_t, state: State) {
        state.lock.lock()
        let done = state.exited
        if !done {
            kill(-pid, SIGTERM)
            kill(pid, SIGTERM)
        }
        state.lock.unlock()
        guard !done else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            state.lock.lock()
            if !state.exited {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
            state.lock.unlock()
        }
    }
}

@MainActor
final class GatewayModel: ObservableObject {
    enum Phase: Equatable { case off, starting, vpn, blocked, direct, stopping, stale }

    nonisolated static let statusPath = "/var/run/waygate/status"
    static let logPath = "/var/log/waygate.log"
    nonisolated static let runDir = "/var/run/waygate"
    static let launchLogPath = runDir + "/launch.log"
    static let coreOutPath = runDir + "/core.out"

    @Published private(set) var phase: Phase = .off
    @Published private(set) var egress = ""
    @Published private(set) var natIfs = ""
    @Published private(set) var vpn = false
    @Published private(set) var vpnExpected = false
    @Published private(set) var via: [String: String] = [:]
    @Published private(set) var badVia: Set<String> = []
    @Published private(set) var allow: [String: String] = [:]
    @Published private(set) var noLan = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var killSwitch: Bool {
        didSet { UserDefaults.standard.set(killSwitch, forKey: "killSwitch"); syncKillSwitchFile() }
    }
    @Published var autoStart: Bool {
        didSet { UserDefaults.standard.set(autoStart, forKey: "autoStart") }
    }
    @Published var keepInMenuBar: Bool {
        didSet { UserDefaults.standard.set(keepInMenuBar, forKey: "keepInMenuBar") }
    }

    let ctlDir: URL
    private var stopFile: URL { ctlDir.appendingPathComponent("stop") }
    private var ksOffFile: URL { ctlDir.appendingPathComponent("killswitch-off") }
    private var vpnExpectedFile: URL { ctlDir.appendingPathComponent("vpn-expected") }
    private let myPID = ProcessInfo.processInfo.processIdentifier
    private var startDeadline: Date?
    private var startAttempt: TimeInterval = 0
    private var stopDeadline: Date?
    private(set) var processAlive = false
    private var timers: [Timer] = []
    private var activeObs: NSObjectProtocol?
    private var didReadStatus = false
    private var lastStatusRaw: String?
    private(set) var lastHeartbeat: Double = 0

    var scriptPath: String? { Bundle.main.url(forResource: "gateway-core", withExtension: "sh")?.path }

    private func setIfChanged<T: Equatable>(_ kp: ReferenceWritableKeyPath<GatewayModel, T>, _ value: T) {
        if self[keyPath: kp] != value { self[keyPath: kp] = value }
    }

    init(testBase: URL? = nil) {
        let passive = testBase != nil
        let fm = FileManager.default
        let base = testBase ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Waygate", isDirectory: true)
        ctlDir = base.appendingPathComponent("ctl", isDirectory: true)
        try? fm.createDirectory(at: ctlDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ctlDir.path)
        let d = UserDefaults.standard
        killSwitch = passive ? true : (d.object(forKey: "killSwitch") as? Bool ?? true)
        autoStart = passive ? false : d.bool(forKey: "autoStart")
        keepInMenuBar = passive ? true : (d.object(forKey: "keepInMenuBar") as? Bool ?? true)
        syncKillSwitchFile()
        if !passive { migrateVpnPolicy(base: base) }
        refreshStatus()
        if passive { return }

        timers.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshStatus() }
        })
        activeObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.setIfChanged(\.launchAtLogin, SMAppService.mainApp.status == .enabled)
            }
        }

        if autoStart && !processAlive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.turnOn() }
        }
    }

    var isOn: Bool { [.starting, .vpn, .blocked, .direct, .stale].contains(phase) }

    var title: String {
        switch phase {
        case .off: return L.gateway.stateOff
        case .starting: return noLan ? L.gateway.stateWaitingLan : L.gateway.stateStarting
        case .vpn: return L.gateway.stateRunningVpn
        case .blocked: return L.gateway.stateBlockedNoVpn
        case .direct: return vpnExpected
            ? L.gateway.stateUnprotectedNoVpn
            : L.gateway.stateRunningDirect
        case .stopping: return L.common.stopping
        case .stale: return L.gateway.stateError
        }
    }

    var subtitle: String {
        switch phase {
        case .off: return L.gateway.descOff
        case .starting: return L.gateway.descStarting
        case .vpn: return L.gateway.descRunningVpn
        case .blocked: return L.gateway.descBlockedNoVpn
        case .direct: return vpnExpected
            ? L.gateway.descUnprotectedNoVpn
            : L.gateway.descRunningDirect
        case .stopping: return L.gateway.descStopping
        case .stale: return L.gateway.descError
        }
    }

    var iconName: String {
        switch phase {
        case .off: return "network.slash"
        case .starting, .stopping: return "hourglass"
        case .vpn: return "checkmark.shield.fill"
        case .blocked: return "exclamationmark.shield.fill"
        case .direct: return vpnExpected ? "shield.slash" : "checkmark.circle.fill"
        case .stale: return "exclamationmark.triangle.fill"
        }
    }

    var iconColor: NSColor {
        switch phase {
        case .vpn: return .systemGreen
        case .blocked, .stale: return .systemOrange
        case .direct: return vpnExpected ? .systemRed : .systemGreen
        default: return .secondaryLabelColor
        }
    }

    var vpnLine: String {
        guard isOn else { return "—" }
        if vpn { return L.gateway.vpnConnected }
        if !vpnExpected { return L.gateway.vpnNoneUnused }
        return killSwitch
            ? L.gateway.vpnDisconnectedBlocked
            : L.gateway.vpnDisconnectedDirect
    }

    private func readStatusRaw() -> String? {
        try? String(contentsOfFile: Self.statusPath, encoding: .utf8)
    }

    private func parseStatus(_ text: String?) -> [String: String] {
        guard let text else { return [:] }
        var v: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            v[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return v
    }

    nonisolated private static func pidAlive(_ s: String?) -> Bool {
        guard let s, let p = Int32(s), p > 1 else { return false }
        // Root-owned gateway process returns EPERM when alive.
        return kill(p, 0) == 0 || errno == EPERM
    }

    nonisolated static func isCoreRunning() -> Bool {
        guard let text = try? String(contentsOfFile: statusPath, encoding: .utf8) else { return false }
        var v: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            v[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return (v["mode"] ?? "off") != "off" && pidAlive(v["pid"])
    }

    func gatewayProcessAlive() -> Bool { Self.isCoreRunning() }

    func refreshStatus() {
        let raw = readStatusRaw()
        if didReadStatus && raw == lastStatusRaw && !processAlive && startDeadline == nil && stopDeadline == nil {
            return
        }
        didReadStatus = true
        lastStatusRaw = raw

        let previous = phase
        let prevEgress = egress
        let prevNatIfs = natIfs
        defer {
            onPhaseChange(from: previous)
            if egress != prevEgress || natIfs != prevNatIfs { onNetworkChange?() }
        }
        let v = parseStatus(raw)
        let mode = v["mode"] ?? "off"
        let hb = Double(v["heartbeat"] ?? "") ?? 0
        lastHeartbeat = hb
        let err = v["error"] ?? ""
        processAlive = mode != "off" && Self.pidAlive(v["pid"])
        setIfChanged(\.egress, v["egress"] ?? "")
        setIfChanged(\.natIfs, v["nat_ifs"] ?? "")
        setIfChanged(\.vpn, v["vpn"] == "1")
        setIfChanged(\.vpnExpected, v["vpn_expected"] == "1" || FileManager.default.fileExists(atPath: vpnExpectedFile.path))
        setIfChanged(\.via, Self.parsePairs(v["via"] ?? ""))
        setIfChanged(\.allow, Self.parseAllow(v["allow"] ?? ""))
        setIfChanged(\.badVia, Set((v["bad_via"] ?? "").split(separator: " ").map(String.init)))
        setIfChanged(\.noLan, err == "no_lan")
        if processAlive, vpn, !FileManager.default.fileExists(atPath: vpnExpectedFile.path) {
            FileManager.default.createFile(atPath: vpnExpectedFile.path, contents: Data())
        }

        if processAlive {
            if let dl = stopDeadline {
                setIfChanged(\.phase, .stopping)
                if Date() > dl {
                    stopDeadline = nil
                    setIfChanged(\.busy, false)
                    message = L.gateway.errorTurnOffTimeout(scriptPath: scriptPath ?? "gateway-core.sh")
                }
                return
            }
            if Date().timeIntervalSince1970 - hb > 8 {
                setIfChanged(\.phase, .stale)
            } else {
                let next: Phase
                switch mode {
                case "vpn": next = .vpn
                case "blocked": next = .blocked
                case "direct": next = .direct
                default: next = .starting
                }
                setIfChanged(\.phase, next)
            }
            if phase != .starting { startDeadline = nil; setIfChanged(\.busy, false) }
            return
        }

        if stopDeadline != nil { stopDeadline = nil; setIfChanged(\.busy, false) }
        if let dl = startDeadline {
            let freshErr = hb >= startAttempt && !err.isEmpty && err != "no_lan"
            if !freshErr && Date() < dl { setIfChanged(\.phase, .starting); return }
            startDeadline = nil
            setIfChanged(\.busy, false)
            message = freshErr ? Self.errorText(err) : L.gateway.errorTurnOnGeneric + Self.diagnostics()
        }
        setIfChanged(\.phase, .off)
    }

    static func parseAllow(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for t in s.split(separator: " ") {
            let p = t.split(separator: "=", maxSplits: 1).map(String.init)
            guard p.count == 2, Validate.isClientIP(p[0]) else { continue }
            if p[1] == "follow" || p[1] == "none" || p[1].range(of: "^[a-z]{2,8}[0-9]{1,4}$", options: .regularExpression) != nil { out[p[0]] = p[1] }
        }
        return out
    }

    static func parsePairs(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for t in s.split(separator: " ") {
            let p = t.split(separator: "=", maxSplits: 1).map(String.init)
            if p.count == 2, Validate.isClientIP(p[0]), p[1].range(of: "^[a-z]{2,8}[0-9]{1,4}$", options: .regularExpression) != nil { out[p[0]] = p[1] }
        }
        return out
    }

    private func migrateVpnPolicy(base: URL) {
        let fm = FileManager.default
        let marker = base.appendingPathComponent(".vpn-policy-migrated")
        guard !fm.fileExists(atPath: marker.path) else { return }
        if fm.fileExists(atPath: base.appendingPathComponent("devices.json").path), !fm.fileExists(atPath: vpnExpectedFile.path) {
            fm.createFile(atPath: vpnExpectedFile.path, contents: Data())
        }
        fm.createFile(atPath: marker.path, contents: Data())
    }

    static func errorText(_ e: String) -> String {
        switch e {
        case "start_failed": return L.gateway.errorTurnOnCheckLog
        case "bad_app_pid": return L.gateway.errorInvalidPid
        default: return L.gateway.errorTurnOnDetails(e)
        }
    }

    static func diagnostics() -> String {
        func head(_ path: String, _ n: Int) -> String {
            guard let t = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
            return t.split(separator: "\n", omittingEmptySubsequences: true).prefix(n).joined(separator: "\n")
        }
        var out = ""
        let l = head(launchLogPath, 8), c = head(coreOutPath, 4)
        if !l.isEmpty { out += L.gateway.diagLaunchHeader + l }
        if !c.isEmpty { out += L.gateway.diagCoreHeader + c }
        if out.isEmpty { out = L.gateway.diagNoOutput(path: launchLogPath) }
        return out
    }

    var onPhase: ((Phase) -> Void)?
    var onNetworkChange: (() -> Void)?
    private var lastPublicPhase: Phase?

    private func onPhaseChange(from previous: Phase) {
        if phase == previous && lastPublicPhase != nil { return }
        lastPublicPhase = phase
        onPhase?(phase)
    }

    private func syncKillSwitchFile() {
        let fm = FileManager.default
        if killSwitch { try? fm.removeItem(at: ksOffFile) }
        else if !fm.fileExists(atPath: ksOffFile.path) { fm.createFile(atPath: ksOffFile.path, contents: Data()) }
    }

    nonisolated static func launchCommand(script: String, hash: String, pid: Int32, ctl: String) -> String {
        let d = runDir
        return [
            "umask 022",
            "D=\(sq(d))",
            "L=\"$D/launch.log\"",
            "[ -L \"$D\" ] && /bin/rm -f \"$D\"",
            "/bin/mkdir -p \"$D\" && /bin/chmod 755 \"$D\" && /usr/sbin/chown root:wheel \"$D\" || exit 1",
            "{ if /bin/cp \(sq(script)) \"$D/gateway-core.sh.new\" && [ \"$(/usr/bin/shasum -a 256 \"$D/gateway-core.sh.new\" | /usr/bin/cut -d' ' -f1)\" = \(sq(hash)) ]; then /bin/chmod 755 \"$D/gateway-core.sh.new\" && /bin/mv -f \"$D/gateway-core.sh.new\" \"$D/gateway-core.sh\" && /bin/bash \"$D/gateway-core.sh\" launch \(pid) \(sq(ctl)); else echo 'gateway-core.sh copy failed SHA-256 verification — launch aborted'; false; fi; } > \"$L\" 2>&1",
            "rc=$?",
            "/bin/chmod 644 \"$L\"",
            "exit $rc",
        ].joined(separator: "; ")
    }

    nonisolated private static func sq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    nonisolated private static func asString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    func turnOn() {
        guard !busy, !processAlive else { return }
        message = nil
        guard let script = scriptPath, let data = FileManager.default.contents(atPath: script) else {
            message = L.gateway.errorMissingScript; return
        }
        // Pin gateway-core.sh by SHA-256 before passing it to osascript with admin privileges.
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.removeItem(at: stopFile)
        syncKillSwitchFile()
        busy = true
        phase = .starting
        startAttempt = Date().timeIntervalSince1970 - 1
        // Allow time for the user to complete the macOS admin password prompt.
        startDeadline = Date().addingTimeInterval(600)
        let cmd = Self.launchCommand(script: script, hash: hash, pid: myPID, ctl: ctlDir.path)
        let prompt = L.gateway.adminPrompt
        let osa = "do shell script \"\(Self.asString(cmd))\" with administrator privileges with prompt \"\(Self.asString(prompt))\""
        Task {
            let r = await Proc.run("/usr/bin/osascript", ["-e", osa])
            if r.code != 0 {
                startDeadline = nil
                busy = false
                phase = .off
                if r.output.contains("-128") { message = L.gateway.cancelled }
                else {
                    let o = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    message = L.gateway.errorTurnOnGeneric + (o.isEmpty ? "" : "\n" + o) + Self.diagnostics()
                }
                return
            }
            startDeadline = Date().addingTimeInterval(15)
        }
    }

    func turnOff() {
        message = nil
        startDeadline = nil
        FileManager.default.createFile(atPath: stopFile.path, contents: Data())
        guard processAlive else { busy = false; phase = .off; return }
        busy = true
        phase = .stopping
        stopDeadline = Date().addingTimeInterval(10)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            message = L.gateway.errorLaunchAtLogin(error.localizedDescription)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        if on && SMAppService.mainApp.status == .requiresApproval {
            message = L.gateway.loginItemsHint
        }
    }

    func openLog() {
        NSWorkspace.shared.open([URL(fileURLWithPath: Self.logPath)],
                                withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    func testSetDemoState(
        phase: Phase,
        egress: String,
        natIfs: String,
        vpn: Bool,
        vpnExpected: Bool,
        allow: [String: String] = [:],
        via: [String: String] = [:]
    ) {
        self.phase = phase
        self.egress = egress
        self.natIfs = natIfs
        self.vpn = vpn
        self.vpnExpected = vpnExpected
        self.allow = allow
        self.via = via
        self.processAlive = (phase != .off)
    }

}
