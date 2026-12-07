import Foundation
import CryptoKit
import Darwin

struct PreflightInfo: Equatable {
    struct Profile: Equatable { var uuid: String; var name: String; var type: String; var dev: String; var reason: String }
    var values: [String: String] = [:]
    var profiles: [Profile] = []

    init(parsing text: String) {
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]), v = String(line[line.index(after: eq)...])
            if k == "profile" {
                let f = v.components(separatedBy: "|")
                if f.count >= 5 { profiles.append(Profile(uuid: f[0], name: f[1], type: f[2], dev: f[3], reason: f[4])) }
            } else { values[k] = v }
        }
    }

    subscript(_ k: String) -> String { values[k] ?? "" }
    var hostname: String { self["hostname"] }
    var nmActive: Bool { self["nm_active"] == "1" }
    var sudoNoPass: Bool { self["sudo_nopasswd"] == "1" }
    var alreadyViaGateway: Bool { self["via_gw"] == "1" }
    var hasBackup: Bool { self["backup"] == "1" }

    var blocker: String? {
        if values.isEmpty { return L.setup.blockerNoResponse }
        if !nmActive { return L.setup.blockerUnsupportedNetwork }
        if profiles.isEmpty { return L.setup.blockerNoMatchingProfile }
        if self["gw_ping"] == "0" { return L.setup.blockerCannotReachMac }
        return nil
    }
}

struct SetupError: Error, Equatable {
    var message: String
    var isSudoPasswordProblem: Bool = false
    var isKeyRejected: Bool = false
}

enum SSHExec {
    nonisolated(unsafe) static var binary = "/usr/bin/ssh"
    nonisolated(unsafe) static var askpassOverride: String?
    nonisolated(unsafe) static var identityOverride: String?
    nonisolated(unsafe) static var sshDirOverride: String?

    static let defaultIdentityNames = ["id_ed25519", "id_rsa", "id_ecdsa", "id_ecdsa_sk", "id_ed25519_sk"]

    static var askpassPath: String? {
        askpassOverride ?? Bundle.main.url(forResource: "askpass", withExtension: "sh")?.path
    }
    static var sshDir: String { sshDirOverride ?? NSHomeDirectory() + "/.ssh" }

    static func identityFiles() -> [String] {
        if let one = identityOverride, !one.isEmpty { return [one] }
        return defaultIdentityNames.map { sshDir + "/" + $0 }.filter { FileManager.default.isReadableFile(atPath: $0) }
    }

    static var identityFile: String { identityFiles().first ?? (sshDir + "/id_ed25519") }

    static func publicKeyFile() -> String? {
        for f in identityFiles() {
            let pub = f + ".pub"
            if FileManager.default.isReadableFile(atPath: pub) { return pub }
        }
        for name in defaultIdentityNames {
            let pub = sshDir + "/" + name + ".pub"
            if FileManager.default.isReadableFile(atPath: pub) { return pub }
        }
        return nil
    }

    static func options(password: Bool) -> [String] {
        var o = ["-F", "/dev/null", "-T",
                 "-o", "ConnectTimeout=8", "-o", "ConnectionAttempts=1", "-o", "LogLevel=ERROR",
                 "-o", "StrictHostKeyChecking=accept-new",
                 "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
                 "-o", "ControlMaster=no", "-o", "ControlPath=none"]
        if password {
            o += ["-o", "BatchMode=no", "-o", "PubkeyAuthentication=no",
                  "-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "NumberOfPasswordPrompts=1"]
        } else {
            o += ["-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes"]
            let files = identityFiles()
            if files.isEmpty {
                o += ["-i", identityFile]
            } else {
                for f in files { o += ["-i", f] }
            }
        }
        return o
    }

    static func exec(args: [String], env: [String: String], stdin: Data?, timeout: TimeInterval) async -> (code: Int32, out: String, err: String) {
        // Ignore SIGPIPE so writing to a closed ssh stdin does not terminate the app.
        signal(SIGPIPE, SIG_IGN)
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: binary)
                p.arguments = args
                var e = ProcessInfo.processInfo.environment
                e["LC_ALL"] = "C"
                e["LANG"] = "C"
                for (k, v) in env { e[k] = v }
                p.environment = e
                let o = Pipe(), er = Pipe(), i = Pipe()
                p.standardOutput = o; p.standardError = er; p.standardInput = i
                do { try p.run() } catch { cont.resume(returning: (-1, "", "\(error)")); return }
                let kill = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
                var outData = Data(), errData = Data()
                let g = DispatchGroup()
                g.enter(); DispatchQueue.global().async { outData = o.fileHandleForReading.readDataToEndOfFile(); g.leave() }
                g.enter(); DispatchQueue.global().async { errData = er.fileHandleForReading.readDataToEndOfFile(); g.leave() }
                if let d = stdin { try? i.fileHandleForWriting.write(contentsOf: d) }
                try? i.fileHandleForWriting.close()
                g.wait()
                p.waitUntilExit()
                kill.cancel()
                cont.resume(returning: (p.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self)))
            }
        }
    }
}

