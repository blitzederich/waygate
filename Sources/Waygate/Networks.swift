import Foundation
import Darwin

struct LANSubnet: Equatable {
    let iface: String
    let address: String
    let net: UInt32
    let mask: UInt32

    var prefix: Int { mask.nonzeroBitCount }
    var cidr: String { "\(Networks.string(net))/\(prefix)" }
    var broadcast: UInt32 { net | ~mask }

    func contains(_ ip: String) -> Bool {
        guard let v = Networks.int(ip) else { return false }
        return (v & mask) == net && v != net && v != broadcast
    }
}

enum NetKind: String, Codable {
    case physical
    case vpn
    case tunnel
}

struct MacNetwork: Identifiable, Equatable {
    var id: String
    var iface: String
    var name: String
    var ssid: String?
    var kind: NetKind
    var up: Bool
    var ip: String?
    var gateway: String?
    var carriesMac: Bool
    var hasDefault: Bool
    var routes: [String] = []
    var isLAN: Bool = false
    var program: String? = nil

    var isTunnel: Bool { kind != .physical }
    var usable: Bool { up && !iface.isEmpty && (isTunnel || gateway != nil) }
    var title: String {
        if let ssid { return "\(name) — «\(ssid)»" }
        if let program, program != name { return "\(name) — \(program)" }
        return name
    }

    var statusLine: String {
        var p: [String] = []
        if !iface.isEmpty { p.append(iface) }
        p.append(up ? L.network.stateConnected : L.network.stateDisconnected)
        if up, let ip { p.append(ip) }
        return p.joined(separator: " · ")
    }

    var facts: [String] {
        var f: [String] = []
        if carriesMac { f.append(L.network.routeDefaultRoute) }
        if isLAN { f.append(L.network.routeManagedDevices) }
        if up, !isTunnel, gateway == nil { f.append(L.network.routeNoDefaultGateway) }
        if up, isTunnel, !hasDefault, !routes.isEmpty {
            let shown = routes.prefix(2).joined(separator: ", ")
            f.append(L.network.routeNonDefaultRoutes(count: routes.count, routes: shown + (routes.count > 2 ? "…" : "")))
            if routes.allSatisfy({ Networks.routeIsPrivate($0) }) { f.append(L.network.routePrivateOnly) }
        }
        return f
    }
}

struct AllowedNet: Codable, Equatable {
    var key: String
    var name: String
    var kind: NetKind
}

struct EgressPolicy: Codable, Equatable {
    var allowed: [AllowedNet]
    func allows(_ key: String) -> Bool { allowed.contains { $0.key == key } }
}

struct NetworkSnapshot: Equatable {
    var lans: [LANSubnet] = []
    var primary: LANSubnet?
    var router: String?
    var networks: [MacNetwork] = []
    var macEgressIface: String?
    var loaded = false

    var macEgressIsTunnel: Bool { macEgressIface.map(Networks.isTunnel) ?? false }
    var macEgress: MacNetwork? { networks.first { $0.carriesMac } }
    func network(key: String) -> MacNetwork? { networks.first { $0.id == key } }
    func lan(containing ip: String) -> LANSubnet? { lans.first { $0.contains(ip) } }

    func resolvedInterfaces(_ p: EgressPolicy) -> [String] {
        var out: [String] = []
        for n in networks where p.allows(n.id) && n.usable && !out.contains(n.iface) { out.append(n.iface) }
        return out
    }

    func missing(_ p: EgressPolicy) -> [AllowedNet] { p.allowed.filter { network(key: $0.key) == nil } }

    func bypassesVPN(_ p: EgressPolicy) -> Bool {
        macEgressIsTunnel && networks.contains { !$0.isTunnel && $0.up && p.allows($0.id) }
    }

    func initialPolicy() -> EgressPolicy {
        let sel = networks.filter { $0.up && ($0.carriesMac || $0.isTunnel) }
        return EgressPolicy(allowed: sel.map { AllowedNet(key: $0.id, name: $0.title, kind: $0.kind) })
    }
}

struct ServiceEntry: Equatable { var name: String; var port: String; var device: String }
struct VPNService: Equatable { var uuid: String; var name: String; var connected: Bool; var provider: String? = nil }

enum Networks {

    static func int(_ ip: String) -> UInt32? {
        let p = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 4 else { return nil }
        var v: UInt32 = 0
        for x in p {
            guard let n = UInt32(x), String(n) == x, n <= 255 else { return nil }
            v = (v << 8) | n
        }
        return v
    }
    static func string(_ v: UInt32) -> String { "\(v >> 24).\((v >> 16) & 255).\((v >> 8) & 255).\(v & 255)" }

    static func isPrivate(_ ip: String) -> Bool {
        guard let v = int(ip) else { return false }
        let a = v >> 24, b = (v >> 16) & 255
        return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
    }

    static func routeIsPrivate(_ dest: String) -> Bool {
        guard dest != "default" else { return false }
        var parts = dest.split(separator: "/").first.map { $0.split(separator: ".").map(String.init) } ?? []
        guard !parts.isEmpty, parts.count <= 4 else { return false }
        while parts.count < 4 { parts.append("0") }
        return isPrivate(parts.joined(separator: "."))
    }

    static func isTunnel(_ name: String) -> Bool {
        ["utun", "ipsec", "ppp", "tun", "tap", "wg"].contains { name.hasPrefix($0) }
    }

    static func isDefaultRoute(_ dest: String) -> Bool {
        ["default", "0/1", "128.0/1", "0.0.0.0/0", "0.0.0.0/1", "128.0.0.0/1"].contains(dest)
    }

    struct Iface: Equatable { var name: String; var ip: String; var mask: UInt32; var up: Bool }

