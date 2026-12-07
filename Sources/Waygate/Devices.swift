import Foundation
import Darwin

struct Device: Equatable, Identifiable {
    var ip: String
    var name: String
    var user: String
    var mac: String?
    var viaApp: Bool?
    var enabled: Bool = true
    var egress: EgressPolicy?
    var id: String { ip }
    var hasSSHLogin: Bool { Validate.isUser(user) }
    var sshURL: URL? {
        guard hasSSHLogin, Validate.isClientIP(ip) else { return nil }
        var c = URLComponents()
        c.scheme = "ssh"
        c.user = user
        c.host = ip
        return c.url
    }
}

extension Device: Codable {
    enum CodingKeys: String, CodingKey { case ip, name, user, mac, viaApp, enabled, egress }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ip = try c.decode(String.self, forKey: .ip)
        name = try c.decode(String.self, forKey: .name)
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? ""
        mac = try c.decodeIfPresent(String.self, forKey: .mac)
        viaApp = try c.decodeIfPresent(Bool.self, forKey: .viaApp)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        egress = try? c.decodeIfPresent(EgressPolicy.self, forKey: .egress)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ip, forKey: .ip)
        try c.encode(name, forKey: .name)
        try c.encode(user, forKey: .user)
        try c.encodeIfPresent(mac, forKey: .mac)
        try c.encodeIfPresent(viaApp, forKey: .viaApp)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(egress, forKey: .egress)
    }
}

enum Validate {
    static func isClientIP(_ s: String) -> Bool {
        guard let v = Networks.int(s), Networks.isPrivate(s) else { return false }
        return (1...254).contains(Int(v & 255))
    }


    static func isUser(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 32, let f = s.unicodeScalars.first,
              f != "-" else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || c == "_" || c == "-" || c == "."
        }
    }

    static func isOptionalUser(_ s: String) -> Bool {
        s.isEmpty || isUser(s)
    }

    static func isDNSList(_ s: String) -> Bool {
        let parts = s.split(separator: " ").map(String.init)
        return !parts.isEmpty && parts.count <= 4 && parts.allSatisfy { PublicIP.isIP($0) && !$0.contains(":") }
    }

    static func normalizeMAC(_ s: String) -> String? {
        let p = s.lowercased().split(separator: ":", omittingEmptySubsequences: false)
        guard p.count == 6 else { return nil }
        var out: [String] = []
        for x in p {
            guard (1...2).contains(x.count), x.allSatisfy({ $0.isHexDigit }) else { return nil }
            out.append(x.count == 1 ? "0" + x : String(x))
        }
        return out.joined(separator: ":")
    }
}

struct DeviceStore {
    let file: URL
    let clientsFile: URL
    private(set) var devices: [Device]
    private(set) var recoveredFromBroken = false

    init(directory: URL, ctlDir: URL) {
        file = directory.appendingPathComponent("devices.json")
        clientsFile = ctlDir.appendingPathComponent("clients")
        if let l = Self.load(file) {
            devices = l
        } else {
            devices = []
            if FileManager.default.fileExists(atPath: file.path) {
                let broken = file.appendingPathExtension("broken")
                try? FileManager.default.removeItem(at: broken)
                if (try? FileManager.default.moveItem(at: file, to: broken)) != nil { recoveredFromBroken = true }
            }
        }
    }

    static func load(_ file: URL) -> [Device]? {
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONDecoder().decode([Device].self, from: data) else { return nil }
        var seen = Set<String>()
        return list.filter { Validate.isClientIP($0.ip) && Validate.isOptionalUser($0.user) && seen.insert($0.ip).inserted }
    }

    func contains(_ ip: String) -> Bool { devices.contains { $0.ip == ip } }

    @discardableResult
    mutating func add(_ d: Device) -> Bool {
        guard Validate.isClientIP(d.ip), Validate.isOptionalUser(d.user), !contains(d.ip) else { return false }
        devices.append(d)
        devices.sort { Self.ipKey($0.ip) < Self.ipKey($1.ip) }
        return true
    }

