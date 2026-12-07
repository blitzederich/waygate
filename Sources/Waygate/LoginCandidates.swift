import Foundation

struct KnownUser: Codable, Equatable {
    var ip: String
    var user: String
    var mac: String?
    var name: String?
}

struct KnownUsers {
    let file: URL
    private(set) var entries: [KnownUser]

    init(directory: URL) {
        file = directory.appendingPathComponent("known-users.json")
        entries = Self.load(file)
    }

    static func load(_ file: URL) -> [KnownUser] {
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONDecoder().decode([KnownUser].self, from: data) else { return [] }
        return list.filter { Validate.isClientIP($0.ip) && Validate.isUser($0.user) }
    }

    @discardableResult
    mutating func remember(ip: String, user: String, mac: String?, name: String?) -> Bool {
        guard Validate.isClientIP(ip), Validate.isUser(user) else { return false }
        let mac = mac.flatMap { Validate.normalizeMAC($0) } ?? mac
        if let i = entries.firstIndex(where: { $0.ip == ip }) {
            entries[i].user = user
            if let mac { entries[i].mac = mac }
            if let name, !name.isEmpty { entries[i].name = name }
        } else if let mac, let i = entries.firstIndex(where: { $0.mac == mac }) {
            entries[i].ip = ip
            entries[i].user = user
            if let name, !name.isEmpty { entries[i].name = name }
        } else {
            entries.append(KnownUser(ip: ip, user: user, mac: mac, name: name))
        }
        return save()
    }

    func user(ip: String, mac: String?) -> String? {
        if let e = entries.first(where: { $0.ip == ip }) { return e.user }
        if let mac, let n = Validate.normalizeMAC(mac) ?? Optional(mac),
           let e = entries.first(where: { $0.mac == n }) { return e.user }
        return nil
    }

    func name(ip: String, mac: String?) -> String? {
        if let e = entries.first(where: { $0.ip == ip }), let n = e.name, !n.isEmpty { return n }
        if let mac, let n = Validate.normalizeMAC(mac) ?? Optional(mac),
           let e = entries.first(where: { $0.mac == n }), let name = e.name, !name.isEmpty { return name }
        return nil
    }

    @discardableResult
    func save() -> Bool {
        do {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(entries).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }
}

enum LoginCandidates {
    nonisolated(unsafe) static var localUserOverride: String?
    nonisolated(unsafe) static var sshGProvider: ((String, String) -> String)?
    nonisolated(unsafe) static var configTextOverride: String?

    static var localUser: String { localUserOverride ?? NSUserName() }

    static func parseSSHG(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            guard s.lowercased().hasPrefix("user ") else { continue }
            let u = String(s.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if Validate.isUser(u) { return u }
        }
        return nil
    }

    static func parseConfigUser(config: String, hosts: [String]) -> String? {
        let wanted = Set(hosts.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return nil }
        var current: [String] = []
        var user: String?
        var found: String?
        func flush() {
            if current.contains(where: { wanted.contains($0) }), let u = user, Validate.isUser(u) { found = u }
        }
        for raw in config.split(whereSeparator: \.isNewline) {
            var line = String(raw)
            if let h = line.firstIndex(of: "#") { line = String(line[..<h]) }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            let parts = t.split(whereSeparator: { $0.isWhitespace || $0 == "=" }).map(String.init)
            guard let cmd = parts.first?.lowercased(), parts.count >= 2 else { continue }
            if cmd == "host" {
                flush()
                current = Array(parts.dropFirst())
                user = nil
            } else if cmd == "user" {
                user = parts[1]
            }
        }
        flush()
        return found
    }

