import Foundation

extension Networks {

    struct UtunSocket: Equatable {
        var unit: Int
        var pid: Int?
        var procHint: String?
    }

    struct ProcessRef: Equatable {
        var pid: Int
        var user: String
        var comm: String
    }

    struct TunnelProgram: Equatable {
        var iface: String
        var name: String?
        var bundleId: String?
        var hide: Bool
    }

    struct AppRef: Equatable {
        var displayName: String
        var bundleId: String?
        var path: String?
    }

    struct AppCatalog {
        var fileNameHits: [String: [String]] = [:]
        var byBundleId: [String: (name: String, path: String)] = [:]
        var plists: [String: (name: String, id: String)] = [:]
        var launchd: [(label: String, program: String)] = []
    }

    static func parseUtunControl(_ text: String) -> [UtunSocket] {
        var out: [UtunSocket] = []
        var inSockets = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.contains("Registered kernel control modules") { inSockets = false; continue }
            if line.contains("Active kernel control sockets") { inSockets = true; continue }
            let w = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard w.last == "com.apple.net.utun_control", w.count >= 4, w.first == "kctl" || inSockets else { continue }
            guard let unit = Int(w[w.count - 3]), Int(w[w.count - 2]) != nil else { continue }
            var pid: Int?
            var hint: String?
            if let tok = w.last(where: { tok in
                guard let c = tok.lastIndex(of: ":") else { return false }
                return Int(tok[tok.index(after: c)...]) != nil
            }), let c = tok.lastIndex(of: ":"), let p = Int(tok[tok.index(after: c)...]) {
                pid = p
                let h = String(tok[..<c])
                hint = h.isEmpty ? nil : h
            }
            out.append(UtunSocket(unit: unit, pid: pid, procHint: hint))
        }
        return out
    }

    static func parsePS(_ text: String) -> [ProcessRef] {
        var out: [ProcessRef] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let w = raw.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard w.count >= 2, let pid = Int(w[0]) else { continue }
            let user = w[1]
            guard w.count >= 3 else { continue }
            let cmd = w[2...].joined(separator: " ")
            guard !cmd.isEmpty else { continue }
            out.append(ProcessRef(pid: pid, user: user, comm: cmd))
        }
        return out
    }

    static func mapUtunUnits(units: [Int], tunnels: [String]) -> [Int: String] {
        let utuns: [(String, Int)] = tunnels.compactMap { n in
            guard n.hasPrefix("utun") else { return nil }
            let s = String(n.dropFirst(4))
            guard let i = Int(s), String(i) == s else { return nil }
            return (n, i)
        }
        let T = Set(utuns.map(\.1))
        let U = Array(Set(units)).sorted()
        guard let uMin = U.min(), let uMax = U.max(), let tMin = T.min(), let tMax = T.max() else { return [:] }
        var ok: [Int] = []
        for k in (uMin - tMax)...(uMax - tMin) {
            let mapped = U.map { $0 - k }
            if Set(mapped).count == U.count && mapped.allSatisfy({ T.contains($0) }) { ok.append(k) }
        }
        if ok.count == 1 {
            let k = ok[0]
            return Dictionary(uniqueKeysWithValues: U.map { ($0, "utun\($0 - k)") })
        }
        let Ts = T.sorted()
        if ok.count != 1, U.count == Ts.count {
            let k = U[0] - Ts[0]
            if zip(U, Ts).allSatisfy({ $0.0 - k == $0.1 }) && ok.contains(k) {
                return Dictionary(uniqueKeysWithValues: zip(U, Ts).map { ($0.0, "utun\($0.1)") })
            }
        }
        return [:]
    }

    static func isAppleSystem(_ comm: String) -> Bool {
        let p = comm.trimmingCharacters(in: .whitespaces)
        if p.hasPrefix("/System/") || p.hasPrefix("/usr/libexec/") || p.hasPrefix("/usr/sbin/")
            || p.hasPrefix("/usr/bin/") || p.hasPrefix("/sbin/") { return true }
        let base = URL(fileURLWithPath: p).lastPathComponent
        let apple: Set<String> = [
            "identityservicesd", "identityservices", "rapportd", "UserEventAgent",
            "configd", "nesessionmanager", "mDNSResponder", "apsd", "sharingd",
            "CommCenter", "symptomsd", "networkserviceproxy", "nesessiontracker"
        ]
        return apple.contains(base)
    }

    static func appBundle(containing path: String) -> String? {
        var url = URL(fileURLWithPath: path)
        var found: String?
        while url.path != "/", url.path != "" {
            if url.pathExtension == "app" { found = url.path }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        return found
    }

    static func outerAppPath(_ paths: [String]) -> String? {
        let std = paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path }.filter { !$0.isEmpty }
        guard !std.isEmpty else { return nil }
        return std.min { a, b in
            if b == a || b.hasPrefix(a + "/") { return true }
            if a.hasPrefix(b + "/") { return false }
            return a.count < b.count
        }
    }

    static func helperAlreadyAssigned(_ app: AppRef, assigned: Set<String>, catalog: AppCatalog) -> Bool {
        let keys = [app.bundleId, app.displayName].compactMap { $0 }
        if keys.contains(where: { assigned.contains($0) }) { return true }
        let assignedPaths: [String] = assigned.compactMap { key in
            if let p = catalog.byBundleId[key]?.path { return p }
            return catalog.byBundleId.first { $0.value.name == key }?.value.path
        }
        guard let path = app.path, !path.isEmpty else { return false }
        for ap in assignedPaths {
            if path == ap || path.hasPrefix(ap + "/") || ap.hasPrefix(path + "/") { return true }
        }
        return false
    }

    static func stripLaunchSuffix(_ label: String) -> String {
        let lower = label.lowercased()
        for suf in [".daemon", ".helper", ".agent", ".service"] {
            if lower.hasSuffix(suf) { return String(label.dropLast(suf.count)) }
        }
        return label
    }

    static func parsePlistData(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    static func displayName(fromPlist dict: [String: Any], fallback: String) -> (name: String, id: String?) {
        let id = dict["CFBundleIdentifier"] as? String
        let name = (dict["CFBundleDisplayName"] as? String) ?? (dict["CFBundleName"] as? String) ?? fallback
        return (name, id)
    }

    static func parseInfoPlist(_ data: Data, fallback: String = "") -> (name: String?, id: String?)? {
        guard let dict = parsePlistData(data) else { return nil }
        let d = displayName(fromPlist: dict, fallback: fallback)
        return (d.name.isEmpty ? nil : d.name, d.id)
    }

    static func parseInfoPlist(text: String, fallback: String = "") -> (name: String?, id: String?)? {
        parseInfoPlist(Data(text.utf8), fallback: fallback)
    }

    static func parseLaunchDaemonPlist(_ data: Data) -> (label: String, program: String)? {
        guard let dict = parsePlistData(data) else { return nil }
        guard let label = dict["Label"] as? String, !label.isEmpty else { return nil }
        if let p = dict["Program"] as? String, !p.isEmpty { return (label, p) }
        if let args = dict["ProgramArguments"] as? [String], let p = args.first, !p.isEmpty { return (label, p) }
        return nil
    }

    static func parseLaunchDaemonPlist(text: String) -> (label: String, program: String)? {
        parseLaunchDaemonPlist(Data(text.utf8))
    }

    static func resolveFromBundleId(_ id: String, catalog: AppCatalog) -> AppRef? {
        if let h = catalog.byBundleId[id] { return AppRef(displayName: h.name, bundleId: id, path: h.path) }
        let matches = catalog.byBundleId.filter { $0.key.hasPrefix(id + ".") || id.hasPrefix($0.key + ".") }
        guard let outer = outerAppPath(matches.map { $0.value.path }),
              let h = matches.first(where: { $0.value.path == outer }) else { return nil }
        return AppRef(displayName: h.value.name, bundleId: h.key, path: h.value.path)
    }

    static func resolveFromComm(_ comm: String, catalog: AppCatalog) -> AppRef? {
        let path = comm.trimmingCharacters(in: .whitespaces)
        if let app = appBundle(containing: path) {
            if let pl = catalog.plists[app] {
                return AppRef(displayName: pl.name, bundleId: pl.id.isEmpty ? nil : pl.id, path: app)
            }
            let n = URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent
            return AppRef(displayName: n, bundleId: catalog.byBundleId.first { $0.value.path == app }?.key, path: app)
        }
        let base = URL(fileURLWithPath: path).lastPathComponent
        if let hits = catalog.fileNameHits[base] {
            for h in hits {
                if let app = appBundle(containing: h) {
                    let pl = catalog.plists[app]
                    let n = pl?.name ?? URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent
                    return AppRef(displayName: n, bundleId: pl?.id, path: app)
                }
            }
        }
        let matches = catalog.launchd.filter { e in
            let prog = e.program
            return prog == path || URL(fileURLWithPath: prog).lastPathComponent == base || prog.hasSuffix("/" + base)
        }
        for m in matches {
            let prefix = stripLaunchSuffix(m.label)
            if let hit = catalog.byBundleId[prefix] {
                return AppRef(displayName: hit.name, bundleId: prefix, path: hit.path)
            }
            let hits = catalog.byBundleId.filter { $0.key == prefix || $0.key.hasPrefix(prefix + ".") || prefix.hasPrefix($0.key + ".") }
            if let outer = outerAppPath(hits.map { $0.value.path }),
               let hit = hits.first(where: { $0.value.path == outer }) {
                return AppRef(displayName: hit.value.name, bundleId: hit.key, path: hit.value.path)
            }
        }
        return nil
    }

    static func resolveTunnels(sockets: [UtunSocket], processes: [Int: ProcessRef], tunnels: [String], catalog: AppCatalog) -> [String: TunnelProgram] {
        let map = mapUtunUnits(units: sockets.map(\.unit), tunnels: tunnels)
        var out: [String: TunnelProgram] = [:]
        for s in sockets {
            guard let iface = map[s.unit] else { continue }
            let proc = s.pid.flatMap { processes[$0] }
            let comm = proc?.comm ?? ""
            if !comm.isEmpty, isAppleSystem(comm) {
                out[iface] = TunnelProgram(iface: iface, name: nil, bundleId: nil, hide: true)
                continue
            }
            if !comm.isEmpty, let app = resolveFromComm(comm, catalog: catalog) {
                out[iface] = TunnelProgram(iface: iface, name: app.displayName, bundleId: app.bundleId, hide: false)
            } else {
                if out[iface] == nil {
                    out[iface] = TunnelProgram(iface: iface, name: nil, bundleId: nil, hide: false)
                }
            }
        }
        return out
    }

    static func unknownTunnelName(_ iface: String) -> String { L.network.unknownTunnel(iface: iface) }

    static func tunnelKey(program: TunnelProgram?, routes: [String], hasDefault: Bool) -> String {
        if let id = program?.bundleId, !id.isEmpty { return "app:\(id)" }
        if let n = program?.name, !n.isEmpty { return "app:\(n)" }
        if hasDefault { return "tun:default" }
        return "tun:routes:\(routes.sorted().prefix(2).joined(separator: ","))"
    }

    static func vpnTitle(service: String, program: String?) -> String {
        if let p = program, !p.isEmpty, p != service { return "\(service) — \(p)" }
        return service
    }

    private static func safeMDQueryToken(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...128).contains(t.count) else { return nil }
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard t.unicodeScalars.allSatisfy({ ok.contains($0) }) else { return nil }
        return t
    }

    static func readAppPlist(at appPath: String) -> (name: String, id: String)? {
        let plist = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist), let dict = parsePlistData(data) else { return nil }
        let fb = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        let d = displayName(fromPlist: dict, fallback: fb)
        return (d.name, d.id ?? "")
    }

    static func ingest(appPath: String, into cat: inout AppCatalog) {
        guard let pl = readAppPlist(at: appPath) else { return }
        cat.plists[appPath] = pl
        if !pl.id.isEmpty { cat.byBundleId[pl.id] = (pl.name, appPath) }
    }

    static func scanAppDir(_ dir: String, depth: Int, maxDepth: Int, into cat: inout AppCatalog) {
        guard depth <= maxDepth else { return }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for item in items where !item.hasPrefix(".") {
            let path = (dir as NSString).appendingPathComponent(item)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            if item.hasSuffix(".app") {
                ingest(appPath: path, into: &cat)
            } else if depth < maxDepth {
                scanAppDir(path, depth: depth + 1, maxDepth: maxDepth, into: &cat)
            }
        }
    }

    static func loadLaunchDaemons(from dir: String) -> [(label: String, program: String)] {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        var out: [(String, String)] = []
        for item in items where item.hasSuffix(".plist") {
            let path = (dir as NSString).appendingPathComponent(item)
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let p = parseLaunchDaemonPlist(data) else { continue }
            out.append(p)
        }
        return out
    }

    enum AppLookupCache {
        static let positiveTTL: TimeInterval = 6 * 60 * 60
        static let negativeTTL: TimeInterval = 90
        private static let lock = NSLock()
        private static var entries: [String: (paths: [String], at: Date, hit: Bool)] = [:]

        static func reset() { lock.lock(); entries = [:]; lock.unlock() }

        static func get(_ key: String, now: Date = Date()) -> [String]? {
            lock.lock(); defer { lock.unlock() }
            guard let e = entries[key] else { return nil }
            let ttl = e.hit ? positiveTTL : negativeTTL
            if now.timeIntervalSince(e.at) > ttl {
                entries[key] = nil
                return nil
            }
            return e.paths
        }

        static func store(_ key: String, paths: [String], now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            entries[key] = (paths, now, !paths.isEmpty)
        }
    }

    private static let spotlightLock = NSLock()
    static var testSpotlightSearch: ((String) async -> String)?
    static var testSpotlightTokens: [String] = []

    static func resetSpotlightTest() {
        spotlightLock.lock()
        testSpotlightSearch = nil
        testSpotlightTokens = []
        spotlightLock.unlock()
        AppLookupCache.reset()
    }

    private static func noteSpotlightToken(_ token: String) -> ((String) async -> String)? {
        spotlightLock.lock()
        testSpotlightTokens.append(token)
        let hook = testSpotlightSearch
        spotlightLock.unlock()
        return hook
    }

    static func spotlightSearch(query: String, token: String) async -> String {
        let hook = noteSpotlightToken(token)
        if let hook { return await hook(query) }
        return await Proc.run("/usr/bin/mdfind", [query], timeout: 5).output
    }

    private static func applySpotlightPaths(_ paths: [String], kind: String, token: String, into cat: inout AppCatalog) {
        if kind == "name" {
            cat.fileNameHits[token, default: []].append(contentsOf: paths)
            for p in paths { if let app = appBundle(containing: p) { ingest(appPath: app, into: &cat) } }
        } else {
            for p in paths {
                let app = p.hasSuffix(".app") ? p : appBundle(containing: p)
                if let app { ingest(appPath: app, into: &cat) }
            }
        }
    }

    static func catalogKnows(_ token: String, kind: String, cat: AppCatalog) -> Bool {
        if kind == "id" { return cat.byBundleId[token] != nil }
        if let hits = cat.fileNameHits[token], !hits.isEmpty { return true }
        if cat.launchd.contains(where: {
            URL(fileURLWithPath: $0.program).lastPathComponent == token || $0.label == token
                || $0.label.hasSuffix("." + token)
        }) { return true }
        return false
    }

    enum DiskCatalogCache {
        static let ttl: TimeInterval = 10 * 60
        private static let lock = NSLock()
        private static var cached: (cat: AppCatalog, at: Date)?

        static func reset() { lock.lock(); cached = nil; lock.unlock() }

        static func load(now: Date = Date()) -> AppCatalog {
            lock.lock()
            if let c = cached, now.timeIntervalSince(c.at) < ttl {
                let copy = c.cat
                lock.unlock()
                return copy
            }
            lock.unlock()

            var cat = AppCatalog()
            let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
            for root in ["/Applications", "/System/Applications", homeApps] {
                scanAppDir(root, depth: 0, maxDepth: 2, into: &cat)
            }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            for dir in ["/Library/LaunchDaemons", "/Library/LaunchAgents", "\(home)/Library/LaunchAgents"] {
                cat.launchd.append(contentsOf: loadLaunchDaemons(from: dir))
            }
            lock.lock()
            cached = (cat, now)
            lock.unlock()
            return cat
        }
    }

    static func loadCatalog(helpers: [String], bundleIds: [String], knownPaths: [String] = []) async -> AppCatalog {
        var cat = DiskCatalogCache.load()
        for p in knownPaths {
            if let app = appBundle(containing: p) { ingest(appPath: app, into: &cat) }
            let base = URL(fileURLWithPath: p).lastPathComponent
            if !base.isEmpty { cat.fileNameHits[base, default: []].append(p) }
        }
        var queries: [(String, String)] = [] // kind, token
        for h in Set(helpers) {
            if let t = safeMDQueryToken(h), appBundle(containing: h) == nil, !catalogKnows(t, kind: "name", cat: cat) {
                queries.append(("name", t))
            }
        }
        for id in Set(bundleIds) {
            if let t = safeMDQueryToken(id), !catalogKnows(t, kind: "id", cat: cat) {
                queries.append(("id", t))
            }
        }
        var pending: [(String, String)] = []
        for (kind, token) in queries {
            let key = "\(kind):\(token)"
            if let cached = AppLookupCache.get(key) {
                applySpotlightPaths(cached, kind: kind, token: token, into: &cat)
            } else {
                pending.append((kind, token))
            }
        }
        await withTaskGroup(of: (String, String, [String]).self) { g in
            for (kind, token) in pending {
                g.addTask {
                    let q = kind == "name" ? "kMDItemFSName == \"\(token)\"c" : "kMDItemCFBundleIdentifier == \"\(token)\"c"
                    let output = await spotlightSearch(query: q, token: token)
                    let paths = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0.hasPrefix("/") }
                    return (kind, token, paths)
                }
            }
            for await (kind, token, paths) in g {
                AppLookupCache.store("\(kind):\(token)", paths: paths)
                applySpotlightPaths(paths, kind: kind, token: token, into: &cat)
            }
        }
        return cat
    }



    static func parseLsof(_ text: String) -> [UtunSocket] {
        var out: [UtunSocket] = []
        var seen = Set<Int>()
        // -F: p<pid> / c<cmd> / n<name>
        var pid: Int?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("p"), let v = Int(line.dropFirst()), line.dropFirst().allSatisfy(\.isNumber) {
                pid = v
                continue
            }
            if line.hasPrefix("n"), let unit = parseUtunControlUnit(line) {
                let u = unit
                if seen.insert(u).inserted { out.append(UtunSocket(unit: u, pid: pid, procHint: nil)) }
            }
        }
        if !out.isEmpty { return out }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            guard let unit = parseUtunControlUnit(line) else { continue }
            let w = line.split(separator: " ", omittingEmptySubsequences: true)
            let p = w.compactMap { Int($0) }.first
            if seen.insert(unit).inserted { out.append(UtunSocket(unit: unit, pid: p, procHint: nil)) }
        }
        return out
    }

    static func parseUtunControlUnit(_ text: String) -> Int? {
        guard text.contains("com.apple.net.utun_control") else { return nil }
        guard let r = text.range(of: #"unit\s+(\d+)"#, options: .regularExpression) else { return nil }
        let s = String(text[r]).split(whereSeparator: \.isWhitespace)
        return s.last.flatMap { Int($0) }
    }

    static func appSupportRoot(_ path: String) -> String? {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard let i = parts.firstIndex(of: "Application Support"), i + 1 < parts.count else { return nil }
        let name = parts[i + 1]
        guard !name.isEmpty, !name.hasPrefix(".") else { return nil }
        var url = URL(fileURLWithPath: "/")
        for p in parts.dropFirst().prefix(i) { url.appendPathComponent(p) } // dropFirst skips "/"
        // pathComponents: ["/", "Library", "Application Support", "Foo", ...]
        // Build up to and including Foo.
        url = URL(fileURLWithPath: "/")
        for p in parts.prefix(i + 2) where p != "/" { url.appendPathComponent(p) }
        return url.path
    }

    static func helperExists(_ name: String, under root: String, maxFiles: Int = 400) -> Bool {
        guard !name.isEmpty, name != "/", !name.contains("/") else { return false }
        let rootURL = URL(fileURLWithPath: root)
        guard let en = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return false }
        var n = 0
        while let item = en.nextObject() as? URL {
            n += 1
            if n > maxFiles { break }
            if item.lastPathComponent == name { return true }
        }
        return false
    }

    static func resolveHelper(_ comm: String, catalog: AppCatalog) -> AppRef? {
        let path = comm.trimmingCharacters(in: .whitespaces)
        if appBundle(containing: path) != nil { return nil }
        let base = URL(fileURLWithPath: path).lastPathComponent
        let launchdHit = catalog.launchd.contains(where: {
            URL(fileURLWithPath: $0.program).lastPathComponent == base || $0.program == path
        })
        if launchdHit, let app = resolveFromComm(path, catalog: catalog) { return app }
        var hits = catalog.fileNameHits[base] ?? (path.hasPrefix("/") ? [path] : [])
        if hits.isEmpty {
            for d in catalog.launchd {
                if let root = appSupportRoot(d.program), helperExists(base, under: root) {
                    hits.append((root as NSString).appendingPathComponent(base))
                    break
                }
            }
        }
        for h in hits {
            guard let root = appSupportRoot(h) else { continue }
            if let m = catalog.launchd.first(where: { appSupportRoot($0.program) == root }) {
                let prefix = stripLaunchSuffix(m.label)
                if let hit = catalog.byBundleId.first(where: { $0.key == prefix || $0.key.hasPrefix(prefix + ".") || prefix.hasPrefix($0.key + ".") }) {
                    return AppRef(displayName: hit.value.name, bundleId: hit.key, path: hit.value.path)
                }
                if let hit = catalog.byBundleId[prefix] {
                    return AppRef(displayName: hit.name, bundleId: prefix, path: hit.path)
                }
            }
        }
        return nil
    }

    static func uniqueLeftoverHelper(processes: [ProcessRef], usedPids: Set<Int>, assigned: Set<String> = [], catalog: AppCatalog) -> AppRef? {
        var found: [AppRef] = []
        func same(_ a: AppRef, _ b: AppRef) -> Bool {
            if let x = a.bundleId, let y = b.bundleId, x == y { return true }
            return a.displayName == b.displayName
        }
        let selfPid = Int(ProcessInfo.processInfo.processIdentifier)
        for p in processes where p.pid != selfPid && !usedPids.contains(p.pid) && !isAppleSystem(p.comm) {
            guard let app = resolveHelper(p.comm, catalog: catalog) else { continue }
            if helperAlreadyAssigned(app, assigned: assigned, catalog: catalog) { continue }
            if let i = found.firstIndex(where: { same($0, app) }) {
                if found[i].bundleId == nil, app.bundleId != nil { found[i] = app }
            } else {
                found.append(app)
            }
        }
        return found.count == 1 ? found[0] : nil
    }

    static func applyLeftoverProgram(_ programs: inout [String: TunnelProgram], ifaces: [String], helper: AppRef?) {
        guard let helper, !ifaces.isEmpty else { return }
        for iface in ifaces {
            if let cur = programs[iface], cur.hide || cur.name != nil { continue }
            programs[iface] = TunnelProgram(iface: iface, name: helper.displayName, bundleId: helper.bundleId, hide: false)
        }
    }


    struct CachedTunnel: Equatable {
        var iface: String
        var name: String
        var bundleId: String?
        var pid: Int?
        var helper: String?
        var ip: String? = nil
        var hide: Bool = false
    }

    enum TunnelNameCache {
        private static let lock = NSLock()
        private static var entries: [String: CachedTunnel] = [:]

        static func reset() { lock.lock(); entries = [:]; lock.unlock() }

        static func stored(_ iface: String) -> CachedTunnel? {
            lock.lock(); defer { lock.unlock() }
            return entries[iface]
        }

        private static func pidAlive(_ pid: Int) -> Bool {
            guard pid > 1 else { return false }
            return kill(Int32(pid), 0) == 0 || errno == EPERM
        }

        static func cachedProgramsIfComplete(liveIfaces: Set<String>, ipv4ByIface: [String: String]) -> [String: TunnelProgram]? {
            lock.lock(); defer { lock.unlock() }
            for gone in entries.keys.filter({ !liveIfaces.contains($0) }) { entries[gone] = nil }
            var out: [String: TunnelProgram] = [:]
            for (iface, ip) in ipv4ByIface {
                guard let e = entries[iface] else { return nil }
                if let prevIP = e.ip, prevIP != ip {
                    entries[iface] = nil
                    return nil
                }
                if let pid = e.pid, !pidAlive(pid) {
                    entries[iface] = nil
                    return nil
                }
                out[iface] = TunnelProgram(iface: iface, name: e.hide ? nil : e.name, bundleId: e.hide ? nil : e.bundleId, hide: e.hide)
            }
            return out
        }

        static func apply(liveIfaces: Set<String>, processes: [Int: ProcessRef],
                          sockets: [UtunSocket] = [], ipv4ByIface: [String: String] = [:],
                          programs: inout [String: TunnelProgram]) {
            lock.lock(); defer { lock.unlock() }
            for gone in entries.keys.filter({ !liveIfaces.contains($0) }) { entries[gone] = nil }
            let pidByIface: [String: Int] = {
                let map = mapUtunUnits(units: sockets.map(\.unit), tunnels: Array(liveIfaces))
                var d: [String: Int] = [:]
                for s in sockets {
                    if let ifn = map[s.unit], let pid = s.pid { d[ifn] = pid }
                }
                return d
            }()
            for (iface, p) in programs {
                if p.hide {
                    let pid = pidByIface[iface]
                    let helper = pid.flatMap { processes[$0]?.comm }.map { URL(fileURLWithPath: $0).lastPathComponent }
                    entries[iface] = CachedTunnel(iface: iface, name: "", bundleId: nil, pid: pid, helper: helper, ip: ipv4ByIface[iface], hide: true)
                    continue
                }
                let unknownPrefix = L.network.unknownTunnel(iface: "")
                if let n = p.name, !n.hasPrefix(unknownPrefix) {
                    let pid = pidByIface[iface] ?? entries[iface]?.pid
                    let helper = pid.flatMap { processes[$0]?.comm }.map { URL(fileURLWithPath: $0).lastPathComponent }
                        ?? entries[iface]?.helper
                    let ip = ipv4ByIface[iface] ?? entries[iface]?.ip
                    entries[iface] = CachedTunnel(iface: iface, name: n, bundleId: p.bundleId, pid: pid, helper: helper, ip: ip, hide: false)
                }
            }
            for iface in liveIfaces {
                if programs[iface]?.hide == true { continue }
                let unknownPrefix = L.network.unknownTunnel(iface: "")
                if let n = programs[iface]?.name, !n.hasPrefix(unknownPrefix) { continue }
                guard let e = entries[iface] else { continue }
                if !isStillValid(e, processes: processes) {
                    entries[iface] = nil
                    continue
                }
                programs[iface] = TunnelProgram(iface: iface, name: e.hide ? nil : e.name, bundleId: e.hide ? nil : e.bundleId, hide: e.hide)
            }
        }

        static func isStillValid(_ e: CachedTunnel, processes: [Int: ProcessRef]) -> Bool {
            if let pid = e.pid, processes[pid] != nil { return true }
            if let h = e.helper, !h.isEmpty {
                return processes.values.contains { URL(fileURLWithPath: $0.comm).lastPathComponent == h }
            }
            return e.pid == nil
        }
    }

    actor SnapshotGate {
        static let shared = SnapshotGate()
        private var inFlight: Task<NetworkSnapshot, Never>?
        func run(_ body: @escaping () async -> NetworkSnapshot) async -> NetworkSnapshot {
            if let inFlight { return await inFlight.value }
            let t = Task { await body() }
            inFlight = t
            defer { inFlight = nil }
            return await t.value
        }
    }

    static func printNetworkDiagnostics() async {
        let all = interfaceNames()
        let ipv4 = interfaces()
        let tunAll = all.filter { $0.hasPrefix("utun") }
        let tun4 = ipv4.map(\.name).filter { $0.hasPrefix("utun") }
        print("interfaces: total \(all.count), utun all: \(tunAll.joined(separator: ", ")), utun with IPv4: \(tun4.joined(separator: ", "))")

        var anv = await Proc.run("/usr/sbin/netstat", ["-anv", "-f", "systm"], timeout: 10).output
        if !anv.contains("com.apple.net.utun_control") {
            anv = await Proc.run("/usr/sbin/netstat", ["-anv"], timeout: 12).output
        }
        var sockets = parseUtunControl(anv)
        var src = "netstat"
        print("netstat -anv: utun_control sockets: \(sockets.count)\(anv.contains("Active kernel control sockets") ? "" : " (no kctl section — expected for ad-hoc signed builds)")")
        if sockets.isEmpty {
            let lx = await Proc.run("/usr/sbin/lsof", ["-nP", "-F", "pcn"], timeout: 20)
            sockets = parseLsof(lx.output)
            src = "lsof"
            print("lsof: utun_control sockets: \(sockets.count)")
        }
        let psAll = await Proc.run("/bin/ps", ["-axo", "pid=,user=,comm="], timeout: 4)
        var processes: [Int: ProcessRef] = [:]
        for p in parsePS(psAll.output) { processes[p.pid] = p }
        let map = mapUtunUnits(units: sockets.map(\.unit), tunnels: tunAll)
        if map.isEmpty {
            print("unit->utun mapping: empty (ambiguous offset or no data; expected when filtering by IPv4 only).")
        } else {
            print("unit->utun mapping: " + sockets.sorted { $0.unit < $1.unit }.compactMap { s -> String? in
                guard let ifn = map[s.unit] else { return "unit \(s.unit)→?" }
                return "unit \(s.unit)→\(ifn)"
            }.joined(separator: ", "))
        }
        for s in sockets.sorted(by: { $0.unit < $1.unit }) {
            let ifn = map[s.unit] ?? "?"
            let proc = s.pid.flatMap { processes[$0] }
            let base = proc.map { URL(fileURLWithPath: $0.comm).lastPathComponent } ?? (s.pid == nil ? "no pid" : "pid \(s.pid!) not in ps")
            let user = proc?.user ?? "-"
            let apple = proc.map { isAppleSystem($0.comm) } ?? false
            print("  \(ifn)  unit \(s.unit)  pid \(s.pid.map(String.init) ?? "—")  user \(user)  comm \(base)\(apple ? "  [Apple, hide]" : "")")
        }

        print("socket source: \(src)")
        let helperNames = (sockets.compactMap(\.pid).compactMap { processes[$0]?.comm } + processes.values.filter { $0.user == "root" && !isAppleSystem($0.comm) }.map(\.comm))
            .map { URL(fileURLWithPath: $0).lastPathComponent }
            .filter { !$0.isEmpty && !$0.contains("/") && !isAppleSystem($0) }
        let catalog = await loadCatalog(helpers: helperNames, bundleIds: [], knownPaths: processes.values.map(\.comm).filter { $0.hasPrefix("/") })
        let programs = resolveTunnels(sockets: sockets, processes: processes, tunnels: tunAll, catalog: catalog)
        let leftovers = tun4.filter { programs[$0]?.name == nil && programs[$0]?.hide != true }
        let assigned = Set(programs.values.compactMap(\.bundleId) + programs.values.compactMap(\.name))
        var cand: [String] = []
        for p in processes.values where !sockets.compactMap(\.pid).contains(p.pid) && !isAppleSystem(p.comm) {
            if let app = resolveHelper(p.comm, catalog: catalog) {
                let skip = helperAlreadyAssigned(app, assigned: assigned, catalog: catalog)
                cand.append("\(URL(fileURLWithPath: p.comm).lastPathComponent) → \(app.displayName)\(skip ? " (already assigned)" : "")")
            }
        }
        print("unowned leftovers: \(leftovers.isEmpty ? "none" : leftovers.joined(separator: ", ")); already assigned: \(assigned.sorted().joined(separator: ", ")); helpers: \(cand.isEmpty ? "none" : cand.joined(separator: "; "))")
        let snap = await snapshot()
        print("network list (\(snap.networks.count)):")
        for n in snap.networks {
            var src = ""
            switch n.kind {
            case .physical: src = "macOS service"
            case .vpn:
                src = "scutil --nc"
                if let p = n.program { src += " + app '\(p)'" }
            case .tunnel:
                if let p = n.program { src = "process -> app '\(p)'" }
                else { src = "unresolved, labeled 'Unknown tunnel'" }
            }
            let prog = n.program ?? "—"
            print("  \(n.iface.isEmpty ? "—" : n.iface)  \(n.kind.rawValue)  \(n.id)  '\(n.title)'  program: \(prog)  source: \(src)\(n.up ? "  connected" : "  disconnected")")
        }
    }
}