    mutating func remove(ip: String) { devices.removeAll { $0.ip == ip } }

    mutating func update(ip: String, name: String? = nil, user: String? = nil, mac: String? = nil) {
        guard let i = devices.firstIndex(where: { $0.ip == ip }) else { return }
        if let name, !name.isEmpty { devices[i].name = name }
        if let user, Validate.isUser(user) { devices[i].user = user }
        if let mac { devices[i].mac = mac }
    }

    mutating func setViaApp(ip: String, _ v: Bool?) {
        guard let i = devices.firstIndex(where: { $0.ip == ip }) else { return }
        devices[i].viaApp = v
    }

    mutating func setEnabled(ip: String, _ on: Bool) {
        guard let i = devices.firstIndex(where: { $0.ip == ip }) else { return }
        devices[i].enabled = on
    }

    mutating func setEgress(ip: String, _ e: EgressPolicy?) {
        guard let i = devices.firstIndex(where: { $0.ip == ip }) else { return }
        devices[i].egress = e
    }

    static func ipKey(_ ip: String) -> UInt32 { Networks.int(ip) ?? 0 }

    func clientsText(resolve: (EgressPolicy) -> [String] = { _ in [] }, extra: [String] = []) -> String {
        let have = Set(devices.map(\.ip))
        let pending = extra.filter { Validate.isClientIP($0) && !have.contains($0) }
            .sorted { Self.ipKey($0) < Self.ipKey($1) }
        let rows = devices.sorted { Self.ipKey($0.ip) < Self.ipKey($1.ip) }
            .map { d -> String in
                guard d.enabled else { return "\(d.ip) off" }
                guard let e = d.egress else { return d.ip }
                var seen = Set<String>()
                let ifs = resolve(e).filter { $0.range(of: "^[a-z]{2,8}[0-9]{1,4}$", options: .regularExpression) != nil && seen.insert($0).inserted }.prefix(8)
                return ifs.isEmpty ? "\(d.ip) off" : "\(d.ip) allow=\(ifs.joined(separator: ","))"
            } + pending
        return rows.joined(separator: "\n") + (rows.isEmpty ? "" : "\n")
    }

    @discardableResult
    func writeClients(resolve: (EgressPolicy) -> [String], extra: [String] = []) -> Bool {
        do {
            try Data(clientsText(resolve: resolve, extra: extra).utf8).write(to: clientsFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: clientsFile.path)
            return true
        } catch { return false }
    }

    @discardableResult
    func save(resolve: (EgressPolicy) -> [String] = { _ in [] }, extra: [String] = []) -> Bool {
        let fm = FileManager.default
        do {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(devices).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { return false }
        return writeClients(resolve: resolve, extra: extra)
    }
}

struct DiscoveredHost: Equatable, Identifiable {
    var ip: String
    var mac: String
    var name: String?
    var ssh: Bool
    var id: String { ip }
}

enum Discovery {
    static func parseARP(_ text: String, within lans: [LANSubnet]) -> [(ip: String, mac: String)] {
        var out: [(String, String)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let l = line.firstIndex(of: "("), let r = line.firstIndex(of: ")"), l < r else { continue }
            let ip = String(line[line.index(after: l)..<r])
            guard PublicIP.isIP(ip), lans.contains(where: { $0.contains(ip) }) else { continue }
            let rest = line[line.index(after: r)...]
            let words = rest.split(separator: " ").map(String.init)
            guard let at = words.firstIndex(of: "at"), at + 1 < words.count,
                  let mac = Validate.normalizeMAC(words[at + 1]) else { continue }
            if mac == "ff:ff:ff:ff:ff:ff" || mac == "00:00:00:00:00:00" { continue }
            if let b = UInt8(mac.prefix(2), radix: 16), b & 1 == 1 { continue }
            out.append((ip, mac))
        }
        return out
    }

    static func ownAddresses() -> Set<String> { Networks.ownAddresses() }