struct SSHCall {
    var title: String
    var remote: String
    var password: Bool = false
    var sudo: Bool = false
    var stdinKind: String = "—"
}

final class SetupEngine: @unchecked Sendable {
    static let remoteScript = "/usr/local/sbin/waygate-setup"
    let user: String, host: String, gw: String
    let dns: String
    let timer: Int
    private let password: String
    private let script: Data
    private let pubKey: String?
    private(set) var useKey = false
    nonisolated(unsafe) static var defaultPollInterval: TimeInterval = 3
    var passwordlessSudo = false
    var pollInterval: TimeInterval = SetupEngine.defaultPollInterval

    var canRunWithoutPassword: Bool { useKey && passwordlessSudo }
    var sudoPasswordMissing: Bool { !passwordlessSudo && password.isEmpty }
    var sudoCheckCall: SSHCall { SSHCall(title: L.setup.stepCheckSudo, remote: "env LC_ALL=C sudo -S -p '' true", sudo: true, stdinKind: "sudo password") }

    func checkSudoPassword() async -> String? {
        guard !passwordlessSudo, !password.isEmpty else { return nil }
        let r = await run(sudoCheckCall, timeout: 25)
        if r.code == 0 { return nil }
        return Self.failText(L.setup.stepCheckSudoTitle, r)
    }

    static var sudoPasswordNeeded: String { L.setup.errorSudoPasswordNeeded }

    init?(user: String, host: String, gw: String, password: String, timer: Int = 180,
          dns: String = "1.1.1.1 9.9.9.9", script: Data, pubKey: String? = nil) {
        guard Validate.isUser(user), Validate.isClientIP(host), Validate.isClientIP(gw),
              Validate.isDNSList(dns), (30...900).contains(timer) else { return nil }
        let cleanedKey: String?
        if let pubKey {
            let k = pubKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.contains("\n"), k.hasPrefix("ssh-ed25519 ") || k.hasPrefix("ssh-rsa ") || k.hasPrefix("ecdsa-sha2-") else { return nil }
            cleanedKey = k
        } else {
            cleanedKey = nil
        }
        self.user = user; self.host = host; self.gw = gw; self.password = password
        self.timer = timer; self.dns = dns; self.script = script; self.pubKey = cleanedKey
    }

    var scriptHash: String { SHA256.hash(data: script).map { String(format: "%02x", $0) }.joined() }
    private var tool: String { Self.remoteScript }
    private var sudoPrefix: String { passwordlessSudo ? "env LC_ALL=C sudo -n" : "env LC_ALL=C sudo -S -p ''" }
    private func sudo(_ args: String) -> String { "\(sudoPrefix) \(tool) \(args)" }
    private var sudoStdinKind: String { passwordlessSudo ? "—" : "sudo password" }

