import SwiftUI
import AppKit

enum SidebarID: Hashable {
    case mac
    case managed(String)
    case found(String)

    var rawValue: String {
        switch self {
        case .mac: return "mac"
        case .managed(let ip): return "m:\(ip)"
        case .found(let ip): return "f:\(ip)"
        }
    }

    init?(rawValue: String) {
        if rawValue == "mac" { self = .mac; return }
        if rawValue.hasPrefix("m:"), rawValue.count > 2 { self = .managed(String(rawValue.dropFirst(2))); return }
        if rawValue.hasPrefix("f:"), rawValue.count > 2 { self = .found(String(rawValue.dropFirst(2))); return }
        return nil
    }
}

enum DeviceStatus {
    static func text(enabled: Bool, reachable: Bool?) -> String {
        if !enabled { return L.device.statusOffLower }
        if reachable == nil { return L.common.checking }
        return reachable == true ? L.device.statusOnlineLower : L.device.statusOfflineLower
    }

    static func dot(enabled: Bool, reachable: Bool?) -> Color {
        if !enabled { return .gray }
        if reachable == true { return .green }
        if reachable == false { return .orange }
        return .gray
    }
}

private struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { configure(v.window) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { configure(v.window) }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { configure(nsView.window) }
    }

    private func configure(_ win: NSWindow?) {
        guard let win else { return }
        if !win.titlebarAppearsTransparent { win.titlebarAppearsTransparent = true }
        if win.titlebarSeparatorStyle != .none { win.titlebarSeparatorStyle = .none }
        if let root = win.contentView {
            softenSplitDividers(in: root)
        }
    }

    private func softenSplitDividers(in view: NSView) {
        if NSStringFromClass(type(of: view)) == "NSSplitDividerView" {
            if view.alphaValue != 0.18 { view.alphaValue = 0.18 }
        }
        for sub in view.subviews { softenSplitDividers(in: sub) }
    }
}

private struct LegacyWindowChromeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content
                .toolbarBackground(.hidden, for: .windowToolbar)
                .background(WindowChromeConfigurator())
        }
    }
}

private struct DetailBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content.background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        }
    }
}

private struct DetailScrollStyle: ViewModifier {
    func body(content: Content) -> some View {
        let wide = content.frame(maxWidth: .infinity, maxHeight: .infinity)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            wide.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            wide
        }
        #else
        wide
        #endif
    }
}

private struct LiquidGlassSidebarToggleModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.toolbar(removing: .sidebarToggle)
        } else {
            content
        }
    }
}

private struct LiquidGlassDetailToggleModifier: ViewModifier {
    @ObservedObject private var lang = LanguageManager.shared

