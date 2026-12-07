import Foundation
import SwiftUI
import AppKit
import Network

enum PublicIPView: Equatable {
    case idle
    case checking
    case value(String)
    case reachable
    case noTools
    case unreachable

    init(_ probe: PublicIP.Probe) {
        switch probe {
        case .address(let ip): self = .value(ip)
        case .reachable: self = .reachable
        case .noTools: self = .noTools
        case .unreachable, .sshFailed: self = .unreachable
        }
    }
}


struct DeviceState: Equatable {
    var reachable: Bool?
    var publicIP: PublicIPView = .idle
}

struct DeviceActivity: Equatable {
    var mode: SetupSession.Mode = .setup
    var errorText: String?
    var failed = false
}

@MainActor
final class DevicesModel: ObservableObject {
    @Published private(set) var managed: [Device]
    @Published private(set) var discovered: [DiscoveredHost] = []
    @Published private(set) var scanning = false
    @Published private(set) var states: [String: DeviceState] = [:]
    @Published private(set) var lastScan: Date?
    @Published var session: SetupSession?
    @Published var notice: String?
    @Published private(set) var activities: [String: DeviceActivity] = [:]
    @Published private(set) var net = NetworkSnapshot()
    @Published private(set) var egressChecking = Set<String>()
    @Published private(set) var egressVerified: [String: String] = [:]
    enum EgressNotice: Equatable {
        case pendingGatewayOn
        case noProbeTools
        case sshFailed
        case revertedUnavailable
        case revertedUnreachable

        var text: String {
            switch self {
            case .pendingGatewayOn:
                return L.devices.policySavedOffline
            case .noProbeTools:
                return L.devices.policyVerifyNoTools
            case .sshFailed:
                return L.devices.policyVerifySshFailed
            case .revertedUnavailable:
                return L.devices.policyRevertedUnavailable
            case .revertedUnreachable:
                return L.devices.policyRevertedNoInternet
            }
        }
    }

    @Published private(set) var egressNotice: [String: EgressNotice] = [:]
    private var egressUnverified = Set<String>()
    private var egressWrittenAt: [String: Double] = [:]
    private var lastClientsText = ""
    private var networksRefreshing = false
    private var pendingSetupIPs = Set<String>()

    private var store: DeviceStore
    private var knownUsers: KnownUsers
    private weak var gateway: GatewayModel?
    private let passive: Bool
    private var timers: [Timer] = []
    private var inFlight = Set<String>()
    private var pathMonitor: NWPathMonitor?
    private var activeObs: NSObjectProtocol?
    private var pendingNetworkRefresh: Task<Void, Never>?
    private var lastIfacesFingerprint: [Networks.Iface] = []
    private var lastPathKey: String?