    var preflightCall: SSHCall { SSHCall(title: L.setup.stepPreflight, remote: "bash -s -- preflight --gw \(gw)", password: true, stdinKind: "setup script (stdin bash)") }
    var installKeyCall: SSHCall { SSHCall(title: L.setup.stepInstallKey, remote: "umask 077; mkdir -p ~/.ssh; k=$(cat); touch ~/.ssh/authorized_keys; grep -qxF \"$k\" ~/.ssh/authorized_keys || printf '%s\\n' \"$k\" >> ~/.ssh/authorized_keys", password: true, stdinKind: "public key") }
    var verifyKeyCall: SSHCall { SSHCall(title: L.setup.stepVerifyKey, remote: "true") }
    var uploadCall: SSHCall { SSHCall(title: L.setup.stepUpload, remote: "umask 077; cat > \"$HOME/.waygate-setup.sh\" && sha256sum \"$HOME/.waygate-setup.sh\" | cut -d' ' -f1", stdinKind: "setup script") }
    var installCall: SSHCall { SSHCall(title: L.setup.stepInstall, remote: "\(sudoPrefix) install -m 755 -o root -g root \"$HOME/.waygate-setup.sh\" \(tool) && sha256sum \(tool) | cut -d' ' -f1", sudo: true, stdinKind: sudoStdinKind) }
    var backupCall: SSHCall { SSHCall(title: L.setup.stepBackup, remote: sudo("backup --gw \(gw)"), sudo: true, stdinKind: sudoStdinKind) }
    var applyCall: SSHCall { SSHCall(title: L.setup.stepApply(timer: timer), remote: sudo("apply --gw \(gw) --dns '\(dns)' --timer \(timer)"), sudo: true, stdinKind: sudoStdinKind) }
    var statusCall: SSHCall { SSHCall(title: L.setup.stepStatus, remote: sudo("status"), sudo: true, stdinKind: sudoStdinKind) }
    var confirmCall: SSHCall { SSHCall(title: L.setup.stepConfirm, remote: sudo("confirm"), sudo: true, stdinKind: sudoStdinKind) }
    var rollbackCall: SSHCall { SSHCall(title: L.setup.stepRollback, remote: sudo("rollback"), sudo: true, stdinKind: sudoStdinKind) }

    var applyStepTitles: [String] {
        [installKeyCall.title, verifyKeyCall.title, uploadCall.title, installCall.title, backupCall.title, applyCall.title,
         L.setup.stepVerifyConnection, confirmCall.title]
    }
    var rollbackStepTitles: [String] { [verifyKeyCall.title, rollbackCall.title, L.setup.stepVerifyRollback] }

    func dryRun(rollback: Bool) -> String {
        let calls: [SSHCall] = rollback ? [verifyKeyCall, rollbackCall] : [preflightCall, installKeyCall, verifyKeyCall, uploadCall, installCall, backupCall, applyCall, statusCall, confirmCall]
        return calls.enumerated().map { i, c in
            let auth = (c.password && !useKey) ? "password via SSH_ASKPASS" : "key"
            return "\(i + 1). \(c.title)\n   ssh \(SSHExec.options(password: c.password).joined(separator: " ")) \(user)@\(host) \(c.remote)\n   auth: \(auth); stdin: \(c.stdinKind)"
        }.joined(separator: "\n")
    }

    private func scrub(_ s: String) -> String {
        password.isEmpty ? s : s.replacingOccurrences(of: password, with: "•••")
    }

    func run(_ c: SSHCall, stdin: Data? = nil, forceKey: Bool = false, timeout: TimeInterval = 40) async -> (code: Int32, out: String, err: String) {
        let pw = c.password && !(useKey || forceKey)
        var env: [String: String] = [:]
        var inData = stdin
        if pw {
            guard let ap = SSHExec.askpassPath else { return (-1, "", L.setup.errorMissingAskpass) }
            env = ["SSH_ASKPASS": ap, "SSH_ASKPASS_REQUIRE": "force", "DG_PW": password]
        }
        if c.sudo && !passwordlessSudo { inData = Data((password + "\n").utf8) }
        let args = SSHExec.options(password: pw) + ["\(user)@\(host)", c.remote]
        let r = await SSHExec.exec(args: args, env: env, stdin: inData, timeout: timeout)
        return (r.code, scrub(r.out), scrub(r.err))
    }