    static func runSSHG(host: String, configFile: String) -> String {
        if let p = sshGProvider { return p(host, configFile) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-G", "-F", configFile, host]
        let o = Pipe()
        p.standardOutput = o
        p.standardError = Pipe()
        do { try p.run() } catch { return "" }
        let data = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    static func userFromSSHConfig(hosts: [String], configText: String? = nil, configFile: String? = nil) -> String? {
        let file = configFile ?? (NSHomeDirectory() + "/.ssh/config")
        let text = configText ?? configTextOverride ?? ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "")
        if let u = parseConfigUser(config: text, hosts: hosts) { return u }
        let local = localUser
        for host in hosts where !host.isEmpty && !host.contains(" ") {
            let configured = parseSSHG(runSSHG(host: host, configFile: file))
            let fallback = parseSSHG(runSSHG(host: host, configFile: "/dev/null"))
            guard let configured else { continue }
            if configured == local && (fallback == nil || fallback == configured) { continue }
            return configured
        }
        return nil
    }

    static func resolve(ip: String, mac: String?, hostname: String?, managed: [Device], known: KnownUsers) -> [String] {
        var out: [String] = []
        func add(_ u: String?) {
            guard let u, Validate.isUser(u), !out.contains(u) else { return }
            out.append(u)
        }
        if let d = managed.first(where: { $0.ip == ip }) { add(d.user) }
        if let mac, let n = Validate.normalizeMAC(mac) ?? Optional(mac),
           let d = managed.first(where: { $0.mac == n }) { add(d.user) }
        var hosts = [ip]
        if let hostname, !hostname.isEmpty, hostname != ip { hosts.append(hostname) }
        add(userFromSSHConfig(hosts: hosts))
        add(known.user(ip: ip, mac: mac))
        return out
    }

    static func runSelfTests() -> Int {
        var failures = 0
        func check(_ name: String, _ cond: Bool) {
            if cond { fputs("self-test-devices: ok \(name)\n", stderr) }
            else { failures += 1; fputs("self-test-devices: FAIL \(name)\n", stderr) }
        }
        let prevLocal = localUserOverride
        let prevG = sshGProvider
        let prevCfg = configTextOverride
        defer { localUserOverride = prevLocal; sshGProvider = prevG; configTextOverride = prevCfg }

        check("ssh -G: parse user", parseSSHG("user alice\nhostname 192.168.1.115\nport 22\n") == "alice")
        check("ssh -G: no user -> nil", parseSSHG("hostname 192.168.1.115\n") == nil)
        check("ssh -G: bad login rejected", parseSSHG("user -oProxy\n") == nil)

        let cfg = """
        Host 192.168.1.115
          HostName 192.168.1.115
          User alice
        Host lab-laptop
          User other
        Host 192.168.1.200
          HostName 192.168.1.200
        """
        check("ssh config: User for IP", parseConfigUser(config: cfg, hosts: ["192.168.1.115"]) == "alice")
        check("ssh config: User by hostname", parseConfigUser(config: cfg, hosts: ["lab-laptop"]) == "other")
        check("ssh config: no User -> nil", parseConfigUser(config: cfg, hosts: ["192.168.1.200"]) == nil)
        check("ssh config: unrelated Host ignored", parseConfigUser(config: cfg, hosts: ["192.168.1.150"]) == nil)

        localUserOverride = "localuser"
        sshGProvider = { host, file in
            if file == "/dev/null" { return "user localuser\nhostname \(host)\n" }
            if host == "192.168.1.115" { return "user alice\nhostname 192.168.1.115\n" }
            return "user localuser\nhostname \(host)\n"
        }
        configTextOverride = cfg
        check("ssh -G: explicit User alice, not localuser",
              userFromSSHConfig(hosts: ["192.168.1.115"]) == "alice")
        configTextOverride = ""
        check("ssh -G: no explicit User in config, -G reports alice",
              userFromSSHConfig(hosts: ["192.168.1.115"], configText: "") == "alice")
        sshGProvider = { _, file in "user localuser\nhostname x\n" }
        check("never use Mac username just because it is ssh default",
              userFromSSHConfig(hosts: ["192.168.1.200"], configText: "") == nil)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dg-known-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var known = KnownUsers(directory: tmp)
        check("known-users: empty on first launch (no hardcoded devices)", known.entries.isEmpty && known.user(ip: "192.168.1.115", mac: nil) == nil)
        known.remember(ip: "192.168.1.115", user: "alice", mac: nil, name: "lab")
        check("known-users: remember and find by IP and MAC",
              known.remember(ip: "192.168.1.120", user: "bob", mac: "aa:bb:cc:dd:ee:ff", name: "lab")
              && known.user(ip: "192.168.1.120", mac: nil) == "bob"
              && known.user(ip: "192.168.1.199", mac: "aa:bb:cc:dd:ee:ff") == "bob")
        check("known-users: login remembered after removal from managed",
              known.user(ip: "192.168.1.115", mac: nil) == "alice")
        let json = (try? String(contentsOf: known.file, encoding: .utf8)) ?? ""
        check("known-users.json contains no secrets", !json.lowercased().contains("pass") && !json.lowercased().contains("token") && !json.contains("PRIVATE"))

        let managed = [Device(ip: "192.168.1.130", name: "box", user: "carol", mac: "11:22:33:44:55:66")]
        sshGProvider = { _, _ in "user localuser\n" }
        configTextOverride = ""
        check("resolve: from managed, not Mac login",
              resolve(ip: "192.168.1.130", mac: "11:22:33:44:55:66", hostname: nil, managed: managed, known: known) == ["carol"])
        check("resolve: from known-users if device no longer in list",
              resolve(ip: "192.168.1.115", mac: nil, hostname: "lab-laptop", managed: [], known: known) == ["alice"])
        check("resolve: never fall back to Mac login",
              !resolve(ip: "192.168.1.200", mac: nil, hostname: nil, managed: [], known: known).contains("localuser")
              && resolve(ip: "192.168.1.200", mac: nil, hostname: nil, managed: [], known: known).isEmpty)
        sshGProvider = { host, file in
            if file == "/dev/null" { return "user localuser\n" }
            if host == "192.168.1.115" || host == "lab-laptop" { return "user alice\n" }
            return "user localuser\n"
        }
        configTextOverride = "Host 192.168.1.115\n  User alice\n"
        let both = resolve(ip: "192.168.1.115", mac: nil, hostname: "lab-laptop", managed: [], known: known)
        check("resolve: ssh config and memory yield alice once", both == ["alice"])
        return failures
    }
}
