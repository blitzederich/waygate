import Foundation
import Darwin

enum PublicIP {
    enum Probe: Equatable {
        case address(String)
        case reachable
        case noTools
        case unreachable
        case sshFailed
    }

    static var probeScript: String {
        let urls: [URL?] = [
            Bundle.main.url(forResource: "public-ip-probe", withExtension: "sh"),
        ]
        for u in urls.compactMap({ $0 }) {
            if let s = try? String(contentsOf: u, encoding: .utf8), s.contains("ADDRESS") { return s }
        }
        return ""
    }

    static func parse(_ raw: String) -> String? {
        let line = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? raw
        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, isIP(s) else { return nil }
        return s
    }

    static func parseProbe(_ raw: String) -> Probe {
        let lines = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for line in lines {
            if line.hasPrefix("ADDRESS ") {
                let ip = String(line.dropFirst("ADDRESS ".count)).trimmingCharacters(in: .whitespaces)
                if isIP(ip) { return .address(ip) }
            }
            if line == "REACHABLE" { return .reachable }
            if line == "NO_TOOLS" { return .noTools }
            if line == "UNREACHABLE" { return .unreachable }
        }
        if let ip = parse(raw) { return .address(ip) }
        let low = raw.lowercased()
        if low.contains("permission denied") || low.contains("connection refused")
            || low.contains("no route to host") || low.contains("connection timed out")
            || low.contains("could not resolve") || low.hasPrefix("ssh:") {
            return .sshFailed
        }
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .sshFailed }
        return .unreachable
    }

    static func isIP(_ s: String) -> Bool {
        var v4 = in_addr()
        if s.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 { return true }
        var v6 = in6_addr()
        return s.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1
    }

    static func display(_ p: Probe) -> String {
        switch p {
        case .address(let ip): return ip
        case .reachable: return L.common.internetOnline
        case .noTools: return L.common.cannotCheck
        case .unreachable: return L.common.internetOffline
        case .sshFailed: return L.common.internetOffline
        }
    }

    static func isConnectionFailure(_ p: Probe) -> Bool {
        switch p {
        case .unreachable: return true
        case .address, .reachable, .noTools, .sshFailed: return false
        }
    }

    static func sshArgs(user: String, host: String) -> [String] {
        SSHExec.options(password: false) + ["\(user)@\(host)", "bash -s"]
    }

    static func fetch(user: String, host: String) async -> Probe {
        guard Validate.isUser(user), Validate.isClientIP(host) else { return .sshFailed }
        let script = probeScript
        guard !script.isEmpty else { return .noTools }
        await CommandLimiter.shared.acquire()
        let r = await SSHExec.exec(args: sshArgs(user: user, host: host), env: [:], stdin: Data(script.utf8), timeout: 30)
        await CommandLimiter.shared.release()
        if r.code == 255 { return .sshFailed }
        let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { return parseProbe(r.out) }
        if r.code != 0 { return .sshFailed }
        return parseProbe(r.err)
    }

    static func runSelfTests() -> Int32 {
        var failures = 0
        func fail(_ m: String) { failures += 1; fputs("self-test-public-ip: FAIL \(m)\n", stderr) }
        func ok(_ m: String) { fputs("self-test-public-ip: ok \(m)\n", stderr) }

        if parse("198.51.100.42") == "198.51.100.42" { ok("IPv4") } else { fail("IPv4") }
        if parse("  1.2.3.4\n") == "1.2.3.4" { ok("whitespace and newline") } else { fail("whitespace") }
        if parse("8.8.8.8\nextra") == "8.8.8.8" { ok("takes first line") } else { fail("first line") }
        if parse("2001:4860:4860::8888") == "2001:4860:4860::8888" { ok("IPv6") } else { fail("IPv6") }
        if parse("") == nil && parse("   ") == nil { ok("empty") } else { fail("empty") }
        if parse("<html>104.1.1.1</html>") == nil { ok("HTML rejected") } else { fail("HTML") }
        if parse("999.1.1.1") == nil && parse("1.2.3") == nil && parse("1.2.3.4.5") == nil { ok("invalid IPv4") } else { fail("invalid IPv4") }
        if parse("ssh: connect to host: No route to host") == nil { ok("ssh error rejected") } else { fail("ssh error") }
        if parse("curl: (28) timed out") == nil { ok("curl error rejected") } else { fail("curl error") }

        if parseProbe("ADDRESS 198.51.100.42\n") == .address("198.51.100.42") { ok("probe: ADDRESS") } else { fail("probe: ADDRESS") }
        if parseProbe("REACHABLE") == .reachable { ok("probe: REACHABLE") } else { fail("probe: REACHABLE") }
        if parseProbe("NO_TOOLS") == .noTools { ok("probe: NO_TOOLS") } else { fail("probe: NO_TOOLS") }
        if parseProbe("UNREACHABLE") == .unreachable { ok("probe: UNREACHABLE") } else { fail("probe: UNREACHABLE") }
        if parseProbe("1.2.3.4\n") == .address("1.2.3.4") { ok("probe: legacy bare IP") } else { fail("probe: legacy bare IP") }
        if parseProbe("ssh: connect to host 1.2.3.4: Permission denied") == .sshFailed { ok("probe: ssh") } else { fail("probe: ssh") }
        if parseProbe("") == .sshFailed { ok("probe: empty -> sshFailed") } else { fail("probe: empty") }
        if display(.noTools) == "cannot check" && display(.unreachable) == "offline"
            && display(.sshFailed) == "offline" && display(.reachable) == "online" {
            ok("labels: cannot check != offline, sshFailed == offline")
        } else { fail("labels") }
        if PublicIPView(.sshFailed) == .unreachable && PublicIPView(.reachable) == .reachable
            && PublicIPView(.noTools) == .noTools && PublicIPView(.address("1.1.1.1")) == .value("1.1.1.1") {
            ok("PublicIPView: sshFailed does not turn into online")
        } else { fail("PublicIPView") }
        if !isConnectionFailure(.noTools) && !isConnectionFailure(.reachable) && isConnectionFailure(.unreachable)
            && !isConnectionFailure(.address("1.1.1.1")) { ok("noTools is not a connection failure") } else { fail("connection failure") }

        let args = sshArgs(user: "bob", host: "192.168.1.120")
        if args.last == "bash -s" && !args.contains("-c") && args.contains("-F") && args.contains("/dev/null")
            && args.contains("BatchMode=yes") && args.contains("StrictHostKeyChecking=accept-new") {
            ok("sshArgs: bash -s (script via stdin), -F /dev/null, BatchMode=yes")
        } else { fail("sshArgs: \(args)") }

        if !probeScript.isEmpty {
            let fm = FileManager.default
            let td = fm.temporaryDirectory.appendingPathComponent("dg-pubip-\(UUID().uuidString)")
            try? fm.createDirectory(at: td, withIntermediateDirectories: true)
            let mock = td.appendingPathComponent("mock-ssh.sh")
            let argvLog = td.appendingPathComponent("argv.log")
            let stdinLog = td.appendingPathComponent("stdin.log")
            let modeFile = td.appendingPathComponent("mode")
            let script = """
            #!/bin/bash
            printf '%s\\n' "$*" > '\(argvLog.path)'
            cat > '\(stdinLog.path)'
            m="$(cat '\(modeFile.path)' 2>/dev/null || echo ok)"
            if [ "$m" = "fail255" ]; then echo "Permission denied (publickey)." >&2; exit 255; fi
            echo "ADDRESS 203.0.113.77"
            exit 0
            """
            try? Data(script.utf8).write(to: mock)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mock.path)
            let prevBin = SSHExec.binary
            SSHExec.binary = mock.path
            defer { SSHExec.binary = prevBin; try? fm.removeItem(at: td) }

            let g = DispatchGroup()
            var pOK: Probe = .unreachable
            var p255: Probe = .reachable
            g.enter()
            Task.detached {
                pOK = await fetch(user: "bob", host: "192.168.1.120")
                try? Data("fail255".utf8).write(to: modeFile)
                p255 = await fetch(user: "bob", host: "192.168.1.120")
                g.leave()
            }
            g.wait()
            let gotArgv = (try? String(contentsOf: argvLog, encoding: .utf8)) ?? ""
            let gotStdin = (try? String(contentsOf: stdinLog, encoding: .utf8)) ?? ""
            if pOK == .address("203.0.113.77") && gotArgv.contains("bash -s") && !gotArgv.contains("#!/bin/bash")
                && gotStdin.contains("#!/bin/bash") && gotStdin.contains("ADDRESS") {
                ok("fetch: script passed via stdin to bash -s (not argv)")
            } else { fail("fetch: pOK=\(pOK) argv=\(gotArgv)") }
            if p255 == .sshFailed { ok("fetch: exit 255 -> .sshFailed") } else { fail("fetch 255: \(p255)") }
        }
        return failures == 0 ? 0 : 1
    }
}