    private static func isKeyRejectedResult(_ r: (code: Int32, out: String, err: String), keyAttempt: Bool) -> Bool {
        guard keyAttempt else { return false }
        let low = (r.err + "\n" + r.out).lowercased()
        let timedOut = r.code == 15 || r.code == 9 || low.contains("timed out") || low.contains("operation timed out")
        if timedOut || low.contains("connection refused") || low.contains("no route") || low.contains("connection closed") {
            return false
        }
        if low.contains("host key verification failed") || low.contains("remote host identification has changed") {
            return false
        }
        return low.contains("permission denied") || r.code == 255
    }

    private static func isSudoPasswordResult(_ r: (code: Int32, out: String, err: String)) -> Bool {
        let low = (r.err + "\n" + r.out).lowercased()
        return low.contains("a password is required")
            || low.contains("incorrect password")
            || low.contains("try again")
            || low.contains("no password was provided")
    }

    static func explain(_ r: (code: Int32, out: String, err: String), keyAttempt: Bool = false, user: String? = nil) -> String {
        let t = (r.err + "\n" + r.out).trimmingCharacters(in: .whitespacesAndNewlines)
        let low = t.lowercased()
        let timedOut = r.code == 15 || r.code == 9 || low.contains("timed out") || low.contains("operation timed out")
        if timedOut || low.contains("connection refused") || low.contains("no route") || low.contains("connection closed") {
            if timedOut && (t.isEmpty || low.contains("timed out") || r.code == 15 || r.code == 9) {
                return L.setup.errorSshTimeout
            }
            return L.setup.errorSshUnreachable(detail: t.split(separator: "\n").last.map(String.init) ?? t)
        }
        if low.contains("host key verification failed") || low.contains("remote host identification has changed") {
            return L.setup.errorHostKeyChanged
        }
        if keyAttempt && (low.contains("permission denied") || r.code == 255) {
            if let user, Validate.isUser(user) {
                return L.setup.errorKeyRejectedUser(user: user)
            }
            return L.setup.errorKeyRejected
        }
        if low.contains("permission denied") { return L.setup.errorSshPermissionDenied }
        if low.contains("is not in the sudoers file") || low.contains("not allowed to execute") || low.contains("may not run sudo") {
            return L.setup.errorSudoNotAllowed
        }
        if low.contains("a password is required") {
            return L.setup.errorSudoPasswordMissing
        }
        if low.contains("incorrect password") || low.contains("try again") || low.contains("no password was provided") {
            return L.setup.errorSudoPasswordWrong
        }
        if low.contains("waygate-setup") && (low.contains("not found") || low.contains("no such file")) {
            return L.setup.errorNotConfiguredByApp
        }
        return t.isEmpty ? L.setup.errorSshExitCode(code: Int(r.code)) : String(t.prefix(600))
    }

    func preflight() async -> Result<PreflightInfo, SetupError> {
        let key = await run(verifyKeyCall, forceKey: true, timeout: 15)
        useKey = key.code == 0
        if !useKey && password.isEmpty {
            return .failure(SetupError(
                message: Self.explain(key, keyAttempt: true, user: user),
                isSudoPasswordProblem: Self.isSudoPasswordResult(key),
                isKeyRejected: Self.isKeyRejectedResult(key, keyAttempt: true)
            ))
        }
        let r = await run(preflightCall, stdin: script, timeout: 40)
        guard r.code == 0 else {
            return .failure(SetupError(
                message: Self.explain(r, keyAttempt: useKey, user: user),
                isSudoPasswordProblem: Self.isSudoPasswordResult(r),
                isKeyRejected: Self.isKeyRejectedResult(r, keyAttempt: useKey)
            ))
        }
        let info = PreflightInfo(parsing: r.out)
        passwordlessSudo = useKey && info.sudoNoPass
        return .success(info)
    }

    private func fail(_ steps: Int, _ title: String, _ r: (code: Int32, out: String, err: String), keyAttempt: Bool = false) -> SetupError {
        SetupError(
            message: Self.failText(title, r, keyAttempt: keyAttempt, user: user),
            isSudoPasswordProblem: Self.isSudoPasswordResult(r),
            isKeyRejected: Self.isKeyRejectedResult(r, keyAttempt: keyAttempt)
        )
    }