    static func interfaces() -> [Iface] {
        var res: [Iface] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return res }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let c = p {
            defer { p = c.pointee.ifa_next }
            guard let sa = c.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), let nm = c.pointee.ifa_netmask else { continue }
            var sin = sockaddr_in(); memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
            var msk = sockaddr_in(); memcpy(&msk, nm, MemoryLayout<sockaddr_in>.size)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var a = sin.sin_addr
            guard inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let flags = Int32(c.pointee.ifa_flags)
            res.append(Iface(name: String(cString: c.pointee.ifa_name), ip: String(cString: buf),
                             mask: UInt32(bigEndian: msk.sin_addr.s_addr), up: flags & IFF_UP != 0))
        }
        return res
    }

    static func interfaceNames() -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return names }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let c = p {
            defer { p = c.pointee.ifa_next }
            let n = String(cString: c.pointee.ifa_name)
            if seen.insert(n).inserted { names.append(n) }
        }
        return names
    }

    static func lanSubnets(_ list: [Iface]) -> [LANSubnet] {
        var out: [LANSubnet] = []
        for i in list where i.up && i.name != "lo0" && !isTunnel(i.name) && isPrivate(i.ip) {
            guard let a = int(i.ip), (8...30).contains(i.mask.nonzeroBitCount) else { continue }
            let s = LANSubnet(iface: i.name, address: i.ip, net: a & i.mask, mask: i.mask)
            if !out.contains(s) { out.append(s) }
        }
        return out
    }

    static func ownAddresses() -> Set<String> { Set(interfaces().map(\.ip)) }

    static func quickPrimary() -> LANSubnet? {
        let l = lanSubnets(interfaces())
        return l.first { $0.iface == "en0" } ?? l.first
    }

    static func parseRouteGet(_ text: String) -> (iface: String?, gateway: String?) {
        var iface: String?, gw: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("interface:") { iface = t.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces) }
            if t.hasPrefix("gateway:") { gw = t.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces) }
        }
        if let g = gw, int(g) == nil { gw = nil }
        return (iface, gw)
    }

    static func parseServiceOrder(_ text: String) -> [ServiceEntry] {
        var out: [ServiceEntry] = []
        var name: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("(Hardware Port:") {
                defer { name = nil }
                guard let n = name, line.hasSuffix(")"), let r = line.range(of: ", Device:", options: .backwards) else { continue }
                let port = line[line.index(line.startIndex, offsetBy: "(Hardware Port:".count)..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                var dev = line[r.upperBound...].dropLast().trimmingCharacters(in: .whitespaces)
                if dev == "(null)" { dev = "" }
                out.append(ServiceEntry(name: n, port: port, device: dev))
            } else if line.hasPrefix("("), let close = line.firstIndex(of: ")") {
                let idx = line[line.index(after: line.startIndex)..<close]
                if idx == "*" { name = nil } else if Int(idx) != nil {
                    name = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
                } else { name = nil }
            }
        }
        return out
    }

    static func parseNCList(_ text: String) -> [VPNService] {
        var out: [VPNService] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let l = String(line)
            guard let st = ["(Connected)", "(Disconnected)", "(Connecting)", "(Disconnecting)", "(Invalid)"].first(where: { l.contains($0) }),
                  let q1 = l.firstIndex(of: "\""), let q2 = l.lastIndex(of: "\""), q1 < q2 else { continue }
            let rest = l[l.range(of: st)!.upperBound..<q1]
            guard let uuid = rest.split(separator: " ").map(String.init).first(where: { $0.count == 36 && $0.filter { $0 == "-" }.count == 4 }) else { continue }
            let name = String(l[l.index(after: q1)..<q2])
            guard !name.isEmpty else { continue }
            var provider: String?
            let after = String(l[l.index(after: q2)...])
            if let rb = after.lastIndex(of: "]"), let lb = after.lastIndex(of: "["), lb < rb {
                let inside = after[after.index(after: lb)..<rb]
                if let c = inside.firstIndex(of: ":") {
                    let val = String(inside[inside.index(after: c)...]).trimmingCharacters(in: .whitespaces)
                    if val.contains(".") { provider = val }
                }
            }
            if provider == nil, let rb = rest.lastIndex(of: ")"), let lb = rest.lastIndex(of: "("), lb < rb {
                let val = String(rest[rest.index(after: lb)..<rb]).trimmingCharacters(in: .whitespaces)
                if val.contains(".") { provider = val }
            }
            out.append(VPNService(uuid: uuid, name: name, connected: st == "(Connected)", provider: provider))
        }
        return out
    }

    static func parseNCInterface(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("InterfaceName") , let c = t.firstIndex(of: ":") {
                let v = t[t.index(after: c)...].trimmingCharacters(in: .whitespaces)
                if v.range(of: "^[a-z]{2,8}[0-9]{1,4}$", options: .regularExpression) != nil { return v }
            }
        }
        return nil
    }

    private static func cleanSSID(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.lowercased().contains("redacted") || t.hasPrefix("<") || t.count > 64 { return nil }
        return t
    }

    static func parseAirport(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            for p in ["Current Wi-Fi Network:", "Current AirPort Network:"] where line.hasPrefix(p) {
                return cleanSSID(String(line.dropFirst(p.count)))
            }
        }
        return nil
    }

    static func parseIPConfigSummary(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("SSID :") { return cleanSSID(String(t.dropFirst("SSID :".count))) }
        }
        return nil
    }

    static func parseNetstat(_ text: String) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let w = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard w.count >= 4, !["Destination", "Routing", "Internet:"].contains(w[0]) else { continue }
            let ifn = w[3]
            guard ifn.first?.isLetter == true else { continue }
            out[ifn, default: []].append(w[0])
        }
        return out
    }

    struct Inputs {
        var ifaces: [Iface] = []
        var services: [ServiceEntry] = []
        var vpns: [(svc: VPNService, iface: String?)] = []
        var routes: [String: [String]] = [:]
        var gateways: [String: String] = [:]
        var ssids: [String: String] = [:]
        var macEgress: String?
        var primary: LANSubnet?
        var vpnPrograms: [String: String] = [:]
        var tunnelPrograms: [String: TunnelProgram] = [:]
    }

    private static func address(_ ifaces: [Iface], _ name: String) -> String? {
        ifaces.first { $0.name == name && $0.up && !$0.ip.hasPrefix("169.254.") && !$0.ip.hasPrefix("127.") }?.ip
    }

    static func build(_ x: Inputs) -> [MacNetwork] {
        var out: [MacNetwork] = []
        var usedIf = Set<String>()
        var services = x.services
        if services.isEmpty {
            services = x.ifaces.filter { $0.up && !isTunnel($0.name) && $0.name != "lo0" && address(x.ifaces, $0.name) != nil }
                .map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .map { ServiceEntry(name: $0, port: $0, device: $0) }
        }
        for s in services where !s.device.isEmpty && !isTunnel(s.device) && s.device != "lo0" {
            guard usedIf.insert(s.device).inserted else { continue }
            let ip = address(x.ifaces, s.device)
            if ip == nil && (!s.device.hasPrefix("en") || s.name.contains("Bluetooth") || s.name.contains("Thunderbolt Bridge")) { continue }
            let gw = ip == nil ? nil : x.gateways[s.device]
            out.append(MacNetwork(id: "svc:\(s.name)", iface: s.device, name: s.name, ssid: ip == nil ? nil : x.ssids[s.device], kind: .physical,
                                  up: ip != nil, ip: ip, gateway: gw, carriesMac: s.device == x.macEgress, hasDefault: gw != nil,
                                  routes: [], isLAN: x.primary?.iface == s.device))
        }
        var claimed = Set<String>()
        for (svc, ifn) in x.vpns {
            let live = svc.connected ? ifn : nil
            let ip = live.flatMap { address(x.ifaces, $0) }
            let r = live.flatMap { x.routes[$0] } ?? []
            let carries = live != nil && live == x.macEgress
            if let live { claimed.insert(live) }
            let program = x.vpnPrograms[svc.uuid] ?? x.vpnPrograms[svc.name]
            out.append(MacNetwork(id: "vpn:\(svc.name)", iface: live ?? "", name: svc.name, ssid: nil, kind: .vpn,
                                  up: svc.connected && ip != nil, ip: ip, gateway: nil, carriesMac: carries,
                                  hasDefault: carries || r.contains(where: isDefaultRoute), routes: r.filter { !isDefaultRoute($0) },
                                  program: program))
        }
        var seen = Set<String>()
        for i in x.ifaces where i.up && isTunnel(i.name) && !claimed.contains(i.name) && !i.ip.hasPrefix("169.254.") {
            guard seen.insert(i.name).inserted else { continue }
            let r = x.routes[i.name] ?? []
            let carries = i.name == x.macEgress
            guard !r.isEmpty || carries else { continue }
            let prog = x.tunnelPrograms[i.name]
            if prog?.hide == true, !carries { continue }
            let def = carries || r.contains(where: isDefaultRoute)
            let shown = r.filter { !isDefaultRoute($0) }
            let key = tunnelKey(program: (prog?.hide == true ? nil : prog), routes: shown, hasDefault: def)
            let name = (prog?.hide == true || prog?.name == nil) ? unknownTunnelName(i.name) : prog!.name!
            out.append(MacNetwork(id: key, iface: i.name, name: name, ssid: nil, kind: .tunnel, up: true, ip: i.ip,
                                  gateway: nil, carriesMac: carries, hasDefault: def, routes: shown, program: prog?.hide == true ? nil : prog?.name))
        }
        var keys = Set<String>()
        return out.filter { keys.insert($0.id).inserted }
    }

    static func snapshot() async -> NetworkSnapshot {
        await SnapshotGate.shared.run { await takeSnapshot() }
    }

    private static func takeSnapshot() async -> NetworkSnapshot {
        let ifaces = interfaces()
        let lans = lanSubnets(ifaces)
        let tuns = interfaceNames().filter { $0.hasPrefix("utun") }
        let ipv4ByIface: [String: String] = Dictionary(
            ifaces.filter { $0.up && $0.name.hasPrefix("utun") && !$0.ip.hasPrefix("169.254.") }.map { ($0.name, $0.ip) },
            uniquingKeysWith: { first, _ in first }
        )
        let cachedTunnels = TunnelNameCache.cachedProgramsIfComplete(liveIfaces: Set(tuns), ipv4ByIface: ipv4ByIface)
        let needSocketProbe = (cachedTunnels == nil && !ipv4ByIface.isEmpty)

        async let probe = Proc.run("/sbin/route", ["-n", "get", "1.1.1.1"], timeout: 3)
        async let def = Proc.run("/sbin/route", ["-n", "get", "default"], timeout: 3)
        async let so = Proc.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"], timeout: 5)
        async let nc = Proc.run("/usr/sbin/scutil", ["--nc", "list"], timeout: 5)
        let (pr, df, sr, ncl) = await (probe, def, so, nc)
        let macEgress = parseRouteGet(pr.output).iface
        let defIface = parseRouteGet(df.output).iface
        let primary = lans.first { $0.iface == defIface } ?? lans.first { $0.iface == "en0" } ?? lans.first
        let services = parseServiceOrder(sr.output)
        var gateways: [String: String] = [:]
        let physical = Set(ifaces.filter { $0.up && !isTunnel($0.name) && $0.name != "lo0" }.map(\.name))
        var ssids: [String: String] = [:]
        let wifi = Set(services.filter { $0.port == "Wi-Fi" || $0.port == "AirPort" }.map(\.device).filter { physical.contains($0) })
        let vpnList = parseNCList(ncl.output)
        let needRoutes = !ipv4ByIface.isEmpty || ifaces.contains { $0.up && isTunnel($0.name) } || vpnList.contains(where: \.connected)
        var vpnIf: [String: String] = [:]
        var routes: [String: [String]] = [:]
        await withTaskGroup(of: (String, String, String?).self) { g in
            if needRoutes {
                g.addTask {
                    let r = await Proc.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 5)
                    return ("routes", "", r.output)
                }
            }
            for n in physical {
                g.addTask {
                    let r = await Proc.run("/sbin/route", ["-n", "get", "-ifscope", n, "default"], timeout: 3)
                    return ("gw", n, parseRouteGet(r.output).gateway)
                }
            }
            for n in wifi {
                g.addTask {
                    let r = await Proc.run("/usr/sbin/networksetup", ["-getairportnetwork", n], timeout: 4)
                    var s = parseAirport(r.output)
                    if s == nil {
                        let q = await Proc.run("/usr/sbin/ipconfig", ["getsummary", n], timeout: 4)
                        s = parseIPConfigSummary(q.output)
                    }
                    return ("ssid", n, s)
                }
            }
            for v in vpnList where v.connected {
                g.addTask {
                    let r = await Proc.run("/usr/sbin/scutil", ["--nc", "status", v.uuid], timeout: 4)
                    return ("vpn", v.uuid, parseNCInterface(r.output))
                }
            }
            for await (kind, k, v) in g {
                guard let v else { continue }
                switch kind {
                case "routes": routes = parseNetstat(v)
                case "gw": gateways[k] = v
                case "ssid": ssids[k] = v
                default: vpnIf[k] = v
                }
            }
        }

        var vpnPrograms: [String: String] = [:]
        var tunnelPrograms: [String: TunnelProgram]
        if !needSocketProbe, let cached = cachedTunnels {
            tunnelPrograms = cached
            let providers = vpnList.compactMap(\.provider)
            if !providers.isEmpty {
                let catalog = await loadCatalog(helpers: [], bundleIds: providers, knownPaths: [])
                for v in vpnList {
                    if let id = v.provider, let app = resolveFromBundleId(id, catalog: catalog) {
                        vpnPrograms[v.uuid] = app.displayName
                    }
                }
            }
        } else {
            var anv = await Proc.run("/usr/sbin/netstat", ["-anv", "-f", "systm"], timeout: 10).output
            if !anv.contains("com.apple.net.utun_control") {
                anv = await Proc.run("/usr/sbin/netstat", ["-anv"], timeout: 12).output
            }
            var sockets = parseUtunControl(anv)
            if sockets.isEmpty {
                let lx = await Proc.run("/usr/sbin/lsof", ["-nP", "-F", "pcn"], timeout: 20)
                sockets = parseLsof(lx.output)
            }
            let pids = Array(Set(sockets.compactMap(\.pid))).sorted()
            var processes: [Int: ProcessRef] = [:]
            let psAll = await Proc.run("/bin/ps", ["-axo", "pid=,user=,comm="], timeout: 4)
            for p in parsePS(psAll.output) { processes[p.pid] = p }
            if processes.isEmpty, !pids.isEmpty {
                let ps = await Proc.run("/bin/ps", ["-p", pids.map(String.init).joined(separator: ","), "-o", "pid=,user=,comm="], timeout: 4)
                for p in parsePS(ps.output) { processes[p.pid] = p }
            }
            let socketComms = sockets.compactMap(\.pid).compactMap { processes[$0]?.comm }
            let rootComms = processes.values.filter { $0.user == "root" && !isAppleSystem($0.comm) }.map(\.comm)
            let helperNames = (socketComms + rootComms)
                .map { URL(fileURLWithPath: $0).lastPathComponent }
                .filter { !$0.isEmpty && !$0.contains("/") && !isAppleSystem($0) }
            let catalog = await loadCatalog(helpers: helperNames, bundleIds: vpnList.compactMap(\.provider),
                                            knownPaths: processes.values.map(\.comm).filter { $0.hasPrefix("/") })
            for v in vpnList {
                if let id = v.provider, let app = resolveFromBundleId(id, catalog: catalog) {
                    vpnPrograms[v.uuid] = app.displayName
                }
            }
            tunnelPrograms = resolveTunnels(sockets: sockets, processes: processes, tunnels: tuns, catalog: catalog)
            let ipv4Tuns = Set(ipv4ByIface.keys)
            let leftovers = tuns.filter { ipv4Tuns.contains($0) && tunnelPrograms[$0]?.name == nil && tunnelPrograms[$0]?.hide != true }
            if !leftovers.isEmpty {
                let used = Set(sockets.compactMap(\.pid))
                let assigned = Set(tunnelPrograms.values.compactMap(\.bundleId) + tunnelPrograms.values.compactMap(\.name))
                applyLeftoverProgram(&tunnelPrograms, ifaces: leftovers, helper: uniqueLeftoverHelper(processes: Array(processes.values), usedPids: used, assigned: assigned, catalog: catalog))
            }
            TunnelNameCache.apply(liveIfaces: Set(tuns), processes: processes, sockets: sockets, ipv4ByIface: ipv4ByIface, programs: &tunnelPrograms)
        }
        let nets = build(Inputs(ifaces: ifaces, services: services, vpns: vpnList.map { ($0, vpnIf[$0.uuid]) },
                                routes: routes, gateways: gateways, ssids: ssids, macEgress: macEgress, primary: primary,
                                vpnPrograms: vpnPrograms, tunnelPrograms: tunnelPrograms))
        return NetworkSnapshot(lans: lans, primary: primary, router: primary.flatMap { gateways[$0.iface] },
                               networks: nets, macEgressIface: macEgress, loaded: true)
    }

    static func runSelfTests() -> Int {
        var failures = 0
        func check(_ name: String, _ cond: Bool) {
            if cond { fputs("self-test-networks: ok \(name)\n", stderr) } else { failures += 1; fputs("self-test-networks: FAIL \(name)\n", stderr) }
        }
        let lan = LANSubnet(iface: "en0", address: "192.168.1.50", net: int("192.168.1.0")!, mask: int("255.255.255.0")!)
        check("subnet: cidr and containment", lan.cidr == "192.168.1.0/24" && lan.contains("192.168.1.77") && !lan.contains("192.168.1.0")
              && !lan.contains("192.168.1.255") && !lan.contains("192.168.2.5") && !lan.contains("10.0.0.1") && !lan.contains("192.168.1.5; rm"))
        let big = LANSubnet(iface: "en0", address: "10.20.0.5", net: int("10.20.0.0")!, mask: int("255.255.0.0")!)
        check("subnet /16", big.cidr == "10.20.0.0/16" && big.contains("10.20.7.9") && !big.contains("10.21.0.1"))
        check("private addresses", isPrivate("10.1.2.3") && isPrivate("172.16.0.1") && isPrivate("172.31.9.9") && isPrivate("192.168.0.1")
              && !isPrivate("172.32.0.1") && !isPrivate("8.8.8.8") && !isPrivate("100.64.0.1") && !isPrivate("x"))
        check("tunnel interfaces", isTunnel("utun4") && isTunnel("ipsec0") && isTunnel("ppp0") && !isTunnel("en0") && !isTunnel("bridge0"))
        check("routes: private vs non-private", routeIsPrivate("10.20.0/24") && routeIsPrivate("192.168.5/24") && routeIsPrivate("172.20/16")
              && !routeIsPrivate("203.0.113.9/32") && !routeIsPrivate("default") && !routeIsPrivate("0/1"))
        let ifs = [Iface(name: "lo0", ip: "127.0.0.1", mask: 0xff000000, up: true),
                   Iface(name: "en0", ip: "192.168.1.50", mask: 0xffffff00, up: true),
                   Iface(name: "en5", ip: "172.20.10.2", mask: 0xfffffff0, up: true),
                   Iface(name: "en6", ip: "203.0.113.9", mask: 0xffffff00, up: true),
                   Iface(name: "utun4", ip: "10.8.0.2", mask: 0xffffff00, up: true),
                   Iface(name: "utun5", ip: "10.66.0.2", mask: 0xffffffff, up: true),
                   Iface(name: "en7", ip: "192.168.9.1", mask: 0xffffff00, up: false)]
        let lans = lanSubnets(ifs)
        check("LAN subnets: only private non-tunnel live, not /32", lans.map(\.iface) == ["en0", "en5"])
        let rg = parseRouteGet("   route to: default\ndestination: default\n       mask: default\n    gateway: 192.168.1.1\n  interface: en0\n      flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>\n")
        check("route get: interface and gateway", rg.iface == "en0" && rg.gateway == "192.168.1.1")
        check("route get: link# gateway rejected", parseRouteGet("gateway: link#21\n interface: utun5\n").gateway == nil)

        let order = parseServiceOrder("An asterisk (*) denotes that a network service is disabled.\n(1) USB 10/100 LAN\n(Hardware Port: USB 10/100 LAN, Device: en6)\n\n(2) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n\n(3) Thunderbolt Bridge\n(Hardware Port: Thunderbolt Bridge, Device: bridge0)\n\n(*) Old Service\n(Hardware Port: Ethernet, Device: en9)\n\n(4) Office L2TP\n(Hardware Port: L2TP, Device: )\n")
        check("services: order, ports and devices; disabled skipped", order.map(\.name) == ["USB 10/100 LAN", "Wi-Fi", "Thunderbolt Bridge", "Office L2TP"]
              && order[1].device == "en0" && order[1].port == "Wi-Fi" && order[3].device == "")
        let nc = parseNCList("Available network connection services in the current set (*=enabled):\n* (Connected)      11111111-2222-3333-4444-555555555555 VPN (com.example.vpn) \"Office VPN\"   [VPN:com.example.vpn]\n* (Disconnected)   AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE PPP --> L2TP         \"Home L2TP\"  [PPP:L2TP]\n")
        check("scutil --nc list: names and states", nc.map(\.name) == ["Office VPN", "Home L2TP"] && nc[0].connected && !nc[1].connected && nc[0].uuid.count == 36)
        check("scutil --nc list: empty output", parseNCList("Available network connection services in the current set (*=enabled):\n").isEmpty)
        check("scutil --nc status: interface", parseNCInterface("Connected\nExtended Status <dictionary> {\n  IPv4 : <dictionary> {\n    InterfaceName : utun4\n  }\n}\n") == "utun4"
              && parseNCInterface("Disconnected\n") == nil && parseNCInterface("InterfaceName : x; rm\n") == nil)
        check("SSID: networksetup", parseAirport("Current Wi-Fi Network: HomeNet\n") == "HomeNet" && parseAirport("You are not associated with an AirPort network.\n") == nil
              && parseAirport("Current Wi-Fi Network: <redacted>\n") == nil && parseAirport("") == nil)
        check("SSID: ipconfig getsummary", parseIPConfigSummary("<dictionary> {\n  SSID : HomeNet\n  BSSID : aa:bb\n}\n") == "HomeNet" && parseIPConfigSummary("  SSID : <redacted>\n") == nil)
        let ns = parseNetstat("Routing tables\n\nInternet:\nDestination        Gateway            Flags               Netif Expire\n0/1                link#21            UScg                utun5       \ndefault            192.168.1.1        UGScg                 en0       \n10.20.0/24         10.8.0.1           UGSc                utun4       \n203.0.113.9/32     10.8.0.1           UGSc                utun4       \n")
        check("netstat: routes per interface", ns["utun5"] == ["0/1"] && ns["en0"] == ["default"] && ns["utun4"] == ["10.20.0/24", "203.0.113.9/32"])

        let x = Inputs(ifaces: ifs, services: order, vpns: [(nc[0], "utun4"), (nc[1], nil)], routes: ns, gateways: ["en0": "192.168.1.1"],
                       ssids: ["en0": "HomeNet"], macEgress: "utun5", primary: lans.first)
        let nets = build(x)
        check("list: macOS services in order, then VPN, then unowned tunnel; skips unusable",
              nets.map(\.id) == ["svc:USB 10/100 LAN", "svc:Wi-Fi", "vpn:Office VPN", "vpn:Home L2TP", "tun:default"]
              && nets[4].name == "Unknown tunnel utun5" && nets[4].iface == "utun5")
        check("scutil --nc list: provider bundle id, not PPP type",
              nc[0].provider == "com.example.vpn" && nc[1].provider == nil)
        check("VPN service title with provider app",
              build(Inputs(ifaces: ifs, services: order, vpns: [(nc[0], "utun4"), (nc[1], nil)], routes: ns, vpnPrograms: [nc[0].uuid: "Studio VPN"]))[2].title == "Office VPN — Studio VPN")

        let anv = """
            Registered kernel control modules
                   5       29        8   524288   524288 com.apple.net.utun_control
            Active kernel control sockets
            Proto Recv-Q Send-Q  pcb flags Recv-Q Send-Q name:pid
            kctl      80      0          160            0  524288  524288                 :100    00182 00000000 0000000000001009 00008000 00000000      1      0 000000      1      5 com.apple.net.utun_control
            kctl       0      0       279876            0  524288  524288 identityservices:200    00182 00000000 000000000000109c 00008000 00000000      1      0 000000      2      5 com.apple.net.utun_control
            kctl       0      0        10000            0  524288  524288                 :201    00182 00000000 000000000000111c 00008000 00000000      1      0 000000      3      5 com.apple.net.utun_control
            kctl       0      0        10000            0  524288  524288                 :202    00182 00000000 0000000000001125 00008000 00000000      1      0 000000      4      5 com.apple.net.utun_control
            kctl       0      0     23007810    334556714  524288  524288  Studio Client:300    00182 00000000 0000000000777689 00008000 00000000      1      0 000000      5      5 com.apple.net.utun_control
            kctl       0      0  25611532688  19691008137  524288  524288         vpnhelper:400    00182 00000000 0000000000005467 00008000 00000000      1      0 000000      6      5 com.apple.net.utun_control
            kctl       0      0          160            0  524288  524288                         00182 00000000 0000000000005e14 00008000 00000000      1      0 000000      7      5 com.apple.net.utun_control
            kctl       0      0        10000            0  524288  524288              leftover:500    00182 00000000 000000000000654b 00008000 00000000      1      0 000000      8      5 com.apple.net.utun_control
            """
        let socks = parseUtunControl(anv)
        check("netstat -anv: unit, pid, empty name, name with space",
              socks.map(\.unit) == [1, 2, 3, 4, 5, 6, 7, 8]
              && socks[0].pid == 100 && socks[0].procHint == nil
              && socks[1].pid == 200 && socks[1].procHint == "identityservices"
              && socks[4].pid == 300 && socks[4].procHint == "Client"
              && socks[5].pid == 400 && socks[5].procHint == "vpnhelper"
              && socks[6].pid == nil && socks[7].pid == 500)
        let utuns = (0...7).map { "utun\($0)" }
        let umap = mapUtunUnits(units: socks.map(\.unit), tunnels: utuns)
        check("unit->utun: offset computed from lists, unit 5 = utun4, unit 6 = utun5",
              umap[5] == "utun4" && umap[6] == "utun5" && umap[1] == "utun0" && umap[8] == "utun7")
        check("unit->utun: another unique offset (not N-1)",
              mapUtunUnits(units: [4, 5], tunnels: ["utun4", "utun5"])[4] == "utun4"
              && mapUtunUnits(units: [3, 5], tunnels: ["utun1", "utun3"])[3] == "utun1")
        check("unit->utun: ambiguous offsets -> do not guess",
              mapUtunUnits(units: [5, 6], tunnels: utuns).isEmpty)
        let ipv4Only = ["utun4", "utun5"]
        check("unit->utun: IPv4-only tunnels with all units -> ambiguous",
              mapUtunUnits(units: Array(1...8), tunnels: ipv4Only).isEmpty)
        check("unit->utun: full utun0..7 list (including non-IPv4) -> unambiguous offset",
              mapUtunUnits(units: Array(1...8), tunnels: utuns)[5] == "utun4"
              && mapUtunUnits(units: Array(1...8), tunnels: utuns)[6] == "utun5")
        check("unit->utun: partial lsof (missing unit 6) with all utun0..7 still unambiguous",
              mapUtunUnits(units: [1, 2, 3, 4, 5, 7, 8], tunnels: utuns)[5] == "utun4")

        let lsofF = """
            p957
            crapportd
            n[ctl com.apple.net.utun_control id 5 unit 1]
            p986
            cidentityservicesd
            n[ctl com.apple.net.utun_control id 5 unit 2]
            n[ctl com.apple.net.utun_control id 5 unit 3]
            n[ctl com.apple.net.utun_control id 5 unit 4]
            n[ctl com.apple.net.utun_control id 5 unit 7]
            n[ctl com.apple.net.utun_control id 5 unit 8]
            p300
            cOpen Example
            n[ctl com.apple.net.utun_control id 5 unit 5]
            """
        let lsofS = parseLsof(lsofF)
        check("lsof -F: unit and pid, including multiple units per process",
              lsofS.first { $0.unit == 5 }?.pid == 300
              && lsofS.first { $0.unit == 1 }?.pid == 957
              && Set(lsofS.map(\.unit)) == [1, 2, 3, 4, 5, 7, 8])
        let lsofT = parseLsof("""
            COMMAND     PID       USER   FD      TYPE             DEVICE   SIZE/OFF                NODE NAME
            rapportd    957 alice         6u    systm 0x1        0t0                     [ctl com.apple.net.utun_control id 5 unit 1]
            OpenEx     300 alice        79u    systm 0x2        0t0                     [ctl com.apple.net.utun_control id 5 unit 5]
            """)
        check("lsof table: unit from NAME, pid from row",
              lsofT.first { $0.unit == 5 }?.pid == 300 && lsofT.first { $0.unit == 1 }?.pid == 957)
        check("netstat without kctl section (ad-hoc build) -> empty parse",
              parseUtunControl("Registered kernel control modules\n       5       29        8   524288   524288 com.apple.net.utun_control\nActive kernel event sockets\nkevt       0      0\n").isEmpty)
        check("Application Support: shared product root",
              appSupportRoot("/Library/Application Support/ExampleVPN/bin/vpnhelper") == "/Library/Application Support/ExampleVPN"
              && appSupportRoot("/Library/Application Support/ExampleVPN/sbin/vpnagent") == "/Library/Application Support/ExampleVPN"
              && appSupportRoot("/Applications/Example.app/Contents/MacOS/x") == nil)
        let ps = parsePS("""
               300 alice /Applications/Open Example/Open Example.app/Contents/MacOS/Open Example
               400 root vpnhelper
               200 alice /usr/libexec/identityservicesd
            """)
        check("ps: path with spaces; root process without path; Apple path",
              ps[0].pid == 300 && ps[0].comm.hasSuffix("Open Example") && ps[0].user == "alice"
              && ps[1].pid == 400 && ps[1].user == "root" && ps[1].comm == "vpnhelper"
              && ps[2].comm.hasSuffix("identityservicesd"))
        check("Apple system process by path and short name",
              isAppleSystem("/usr/libexec/identityservicesd") && isAppleSystem("identityservicesd")
              && isAppleSystem("identityservices") && isAppleSystem("rapportd")
              && !isAppleSystem("vpnhelper") && !isAppleSystem("/Applications/Open Example/Open Example.app/Contents/MacOS/Open Example"))
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
              <key>CFBundleDisplayName</key><string>Studio VPN</string>
              <key>CFBundleName</key><string>StudioVPN</string>
              <key>CFBundleIdentifier</key><string>org.example.vpn</string>
            </dict></plist>
            """
        let infoP = parseInfoPlist(text: plist)
        check("Info.plist: DisplayName and bundle id", infoP?.name == "Studio VPN" && infoP?.id == "org.example.vpn")
        let exe = "/Applications/Open Example/Open Example.app/Contents/MacOS/Open Example"
        check("path inside .app", appBundle(containing: exe) == "/Applications/Open Example/Open Example.app")
        let nested = "/Applications/Open Example/Open Example.app/Contents/Frameworks/Open Example Helper.app/Contents/MacOS/Open Example Helper"
        check("nested Helper.app maps to outer bundle",
              appBundle(containing: nested) == "/Applications/Open Example/Open Example.app")
        let ld = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict>
              <key>Label</key><string>org.example.vpn.daemon</string>
              <key>ProgramArguments</key>
              <array>
                <string>/Library/Application Support/ExampleVPN/bin/vpnhelper</string>
                <string>--config</string>
                <string>/secret/do-not-keep</string>
              </array>
            </dict></plist>
            """
        let ldP = parseLaunchDaemonPlist(text: ld)
        check("LaunchDaemon: Label and executable path without args",
              ldP?.label == "org.example.vpn.daemon" && ldP?.program.hasSuffix("/vpnhelper") == true
              && ldP?.program.contains("secret") == false && stripLaunchSuffix(ldP!.label) == "org.example.vpn")
        var cat = AppCatalog()
        cat.plists["/Applications/Open Example/Open Example.app"] = ("Open Example", "org.example.open")
        cat.byBundleId["org.example.open"] = ("Open Example", "/Applications/Open Example/Open Example.app")
        cat.byBundleId["org.example.vpn"] = ("Studio VPN", "/Applications/Studio VPN.app")
        cat.plists["/Applications/Studio VPN.app"] = ("Studio VPN", "org.example.vpn")
        cat.fileNameHits["vpnhelper"] = ["/Library/Application Support/ExampleVPN/bin/vpnhelper"]
        cat.launchd = [(ldP!.label, ldP!.program)]
        let fromPath = resolveFromComm(exe, catalog: cat)
        let fromRoot = resolveFromComm("vpnhelper", catalog: cat)
        check("app resolved from .app path without hardcoded name",
              fromPath?.displayName == "Open Example" && fromPath?.bundleId == "org.example.open")
        check("root helper without path: Spotlight filename + LaunchDaemon Label",
              fromRoot?.displayName == "Studio VPN" && fromRoot?.bundleId == "org.example.vpn")
        check("provider matched by bundle id including prefix",
              resolveFromBundleId("org.example.vpn", catalog: cat)?.displayName == "Studio VPN"
              && resolveFromBundleId("org.example.open", catalog: cat)?.displayName == "Open Example")
        var catAmb = cat
        catAmb.byBundleId["org.example.open.helper"] = ("Open Example Helper",
            "/Applications/Open Example/Open Example.app/Contents/Frameworks/Open Example Helper.app")
        catAmb.launchd.append(("org.example.open.helper", "/Library/Frameworks/OpenExample.framework/sbin/openagent"))
        let fromAmb = resolveFromComm("/Library/Frameworks/OpenExample.framework/sbin/openagent", catalog: catAmb)
        check("if label matches both main bundle and nested Helper, pick outer .app",
              fromAmb?.displayName == "Open Example" && fromAmb?.bundleId == "org.example.open")

        let procs: [Int: ProcessRef] = [
            200: ProcessRef(pid: 200, user: "alice", comm: "/usr/libexec/identityservicesd"),
            300: ProcessRef(pid: 300, user: "alice", comm: exe),
            400: ProcessRef(pid: 400, user: "root", comm: "vpnhelper")
        ]
        let resolved = resolveTunnels(sockets: socks, processes: procs, tunnels: utuns, catalog: cat)
        check("two tunnels: app names; Apple hidden; unit without process has no name",
              resolved["utun4"]?.name == "Open Example" && resolved["utun4"]?.bundleId == "org.example.open" && resolved["utun4"]?.hide == false
              && resolved["utun5"]?.name == "Studio VPN" && resolved["utun5"]?.bundleId == "org.example.vpn"
              && resolved["utun1"]?.hide == true && resolved["utun1"]?.name == nil
              && resolved["utun0"]?.name == nil && resolved["utun0"]?.hide == false)
        check("unit without process and pid without ps entry get no name",
              resolved["utun6"]?.name == nil && resolved["utun6"]?.hide == false
              && resolved["utun7"]?.name == nil && resolved["utun7"]?.hide == false)

        var catL = cat
        catL.fileNameHits["vpnhelper"] = ["/Library/Application Support/ExampleVPN/bin/vpnhelper"]
        catL.launchd = [(ldP!.label, "/Library/Application Support/ExampleVPN/sbin/vpnagent")]
        let helper = resolveHelper("vpnhelper", catalog: catL)
        check("helper in same Application Support dir as LaunchDaemon even with different binary",
              helper?.displayName == "Studio VPN" && helper?.bundleId == "org.example.vpn")
        var left = resolveTunnels(sockets: lsofS, processes: [
            957: ProcessRef(pid: 957, user: "alice", comm: "rapportd"),
            986: ProcessRef(pid: 986, user: "alice", comm: "/usr/libexec/identityservicesd"),
            300: ProcessRef(pid: 300, user: "alice", comm: exe)
        ], tunnels: utuns, catalog: cat)
        let leftoverIfs = ["utun5"]
        applyLeftoverProgram(&left, ifaces: leftoverIfs, helper: uniqueLeftoverHelper(
            processes: [ProcessRef(pid: 400, user: "root", comm: "vpnhelper"),
                        ProcessRef(pid: 300, user: "alice", comm: exe),
                        ProcessRef(pid: 399, user: "root", comm: "ovpnagent")],
            usedPids: [300, 957, 986], assigned: ["org.example.open", "Open Example"], catalog: {
                var c = catL
                c.fileNameHits["ovpnagent"] = ["/Library/Application Support/OpenExample/bin/ovpnagent"]
                c.launchd.append(("org.example.open.daemon", "/Library/Application Support/OpenExample/sbin/ovpnagent"))
                return c
            }()))
        check("leftover tunnel: single LaunchDaemon helper (root, no path in lsof)",
              left["utun4"]?.name == "Open Example" && left["utun5"]?.name == "Studio VPN" && left["utun5"]?.bundleId == "org.example.vpn")
        let twoHelpers = uniqueLeftoverHelper(
            processes: [ProcessRef(pid: 400, user: "root", comm: "vpnhelper"),
                        ProcessRef(pid: 401, user: "root", comm: "otherhelper")],
            usedPids: [300], catalog: {
                var c = catL
                c.fileNameHits["otherhelper"] = ["/Library/Application Support/OtherVPN/bin/otherhelper"]
                c.launchd.append(("org.other.vpn.daemon", "/Library/Application Support/OtherVPN/sbin/agent"))
                c.byBundleId["org.other.vpn"] = ("Other VPN", "/Applications/Other VPN.app")
                return c
            }())
        check("two different helpers for leftovers are not assigned", twoHelpers == nil)
        var leftNested: [String: TunnelProgram] = [
            "utun4": TunnelProgram(iface: "utun4", name: "Open Example", bundleId: "org.example.open", hide: false)
        ]
        applyLeftoverProgram(&leftNested, ifaces: ["utun5"], helper: uniqueLeftoverHelper(
            processes: [ProcessRef(pid: 301, user: "alice", comm: nested),
                        ProcessRef(pid: 400, user: "root", comm: "vpnhelper")],
            usedPids: [300], assigned: ["org.example.open", "Open Example"], catalog: {
                var c = catL
                c.plists["/Applications/Open Example/Open Example.app/Contents/Frameworks/Open Example Helper.app"] =
                    ("Open Example Helper", "org.example.open.helper")
                c.byBundleId["org.example.open.helper"] =
                    ("Open Example Helper", "/Applications/Open Example/Open Example.app/Contents/Frameworks/Open Example Helper.app")
                return c
            }()))
        check("nested helper of already-assigned .app does not steal leftover name",
              leftNested["utun5"]?.name == "Studio VPN")
        check("running .app without LaunchDaemon is not treated as leftover helper",
              resolveHelper("Open Example", catalog: cat) == nil
              && uniqueLeftoverHelper(processes: [ProcessRef(pid: 9, user: "alice", comm: exe)], usedPids: [], catalog: cat) == nil)

        TunnelNameCache.reset()
        var scan1: [String: TunnelProgram] = [
            "utun5": TunnelProgram(iface: "utun5", name: "Studio VPN", bundleId: "org.example.vpn", hide: false)
        ]
        let still = [400: ProcessRef(pid: 400, user: "root", comm: "vpnhelper")]
        TunnelNameCache.apply(liveIfaces: ["utun4", "utun5"], processes: still, programs: &scan1)
        var scan2: [String: TunnelProgram] = [:]
        TunnelNameCache.apply(liveIfaces: ["utun4", "utun5"], processes: still, programs: &scan2)
        check("cache: tunnel name does not flicker after failed probe",
              scan2["utun5"]?.name == "Studio VPN" && scan2["utun5"]?.bundleId == "org.example.vpn")
        var flickerOK = true
        for i in 0..<6 {
            var s: [String: TunnelProgram] = i % 2 == 0
                ? ["utun5": TunnelProgram(iface: "utun5", name: "Studio VPN", bundleId: "org.example.vpn", hide: false)]
                : [:]
            TunnelNameCache.apply(liveIfaces: ["utun5"], processes: still, programs: &s)
            if s["utun5"]?.name != "Studio VPN" { flickerOK = false }
        }
        check("cache: alternating good/empty probes do not show Unknown tunnel", flickerOK)
        var gone: [String: TunnelProgram] = [:]
        TunnelNameCache.apply(liveIfaces: ["utun4"], processes: still, programs: &gone)
        check("cache: entry evicted after interface disappears", TunnelNameCache.stored("utun5") == nil)
        var back: [String: TunnelProgram] = [:]
        TunnelNameCache.apply(liveIfaces: ["utun5"], processes: still, programs: &back)
        check("cache: reappearing tunnel without probe does not reuse stale name", back["utun5"]?.name == nil)
        var scanPid: [String: TunnelProgram] = [
            "utun4": TunnelProgram(iface: "utun4", name: "Open Example", bundleId: "org.example.open", hide: false)
        ]
        let livePid = [300: ProcessRef(pid: 300, user: "alice", comm: exe)]
        TunnelNameCache.apply(liveIfaces: ["utun4"], processes: livePid,
                              sockets: [UtunSocket(unit: 5, pid: 300, procHint: nil)], programs: &scanPid)
        var deadPid: [String: TunnelProgram] = [:]
        TunnelNameCache.apply(liveIfaces: ["utun4"], processes: [:],
                              sockets: [], programs: &deadPid)
        check("cache: drop name if known pid exited and no helper",
              deadPid["utun4"]?.name == nil && TunnelNameCache.stored("utun4") == nil)
        TunnelNameCache.reset()

        let myPid = Int(ProcessInfo.processInfo.processIdentifier)
        var fastFill: [String: TunnelProgram] = [
            "utun4": TunnelProgram(iface: "utun4", name: "Open Example", bundleId: "org.example.open", hide: false)
        ]
        TunnelNameCache.apply(liveIfaces: ["utun4"], processes: [myPid: ProcessRef(pid: myPid, user: "me", comm: exe)],
                              sockets: [UtunSocket(unit: 5, pid: myPid, procHint: nil)],
                              ipv4ByIface: ["utun4": "10.8.0.2"], programs: &fastFill)
        let fastHit = TunnelNameCache.cachedProgramsIfComplete(liveIfaces: ["utun4"], ipv4ByIface: ["utun4": "10.8.0.2"])
        check("fast tunnel cache: matching iface, IPv4, and live pid skips lsof",
              fastHit?["utun4"]?.name == "Open Example")
        let fastNewTun = TunnelNameCache.cachedProgramsIfComplete(liveIfaces: ["utun4", "utun5"], ipv4ByIface: ["utun4": "10.8.0.2", "utun5": "10.9.0.2"])
        check("fast tunnel cache: new utun triggers rescan", fastNewTun == nil)
        let fastChangedIP = TunnelNameCache.cachedProgramsIfComplete(liveIfaces: ["utun4"], ipv4ByIface: ["utun4": "10.8.0.99"])
        check("fast tunnel cache: utun IPv4 change triggers rescan",
              fastChangedIP == nil && TunnelNameCache.stored("utun4") == nil)
        TunnelNameCache.reset()

        resetSpotlightTest()
        var mdNames: [String] = []
        testSpotlightSearch = { _ in
            return ""
        }
        let mdGroup = DispatchGroup()
        mdGroup.enter()
        Task.detached {
            for _ in 0..<5 {
                _ = await loadCatalog(helpers: ["vpnhelperd", "sampleagent"], bundleIds: ["org.example.vpnlookup"])
            }
            mdNames = testSpotlightTokens
            mdGroup.leave()
        }
        mdGroup.wait()
        let mdCounts = Dictionary(grouping: mdNames, by: { $0 }).mapValues(\.count)
        check("Spotlight cache: five updates trigger at most one mdfind per unique name",
              Set(mdNames).isSubset(of: ["vpnhelperd", "sampleagent", "org.example.vpnlookup"])
              && mdCounts.values.allSatisfy { $0 == 1 }
              && Set(mdNames).count == 3)
        let knownGroup = DispatchGroup()
        var knownTokens: [String] = []
        resetSpotlightTest()
        testSpotlightSearch = { _ in "" }
        knownGroup.enter()
        Task.detached {
            _ = await loadCatalog(helpers: ["vpnhelperd"], bundleIds: [], knownPaths: ["/tmp/vpnhelperd"])
            _ = await loadCatalog(helpers: ["vpnhelperd"], bundleIds: [], knownPaths: ["/tmp/vpnhelperd"])
            knownTokens = testSpotlightTokens
            knownGroup.leave()
        }
        knownGroup.wait()
        check("process path resolves name without mdfind", knownTokens.isEmpty)
        resetSpotlightTest()

        let twoIfs = [Iface(name: "utun4", ip: "10.8.0.2", mask: 0xffffff00, up: true),
                      Iface(name: "utun5", ip: "10.9.0.2", mask: 0xffffffff, up: true),
                      Iface(name: "utun1", ip: "10.10.0.2", mask: 0xffffff00, up: true),
                      Iface(name: "utun6", ip: "10.11.0.2", mask: 0xffffff00, up: true)]
        let twoRoutes: [String: [String]] = ["utun4": ["10.20.0/24"], "utun5": ["0/1"], "utun1": ["10.30.0/24"], "utun6": ["10.40.0/24"]]
        let two = build(Inputs(ifaces: twoIfs, routes: twoRoutes, macEgress: "utun5", tunnelPrograms: [
            "utun4": TunnelProgram(iface: "utun4", name: "Open Example", bundleId: "org.example.open", hide: false),
            "utun5": TunnelProgram(iface: "utun5", name: "Studio VPN", bundleId: "org.example.vpn", hide: false),
            "utun1": TunnelProgram(iface: "utun1", name: nil, bundleId: nil, hide: true),
            "utun6": TunnelProgram(iface: "utun6", name: nil, bundleId: nil, hide: false)
        ]))
        check("list: two tunnels by app name, Apple hidden, no process -> Unknown tunnel",
              two.map(\.iface) == ["utun4", "utun5", "utun6"]
              && two.map(\.name) == ["Open Example", "Studio VPN", "Unknown tunnel utun6"]
              && two.map(\.id) == ["app:org.example.open", "app:org.example.vpn", "tun:routes:10.40.0/24"]
              && !two.contains { $0.iface == "utun1" })
        check("titles: real service names and SSID", nets[0].title == "USB 10/100 LAN" && nets[1].title == "Wi-Fi — «HomeNet»" && nets[2].title == "Office VPN")
        check("status and address", nets[0].up && nets[0].statusLine == "en6 · connected · 203.0.113.9" && !nets[0].usable && nets[0].facts.first?.contains("no default gateway") == true
              && build(Inputs(ifaces: Array(ifs.prefix(2)), services: order, macEgress: "en0"))[0].statusLine == "en6 · disconnected" && nets[1].statusLine == "en0 · connected · 192.168.1.50"
              && nets[2].iface == "utun4" && nets[2].up && !nets[3].up && nets[3].statusLine == "disconnected")
        check("facts: default route via tunnel; split-route VPN uses neutral wording",
              nets[4].facts == ["currently the Mac's default route"]
              && nets[2].facts.contains(where: { $0.contains("not the default route") }) && !nets.flatMap(\.facts).contains(where: { $0.lowercased().contains("corporate") })
              && nets[1].facts == ["managed devices connect via this network"])
        check("facts: private routes only", build(Inputs(ifaces: ifs, vpns: [(nc[0], "utun4")], routes: ["utun4": ["10.20.0/24"]], macEgress: "en0")).first(where: { $0.kind == .vpn })?.facts.contains("private network routes only") == true)
        let noSvc = build(Inputs(ifaces: ifs, services: [], routes: ns, gateways: ["en0": "192.168.1.1"], macEgress: "en0", primary: lans.first))
        check("no networksetup: live interfaces under their own names", noSvc.map(\.name).prefix(3) == ["en0", "en5", "en6"] && noSvc.first?.id == "svc:en0")
        check("keys remain stable when tunnel interface name changes", build(Inputs(ifaces: [Iface(name: "utun9", ip: "10.66.0.2", mask: 0xffffffff, up: true)], routes: ["utun9": ["0/1"]], macEgress: "utun9"))[0].id == "tun:default"
              && build(Inputs(ifaces: [Iface(name: "utun2", ip: "10.8.0.2", mask: 0xffffff00, up: true)], routes: ["utun2": ["10.20.0/24"]], macEgress: "en0"))[0].id == "tun:routes:10.20.0/24")
        let snap = NetworkSnapshot(lans: lans, primary: lans.first, router: "192.168.1.1", networks: nets, macEgressIface: "utun5", loaded: true)
        let pol = EgressPolicy(allowed: [AllowedNet(key: "vpn:Office VPN", name: "Office VPN", kind: .vpn), AllowedNet(key: "svc:Wi-Fi", name: "Wi-Fi", kind: .physical),
                                         AllowedNet(key: "svc:Gone", name: "Gone", kind: .physical), AllowedNet(key: "vpn:Home L2TP", name: "Home L2TP", kind: .vpn)])
        check("resolvedInterfaces: ordered, skips down and missing", snap.resolvedInterfaces(pol) == ["en0", "utun4"] && snap.missing(pol).map(\.key) == ["svc:Gone"])
        check("bypassesVPN: detected when physical is allowed while tunnel is default", snap.bypassesVPN(pol)
              && !snap.bypassesVPN(EgressPolicy(allowed: [AllowedNet(key: "vpn:Office VPN", name: "x", kind: .vpn)]))
              && !NetworkSnapshot(lans: lans, networks: nets, macEgressIface: "en0", loaded: true).bypassesVPN(pol))
        let ip = snap.initialPolicy()
        check("initialPolicy: Mac network and live tunnels, physical unchecked", ip.allowed.map(\.key) == ["vpn:Office VPN", "tun:default"] && !ip.allows("svc:Wi-Fi"))
        let pj = try? JSONDecoder().decode(EgressPolicy.self, from: JSONEncoder().encode(pol))
        check("policy round-trips through JSON", pj == pol)
        return failures
    }
}