    func body(content: Content) -> some View {
        let _ = lang.language
        if #available(macOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .navigation) {
                    Button {
                        NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
                    } label: {
                        Label(L.sidebar.title, systemImage: "sidebar.leading")
                    }
                    .help(L.sidebar.toggleHelp)
                }
            }
        } else {
            content
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: GatewayModel
    @ObservedObject var devices: DevicesModel
    var fixedSelection: SidebarID? = nil
    @ObservedObject private var lang = LanguageManager.shared
    @AppStorage("sidebar.selection") private var storedSelection = "mac"
    @State private var selection: SidebarID? = .mac
    @State private var manualAdd = false
    @State private var removing: Device?
    @State private var manualGuide: ManualGuideTarget?

    var body: some View {
        let _ = lang.language
        NavigationSplitView {
            SidebarView(devices: devices, model: model, selection: $selection, manualAdd: $manualAdd)
                .modifier(LiquidGlassSidebarToggleModifier())
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
        } detail: {
            detailPane
                .frame(minWidth: 560, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity, alignment: .topLeading)
                .navigationTitle(detailTitle)
                .toolbar {
                    if let d = selectedSSHDevice, let url = d.sshURL {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Label(L.main.terminal, systemImage: "terminal")
                            }
                            .help(L.main.terminalHelp(user: d.user, ip: d.ip))
                        }
                    }
                }
                .modifier(DetailBackgroundModifier())
                .modifier(LiquidGlassDetailToggleModifier())
        }
        .frame(maxWidth: 1000)
        .modifier(LegacyWindowChromeModifier())
        .onAppear { restoreSelection() }
        .onChange(of: selection) { new in
            if fixedSelection == nil, let new { storedSelection = new.rawValue }
        }
        .onChange(of: devices.managed) { _ in reconcileSelection() }
        .onChange(of: devices.discoveredUnmanaged.map(\.ip).joined()) { _ in reconcileSelection() }
        .sheet(item: $removing) { d in
            RemoveDeviceSheet(device: d, devices: devices, onClose: { removing = nil })
        }
        .sheet(isPresented: $manualAdd) {
            ManualAddSheet(devices: devices, onClose: { manualAdd = false })
        }
        .sheet(item: $manualGuide) { target in
            ManualSetupGuideSheet(target: target, devices: devices, gateway: model, onClose: { manualGuide = nil })
        }
        .sheet(item: $devices.session) { s in SetupSheet(session: s) }
    }

    private var selectedSSHDevice: Device? {
        guard case .managed(let ip) = selection,
              let d = devices.managed.first(where: { $0.ip == ip }),
              d.sshURL != nil else { return nil }
        return d
    }

    private var detailTitle: String {
        switch selection ?? .mac {
        case .mac:
            return L.common.thisMac
        case .managed(let ip):
            return devices.managed.first(where: { $0.ip == ip })?.name ?? "Waygate"
        case .found(let ip):
            if let h = devices.discoveredUnmanaged.first(where: { $0.ip == ip }) {
                return h.name ?? h.ip
            }
            return "Waygate"
        }
    }

    @ViewBuilder var detailPane: some View {
        switch selection ?? .mac {
        case .mac:
            MacDetailView(model: model, devices: devices)
        case .managed(let ip):
            if let d = devices.managed.first(where: { $0.ip == ip }) {
                ManagedDetailView(
                    device: d,
                    devices: devices,
                    gateway: model,
                    askRemove: { removing = d },
                    onOpenGuide: { manualGuide = $0 }
                )
            } else {
                EmptyDetailView(devices: devices)
            }
        case .found(let ip):
            if let h = devices.discoveredUnmanaged.first(where: { $0.ip == ip }) {
                FoundDetailView(
                    host: h,
                    devices: devices,
                    onOpenGuide: { manualGuide = $0 }
                )
            } else {
                EmptyDetailView(devices: devices)
            }
        }
    }

    private func restoreSelection() {
        if let fixedSelection {
            selection = fixedSelection
        } else if let s = SidebarID(rawValue: storedSelection) {
            selection = s
        } else {
            selection = .mac
        }
        reconcileSelection()
    }

    private func reconcileSelection() {
        switch selection {
        case .managed(let ip):
            if devices.managed.contains(where: { $0.ip == ip }) { return }
            if devices.discoveredUnmanaged.contains(where: { $0.ip == ip }) {
                selection = .found(ip); return
            }
            selection = .mac
        case .found(let ip):
            if devices.managed.contains(where: { $0.ip == ip }) {
                selection = .managed(ip); return
            }
            if devices.discoveredUnmanaged.contains(where: { $0.ip == ip }) { return }
            selection = .mac
        case .mac, .none:
            if selection == nil { selection = .mac }
        }
    }
}

struct SidebarView: View {
    @ObservedObject var devices: DevicesModel
    @ObservedObject var model: GatewayModel
    @ObservedObject private var lang = LanguageManager.shared
    @Binding var selection: SidebarID?
    @Binding var manualAdd: Bool
    @State private var managedExpanded: Bool = UserDefaults.standard.object(forKey: "sidebar.managedExpanded") as? Bool ?? true
    @State private var othersExpanded: Bool = UserDefaults.standard.object(forKey: "sidebar.othersExpanded") as? Bool ?? true

    var body: some View {
        let _ = lang.language
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SidebarRowContainer(
                    selected: (selection ?? .mac) == .mac,
                    onSelect: { selection = .mac }
                ) {
                    MacSidebarRow(model: model, devices: devices)
                }

                SidebarCollapsibleSection(
                    title: L.sidebar.myComputers,
                    expanded: $managedExpanded,
                    accessory: { EmptyView() }
                ) {
                    ForEach(devices.managed) { d in
                        let id = SidebarID.managed(d.ip)
                        SidebarRowContainer(
                            selected: (selection ?? .mac) == id,
                            onSelect: { selection = id }
                        ) {
                            ManagedSidebarRow(device: d, devices: devices)
                        }
                        .contextMenu {
                            if let url = d.sshURL {
                                Button {
                                    NSWorkspace.shared.open(url)
                                } label: {
                                    Label(L.sidebar.openInTerminal, systemImage: "terminal")
                                }
                                Divider()
                            }
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(d.ip, forType: .string)
                            } label: {
                                Label(L.sidebar.copyIpAddress, systemImage: "doc.on.doc")
                            }
                        }
                    }
                    AddByIPSidebarRow(action: { manualAdd = true })
                }