    static func failText(_ title: String, _ r: (code: Int32, out: String, err: String), keyAttempt: Bool = false, user: String? = nil) -> String {
        let e = explain(r, keyAttempt: keyAttempt, user: user)
        let raw = (r.err + "\n" + r.out).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.suffix(4).joined(separator: " | ")
        let detail = raw.isEmpty || e.contains(raw) ? "" : L.setup.errorComputerReply(code: Int(r.code), output: String(raw.prefix(400)))
        return "\(title): \(e)\(detail)"
    }

    func apply(progress: @escaping @Sendable (Int, Bool) -> Void) async -> Result<Void, SetupError> {
        if sudoPasswordMissing { return .failure(SetupError(message: Self.sudoPasswordNeeded, isSudoPasswordProblem: true)) }
        var i = 0
        func begin() { progress(i, false) }
        func end() { progress(i, true); i += 1 }

        begin()
        if !useKey {
            guard let pubKey else { return .failure(SetupError(message: L.setup.errorMissingPubKey)) }
            let r = await run(installKeyCall, stdin: Data((pubKey + "\n").utf8), timeout: 40)
            guard r.code == 0 else { return .failure(fail(i, installKeyCall.title, r)) }
        }
        end()
        begin()
        let vk = await run(verifyKeyCall, forceKey: true, timeout: 20)
        guard vk.code == 0 else { return .failure(fail(i, verifyKeyCall.title, vk, keyAttempt: true)) }
        useKey = true
        end()
        begin()
        let up = await run(uploadCall, stdin: script, timeout: 40)
        guard up.code == 0, up.out.trimmingCharacters(in: .whitespacesAndNewlines) == scriptHash else {
            return .failure(up.code == 0 ? SetupError(message: L.setup.errorUploadHashMismatch(title: uploadCall.title)) : fail(i, uploadCall.title, up))
        }
        end()
        begin()
        let ins = await run(installCall, timeout: 40)
        guard ins.code == 0, ins.out.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(scriptHash) else {
            let got = ins.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? ""
            return .failure(ins.code == 0 ? SetupError(message: L.setup.errorInstallHashMismatch(title: installCall.title, expected: String(scriptHash.prefix(16)), got: got.isEmpty ? L.setup.valueEmpty : String(got.prefix(16)) + "…")) : fail(i, installCall.title, ins))
        }
        end()
        begin()
        let bk = await run(backupCall, timeout: 40)
        guard bk.code == 0 else { return .failure(fail(i, backupCall.title, bk)) }
        end()
        begin()
        let ap = await run(applyCall, timeout: 40)
        guard ap.code == 0 else {
            _ = await run(rollbackCall, timeout: 40)
            return .failure(SetupError(message: L.setup.errorApplyFailed(title: applyCall.title, detail: Self.explain(ap)), isSudoPasswordProblem: Self.isSudoPasswordResult(ap)))
        }
        end()
        begin()
        var ok = false
        var lastInfo = PreflightInfo(parsing: "")
        var lastRaw = ""
        var attempts = 15
        while attempts > 0 {
            attempts -= 1
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
            let st = await run(statusCall, timeout: 15)
            if st.code == 0 {
                lastInfo = PreflightInfo(parsing: st.out)
                lastRaw = st.out
                if lastInfo["apply_state"] == "done" && lastInfo["default_via"] == gw { ok = true; break }
                if lastInfo["apply_state"] == "failed" { break }
            } else { lastRaw = Self.explain(st) }
        }
        guard ok else {
            let rb = await run(rollbackCall, timeout: 40)
            return .failure(SetupError(message: Self.confirmFailureMessage(
                info: lastInfo, gw: gw, raw: lastRaw, rollbackOK: rb.code == 0, timer: timer)))
        }
        end()
        begin()
        let cf = await run(confirmCall, timeout: 40)
        guard cf.code == 0 else { return .failure(fail(i, confirmCall.title, cf)) }
        end()
        return .success(())
    }