    static func name(for ip: String, router: String?) async -> String? {
        var servers = [["@224.0.0.251", "-p", "5353"]]
        if let router { servers.append(["@" + router]) }
        for server in servers {
            let r = await Proc.run("/usr/bin/dig", server + ["+short", "+time=1", "+tries=1", "-x", ip], timeout: 2)
            if r.code == 0, let n = cleanName(r.output) { return n }
        }
        return nil
    }

    static func cleanName(_ raw: String) -> String? {
        guard var l = raw.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces),
              !l.isEmpty, !l.hasPrefix(";") else { return nil }
        if l.hasSuffix(".") { l.removeLast() }
        for suf in [".local", ".lan", ".home", ".localdomain"] where l.hasSuffix(suf) { l = String(l.dropLast(suf.count)) }
        guard !l.isEmpty, l.count <= 63,
              l.unicodeScalars.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "-" || $0 == "_" || $0 == "." }) else { return nil }
        return l
    }

    static func sweepTargets(_ s: LANSubnet) -> [String] {
        guard let a = Networks.int(s.address) else { return [] }
        let (lo, hi): (UInt32, UInt32) = s.prefix >= 24 ? (s.net + 1, s.broadcast - 1) : ((a & 0xFFFFFF00) + 1, (a & 0xFFFFFF00) + 254)
        guard lo <= hi else { return [] }
        return (lo...hi).map { Networks.string($0) }
    }

    static func sweep(subnet: LANSubnet, skip: Set<String>) async -> Set<String> {
        let ips = sweepTargets(subnet).filter { !skip.contains($0) }
        var ok = Set<String>()
        var i = 0
        while i < ips.count {
            let chunk = Array(ips[i..<min(i + 16, ips.count)])
            await withTaskGroup(of: String?.self) { g in
                for ip in chunk {
                    g.addTask {
                        let r = await Proc.run("/sbin/ping", ["-c", "1", "-t", "1", ip], timeout: 2)
                        return r.code == 0 ? ip : nil
                    }
                }
                for await ip in g { if let ip { ok.insert(ip) } }
            }
            i += 16
        }
        return ok
    }

    static func sshOpen(_ ip: String) async -> Bool {
        let r = await Proc.run("/usr/bin/nc", ["-z", "-G", "1", ip, "22"], timeout: 2)
        return r.code == 0
    }

    static func candidates(arp: [(ip: String, mac: String)], pinged: Set<String>, own: Set<String>) -> [(ip: String, mac: String)] {
        var macs: [String: String] = [:]
        for e in arp { macs[e.ip] = e.mac }
        let ips = Set(macs.keys).union(pinged).subtracting(own)
        return ips.sorted { DeviceStore.ipKey($0) < DeviceStore.ipKey($1) }.map { ($0, macs[$0] ?? "") }
    }

    static func scan(known: [String: String], net: NetworkSnapshot) async -> [DiscoveredHost] {
        guard let primary = net.primary else { return [] }
        let own = ownAddresses()
        let arpBefore = parseARP((await Proc.run("/usr/sbin/arp", ["-an"], timeout: 5)).output, within: net.lans)
        let already = Set(arpBefore.map(\.ip))
        let pinged = await sweep(subnet: primary, skip: own.union(already))
        let arpAfter = parseARP((await Proc.run("/usr/sbin/arp", ["-an"], timeout: 5)).output, within: net.lans)
        let entries = candidates(arp: arpBefore + arpAfter, pinged: pinged.union(already), own: own)
        var hosts: [DiscoveredHost] = []
        await withTaskGroup(of: DiscoveredHost.self) { g in
            for e in entries {
                g.addTask {
                    async let ssh = sshOpen(e.ip)
                    async let nm = name(for: e.ip, router: net.router)
                    return DiscoveredHost(ip: e.ip, mac: e.mac, name: await nm ?? known[e.ip], ssh: await ssh)
                }
            }
            for await h in g { hosts.append(h) }
        }
        return hosts.sorted { DeviceStore.ipKey($0.ip) < DeviceStore.ipKey($1.ip) }
    }

    static func runSelfTests() -> Int32 {
        var failures = 0
        func check(_ name: String, _ cond: Bool) {
            if cond { fputs("self-test-devices: ok \(name)\n", stderr) } else { failures += 1; fputs("self-test-devices: FAIL \(name)\n", stderr) }
        }
        let arp = """
        ? (192.168.1.1) at 4c:9e:ff:aa:bb:cc on en0 ifscope [ethernet]
        ? (192.168.1.115) at 0:1a:2b:3c:4d:5e on en0 ifscope [ethernet]
        ? (192.168.1.50) at (incomplete) on en0 ifscope [ethernet]
        ? (192.168.1.255) at ff:ff:ff:ff:ff:ff on en0 ifscope [ethernet]
        ? (224.0.0.251) at 1:0:5e:0:0:fb on en0 ifscope permanent [ethernet]
        ? (192.168.1.77) at 1:0:5e:0:0:1 on en0 ifscope [ethernet]
        ? (10.0.0.5) at 0:1:2:3:4:5 on utun3 [ethernet]
        mdns.mcast.net (192.168.1.9) at aa:bb:cc:dd:ee:f on en0 ifscope [ethernet]
        ? (192.168.1.300) at 0:1:2:3:4:5 on en0 [ethernet]
        """
        let lanT = LANSubnet(iface: "en0", address: "192.168.1.111", net: Networks.int("192.168.1.0")!, mask: Networks.int("255.255.255.0")!)
        let r = parseARP(arp, within: [lanT])
        check("ARP: expected entries", r.map { $0.ip } == ["192.168.1.1", "192.168.1.115", "192.168.1.9"])
        check("ARP: MAC without leading zeros normalized", r.first(where: { $0.ip == "192.168.1.115" })?.mac == "00:1a:2b:3c:4d:5e")
        check("ARP: «aa:bb:cc:dd:ee:f» → …:0f", r.last?.mac == "aa:bb:cc:dd:ee:0f")
        check("ARP: incomplete/broadcast/multicast/foreign subnet dropped", !r.contains { ["192.168.1.50", "192.168.1.255", "192.168.1.77", "10.0.0.5", "224.0.0.251"].contains($0.ip) })
        let real = parseARP("? (192.168.1.115) at 02:11:22:33:44:f3 on en0 ifscope [ethernet]\n? (192.168.1.116) at 02:aa:bb:9:cc:dd on en0 ifscope [ethernet]\n", within: [lanT])
        check("ARP: real line and short MAC octet", real.count == 2 && real[0].mac == "02:11:22:33:44:f3" && real[1].mac == "02:aa:bb:09:cc:dd")
        let merged = candidates(arp: r + real, pinged: ["192.168.1.115", "192.168.1.50", "192.168.1.111"], own: ["192.168.1.111"])
        check("discovery: ping keeps host even if ARP is incomplete and has no MAC",
              merged.contains(where: { $0.ip == "192.168.1.50" && $0.mac.isEmpty })
              && merged.contains(where: { $0.ip == "192.168.1.115" && $0.mac == "02:11:22:33:44:f3" })
              && !merged.contains(where: { $0.ip == "192.168.1.111" })
              && !merged.contains(where: { $0.ip == "192.168.1.255" }))
        check("MAC: junk rejected", Validate.normalizeMAC("zz:1:2:3:4:5") == nil && Validate.normalizeMAC("1:2:3") == nil && Validate.normalizeMAC("001:2:3:4:5:6") == nil)

        check("IP: valid (any private subnet)", Validate.isClientIP("192.168.1.115") && Validate.isClientIP("192.168.1.2") && Validate.isClientIP("10.20.7.9") && Validate.isClientIP("172.16.5.5"))
        check("IP: invalid (.0, .255, public, leading zeros, junk)",
              !Validate.isClientIP("192.168.1.0") && !Validate.isClientIP("192.168.1.255") && !Validate.isClientIP("8.8.8.8") && !Validate.isClientIP("172.32.0.9")
              && !Validate.isClientIP("192.168.1.05") && !Validate.isClientIP("192.168.1.5; rm") && !Validate.isClientIP(""))
        let lan24 = LANSubnet(iface: "en0", address: "192.168.1.111", net: Networks.int("192.168.1.0")!, mask: Networks.int("255.255.255.0")!)
        let lan16 = LANSubnet(iface: "en0", address: "10.20.4.5", net: Networks.int("10.20.0.0")!, mask: Networks.int("255.255.0.0")!)
        check("discovery: /24 scans full subnet without .0/.255, /16 scans /24 around Mac",
              sweepTargets(lan24).count == 254 && sweepTargets(lan24).first == "192.168.1.1" && sweepTargets(lan24).last == "192.168.1.254"
              && sweepTargets(lan16).count == 254 && sweepTargets(lan16).first == "10.20.4.1" && sweepTargets(lan16).last == "10.20.4.254")
        check("login: valid", Validate.isUser("alice") && Validate.isUser("a.b-c_1"))
        check("login: invalid (-o, space, quote, ;, $, empty)",
              !Validate.isUser("-oProxyCommand=x") && !Validate.isUser("a b") && !Validate.isUser("a'b") && !Validate.isUser("a;b") && !Validate.isUser("$x") && !Validate.isUser(""))
        check("DNS list", Validate.isDNSList("1.1.1.1 9.9.9.9") && !Validate.isDNSList("1.1.1.1; reboot") && !Validate.isDNSList("") && !Validate.isDNSList("::1"))
        check("mDNS name: .local and trailing dot stripped", cleanName("laptop2.local.\n") == "laptop2" && cleanName(";; connection timed out") == nil && cleanName("") == nil && cleanName("a b") == nil)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dg-devtest-\(getpid())")
        let ctl = tmp.appendingPathComponent("ctl")
        try? FileManager.default.createDirectory(at: ctl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var s = DeviceStore(directory: tmp, ctlDir: ctl)
        check("store: first launch is empty (no hardcoded devices)", s.devices.isEmpty)
        check("store: first add", s.add(Device(ip: "192.168.1.115", name: "First", user: "alice", mac: nil)))
        check("store: second add", s.add(Device(ip: "192.168.1.120", name: "Second", user: "bob", mac: "aa:bb:cc:dd:ee:ff")))
        check("store: duplicate/foreign subnet/bad login rejected",
              !s.add(Device(ip: "192.168.1.120", name: "x", user: "bob", mac: nil)) && !s.add(Device(ip: "8.8.8.8", name: "x", user: "bob", mac: nil))
              && !s.add(Device(ip: "192.168.1.121", name: "x", user: "-oFoo", mac: nil)))
        check("store: device without SSH login (iPhone/PS5) is added and persists",
              s.add(Device(ip: "192.168.1.146", name: "iPhone", user: "", mac: "11:22:33:44:55:66")))
        check("store: save", s.save())
        let s2 = DeviceStore(directory: tmp, ctlDir: ctl)
        check("store: reload yields same devices", s2.devices == s.devices && s2.devices.count == 3 && !s2.devices.last!.hasSSHLogin)
        check("sshURL: built for SSH devices and nil for manual without login",
              Device(ip: "192.168.1.115", name: "a", user: "alice", mac: nil).sshURL?.absoluteString == "ssh://alice@192.168.1.115"
              && Device(ip: "192.168.1.146", name: "iPhone", user: "", mac: nil).sshURL == nil
              && Device(ip: "8.8.8.8", name: "bad", user: "alice", mac: nil).sshURL == nil)
        s.remove(ip: "192.168.1.146")
        _ = s.save()
        let clients = (try? String(contentsOf: ctl.appendingPathComponent("clients"), encoding: .utf8)) ?? ""
        check("clients: strict IP per line, ascending", clients == "192.168.1.115\n192.168.1.120\n")
        s.setEnabled(ip: "192.168.1.120", false)
        check("store: disabled written as IP off, others without suffix", s.save() && (try? String(contentsOf: ctl.appendingPathComponent("clients"), encoding: .utf8)) == "192.168.1.115\n192.168.1.120 off\n")
        let sOff = DeviceStore(directory: tmp, ctlDir: ctl)
        check("store: enabled=false persists across reload", sOff.devices.first(where: { $0.ip == "192.168.1.120" })?.enabled == false && sOff.devices.first(where: { $0.ip == "192.168.1.115" })?.enabled == true)
        s.setEnabled(ip: "192.168.1.120", true)
        _ = s.save()
        try? Data(#"[{"ip":"192.168.1.115","name":"Legacy","user":"alice"}]"#.utf8).write(to: tmp.appendingPathComponent("devices.json"))
        check("store: legacy JSON without enabled/egress defaults to enabled and follow-Mac",
              DeviceStore(directory: tmp, ctlDir: ctl).devices.count == 1 && DeviceStore(directory: tmp, ctlDir: ctl).devices[0].enabled && DeviceStore(directory: tmp, ctlDir: ctl).devices[0].egress == nil)
        s = DeviceStore(directory: tmp, ctlDir: ctl)
        _ = s.add(Device(ip: "192.168.1.120", name: "Second", user: "bob", mac: "aa:bb:cc:dd:ee:ff"))
        _ = s.save()
        let json = (try? String(contentsOf: tmp.appendingPathComponent("devices.json"), encoding: .utf8)) ?? ""
        check("devices.json has no secrets (no password/key/token)", !json.lowercased().contains("pass") && !json.lowercased().contains("token") && !json.contains("PRIVATE"))
        let perm = (try? FileManager.default.attributesOfItem(atPath: tmp.appendingPathComponent("devices.json").path)[.posixPermissions] as? Int) ?? 0
        check("devices.json: mode 0600", perm == 0o600)
        s.remove(ip: "192.168.1.115")
        check("store: remove -> clients excludes removed", s.save() && (try? String(contentsOf: ctl.appendingPathComponent("clients"), encoding: .utf8)) == "192.168.1.120\n")
        s.remove(ip: "192.168.1.120")
        check("store: empty list -> empty clients", s.save() && (try? String(contentsOf: ctl.appendingPathComponent("clients"), encoding: .utf8)) == "")
        s = DeviceStore(directory: tmp, ctlDir: ctl)
        _ = s.add(Device(ip: "192.168.1.115", name: "a", user: "alice"))
        let pending = s.clientsText(extra: ["192.168.1.189", "192.168.1.115", "nope"])
        check("clients: temporary setup IP written to root file before devices.json",
              pending == "192.168.1.115\n192.168.1.189\n")
        try? Data("{ broken json".utf8).write(to: tmp.appendingPathComponent("devices.json"))
        let brokenStore = DeviceStore(directory: tmp, ctlDir: ctl)
        check("store: broken devices.json -> empty list, backup saved alongside", brokenStore.devices.isEmpty && brokenStore.recoveredFromBroken
              && (try? String(contentsOf: tmp.appendingPathComponent("devices.json.broken"), encoding: .utf8)) == "{ broken json")
        try? Data(#"[{"ip":"8.8.4.4","name":"x","user":"u"},{"ip":"192.168.1.9","name":"ok","user":"u"},{"ip":"192.168.1.9","name":"dup","user":"u"},{"ip":"192.168.1.8","name":"bad","user":"-x"}]"#.utf8).write(to: tmp.appendingPathComponent("devices.json"))
        check("store: invalid/duplicate entries filtered out", DeviceStore(directory: tmp, ctlDir: ctl).devices.map { $0.ip } == ["192.168.1.9"])
        let pol = EgressPolicy(allowed: [AllowedNet(key: "svc:Ethernet", name: "Ethernet", kind: .physical), AllowedNet(key: "vpn:Work", name: "Work", kind: .vpn)])
        let tmp2 = tmp.appendingPathComponent("egress"); try? FileManager.default.createDirectory(at: tmp2, withIntermediateDirectories: true)
        var sv = DeviceStore(directory: tmp2, ctlDir: ctl)
        _ = sv.add(Device(ip: "192.168.1.130", name: "A", user: "u", mac: nil))
        _ = sv.add(Device(ip: "192.168.1.131", name: "B", user: "u", mac: nil))
        _ = sv.add(Device(ip: "192.168.1.132", name: "C", user: "u", mac: nil))
        _ = sv.add(Device(ip: "192.168.1.133", name: "D", user: "u", mac: nil))
        sv.setEgress(ip: "192.168.1.130", pol)
        sv.setEgress(ip: "192.168.1.131", EgressPolicy(allowed: [AllowedNet(key: "svc:Gone", name: "Gone", kind: .physical)]))
        sv.setEnabled(ip: "192.168.1.132", false)
        sv.setEgress(ip: "192.168.1.132", pol)
        let txt = sv.clientsText(resolve: { $0.allows("svc:Ethernet") ? ["en1", "utun4", "en1"] : [] })
        check("clients: allow=networks ordered deduplicated, none live -> off, disabled -> off, default -> IP",
              txt == "192.168.1.130 allow=en1,utun4\n192.168.1.131 off\n192.168.1.132 off\n192.168.1.133\n")
        check("clients: junk interface name never written to root file", sv.clientsText(resolve: { _ in ["en1; rm -rf /", "$(id)"] }).contains("192.168.1.130 off")
              && !sv.clientsText(resolve: { _ in ["en1; rm"] }).contains("rm"))
        check("clients: at most 8 interfaces", sv.clientsText(resolve: { _ in (0..<12).map { "en\($0)" } }).split(separator: "\n")[0].split(separator: ",").count == 8)
        _ = sv.save(resolve: { _ in ["en1"] })
        let re = DeviceStore(directory: tmp2, ctlDir: ctl)
        check("devices.json: network selection persists across reload, including missing on Mac", re.devices.first { $0.ip == "192.168.1.130" }?.egress == pol && re.devices.first { $0.ip == "192.168.1.131" }?.egress?.allowed.first?.key == "svc:Gone"
              && re.devices.first { $0.ip == "192.168.1.133" }?.egress == nil)
        try? Data(#"[{"ip":"192.168.1.140","name":"Legacy","user":"u","egress":{"key":"if:en0","title":"x","kind":"physical"}}]"#.utf8).write(to: tmp2.appendingPathComponent("devices.json"))
        check("devices.json: legacy single-network format falls back to follow-Mac", DeviceStore(directory: tmp2, ctlDir: ctl).devices.count == 1 && DeviceStore(directory: tmp2, ctlDir: ctl).devices[0].egress == nil)
        check("verifyEgress: old interface does not satisfy new policy",
              !DevicesModel.allowMatchesPolicy("utun5", allowedIfs: ["en0"], macEgress: "utun5")
              && DevicesModel.allowMatchesPolicy("en0", allowedIfs: ["en0"], macEgress: "utun5")
              && DevicesModel.allowMatchesPolicy("follow", allowedIfs: ["utun5", "utun4"], macEgress: "utun5")
              && !DevicesModel.allowMatchesPolicy("follow", allowedIfs: ["en0"], macEgress: "utun5")
              && !DevicesModel.allowMatchesPolicy("none", allowedIfs: ["en0"], macEgress: "en0")
              && !DevicesModel.allowMatchesPolicy(nil, allowedIfs: ["en0"], macEgress: "en0"))
        check("ipKey: full IPv4 sort (not just last octet)",
              DeviceStore.ipKey("10.0.1.20") < DeviceStore.ipKey("10.0.2.5")
              && DeviceStore.ipKey("10.0.2.5") < DeviceStore.ipKey("192.168.1.1"))
        do {
            let g = DispatchGroup()
            var rc: Int32 = 0
            let t0 = Date()
            g.enter()
            Task.detached {
                rc = await Proc.run("/bin/bash", ["-c", "sleep 30 & wait"], timeout: 0.3).code
                g.leave()
            }
            g.wait()
            let dt = Date().timeIntervalSince(t0)
            check("Proc.run: timeout kills entire process group (including child holding stdout)", rc != 0 && dt < 2.5)
        }
        failures += Networks.runSelfTests()
        failures += LoginCandidates.runSelfTests()
        return failures == 0 ? 0 : 1
    }
}
