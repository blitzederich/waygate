import SwiftUI

struct SetupSheet: View {
    @ObservedObject var session: SetupSession
    @ObservedObject private var lang = LanguageManager.shared
    @State private var showDetails = false

    init(session: SetupSession) {
        self.session = session
    }

    private var headerIcon: (name: String, tint: Color) {
        switch session.mode {
        case .setup: return ("desktopcomputer", .accentColor)
        case .rollback: return ("arrow.uturn.backward.circle.fill", .orange)
        case .adopt: return ("plus.circle.fill", .accentColor)
        }
    }

    var title: String {
        switch session.mode {
        case .setup: return L.common.connectViaThisMac
        case .rollback: return L.common.restoreDirectInternet
        case .adopt: return L.setup.modeAdoptTitle
        }
    }

    private var subtitle: String {
        switch session.mode {
        case .setup, .adopt: return session.ip
        case .rollback: return "\(session.name) · \(session.ip)"
        }
    }

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: headerIcon.name,
                iconTint: headerIcon.tint,
                title: title,
                subtitle: subtitle
            )

            FittingScroll(minHeight: 220, maxHeight: SheetLayout.screenLimit()) {
                VStack(alignment: .leading, spacing: 14) { stageBody }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .animation(.easeInOut(duration: 0.18), value: session.stage)

            footer
        }
        .padding(22)
        .frame(minWidth: 520, idealWidth: 560, maxWidth: 640)
        .onAppear { session.probe() }
    }

    @ViewBuilder var stageBody: some View {
        switch session.stage {
        case .credentials:
            credentials
        case .checking:
            SettingsCard {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(L.setup.checkingSettings)
                        .font(.headline)
                    Text(L.setup.nothingChangedYet)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .padding(.horizontal, 16)
            }
        case .review:
            review
        case .running:
            progress
        case .done:
            SettingsCard {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L.common.done)
                            .font(.headline)
                        Text(session.doneText ?? L.setup.completed)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .failed:
            errorBox(
                session.errorText ?? L.setup.unknownError,
                color: .red,
                icon: "xmark.octagon.fill"
            )
            if !session.steps.isEmpty { stepList }
        }
    }

    @ViewBuilder var footer: some View {
        SheetFooter {
            switch session.stage {
            case .credentials:
                Spacer()
                Button(L.common.cancel) { session.close() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                if session.mode == .adopt {
                    Button(L.common.add) { session.adopt() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!session.userOK)
                } else if session.mode == .setup {
                    Button(L.setup.actionCheckComputer) { session.connect() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!session.userOK || (session.needsPassword && session.password.isEmpty && !session.loginUnknown))
                } else {
                    Button(L.common.restoreDirectInternet) { session.rollback() }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!session.userOK || (session.needsPassword && session.password.isEmpty))
                }
            case .review:
                Spacer()
                Button(L.common.cancel) { session.close() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button(L.setup.actionConnect) { session.start() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.gatewayStarting)
            case .done, .failed:
                Spacer()
                Button(L.common.close) { session.close() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .checking:
                ProgressView().controlSize(.mini)
                Text(L.setup.checkingConnection)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            case .running:
                ProgressView().controlSize(.mini)
                Text(L.setup.keepAppOpen)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var credentialsIntro: String {
        switch session.mode {
        case .adopt:
            return L.setup.introAdopt
        case .setup:
            return L.setup.introSetup
        case .rollback:
            return L.setup.introRollback
        }
    }

    @ViewBuilder var credentials: some View {
        Text(credentialsIntro)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        SettingsCard {
            if session.mode == .adopt || session.mode == .setup {
                SheetFieldRow(label: L.common.name) {
                    TextField(L.common.name, text: $session.name)
                }
                SettingsDivider()
            }

            SheetFieldRow(label: L.setup.usernameLabel) {
                TextField(L.setup.usernamePlaceholder, text: $session.user)
                    .disabled(session.mode == .rollback && !session.loginUnknown)
            }

            if session.mode != .adopt {
                if session.needsPassword {
                    SettingsDivider()
                    SheetFieldRow(label: L.setup.passwordPrompt(user: session.user, ip: session.ip)) {
                        SecureField(L.setup.passwordPlaceholder, text: $session.password)
                    }
                } else if let h = session.authHint, !session.loginUnknown {
                    SettingsDivider()
                    SettingsRow {
                        HStack(spacing: 8) {
                            Image(systemName: "key.fill")
                                .foregroundStyle(.green)
                            Text(h)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }

        if session.loginUnknown {
            NoticeBanner(
                text: L.setup.usernameAutoDetectFailed,
                color: .secondary,
                icon: "person.crop.circle.badge.questionmark"
            )
        }

        if session.mode != .adopt, session.needsPassword, let h = session.authHint, session.errorText == nil, !session.loginUnknown {
            Text(h)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }

        if let e = session.errorText {
            NoticeBanner(text: e, color: .orange)
        }
    }

    @ViewBuilder var review: some View {
        let i = session.info
        if let e = session.errorText { errorBox(e, color: .orange, icon: "exclamationmark.triangle.fill") }

        SettingsCard {
            SettingsRow {
                HStack(spacing: 10) {
                    Image(systemName: "desktopcomputer")
                        .frame(width: 22)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(i?.hostname ?? "?")
                            .font(.headline)
                        if let os = i?["os"], !os.isEmpty {
                            Text(os)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 10)
                    if !session.needsPassword {
                        StatusPill(text: L.setup.sshKey, color: .green)
                    }
                }
            }
            if i?.alreadyViaGateway == true {
                SettingsDivider()
                SettingsRow {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.blue)
                        Text(L.setup.alreadyRoutingHint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        SettingsSection(
            title: L.setup.reviewWhatWillChange,
            footer: L.setup.reviewFilesUntouched
        ) {
            ForEach(Array(reviewItems.enumerated()), id: \.offset) { idx, item in
                if idx > 0 { SettingsDivider() }
                SettingsRow {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: item.icon)
                            .frame(width: 18)
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)
                        Text(item.text)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        if !reviewDetails.isEmpty {
            SettingsCard {
                DisclosureGroup(isExpanded: $showDetails) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(reviewDetails.enumerated()), id: \.offset) { _, l in
                            Text("• " + l)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
                } label: {
                    Text(L.setup.reviewTechnicalDetails)
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private var reviewItems: [(icon: String, text: String)] {
        [
            ("network", L.setup.reviewBulletTraffic),
            ("arrow.uturn.backward", L.setup.reviewBulletBackup),
            ("number", L.setup.reviewBulletLocalIp),
            ("timer", L.setup.reviewBulletAutoRollback),
            ("wifi.slash", L.setup.reviewBulletGatewayOff)
        ]
    }

    var reviewDetails: [String] {
        guard let i = session.info else { return [] }
        let gw = session.gatewayAddress ?? "?"
        var l: [String] = []
        l.append(L.setup.reviewProfilesUpdated(i.profiles.map { L.common.quoted($0.name) }.joined(separator: ", ")))
        l.append(L.setup.reviewGatewayDetails(gateway: gw))
        l.append(L.setup.reviewBackupPath)
        l.append(L.setup.reviewSshKeyDetails(user: session.user))
        l.append(L.setup.reviewHostsUnchanged)
        return l
    }

    @ViewBuilder func errorBox(_ text: String, color: Color = .red, icon: String = "exclamationmark.triangle.fill") -> some View {
        NoticeBanner(text: text, color: color, icon: icon) {
            if session.gatewayOff || session.canRetryWithPassword {
                HStack(spacing: 8) {
                    if session.gatewayOff {
                        Button(L.common.turnOnWaygate) { session.enableGateway() }
                            .buttonStyle(.borderedProminent)
                    }
                    if session.canRetryWithPassword {
                        Button(L.setup.actionReenterPassword) { session.backToCredentials() }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    var stepList: some View {
        SettingsCard {
            ForEach(Array(session.steps.enumerated()), id: \.element.id) { idx, s in
                if idx > 0 { SettingsDivider() }
                SettingsRow {
                    HStack(alignment: .top, spacing: 10) {
                        Group {
                            switch s.state {
                            case .pending:
                                Image(systemName: "circle")
                                    .foregroundStyle(.tertiary)
                            case .running:
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.85)
                            case .done:
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            case .failed:
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.red)
                            }
                        }
                        .frame(width: 18, height: 18)

                        Text(s.title)
                            .font(.callout.weight(s.state == .running ? .medium : .regular))
                            .foregroundStyle(s.state == .pending ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder var progress: some View {
        stepList
        Text(L.setup.closeEarlyWarning)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
    }
}

struct RemoveDeviceSheet: View {
    let device: Device
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared
    let onClose: () -> Void

    var canRollback: Bool { device.viaApp == true }

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "trash.fill",
                iconTint: .red,
                title: L.device.removeConfirmTitle(device.name),
                subtitle: device.hasSSHLogin ? "\(device.user)@\(device.ip)" : device.ip
            )

            FittingScroll(maxHeight: 240) {
                SettingsCard {
                    SettingsRow {
                        Group {
                            if canRollback {
                                Text(L.device.removeViaAppBody)
                            } else {
                                Text(L.device.removeManualBody)
                            }
                        }
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SheetFooter {
                if canRollback {
                    Button(L.device.removeOnly, role: .destructive) {
                        devices.remove(ip: device.ip)
                        onClose()
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .help(L.device.removeOnlyHelp)

                    Spacer()

                    Button(L.common.cancel, role: .cancel, action: onClose)
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)

                    Button(L.device.restoreInternetFirst) {
                        onClose()
                        devices.beginRollback(device: device)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Spacer()

                    Button(L.common.cancel, role: .cancel, action: onClose)
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)

                    Button(L.device.removeFromList, role: .destructive) {
                        devices.remove(ip: device.ip)
                        onClose()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(minWidth: 480, idealWidth: 520, maxWidth: 580)
        .frame(maxHeight: 520)
    }
}

struct ManualAddSheet: View {
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared
    let onClose: () -> Void
    @State private var ip = ""
    @State private var name = ""
    @State private var user = ""
    @State private var error: String?

    private var ipPlaceholder: String {
        let prefix = devices.net.primary.map { $0.address.split(separator: ".").dropLast().joined(separator: ".") + ".20" } ?? "192.168.1.20"
        return L.device.addIpPlaceholder(prefix)
    }

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "plus.circle.fill",
                iconTint: .accentColor,
                title: L.device.addByIpTitle,
                subtitle: L.device.addByIpSubtitle
            )

            FittingScroll(maxHeight: 380) {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsSection(footer: L.device.addByIpSshHint) {
                        SheetFieldRow(label: L.device.addByIpLocalAddress) {
                            TextField(ipPlaceholder, text: $ip)
                        }
                        SettingsDivider()
                        SheetFieldRow(label: L.common.name) {
                            TextField(L.common.name, text: $name)
                        }
                        SettingsDivider()
                        SheetFieldRow(label: L.device.addByIpSshUsernameLabel) {
                            TextField(L.device.addByIpSshUsernamePlaceholder, text: $user)
                        }
                    }

                    if let error {
                        NoticeBanner(text: error, color: .orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            SheetFooter {
                Spacer()
                Button(L.common.cancel, role: .cancel, action: onClose)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button(L.common.add) { add() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        !Validate.isClientIP(ip.trimmingCharacters(in: .whitespacesAndNewlines))
                        || !Validate.isOptionalUser(user.trimmingCharacters(in: .whitespacesAndNewlines))
                    )
            }
        }
        .padding(22)
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 560)
        .frame(maxHeight: 560)
        .onChange(of: ip) { _ in prefill() }
    }

    func prefill() {
        let i = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Validate.isClientIP(i) else { return }
        let mac = devices.discoveredInfo(i)?.mac
        let host = devices.discoveredInfo(i)?.name
        if user.isEmpty, devices.discoveredInfo(i)?.ssh == true,
           let u = devices.loginCandidates(ip: i, mac: mac, hostname: host).first { user = u }
        if name.isEmpty, let n = devices.rememberedName(ip: i, mac: mac) ?? host { name = n }
    }

    func add() {
        let i = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let p = devices.clientProblem(i) { error = p; return }
        guard Validate.isOptionalUser(u) else { error = L.device.errorInvalidUsername; return }
        if devices.managed.contains(where: { $0.ip == i }) { error = L.device.errorAlreadyInList; return }
        let mac = devices.discoveredInfo(i)?.mac
        _ = devices.addManaged(Device(ip: i, name: n.isEmpty ? i : n, user: u, mac: mac, viaApp: nil, enabled: true))
        onClose()
    }
}

struct ManualGuideTarget: Identifiable, Equatable {
    let ip: String
    let name: String
    var id: String { ip }
}

private enum ManualGuidePlatform: String, CaseIterable, Identifiable {
    case ios
    case android
    case windows
    case console

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ios: return "iPhone / iPad"
        case .android: return "Android"
        case .windows: return "Windows"
        case .console: return L.guide.platformConsole
        }
    }

    static func guess(from name: String) -> ManualGuidePlatform {
        let low = name.lowercased()
        if low.contains("iphone") || low.contains("ipad") { return .ios }
        if low.contains("android") || low.contains("pixel") || low.contains("galaxy")
            || low.contains("xiaomi") || low.contains("oneplus") || low.contains("samsung") {
            return .android
        }
        if low.contains("playstation") || low.contains("ps5") || low.contains("ps4")
            || low.contains("xbox") || low.contains("nintendo") || low.contains("switch")
            || low.contains("appletv") || low.contains("apple-tv") || low.contains("apple tv")
            || low.contains("tv") {
            return .console
        }
        if low.contains("win") || low.contains("desktop-") || low.contains("pc") { return .windows }
        return .ios
    }
}

struct ManualSetupGuideSheet: View {
    let target: ManualGuideTarget
    @ObservedObject var devices: DevicesModel
    @ObservedObject var gateway: GatewayModel
    let onClose: () -> Void
    @ObservedObject private var lang = LanguageManager.shared
    @State private var platform: ManualGuidePlatform
    @Environment(\.colorScheme) private var colorScheme

    init(target: ManualGuideTarget, devices: DevicesModel, gateway: GatewayModel, onClose: @escaping () -> Void) {
        self.target = target
        self.devices = devices
        self.gateway = gateway
        self.onClose = onClose
        _platform = State(initialValue: ManualGuidePlatform.guess(from: target.name))
    }

    private var config: DevicesModel.ManualGatewayConfig? {
        devices.manualGatewayConfig(for: target.ip)
    }

    private var steps: [(title: String, detail: String)] {
        let ip = config?.deviceIP ?? target.ip
        let mask = config?.subnetMask ?? "255.255.255.0"
        let gw = config?.gatewayIP ?? L.guide.thisMacIpPlaceholder
        let dns = config?.dns ?? "1.1.1.1"
        switch platform {
        case .ios:
            return [
                (
                    L.guide.iosOpenTitle,
                    L.guide.iosOpenDesc
                ),
                (
                    L.guide.iosIpTitle,
                    L.guide.iosIpDesc(ip: ip, mask: mask, gw: gw)
                ),
                (
                    L.guide.iosDnsTitle,
                    L.guide.iosDnsDesc(dns: dns)
                ),
                (
                    L.guide.iosDoneTitle,
                    L.guide.iosDoneDesc
                )
            ]
        case .android:
            return [
                (
                    L.guide.androidOpenTitle,
                    L.guide.androidOpenDesc
                ),
                (
                    L.guide.androidIpTitle,
                    L.guide.androidIpDesc(ip: ip, gw: gw, mask: mask, dns: dns)
                ),
                (
                    L.guide.androidSaveTitle,
                    L.guide.androidSaveDesc
                )
            ]
        case .windows:
            return [
                (
                    L.guide.windowsOpenTitle,
                    L.guide.windowsOpenDesc
                ),
                (
                    L.guide.windowsIpTitle,
                    L.guide.windowsIpDesc(ip: ip, mask: mask, gw: gw, dns: dns)
                ),
                (
                    L.guide.windowsSaveTitle,
                    L.guide.windowsSaveDesc
                )
            ]
        case .console:
            return [
                (
                    L.guide.consoleOpenTitle,
                    L.guide.consoleOpenDesc
                ),
                (
                    L.guide.consoleIpTitle,
                    L.guide.consoleIpDesc(ip: ip, mask: mask, gw: gw, dns: dns)
                ),
                (
                    L.guide.consoleDoneTitle,
                    L.guide.consoleDoneDesc
                )
            ]
        }
    }

    private var revertHint: String {
        switch platform {
        case .ios:
            return L.guide.iosRollbackHint
        case .android:
            return L.guide.androidRollbackHint
        case .windows:
            return L.guide.windowsRollbackHint
        case .console:
            return L.guide.consoleRollbackHint
        }
    }

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: DeviceIcon.symbol(name: target.name, ssh: false),
                iconTint: .accentColor,
                title: L.guide.sheetTitle(target.name),
                subtitle: target.ip
            )

            Picker("", selection: $platform) {
                ForEach(ManualGuidePlatform.allCases) { p in
                    Text(p.title).tag(p)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            FittingScroll(minHeight: 300, maxHeight: SheetLayout.screenLimit(chrome: 210, cap: 620)) {
                VStack(alignment: .leading, spacing: 14) {
                    if !gateway.isOn {
                        NoticeBanner(
                            text: L.guide.gatewayOffWarning,
                            color: .orange
                        ) {
                            Button(L.common.turnOnWaygate) {
                                gateway.turnOn()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(gateway.busy)
                        }
                    }

                    if let cfg = config {
                        SettingsSection(title: L.guide.valuesToEnter) {
                            CopyableValueRow(label: L.common.ipAddress, value: cfg.deviceIP)
                            SettingsDivider()
                            CopyableValueRow(label: L.common.subnetMask, value: cfg.subnetMask)
                            SettingsDivider()
                            CopyableValueRow(label: L.common.routerGateway, value: cfg.gatewayIP)
                            SettingsDivider()
                            CopyableValueRow(label: "DNS", value: cfg.dns)
                        }
                    }

                    SettingsSection(
                        title: L.guide.stepByStep,
                        footer: revertHint
                    ) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                            if idx > 0 { SettingsDivider() }
                            SettingsRow {
                                HStack(alignment: .top, spacing: 10) {
                                    ZStack {
                                        Circle()
                                            .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14))
                                        Text("\(idx + 1)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .frame(width: 22, height: 22)
                                    .padding(.top, 1)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(step.title)
                                            .font(.callout.weight(.semibold))
                                        Text(step.detail)
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            SheetFooter {
                Spacer()
                Button(L.common.done, action: onClose)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(minWidth: 520, idealWidth: 560, maxWidth: 640)
    }
}