    func rollback(progress: @escaping @Sendable (Int, Bool) -> Void) async -> Result<Void, SetupError> {
        if sudoPasswordMissing { return .failure(SetupError(message: Self.sudoPasswordNeeded, isSudoPasswordProblem: true)) }
        progress(0, false)
        let vk = await run(verifyKeyCall, forceKey: true, timeout: 20)
        guard vk.code == 0 else { return .failure(fail(0, verifyKeyCall.title, vk, keyAttempt: true)) }
        useKey = true
        progress(0, true); progress(1, false)
        let rb = await run(rollbackCall, timeout: 60)
        guard rb.code == 0 else { return .failure(fail(1, rollbackCall.title, rb)) }
        progress(1, true); progress(2, false)
        try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        let chk = await run(verifyKeyCall, forceKey: true, timeout: 20)
        guard chk.code == 0 else { return .failure(SetupError(message: L.setup.errorRollbackUnreachable(detail: Self.explain(chk, keyAttempt: true, user: user)))) }
        progress(2, true)
        return .success(())
    }

    static func confirmFailureMessage(info: PreflightInfo, gw: String, raw: String, rollbackOK: Bool, timer: Int) -> String {
        let tail = rollbackOK
            ? L.setup.errorRollbackOkTail
            : L.setup.errorRollbackAutoTail(timer: timer)
        let state = info["apply_state"]
        let via = info["default_via"]
        let err = info["apply_error"]
        let reason: String
        if state == "failed" {
            if !err.isEmpty {
                reason = L.setup.errorConfirmProfileApplyDetail(error: err)
            } else {
                reason = L.setup.errorConfirmProfileApply
            }
        } else if state == "done", !via.isEmpty, via != gw {
            reason = L.setup.errorConfirmRouteWrong(via: via, gw: gw)
        } else if state == "running" || (state.isEmpty && raw.isEmpty) {
            reason = L.setup.errorConfirmNoConfirmation
        } else if state.isEmpty, !raw.isEmpty {
            reason = raw
        } else {
            var bits = [L.setup.errorConfirmState(state: state.isEmpty ? L.setup.errorConfirmStateNoResponse : state)]
            if !via.isEmpty { bits.append(L.setup.errorConfirmVia(via: via)) }
            if !err.isEmpty { bits.append(err) }
            reason = bits.joined(separator: ", ")
        }
        return L.setup.errorConfirmFailed(reason: reason, tail: tail)
    }