    init(gateway: GatewayModel, passive: Bool = false) {
        self.gateway = gateway
        self.passive = passive
        let base = gateway.ctlDir.deletingLastPathComponent()
        store = DeviceStore(directory: base, ctlDir: gateway.ctlDir)
        knownUsers = KnownUsers(directory: base)
        managed = store.devices
        for d in managed { knownUsers.remember(ip: d.ip, user: d.user, mac: d.mac, name: d.name) }
        if store.recoveredFromBroken {
            notice = L.devices.errorListCorrupted
        }
        if !store.save(resolve: resolver) {
            notice = L.devices.errorSaveFailed
        }
        if passive { return }
        gateway.onPhase = { [weak self] phase in self?.gatewayPhaseChanged(phase) }
        gateway.onNetworkChange = { [weak self] in self?.scheduleNetworkRefresh(delay: 0.2) }

        let mon = NWPathMonitor()
        mon.pathUpdateHandler = { [weak self] path in
            let key = "\(path.status)|\(path.availableInterfaces.map(\.name).joined(separator: ","))"
            Task { @MainActor in
                guard let self, self.lastPathKey != key else { return }
                let first = self.lastPathKey == nil
                self.lastPathKey = key
                if !first { self.scheduleNetworkRefresh(delay: 0.8) }
            }
        }
        mon.start(queue: DispatchQueue(label: "app.waygate.net-monitor", qos: .utility))
        pathMonitor = mon

        activeObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleNetworkRefresh(delay: 0.2) }
        }

        timers.append(Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.pingAll()
                let cur = Networks.interfaces()
                if cur != self.lastIfacesFingerprint {
                    await self.refreshNetworks()
                }
            }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshAllPublic(force: false) }
        })
        Task { await pingAll() }
        Task { await refreshNetworks(); await scan() }
    }

    deinit {
        pathMonitor?.cancel()
        if let obs = activeObs { NotificationCenter.default.removeObserver(obs) }
    }

    private func scheduleNetworkRefresh(delay: TimeInterval) {
        pendingNetworkRefresh?.cancel()
        pendingNetworkRefresh = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            await self?.refreshNetworks()
        }
    }

    func testSetNetworks(_ n: NetworkSnapshot) { net = n }

    private var resolver: (EgressPolicy) -> [String] { { [net] in net.resolvedInterfaces($0) } }

    func refreshNetworks() async {
        if networksRefreshing { return }
        networksRefreshing = true
        defer { networksRefreshing = false }
        lastIfacesFingerprint = Networks.interfaces()
        let snap = await Networks.snapshot()
        if snap != net { net = snap }
        syncClients()
    }

    private func syncClients() {
        let text = store.clientsText(resolve: resolver, extra: Array(pendingSetupIPs))
        guard text != lastClientsText else { return }
        lastClientsText = text
        store.writeClients(resolve: resolver, extra: Array(pendingSetupIPs))
    }

    func clientProblem(_ ip: String) -> String? {
        guard Validate.isClientIP(ip) else {
            return L.devices.errorNeedLocalIp
        }
        if Networks.ownAddresses().contains(ip) {
            return L.devices.errorMacOwnIp
        }
        if ip == net.router {
            return L.devices.errorRouterIp
        }
        let lans = net.lans.isEmpty ? Networks.lanSubnets(Networks.interfaces()) : net.lans
        if !lans.contains(where: { $0.contains(ip) }) {
            return lans.isEmpty
                ? L.devices.errorNoLocalNetwork
                : L.devices.errorOutsideLocalNetwork(lans.map(\.cidr).joined(separator: ", "))
        }
        return nil
    }

    func testFill(discovered: [DiscoveredHost], states: [String: DeviceState]) { self.discovered = discovered; self.states = states }

    var discoveredUnmanaged: [DiscoveredHost] { discovered.filter { h in !managed.contains { $0.ip == h.ip } } }

    func discoveredInfo(_ ip: String) -> DiscoveredHost? { discovered.first { $0.ip == ip } }

    func state(_ ip: String) -> DeviceState { states[ip] ?? DeviceState() }

    func scan() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let known = Dictionary(uniqueKeysWithValues: managed.map { ($0.ip, $0.name) })
        let hosts = await Discovery.scan(known: known, net: net)
        discovered = hosts
        lastScan = Date()
        for d in managed { if let h = hosts.first(where: { $0.ip == d.ip }), !h.mac.isEmpty, d.mac != h.mac { store.update(ip: d.ip, mac: h.mac) } }
        persist()
    }

    private func persist() {
        managed = store.devices
        if !store.save(resolve: resolver, extra: Array(pendingSetupIPs)) {
            notice = L.devices.errorSaveFailedAtPath(store.file.path)
        }
        lastClientsText = store.clientsText(resolve: resolver, extra: Array(pendingSetupIPs))
        let ips = Set(managed.map { $0.ip })
        states = states.filter { ips.contains($0.key) }
        if !passive {
            Task { await pingAll(); await refreshAllPublic(force: true) }
        }
    }

    @discardableResult
    func addManaged(_ d: Device) -> Bool {
        let added = store.add(d)
        if !added, store.contains(d.ip) { store.update(ip: d.ip, name: d.name, user: d.user, mac: d.mac) }
        if d.viaApp == true { store.setViaApp(ip: d.ip, true) }
        if d.hasSSHLogin {
            knownUsers.remember(ip: d.ip, user: d.user, mac: d.mac, name: d.name)
        }
        persist()
        return added
    }

    @discardableResult
    func addManualDevice(host: DiscoveredHost) -> Bool {
        guard clientProblem(host.ip) == nil else { return false }
        let name = host.name ?? rememberedName(ip: host.ip, mac: host.mac) ?? host.ip
        let mac = host.mac.isEmpty ? nil : host.mac
        return addManaged(Device(ip: host.ip, name: name, user: "", mac: mac, viaApp: nil, enabled: true))
    }

    struct ManualGatewayConfig: Equatable {
        let deviceIP: String
        let subnetMask: String
        let gatewayIP: String
        let dns: String
    }

    func manualGatewayConfig(for ip: String) -> ManualGatewayConfig? {
        guard let lan = net.lan(containing: ip) ?? net.primary else { return nil }
        return ManualGatewayConfig(
            deviceIP: ip,
            subnetMask: Networks.string(lan.mask),
            gatewayIP: lan.address,
            dns: "1.1.1.1"
        )
    }

    func clearViaApp(_ ip: String) { store.setViaApp(ip: ip, nil) }

    enum PrepareSetupFailure: Equatable {
        case invalidIP
        case gatewayOff

        var message: String {
            switch self {
            case .invalidIP: return L.devices.errorInvalidIp
            case .gatewayOff: return L.devices.errorGatewayOff
            }
        }
    }

    func prepareSetupClient(ip: String) async -> PrepareSetupFailure? {
        guard Validate.isClientIP(ip) else { return .invalidIP }
        if !gatewayIsForwarding() { return .gatewayOff }
        pendingSetupIPs.insert(ip)
        syncClients()
        for _ in 0..<10 {
            if gatewayClientsContain(ip) { return nil }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return nil
    }

    static var gatewayOffText: String {
        L.devices.errorGatewayOff
    }
    var gatewayReady: Bool { gatewayIsForwarding() }
    func turnOnGateway() { gateway?.turnOn() }

    func cancelSetupClient(ip: String) {
        pendingSetupIPs.remove(ip)
        if !store.contains(ip) { syncClients() }
    }

    func finishSetupClient(_ d: Device) {
        pendingSetupIPs.remove(d.ip)
        _ = addManaged(d)
    }

    private func gatewayIsForwarding() -> Bool {
        guard GatewayModel.isCoreRunning(),
              let t = try? String(contentsOfFile: GatewayModel.statusPath, encoding: .utf8) else { return false }
        return t.contains("mode=vpn") || t.contains("mode=direct")
    }

    private func gatewayClientsContain(_ ip: String) -> Bool {
        guard let t = try? String(contentsOfFile: GatewayModel.statusPath, encoding: .utf8) else { return false }
        for raw in t.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            guard line.hasPrefix("clients=") else { continue }
            return line.dropFirst("clients=".count).split(whereSeparator: \.isWhitespace).map(String.init).contains(ip)
        }
        return false
    }

    func policyToggling(_ d: Device, key: String, on: Bool) -> EgressPolicy {
        var cur = d.egress ?? net.initialPolicy()
        cur.allowed.removeAll { $0.key == key }
        if on, let n = net.network(key: key) { cur.allowed.append(AllowedNet(key: n.id, name: n.title, kind: n.kind)) }
        let order = Dictionary(uniqueKeysWithValues: net.networks.enumerated().map { ($1.id, $0) })
        cur.allowed = cur.allowed.enumerated().sorted { a, b in
            let ia = order[a.element.key] ?? (1000 + a.offset), ib = order[b.element.key] ?? (1000 + b.offset)
            return ia < ib
        }.map(\.element)
        cur.allowed = cur.allowed.map { a in net.network(key: a.key).map { AllowedNet(key: $0.id, name: $0.title, kind: $0.kind) } ?? a }
        return cur
    }

    nonisolated static func allowMatchesPolicy(_ status: String?, allowedIfs: Set<String>, macEgress: String) -> Bool {
        guard let st = status, !st.isEmpty, st != "none" else { return false }
        if st == "follow" { return !macEgress.isEmpty && allowedIfs.contains(macEgress) }
        return allowedIfs.contains(st)
    }

    func setEgress(ip: String, _ policy: EgressPolicy?) {
        guard let d = managed.first(where: { $0.ip == ip }), d.egress != policy else { return }
        store.setEgress(ip: ip, policy)
        egressNotice[ip] = nil
        egressVerified[ip] = nil
        let floorHB = max(gateway?.lastHeartbeat ?? 0, floor(Date().timeIntervalSince1970))
        persist()
        guard policy != nil else {
            egressUnverified.remove(ip)
            egressWrittenAt.removeValue(forKey: ip)
            return
        }
        guard managed.first(where: { $0.ip == ip })?.hasSSHLogin == true else {
            egressUnverified.remove(ip)
            egressWrittenAt.removeValue(forKey: ip)
            return
        }
        egressWrittenAt[ip] = floorHB
        egressUnverified.insert(ip)
        Task { await verifyEgress(ip: ip) }
    }

    func verifyEgress(ip: String) async {
        guard let g = gateway, let dev = managed.first(where: { $0.ip == ip }), let policy = dev.egress, !egressChecking.contains(ip) else { return }
        guard dev.enabled, g.isOn else {
            egressNotice[ip] = .pendingGatewayOn
            return
        }
        let allowedIfs = Set(net.resolvedInterfaces(policy))
        guard !allowedIfs.isEmpty else { egressUnverified.remove(ip); return }
        egressChecking.insert(ip)
        defer { egressChecking.remove(ip) }
        let minHB = egressWrittenAt[ip] ?? 0
        var applied = false
        for _ in 0..<16 {
            g.refreshStatus()
            if g.lastHeartbeat > minHB {
                let st = g.allow[ip]
                if st == "none" || g.badVia.contains(ip) { break }
                if Self.allowMatchesPolicy(st, allowedIfs: allowedIfs, macEgress: g.egress) {
                    applied = true
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        var probe: PublicIP.Probe?
        if applied {
            for attempt in 0..<2 {
                let p = await PublicIP.fetch(user: dev.user, host: dev.ip)
                probe = p
                if case .address = p { break }
                if !PublicIP.isConnectionFailure(p) { break }
                if attempt == 0 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            }
        }
        guard let cur = managed.first(where: { $0.ip == ip }), cur.egress == policy else {
            if managed.first(where: { $0.ip == ip })?.egress != nil { Task { await verifyEgress(ip: ip) } }
            return
        }
        egressUnverified.remove(ip)
        switch probe {
        case .address(let addr):
            egressVerified[ip] = addr
            egressNotice[ip] = nil
            setPublicIP(ip, .value(addr))
        case .reachable:
            egressVerified[ip] = nil
            egressNotice[ip] = nil
            setPublicIP(ip, .reachable)
        case .noTools:
            egressVerified[ip] = nil
            egressNotice[ip] = .noProbeTools
            setPublicIP(ip, .noTools)
        case .sshFailed:
            egressVerified[ip] = nil
            egressNotice[ip] = .sshFailed
            setPublicIP(ip, .unreachable)
        default:
            store.setEgress(ip: ip, nil)
            persist()
            egressNotice[ip] = g.badVia.contains(ip) ? .revertedUnavailable : .revertedUnreachable
            setPublicIP(ip, .unreachable)
        }
    }

    func egressUnavailable(_ d: Device) -> Bool {
        guard let e = d.egress else { return false }
        return net.loaded && net.resolvedInterfaces(e).isEmpty
    }

    func egressNow(_ d: Device) -> String? {
        guard d.enabled, d.egress != nil, let st = gateway?.allow[d.ip] else { return nil }
        if st == "none" { return nil }
        if st == "follow" {
            return L.devices.routeSameAsMac + (net.macEgress.map { L.devices.routeViaSuffix($0.title) } ?? "")
        }
        return net.networks.first(where: { $0.iface == st }).map { L.common.quoted($0.title) } ?? st
    }

    func remove(ip: String) {
        if let d = store.devices.first(where: { $0.ip == ip }) {
            knownUsers.remember(ip: d.ip, user: d.user, mac: d.mac, name: d.name)
        }
        store.remove(ip: ip)
        persist()
    }

    var anyEnabled: Bool { managed.contains { $0.enabled } }
    var allEnabled: Bool { !managed.isEmpty && managed.allSatisfy(\.enabled) }

    func setEnabled(ip: String, _ on: Bool) {
        store.setEnabled(ip: ip, on)
        persist()
        if !on { setPublicIP(ip, .idle) }
        if on { startGatewayIfNeeded() }
    }

    func enableAll() {
        for d in store.devices { store.setEnabled(ip: d.ip, true) }
        persist()
        startGatewayIfNeeded()
    }

    func disableAll() {
        for d in store.devices { store.setEnabled(ip: d.ip, false) }
        persist()
        for d in managed { setPublicIP(d.ip, .idle) }
    }

    func startGatewayIfNeeded() {
        guard let g = gateway else { return }
        if !g.isOn && g.phase != .starting && g.phase != .stopping { g.turnOn() }
    }

    func setupBusy(for ip: String) -> Bool {
        guard let s = session, s.ip == ip else { return false }
        return s.stage == .checking || s.stage == .running
    }

    func activity(for ip: String) -> DeviceActivity? { activities[ip] }

    func setActivity(ip: String, _ a: DeviceActivity) { activities[ip] = a }

    func pingAll() async {
        let list = managed.map { $0.ip }
        guard !list.isEmpty else { return }
        await withTaskGroup(of: (String, Bool).self) { g in
            for ip in list { g.addTask { (ip, await Proc.run("/sbin/ping", ["-c", "1", "-t", "1", ip], timeout: 2).code == 0) } }
            for await (ip, ok) in g where store.contains(ip) {
                if states[ip]?.reachable != ok {
                    states[ip, default: DeviceState()].reachable = ok
                }
            }
        }
    }

    var canShowPublic: Bool { gateway.map { $0.phase == .vpn || $0.phase == .direct } ?? false }

    func canShowPublic(for ip: String) -> Bool {
        guard let d = managed.first(where: { $0.ip == ip }), d.enabled, d.hasSSHLogin else { return false }
        if canShowPublic { return true }
        return gateway?.phase == .blocked && d.egress != nil && gateway?.badVia.contains(ip) == false
    }

    private func setPublicIP(_ ip: String, _ next: PublicIPView) {
        if states[ip]?.publicIP != next {
            states[ip, default: DeviceState()].publicIP = next
        }
    }

    func gatewayPhaseChanged(_ phase: GatewayModel.Phase) {
        switch phase {
        case .off, .stopping: for d in managed { setPublicIP(d.ip, .idle) }
        case .blocked:
            for d in managed {
                setPublicIP(d.ip, d.enabled ? (d.egress != nil ? .checking : .unreachable) : .idle)
            }
            Task { await refreshAllPublic(force: true) }
        case .vpn, .direct:
            Task {
                await refreshAllPublic(force: true)
                for ip in egressUnverified { await verifyEgress(ip: ip) }
            }
        case .starting, .stale: break
        }
    }

    func refreshAllPublic(force: Bool) async {
        for d in managed where d.enabled { await refreshPublic(d.ip, force: force) }
    }

    func refreshPublic(_ ip: String, force: Bool = true) async {
        guard canShowPublic(for: ip), let dev = managed.first(where: { $0.ip == ip }), !inFlight.contains(ip) else { return }
        inFlight.insert(ip)
        let cur = state(ip).publicIP
        if force || cur == .idle {
            if case .value = cur { } else { setPublicIP(ip, .checking) }
        }
        let r = await PublicIP.fetch(user: dev.user, host: dev.ip)
        inFlight.remove(ip)
        guard store.contains(ip) else { return }
        guard canShowPublic(for: ip) else { setPublicIP(ip, .idle); return }
        setPublicIP(ip, PublicIPView(r))
    }

    func publicLine(_ ip: String) -> String {
        if managed.first(where: { $0.ip == ip })?.enabled == false { return "—" }
        switch state(ip).publicIP {
        case .idle: return "—"
        case .checking: return L.common.checking
        case .value(let v): return v
        case .reachable: return L.common.internetOnline
        case .noTools: return L.common.cannotCheck
        case .unreachable: return L.common.internetOffline
        }
    }

    func loginCandidates(ip: String, mac: String?, hostname: String?) -> [String] {
        LoginCandidates.resolve(ip: ip, mac: mac, hostname: hostname, managed: managed, known: knownUsers)
    }

    func rememberedName(ip: String, mac: String?) -> String? { knownUsers.name(ip: ip, mac: mac) }

    func rememberUser(ip: String, user: String, mac: String?, name: String?) {
        knownUsers.remember(ip: ip, user: user, mac: mac, name: name)
    }

    private func openSession(mode: SetupSession.Mode, ip: String, mac: String?, hostname: String?, fallbackName: String, preferredUser: String? = nil) {
        var cands = loginCandidates(ip: ip, mac: mac, hostname: hostname)
        if let u = preferredUser, Validate.isUser(u) {
            cands.removeAll { $0 == u }
            cands.insert(u, at: 0)
        }
        let name = fallbackName
        session = SetupSession(mode: mode, ip: ip, user: cands.first ?? "", name: name, mac: mac, candidates: cands, owner: self)
    }

    func beginSetup(host: DiscoveredHost) {
        let n = host.name ?? rememberedName(ip: host.ip, mac: host.mac) ?? host.ip
        openSession(mode: .setup, ip: host.ip, mac: host.mac, hostname: host.name, fallbackName: n)
    }
    func beginSetup(device d: Device) {
        openSession(mode: .setup, ip: d.ip, mac: d.mac, hostname: d.name, fallbackName: d.name, preferredUser: d.user)
    }
    func beginRollback(device d: Device) {
        openSession(mode: .rollback, ip: d.ip, mac: d.mac, hostname: d.name, fallbackName: d.name, preferredUser: d.user)
    }
    func beginAdopt(host: DiscoveredHost) {
        let n = host.name ?? rememberedName(ip: host.ip, mac: host.mac) ?? host.ip
        openSession(mode: .adopt, ip: host.ip, mac: host.mac, hostname: host.name, fallbackName: n)
    }
}

@MainActor
final class SetupSession: ObservableObject, Identifiable {
    enum Mode { case setup, rollback, adopt }
    enum Stage: Equatable { case credentials, checking, review, running, done, failed }
    struct Step: Identifiable, Equatable { var id: Int; var title: String; var state: StepState }
    enum StepState: Equatable { case pending, running, done, failed }

    let id = UUID()
    let mode: Mode
    let ip: String
    let mac: String?
    let candidates: [String]
    @Published var user: String
    @Published var name: String
    @Published var password = ""
    @Published private(set) var needsPassword = false
    @Published private(set) var loginUnknown = false
    @Published private(set) var authHint: String?
    @Published private(set) var stage: Stage = .credentials
    private var didProbe = false
    @Published private(set) var steps: [Step] = []
    @Published private(set) var info: PreflightInfo?
    @Published private(set) var errorText: String?
    @Published private(set) var doneText: String?
    @Published private(set) var gatewayOff = false
    @Published private(set) var gatewayStarting = false
    private var errorIsGatewayOff = false
    @Published private(set) var canRetryWithPassword = false
    private weak var owner: DevicesModel?
    private var engine: SetupEngine?
    private var probedUser: String?

    init(mode: Mode, ip: String, user: String, name: String, mac: String?, candidates: [String] = [], owner: DevicesModel?) {
        self.mode = mode; self.ip = ip; self.user = user; self.name = name; self.mac = mac
        self.candidates = candidates; self.owner = owner
        self.loginUnknown = candidates.isEmpty && !Validate.isUser(user)
    }

    func testSet(stage: Stage, steps: [Step] = [], info: PreflightInfo? = nil, error: String? = nil, done: String? = nil, needsPassword: Bool = true, authHint: String? = nil,
                 gatewayOff: Bool = false, canRetryWithPassword: Bool = false) {
        self.stage = stage; self.steps = steps; self.info = info; self.errorText = error; self.doneText = done
        self.gatewayOff = gatewayOff; self.canRetryWithPassword = canRetryWithPassword
        self.needsPassword = needsPassword; self.authHint = authHint
        didProbe = true
    }

    var canClose: Bool { stage != .checking && stage != .running }
    var gatewayAddress: String? {
        (owner?.net.lan(containing: ip)
         ?? Networks.lanSubnets(Networks.interfaces()).first(where: { $0.contains(ip) })
         ?? owner?.net.primary
         ?? Networks.quickPrimary())?.address
    }

    var userOK: Bool { Validate.isUser(user) }

    private func makeEngine() -> SetupEngine? {
        guard let gw = gatewayAddress else { errorText = L.setup.errorNoLocalAddress; errorIsGatewayOff = false; stage = .failed; return nil }
        guard let sp = Bundle.main.url(forResource: "device-setup", withExtension: "sh"), let script = try? Data(contentsOf: sp) else {
            errorText = L.setup.errorMissingDeviceScript; errorIsGatewayOff = false; stage = .failed; return nil
        }
        let key: String?
        if mode == .rollback {
            key = SSHExec.publicKeyFile().flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        } else {
            let keyPath = SSHExec.publicKeyFile() ?? (SSHExec.identityFile + ".pub")
            guard let k = try? String(contentsOfFile: keyPath, encoding: .utf8) else {
                errorText = L.setup.errorMissingPubKeyAtPath(path: keyPath); errorIsGatewayOff = false; stage = .failed; return nil
            }
            key = k
        }
        guard let e = SetupEngine(user: user, host: ip, gw: gw, password: password, script: script, pubKey: key) else {
            errorText = L.setup.errorInvalidParams; errorIsGatewayOff = false; stage = .failed; return nil
        }
        return e
    }

    private func applyProbe(_ e: SetupEngine, _ i: PreflightInfo) {
        info = i
        probedUser = user
        needsPassword = !(e.useKey && i.sudoNoPass)
        loginUnknown = false
        if e.useKey && i.sudoNoPass {
            authHint = L.setup.authHintKeyNoPassword(user: user)
        } else if e.useKey && !i.sudoNoPass {
            authHint = L.setup.authHintKeyNeedsSudo(user: user)
        } else {
            authHint = nil
        }
        owner?.rememberUser(ip: ip, user: user, mac: mac, name: name)
    }

    func probe() {
        guard (mode == .setup || mode == .rollback), stage == .credentials, !didProbe else { return }
        didProbe = true
        errorText = nil
        errorIsGatewayOff = false
        var users = candidates
        if userOK, !users.contains(user) { users.insert(user, at: 0) }
        if users.isEmpty {
            loginUnknown = true
            needsPassword = false
            authHint = L.setup.usernameDetectFailedPrompt
            return
        }
        stage = .checking
        Task { await probeUsers(users) }
    }

    private func probeUsers(_ users: [String]) async {
        var failed: [(String, SetupError)] = []
        for u in users {
            user = u
            guard let e = makeEngine() else { engine = nil; return }
            engine = e
            let r = await e.preflight()
            switch r {
            case .success(let i):
                applyProbe(e, i)
                if mode == .setup, let b = i.blocker { errorText = b; errorIsGatewayOff = false; stage = .credentials; return }
                if mode == .setup && !needsPassword { stage = .review } else { stage = .credentials }
                return
            case .failure(let err):
                failed.append((u, err))
            }
        }
        engine = nil
        loginUnknown = true
        needsPassword = true
        let names = failed.map(\.0).joined(separator: ", ")
        authHint = L.setup.usernameDetectFailedPrompt
        errorIsGatewayOff = false
        if failed.allSatisfy({ $0.1.isKeyRejected }) && !names.isEmpty {
            errorText = L.setup.errorKeyRejectedUsers(users: names)
        } else if let first = failed.first {
            errorText = failed.count == 1 ? first.1.message : failed.map { "\($0.0): \($0.1.message)" }.joined(separator: "\n")
        }
        stage = .credentials
    }

    func connect() {
        guard mode == .setup, userOK else { return }
        guard let e = makeEngine() else { return }
        engine = e
        errorText = nil
        errorIsGatewayOff = false
        stage = .checking
        Task {
            let r = await e.preflight()
            switch r {
            case .failure(let err): errorText = err.message; stage = .credentials
            case .success(let i):
                applyProbe(e, i)
                if let b = i.blocker { errorText = b; stage = .credentials }
                else if e.sudoPasswordMissing { errorText = SetupEngine.sudoPasswordNeeded; stage = .credentials }
                else if let bad = await e.checkSudoPassword() {
                    errorText = bad; password = ""; needsPassword = true; stage = .credentials
                }
                else { refreshGateway(); stage = .review }
            }
        }
    }

    func start() {
        guard mode == .setup, stage == .review, let e = engine else { return }
        refreshGateway()
        if gatewayOff { errorText = DevicesModel.gatewayOffText; errorIsGatewayOff = true; return }
        errorText = nil
        errorIsGatewayOff = false
        steps = e.applyStepTitles.enumerated().map { Step(id: $0.offset, title: $0.element, state: .pending) }
        stage = .running
        Task {
            if let failure = await owner?.prepareSetupClient(ip: ip) {
                errorText = failure.message
                gatewayOff = failure == .gatewayOff
                errorIsGatewayOff = failure == .gatewayOff
                finish(.failed)
                return
            }
            let r = await e.apply { [weak self] i, done in
                Task { @MainActor in self?.mark(i, done: done) }
            }
            switch r {
            case .success:
                owner?.finishSetupClient(Device(ip: ip, name: name.isEmpty ? ip : name, user: user, mac: mac, viaApp: true))
                doneText = L.setup.doneApplied
                finish(.done)
            case .failure(let err):
                owner?.cancelSetupClient(ip: ip)
                errorText = err.message
                errorIsGatewayOff = false
                canRetryWithPassword = err.isSudoPasswordProblem
                finish(.failed)
            }
        }
    }

    func rollback() {
        guard mode == .rollback, stage == .credentials, userOK else { return }
        if needsPassword && password.isEmpty { return }
        guard let e = makeEngine() else { return }
        let sameProbed = (probedUser == user && info != nil)
        if sameProbed && info?.sudoNoPass == true && password.isEmpty {
            e.passwordlessSudo = true
        }
        engine = e
        steps = e.rollbackStepTitles.enumerated().map { Step(id: $0.offset, title: $0.element, state: .pending) }
        errorText = nil
        errorIsGatewayOff = false
        canRetryWithPassword = false
        stage = .running
        Task {
            if !sameProbed {
                let pr = await e.preflight()
                switch pr {
                case .success(let i):
                    applyProbe(e, i)
                    if e.sudoPasswordMissing {
                        errorText = SetupEngine.sudoPasswordNeeded
                        needsPassword = true
                        password = ""
                        engine = nil
                        steps = []
                        stage = .credentials
                        return
                    }
                case .failure(let err):
                    errorText = err.message
                    canRetryWithPassword = err.isSudoPasswordProblem
                    finish(.failed)
                    return
                }
            }
            let r = await e.rollback { [weak self] i, done in
                Task { @MainActor in self?.mark(i, done: done) }
            }
            switch r {
            case .success:
                owner?.clearViaApp(ip)
                owner?.remove(ip: ip)
                doneText = L.setup.doneRolledBack
                finish(.done)
            case .failure(let err):
                errorText = err.message
                canRetryWithPassword = err.isSudoPasswordProblem
                finish(.failed)
            }
        }
    }

    func adopt() {
        guard mode == .adopt, userOK else { return }
        owner?.addManaged(Device(ip: ip, name: name.isEmpty ? ip : name, user: user, mac: mac, viaApp: nil))
        owner?.session = nil
    }

    private func mark(_ i: Int, done: Bool) {
        guard steps.indices.contains(i) else { return }
        steps[i].state = done ? .done : .running
        publishActivity()
    }

    private func refreshGateway() {
        guard mode == .setup, let o = owner else { return }
        gatewayOff = !o.gatewayReady
        if !gatewayOff && errorIsGatewayOff { errorText = nil; errorIsGatewayOff = false }
    }

    func enableGateway() {
        guard let o = owner, !gatewayStarting else { return }
        o.turnOnGateway()
        gatewayStarting = true
        Task {
            for _ in 0..<240 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if o.gatewayReady { break }
            }
            gatewayStarting = false
            let wasGatewayOffError = errorIsGatewayOff
            refreshGateway()
            if stage == .failed && !gatewayOff && wasGatewayOffError {
                errorText = nil; errorIsGatewayOff = false; steps = []; stage = engine == nil ? .credentials : .review
            }
        }
    }

    func backToCredentials() {
        guard stage == .failed || stage == .review else { return }
        canRetryWithPassword = false
        errorIsGatewayOff = false
        password = ""; needsPassword = true; errorText = nil; steps = []; engine = nil
        stage = .credentials
    }

    private func finish(_ s: Stage) {
        if s == .failed { for k in steps.indices where steps[k].state == .running { steps[k].state = .failed } }
        password = ""
        engine = nil
        stage = s
        publishActivity()
    }

    private func publishActivity() {
        owner?.setActivity(ip: ip, DeviceActivity(mode: mode, errorText: errorText, failed: stage == .failed))
    }

    func close() {
        guard canClose else { return }
        password = ""
        owner?.session = nil
    }

    static func runRollbackSelfTests() -> Int {
        var failures = 0
        func check(_ n: String, _ c: Bool) {
            if c { fputs("self-test-setup: ok \(n)\n", stderr) } else { failures += 1; fputs("self-test-setup: FAIL \(n)\n", stderr) }
        }
        guard Bundle.main.url(forResource: "device-setup", withExtension: "sh") != nil else {
            return 0
        }
        let fm = FileManager.default
        let td = fm.temporaryDirectory.appendingPathComponent("dg-rb-session-\(UUID().uuidString)")
        let sshDir = td.appendingPathComponent("ssh")
        let mockSSH = td.appendingPathComponent("mock-ssh.sh")
        let logFile = td.appendingPathComponent("calls.log")
        let nopassFlag = td.appendingPathComponent("nopass")
        try? fm.createDirectory(at: sshDir, withIntermediateDirectories: true)
        fm.createFile(atPath: sshDir.appendingPathComponent("id_ed25519").path, contents: Data("k".utf8))
        let mockScript = """
        #!/bin/bash
        args=("$@")
        remote="${args[$((${#args[@]}-1))]}"
        stdin_line="$(head -1)"
        printf '%s|%s\\n' "$remote" "$stdin_line" >> '\(logFile.path)'
        case "$remote" in
          true) exit 0 ;;
          "bash -s -- preflight"*)
            if [ -f '\(nopassFlag.path)' ]; then sn=1; else sn=0; fi
            printf 'hostname=lab2\\nos=Ubuntu\\nuser=bob\\nnm_active=1\\nsudo_nopasswd=%s\\ngw_ping=0\\nvia_gw=1\\nbackup=1\\nprofiles_n=0\\n' "$sn"
            exit 0 ;;
          "env LC_ALL=C sudo -n /usr/local/sbin/waygate-setup rollback")
            if [ -f '\(nopassFlag.path)' ]; then exit 0; fi
            echo "sudo: a password is required" >&2; exit 1 ;;
          "env LC_ALL=C sudo -S -p '' /usr/local/sbin/waygate-setup rollback")
            if [ "$stdin_line" = "GoodSudoPW" ]; then exit 0; fi
            echo "sudo: 1 incorrect password attempt" >&2; exit 1 ;;
          *) echo "unexpected: $remote" >&2; exit 99 ;;
        esac
        """
        try? Data(mockScript.utf8).write(to: mockSSH)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSSH.path)

        let prevBin = SSHExec.binary
        let prevDir = SSHExec.sshDirOverride
        let prevId = SSHExec.identityOverride
        let prevPoll = SetupEngine.defaultPollInterval
        SSHExec.binary = mockSSH.path
        SSHExec.sshDirOverride = sshDir.path
        SSHExec.identityOverride = nil
        SetupEngine.defaultPollInterval = 0.02
        defer {
            SSHExec.binary = prevBin
            SSHExec.sshDirOverride = prevDir
            SSHExec.identityOverride = prevId
            SetupEngine.defaultPollInterval = prevPoll
            try? fm.removeItem(at: td)
        }

        func pump(until cond: () -> Bool, timeout: TimeInterval = 5) -> Bool {
            let dl = Date().addingTimeInterval(timeout)
            while !cond() && Date() < dl {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            return cond()
        }

        let gw = GatewayModel(testBase: td.appendingPathComponent("app"))
        let dm = DevicesModel(gateway: gw, passive: true)
        let lan = LANSubnet(iface: "en0", address: "192.168.1.111", net: Networks.int("192.168.1.0")!, mask: Networks.int("255.255.255.0")!)
        let lan2 = LANSubnet(iface: "en5", address: "10.20.0.1", net: Networks.int("10.20.0.0")!, mask: Networks.int("255.255.255.0")!)
        dm.testSetNetworks(NetworkSnapshot(lans: [lan, lan2], primary: lan, router: "192.168.1.1", networks: [], macEgressIface: "en0", loaded: true))
        let multiLanSession = SetupSession(mode: .setup, ip: "10.20.0.42", user: "bob", name: "usb-box", mac: nil, candidates: [], owner: dm)
        check("session: with multiple LANs, picks Mac IP in device subnet rather than primary",
              multiLanSession.gatewayAddress == "10.20.0.1")
        dm.addManaged(Device(ip: "192.168.1.120", name: "lab2", user: "bob", mac: nil, viaApp: true))

        let s1 = SetupSession(mode: .rollback, ip: "192.168.1.120", user: "bob", name: "lab2", mac: nil, candidates: ["bob"], owner: dm)
        s1.probe()
        let p1 = pump(until: { s1.stage == .credentials })
        check("session rollback: probe without .pub and gw_ping=0 asks sudo password without setup blocker",
              p1 && s1.needsPassword && s1.errorText == nil && s1.user == "bob")

        s1.password = "WrongPW"
        s1.rollback()
        let f1 = pump(until: { s1.stage == .failed })
        check("session rollback: wrong sudo password enables canRetryWithPassword",
              f1 && s1.canRetryWithPassword && (s1.errorText?.contains("Incorrect sudo password") ?? false))

        s1.backToCredentials()
        s1.password = "GoodSudoPW"
        s1.rollback()
        let d1 = pump(until: { s1.stage == .done })
        let calls1 = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        check("session rollback: entered password passed to sudo -S and rollback succeeded",
              d1 && calls1.contains("env LC_ALL=C sudo -S -p '' /usr/local/sbin/waygate-setup rollback|GoodSudoPW")
              && !calls1.contains("sudo -n ") && !dm.managed.contains(where: { $0.ip == "192.168.1.120" }))

        fm.createFile(atPath: nopassFlag.path, contents: Data())
        try? Data().write(to: logFile)
        dm.addManaged(Device(ip: "192.168.1.121", name: "lab3", user: "bob", mac: nil, viaApp: true))
        let s2 = SetupSession(mode: .rollback, ip: "192.168.1.121", user: "bob", name: "lab3", mac: nil, candidates: ["bob"], owner: dm)
        s2.probe()
        let p2 = pump(until: { s2.stage == .credentials })
        check("session rollback: with sudo -n, password is not required", p2 && !s2.needsPassword)
        s2.rollback()
        let d2 = pump(until: { s2.stage == .done })
        let calls2 = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        check("session rollback: with sudo -n, rollback runs without password", d2 && calls2.contains("env LC_ALL=C sudo -n /usr/local/sbin/waygate-setup rollback"))

        return failures
    }
}