                SidebarCollapsibleSection(
                    title: L.sidebar.otherDevices,
                    expanded: $othersExpanded,
                    accessory: {
                        SidebarRefreshButton(scanning: devices.scanning) {
                            Task { await devices.scan() }
                        }
                    }
                ) {
                    let others = devices.discoveredUnmanaged
                    if others.isEmpty {
                        Text(devices.scanning
                             ? L.sidebar.scanningNetwork
                             : L.sidebar.noOtherDevices)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(others) { h in
                            let id = SidebarID.found(h.ip)
                            SidebarRowContainer(
                                selected: (selection ?? .mac) == id,
                                onSelect: { selection = id }
                            ) {
                                FoundSidebarRow(host: h, router: devices.net.router)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 14)
        }
        .modifier(DetailScrollStyle())
        .onChange(of: managedExpanded) { UserDefaults.standard.set($0, forKey: "sidebar.managedExpanded") }
        .onChange(of: othersExpanded) { UserDefaults.standard.set($0, forKey: "sidebar.othersExpanded") }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let n = devices.notice {
                    NoticeBanner(text: n, color: .orange)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                }
                SidebarFooterBar()
            }
        }
    }
}

private struct SidebarIconBadge: View {
    let icon: String
    let tint: Color
    var iconOpacity: Double = 1.0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(tint.opacity(colorScheme == .dark ? 0.18 : 0.12))
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(tint.opacity(colorScheme == .dark ? 0.28 : 0.18), lineWidth: 0.5)
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(tint.opacity(iconOpacity))
        }
        .frame(width: 28, height: 28)
    }
}

private struct SidebarRowContainer<Content: View>: View {
    let selected: Bool
    let onSelect: () -> Void
    @ViewBuilder var content: () -> Content
    @State private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var fillColor: Color {
        if selected {
            return colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)
        }
        if hovered {
            return colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.04)
        }
        return .clear
    }

    var body: some View {
        content()
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(fillColor)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .onHover { hovered = $0 }
            .onTapGesture(perform: onSelect)
            .animation(.easeInOut(duration: 0.13), value: selected)
            .animation(.easeInOut(duration: 0.12), value: hovered)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarSectionHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct SidebarCollapsibleSection<Accessory: View, Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content
    @ObservedObject private var lang = LanguageManager.shared
    @State private var headerHovered = false
    @State private var measuredHeight: CGFloat = 0

    private func toggle() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            expanded.toggle()
        }
    }

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Button(action: toggle) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.primary.opacity(headerHovered ? 0.82 : 0.56))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                accessory()

                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(headerHovered ? 0.85 : 0.55))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? L.sidebar.collapseSection(title) : L.sidebar.expandSection(title))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .onHover { headerHovered = $0 }
            .animation(.easeInOut(duration: 0.12), value: headerHovered)

            VStack(alignment: .leading, spacing: 2) {
                content()
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { g in
                    Color.clear.preference(key: SidebarSectionHeightKey.self, value: g.size.height)
                }
            )
            .frame(height: expanded ? (measuredHeight > 0 ? measuredHeight : nil) : 0, alignment: .top)
            .opacity(expanded ? 1 : 0)
            .clipped()
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
            .onPreferenceChange(SidebarSectionHeightKey.self) { h in
                if h > 0, abs(h - measuredHeight) > 0.5 {
                    measuredHeight = h
                }
            }
        }
    }
}

private struct SidebarRefreshButton: View {
    let scanning: Bool
    let action: () -> Void
    @ObservedObject private var lang = LanguageManager.shared
    @State private var hovered = false

    var body: some View {
        let _ = lang.language
        Group {
            if scanning {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Button(action: action) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(hovered ? 1.0 : 0.58))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .animation(.easeInOut(duration: 0.12), value: hovered)
                .accessibilityLabel(L.sidebar.scanNetwork)
                .help(L.sidebar.scanNetworkHelp)
            }
        }
        .frame(width: 18, height: 18)
    }
}

struct MacSidebarRow: View {
    @ObservedObject var model: GatewayModel
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared

    private var iconTint: Color {
        if model.isOn && !devices.anyEnabled { return .orange }
        return model.isOn ? Color(nsColor: model.iconColor) : .secondary
    }

    var subtitle: String {
        switch model.phase {
        case .starting: return L.common.starting
        case .stopping: return L.common.stopping
        case .off: return L.sidebar.gatewayOff
        case .stale: return L.sidebar.serviceNotResponding
        case .blocked: return L.sidebar.noVpnBlocked
        case .vpn:
            return devices.anyEnabled ? L.sidebar.gatewayOnVpn : L.common.offForAll
        case .direct:
            return devices.anyEnabled ? L.sidebar.gatewayOn : L.common.offForAll
        }
    }

    var body: some View {
        let _ = lang.language
        HStack(spacing: 10) {
            SidebarIconBadge(icon: "laptopcomputer", tint: iconTint)
            VStack(alignment: .leading, spacing: 1) {
                Text(L.common.thisMac)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct AddByIPSidebarRow: View {
    let action: () -> Void
    @ObservedObject private var lang = LanguageManager.shared
    @State private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = lang.language
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? (colorScheme == .dark ? 0.14 : 0.10) : (colorScheme == .dark ? 0.06 : 0.05)))
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(hovered ? 0.24 : 0.10), lineWidth: 0.5)
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(hovered ? 1.0 : 0.55))
                }
                .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 1) {
                    Text(L.sidebar.addComputer)
                        .foregroundStyle(Color.primary.opacity(hovered ? 1.0 : 0.55))
                        .lineLimit(1)
                    Text(L.sidebar.addComputerSubtitle)
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(hovered ? 0.8 : 0.42))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .animation(.easeInOut(duration: 0.12), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(L.sidebar.addComputerHelp)
    }
}

struct ManagedSidebarRow: View {
    let device: Device
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        let _ = lang.language
        let st = devices.state(device.ip)
        let status = DeviceStatus.text(enabled: device.enabled, reachable: st.reachable)
        let dotColor = DeviceStatus.dot(enabled: device.enabled, reachable: st.reachable)
        let iconTint: Color = device.enabled ? dotColor : .secondary