    static func runSelfTests() -> Int32 {
        var failures = 0
        func check(_ n: String, _ c: Bool) {
            if c { fputs("self-test-setup: ok \(n)\n", stderr) } else { failures += 1; fputs("self-test-setup: FAIL \(n)\n", stderr) }
        }
        let sample = """
        hostname=lab2
        os=Ubuntu 24.04.5 LTS
        nm_active=1
        gw_ping=1
        via_gw=0
        backup=0
        profile=11-22|Office|802-11-wireless|wlp4s0|active profile on your network
        profile=33-44|Wired connection 1|802-3-ethernet||wired profile
        profiles_n=2
        """
        let i = PreflightInfo(parsing: sample)
        check("preflight: fields", i.hostname == "lab2" && i.nmActive && !i.alreadyViaGateway && !i.hasBackup)
        check("preflight: profiles", i.profiles.count == 2 && i.profiles[1].name == "Wired connection 1" && i.profiles[1].dev == "")
        check("preflight: no blockers", i.blocker == nil)
        check("preflight: no NetworkManager -> blocker", PreflightInfo(parsing: "nm_active=0\nprofiles_n=0").blocker != nil)
        check("preflight: empty -> blocker", PreflightInfo(parsing: "").blocker != nil)
        check("preflight: Mac unreachable -> blocker", PreflightInfo(parsing: sample.replacingOccurrences(of: "gw_ping=1", with: "gw_ping=0")).blocker != nil)
        let key = "ssh-ed25519 AAAAC3Nza test@mac"
        let d = Data("#!/bin/bash\n".utf8)
        check("engine: valid parameters", SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "p", script: d, pubKey: key) != nil)
        check("engine: bad login/IP/DNS/key rejected",
              SetupEngine(user: "-oX", host: "192.168.1.120", gw: "192.168.1.111", password: "p", script: d, pubKey: key) == nil
              && SetupEngine(user: "bob", host: "8.8.8.8", gw: "192.168.1.111", password: "p", script: d, pubKey: key) == nil
              && SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "p", dns: "1.1.1.1;x", script: d, pubKey: key) == nil
              && SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "p", script: d, pubKey: "ssh-ed25519 A\nssh-rsa B") == nil
              && SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "p", script: d, pubKey: "-----BEGIN PRIVATE KEY-----") == nil)
        let e = SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "S3cret!", script: d, pubKey: key)!
        let plan = e.dryRun(rollback: false)
        check("dry-run: password scrubbed from plan", !plan.contains("S3cret!") && plan.contains("SSH_ASKPASS"))
        check("dry-run: apply includes gateway, DNS, and timer", plan.contains("apply --gw 192.168.1.111 --dns '1.1.1.1 9.9.9.9' --timer 180") && !plan.contains("--hosts-b64"))
        check("dry-run: backup comes before apply", (plan.range(of: " backup")?.lowerBound ?? plan.endIndex) < (plan.range(of: " apply --gw")?.lowerBound ?? plan.startIndex))
        check("explain: ssh/sudo password", explain((255, "", "bob@x: Permission denied (publickey,password).")).contains("Incorrect username or password")
              && explain((1, "", "Sorry, try again.\nsudo: 1 incorrect password attempt")).contains("Incorrect sudo password"))
        check("explain: key rejected", explain((255, "", "Permission denied (publickey,password)."), keyAttempt: true).contains("SSH key rejected"))
        check("explain: key rejected for user",
              explain((255, "", "Permission denied (publickey,password)."), keyAttempt: true, user: "localuser").contains("for localuser"))
        check("explain: timeout", explain((15, "", ""), keyAttempt: true).contains("timed out"))
        let prevId = SSHExec.identityOverride
        let prevDir = SSHExec.sshDirOverride
        SSHExec.identityOverride = nil
        let td = FileManager.default.temporaryDirectory.appendingPathComponent("dg-ids-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: td, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: td.appendingPathComponent("id_ed25519").path, contents: Data("x".utf8))
        FileManager.default.createFile(atPath: td.appendingPathComponent("id_rsa").path, contents: Data("x".utf8))
        SSHExec.sshDirOverride = td.path
        let optsBoth = SSHExec.options(password: false)
        check("keys: tries both id_ed25519 and id_rsa",
              optsBoth.contains("-i") && optsBoth.contains(td.appendingPathComponent("id_ed25519").path) && optsBoth.contains(td.appendingPathComponent("id_rsa").path) && optsBoth.contains("IdentitiesOnly=yes"))
        try? FileManager.default.removeItem(at: td.appendingPathComponent("id_ed25519"))
        let optsRsa = SSHExec.options(password: false)
        check("keys: picks existing id_rsa instead of missing id_ed25519",
              optsRsa.contains(td.appendingPathComponent("id_rsa").path) && !optsRsa.contains(td.appendingPathComponent("id_ed25519").path))
        SSHExec.identityOverride = "/tmp/only-this-key"
        check("keys: test override uses only specified file", SSHExec.options(password: false).contains("/tmp/only-this-key") && !SSHExec.options(password: false).contains(td.appendingPathComponent("id_rsa").path))
        SSHExec.identityOverride = nil
        FileManager.default.createFile(atPath: td.appendingPathComponent("id_ed25519").path, contents: Data("x".utf8))
        FileManager.default.createFile(atPath: td.appendingPathComponent("id_rsa.pub").path, contents: Data("ssh-rsa AAAATEST\n".utf8))
        check("keys: publicKeyFile picks existing id_rsa.pub when id_ed25519.pub is missing",
              SSHExec.publicKeyFile() == td.appendingPathComponent("id_rsa.pub").path)
        SSHExec.identityOverride = prevId
        SSHExec.sshDirOverride = prevDir
        try? FileManager.default.removeItem(at: td)
        check("engine: pubKey=nil allowed (for rollback without .pub)", SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "p", script: d, pubKey: nil) != nil)
        let e2 = SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "", script: d, pubKey: key)!
        e2.useKey = true; e2.passwordlessSudo = true
        let plan2 = e2.dryRun(rollback: false)
        check("dry-run passwordless: sudo -n and key, no sudo -S and no password",
              plan2.contains("sudo -n") && plan2.contains("auth: key") && !plan2.contains("sudo -S") && !plan2.contains("SSH_ASKPASS"))
        check("engine: empty password allowed (key + sudo -n)", e2.canRunWithoutPassword && !e2.sudoPasswordMissing)
        let e3 = SetupEngine(user: "bob", host: "192.168.1.120", gw: "192.168.1.111", password: "", script: d, pubKey: key)!
        e3.useKey = true; e3.passwordlessSudo = false
        check("engine: key present, no passwordless sudo, empty password -> blocked before run", e3.sudoPasswordMissing)
        check("explain: sudo -n without password asks for password, not wrong password",
              explain((1, "", "sudo: a password is required")).contains("none was provided")
              && !explain((1, "", "sudo: a password is required")).contains("Incorrect"))
        let wrong = explain((1, "", "sudo: 1 incorrect password attempt"))
        check("explain: wrong sudo password hints at remote password and keyboard layout",
              wrong.contains("Incorrect sudo password") && wrong.contains("not your Mac password") && wrong.contains("keyboard layout")
              && isSudoPasswordResult((1, "", "sudo: 1 incorrect password attempt"))
              && !isSudoPasswordResult((1, "", "bob is not in the sudoers file.")))
        check("sudo password check: only `env LC_ALL=C sudo -S -p '' true`, read-only", e3.sudoCheckCall.remote == "env LC_ALL=C sudo -S -p '' true" && e3.sudoCheckCall.sudo)
        check("sheet height: fits content up to max", SheetLayout.height(content: 900, max: 600) == 600
              && SheetLayout.height(content: 300, max: 600) == 300 && SheetLayout.height(content: 0, max: 600) == 40)
        check("explain: not in sudoers", explain((1, "", "bob is not in the sudoers file.  This incident will be reported.")).contains("administrator (sudo) privileges"))
        let ft = failText("Installing setup helper", (1, "", "install: cannot create regular file '/usr/local/sbin/x': Read-only file system"))
        check("step error: includes raw device output", ft.contains("Read-only file system") && ft.hasPrefix("Installing setup helper: "))
        check("step error: no duplicate output when empty", failText("Step", (1, "", "")).contains("exited with code 1") && !failText("Step", (1, "", "")).contains("Computer output"))
                check("confirm error: apply_state=failed expands beyond single word failed",
              confirmFailureMessage(info: PreflightInfo(parsing: "apply_state=failed\napply_error=«Wired connection 1»: invalid route\ndefault_via=192.168.1.1\n"),
                                    gw: "192.168.1.111", raw: "", rollbackOK: true, timer: 180)
              .contains("could not modify the network profile")
              && !confirmFailureMessage(info: PreflightInfo(parsing: "apply_state=failed\n"),
                                        gw: "192.168.1.111", raw: "", rollbackOK: true, timer: 180)
              .contains("(failed)"))
        check("confirm error: route bypassing Mac is explained with IPs",
              confirmFailureMessage(info: PreflightInfo(parsing: "apply_state=done\ndefault_via=192.168.1.1\n"),
                                    gw: "192.168.1.111", raw: "", rollbackOK: true, timer: 180)
              .contains("192.168.1.1")
              && confirmFailureMessage(info: PreflightInfo(parsing: "apply_state=done\ndefault_via=192.168.1.1\n"),
                                       gw: "192.168.1.111", raw: "", rollbackOK: true, timer: 180)
              .contains("192.168.1.111"))

        failures += MainActor.assumeIsolated { SetupSession.runRollbackSelfTests() }

        return failures == 0 ? 0 : 1
    }
}