        HStack(spacing: 10) {
            SidebarIconBadge(
                icon: DeviceIcon.symbol(name: device.name, ssh: device.hasSSHLogin),
                tint: iconTint
            )
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text("\(device.ip) · \(status)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Toggle("", isOn: Binding(
                get: { device.enabled },
                set: { devices.setEnabled(ip: device.ip, $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .help(device.enabled
                  ? L.sidebar.deviceToggleOnHelp
                  : L.sidebar.deviceToggleOffHelp)
        }
    }
}

struct FoundSidebarRow: View {
    let host: DiscoveredHost
    let router: String?
    @ObservedObject private var lang = LanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = lang.language
        let isRouter = host.ip == router
        let icon = DeviceIcon.symbol(name: host.name, ssh: host.ssh, isRouter: isRouter)
        let suffix: String = {
            if isRouter { return L.sidebar.badgeRouter }
            return host.ssh ? L.sidebar.badgeReadyToConnect : L.sidebar.badgeManualSetup
        }()

        HStack(spacing: 10) {
            SidebarIconBadge(icon: icon, tint: .secondary)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(host.name ?? L.common.unnamed)
                        .lineLimit(1)
                    if isRouter {
                        Text(L.common.router)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
                            )
                    }
                }
                Text(host.ip + suffix)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

struct MacDetailView: View {
    @ObservedObject var model: GatewayModel
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared

    private var badge: (text: String, color: Color) {
        switch model.phase {
        case .starting: return (L.common.starting, .blue)
        case .stopping: return (L.common.stopping, .secondary)
        case .off: return (L.common.off, .secondary)
        case .stale: return (L.main.statusNotResponding, .orange)
        case .blocked: return (L.main.statusBlockedNoVpn, .orange)
        case .vpn:
            if !devices.anyEnabled { return (L.common.offForAll, .orange) }
            return (L.main.statusRunningVpn, .green)
        case .direct:
            if !devices.anyEnabled { return (L.common.offForAll, .orange) }
            if model.vpnExpected { return (L.main.statusDirectNoVpn, .orange) }
            return (L.main.statusRunning, .green)
        }
    }

    private var iconTint: Color {
        if model.isOn && !devices.anyEnabled { return .orange }
        let c = Color(nsColor: model.iconColor)
        return model.isOn ? c : .secondary
    }

    private var headerSubtitle: String {
        if model.isOn && !devices.anyEnabled {
            return L.main.allDevicesOffBanner
        }
        return model.subtitle
    }

    var body: some View {
        let _ = lang.language
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                DetailHeader(
                    icon: model.iconName,
                    iconTint: iconTint,
                    title: L.common.thisMac,
                    subtitle: headerSubtitle,
                    badgeText: badge.text,
                    badgeColor: badge.color
                ) {
                    HeaderSwitchControl(
                        caption: L.main.allComputers,
                        isOn: Binding(
                            get: { devices.anyEnabled && (model.isOn || model.phase == .starting || model.phase == .stopping) },
                            set: { $0 ? devices.enableAll() : devices.disableAll() }
                        ),
                        disabled: model.busy || devices.managed.isEmpty,
                        helpText: L.main.allComputersHelp
                    )
                }

                if let msg = model.message {
                    NoticeBanner(text: msg, color: .orange)
                }

                SettingsSection(title: L.main.sectionStatus) {
                    SettingsValueRow(label: L.main.vpnOnThisMac, value: model.vpnLine)
                    SettingsDivider()
                    SettingsValueRow(
                        label: L.main.activeInternetRoute,
                        value: model.isOn && !model.egress.isEmpty ? model.egress : "—"
                    )
                    SettingsDivider()
                    SettingsValueRow(
                        label: L.main.networkInterfaces,
                        value: model.isOn && !model.natIfs.isEmpty ? model.natIfs : "—",
                        monospaced: true
                    )
                }

                NetworksSection(devices: devices)

                SettingsSection(
                    title: L.main.sectionSettings,
                    footer: model.keepInMenuBar ? L.main.settingsMenuBarNote : L.main.settingsKeepOpenNote
                ) {
                    if model.vpnExpected || model.vpn {
                        SettingsToggleRow(
                            title: L.main.settingKillSwitch,
                            subtitle: L.main.settingKillSwitchSubtitle,
                            isOn: $model.killSwitch,
                            helpText: L.main.settingKillSwitchHelp
                        )
                        SettingsDivider()
                    }
                    SettingsToggleRow(
                        title: L.main.settingAutoStart,
                        subtitle: L.main.settingAutoStartSubtitle,
                        isOn: $model.autoStart,
                        helpText: L.main.settingAutoStartHelp
                    )
                    SettingsDivider()
                    SettingsToggleRow(
                        title: L.main.settingOpenAtLogin,
                        isOn: Binding(
                            get: { model.launchAtLogin },
                            set: { model.setLaunchAtLogin($0) }
                        )
                    )
                    SettingsDivider()
                    SettingsToggleRow(
                        title: L.main.settingKeepInMenuBar,
                        subtitle: L.main.settingKeepInMenuBarSubtitle,
                        isOn: $model.keepInMenuBar
                    )
                    SettingsDivider()
                    SettingsRow {
                        HStack(alignment: .center, spacing: 12) {
                            Text(L.main.settingLanguage)
                            Spacer(minLength: 12)
                            Picker("", selection: $lang.language) {
                                ForEach(AppLanguage.allCases) { option in
                                    Text(option.title).tag(option)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                }

                HStack {
                    Button(L.main.openLog) { model.openLog() }
                    Spacer()
                    Button(L.main.quitApp, role: .destructive) { NSApp.terminate(nil) }
                        .help(L.main.quitAppHelp)
                }
                .buttonStyle(.bordered)
                .padding(.top, 2)
            }
            .animation(.easeInOut(duration: 0.18), value: model.vpnExpected || model.vpn)
            .animation(.easeInOut(duration: 0.18), value: model.message != nil)
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(DetailScrollStyle())
    }
}

struct ManagedDetailView: View {
    let device: Device
    @ObservedObject var devices: DevicesModel
    @ObservedObject var gateway: GatewayModel
    @ObservedObject private var lang = LanguageManager.shared
    let askRemove: () -> Void
    var onOpenGuide: ((ManualGuideTarget) -> Void)? = nil

    private var setupBusy: Bool { devices.setupBusy(for: device.ip) }

    private func badge(reachable: Bool?) -> (text: String, color: Color) {
        if !device.enabled { return (L.common.off, .secondary) }
        if reachable == true { return (L.device.statusOnline, .green) }
        if reachable == false { return (L.device.statusOffline, .orange) }
        return (L.device.statusChecking, .secondary)
    }

    var body: some View {
        let _ = lang.language
        let st = devices.state(device.ip)
        let b = badge(reachable: st.reachable)
        let originNote: String = {
            if device.viaApp == true { return L.device.modeConfiguredByApp }
            if !device.hasSSHLogin { return L.device.modeManualGateway }
            return L.device.modeAddedManually
        }()
        let headerSubtitle = device.hasSSHLogin
            ? "\(device.user)@\(device.ip) · \(originNote)"
            : "\(device.ip) · \(originNote)"
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                DetailHeader(
                    icon: DeviceIcon.symbol(name: device.name, ssh: device.hasSSHLogin),
                    iconTint: device.enabled ? DeviceStatus.dot(enabled: device.enabled, reachable: st.reachable) : .secondary,
                    title: device.name,
                    subtitle: headerSubtitle,
                    badgeText: b.text,
                    badgeColor: b.color
                ) {
                    HeaderSwitchControl(
                        caption: L.device.viaThisMac,
                        isOn: Binding(
                            get: { device.enabled },
                            set: { devices.setEnabled(ip: device.ip, $0) }
                        ),
                        helpText: device.enabled
                            ? L.device.toggleOnHelp
                            : L.device.toggleOffHelp
                    )
                }

                lastResultLine

                if device.hasSSHLogin {
                    SettingsSection(title: L.device.sectionConnection) {
                        SettingsRow {
                            HStack(alignment: .center, spacing: 10) {
                                Text(L.device.publicIpAddress)
                                Spacer(minLength: 12)
                                Text(devices.publicLine(device.ip))
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                if devices.canShowPublic(for: device.ip) {
                                    Button { Task { await devices.refreshPublic(device.ip) } } label: {
                                        if st.publicIP == .checking {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.callout)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .frame(width: 20, height: 20)
                                    .disabled(st.publicIP == .checking)
                                    .help(L.device.refreshPublicIpHelp)
                                }
                            }
                        }

                        SettingsDivider()

                        SettingsRow {
                            if device.viaApp == true {
                                HStack(spacing: 10) {
                                    Button(L.device.rerunSetup) { devices.beginSetup(device: device) }
                                        .disabled(setupBusy)
                                        .help(setupBusy
                                              ? L.device.setupInProgress
                                              : L.device.rerunSetupHelp)
                                    Button(L.device.restoreDirectEllipsis) { devices.beginRollback(device: device) }
                                        .disabled(setupBusy)
                                        .help(L.device.restoreDirectHelp)
                                    Spacer(minLength: 0)
                                }
                                .buttonStyle(.bordered)
                            } else {
                                HStack(spacing: 12) {
                                    Text(L.device.configureRoutingLabel)
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 12)
                                    Button(L.device.connectViaMacEllipsis) { devices.beginSetup(device: device) }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(setupBusy)
                                        .help(setupBusy
                                              ? L.device.setupInProgress
                                              : L.device.connectViaMacHelp)
                                }
                            }
                        }
                    }
                } else if let cfg = devices.manualGatewayConfig(for: device.ip) {
                    ManualGatewaySetupSection(
                        config: cfg,
                        onOpenGuide: onOpenGuide.map { open in
                            { open(ManualGuideTarget(ip: device.ip, name: device.name)) }
                        }
                    )
                }

                EgressSection(device: device, devices: devices, gateway: gateway)

                SettingsSection(
                    title: L.device.sectionDetails,
                    footer: {
                        if device.viaApp == true {
                            return L.device.detailsViaApp
                        }
                        if !device.hasSSHLogin {
                            return L.device.detailsManualGateway
                        }
                        return L.device.detailsAddedManually
                    }()
                ) {
                    if device.hasSSHLogin {
                        SettingsValueRow(label: L.device.username, value: device.user, monospaced: true)
                        SettingsDivider()
                    }
                    SettingsValueRow(label: L.common.localIp, value: device.ip, monospaced: true)
                    SettingsDivider()
                    SettingsValueRow(
                        label: L.common.macAddress,
                        value: device.mac.flatMap { $0.isEmpty ? nil : $0 } ?? L.common.unknown,
                        monospaced: true
                    )
                }

                HStack {
                    Spacer()
                    Button(L.device.removeFromListEllipsis, role: .destructive, action: askRemove)
                        .buttonStyle(.bordered)
                }
                .padding(.top, 2)
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(DetailScrollStyle())
    }

    @ViewBuilder var lastResultLine: some View {
        if devices.session?.ip == device.ip {
            EmptyView()
        } else if let a = devices.activity(for: device.ip), a.failed, let err = a.errorText, !err.isEmpty {
            let lead: String = {
                switch a.mode {
                case .rollback: return L.device.errorRestoreFailed
                case .adopt: return L.device.errorAddFailed
                case .setup: return L.device.errorConnectFailed
                }
            }()
            NoticeBanner(text: "\(lead): \(err)", color: .orange)
        }
    }
}

struct FoundDetailView: View {
    let host: DiscoveredHost
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared
    var onOpenGuide: ((ManualGuideTarget) -> Void)? = nil

    private var badge: (text: String, color: Color) {
        if host.ip == devices.net.router { return (L.common.router, .secondary) }
        if host.ssh { return (L.found.statusReadyToConnect, .green) }
        return (L.found.statusManualSetup, .blue)
    }

    var body: some View {
        let _ = lang.language
        let isRouter = host.ip == devices.net.router
        let problem = devices.clientProblem(host.ip)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                DetailHeader(
                    icon: DeviceIcon.symbol(name: host.name, ssh: host.ssh, isRouter: isRouter),
                    iconTint: isRouter ? .secondary : .accentColor,
                    title: host.name ?? L.common.unnamed,
                    subtitle: host.ip,
                    badgeText: badge.text,
                    badgeColor: badge.color
                ) {
                    EmptyView()
                }

                SettingsSection(title: L.found.sectionInfo) {
                    SettingsValueRow(label: L.common.localIp, value: host.ip, monospaced: true)
                    SettingsDivider()
                    SettingsValueRow(
                        label: L.common.macAddress,
                        value: host.mac.isEmpty ? L.common.unknown : host.mac,
                        monospaced: true
                    )
                    SettingsDivider()
                    SettingsValueRow(
                        label: L.found.remoteLoginSsh,
                        value: host.ssh ? L.found.sshAvailable : L.found.sshUnavailable
                    )
                }

                if problem == nil {
                    if host.ssh {
                        SettingsSection(
                            title: L.found.sectionSetup,
                            footer: L.found.sshSetupNote
                        ) {
                            SettingsRow {
                                HStack(spacing: 10) {
                                    Button(L.common.connectViaThisMac) { devices.beginSetup(host: host) }
                                        .buttonStyle(.borderedProminent)
                                        .help(L.found.connectViaThisMacHelp)
                                    Button(L.found.addAlreadyConfigured) { devices.beginAdopt(host: host) }
                                        .buttonStyle(.bordered)
                                        .help(L.found.addAlreadyConfiguredHelp)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    } else {
                        SettingsSection(
                            title: L.found.sectionSetup,
                            footer: L.found.manualSetupNote
                        ) {
                            SettingsRow {
                                HStack(spacing: 10) {
                                    let displayName = host.name ?? host.ip
                                    Button(L.found.addAndOpenGuide) {
                                        _ = devices.addManualDevice(host: host)
                                        onOpenGuide?(ManualGuideTarget(ip: host.ip, name: displayName))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .help(L.found.addAndOpenGuideHelp)

                                    if let onOpenGuide {
                                        Button(L.found.setupGuideEllipsis) {
                                            onOpenGuide(ManualGuideTarget(ip: host.ip, name: displayName))
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                        }

                        if let cfg = devices.manualGatewayConfig(for: host.ip) {
                            ManualGatewaySetupSection(config: cfg)
                        }
                    }
                } else {
                    NoticeBanner(
                        text: isRouter
                            ? L.found.routerCannotAdd
                            : (problem ?? L.found.addressCannotAdd),
                        color: .secondary,
                        icon: "info.circle.fill"
                    )
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(DetailScrollStyle())
    }
}

struct EmptyDetailView: View {
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = lang.language
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.secondary.opacity(colorScheme == .dark ? 0.14 : 0.10))
                Image(systemName: "sidebar.left")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 56, height: 56)
            Text(L.empty.title)
                .font(.title3.weight(.semibold))
            Text(L.empty.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            Button {
                Task { await devices.scan() }
            } label: {
                Label(L.empty.scanNetwork, systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .disabled(devices.scanning)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(22)
    }
}
