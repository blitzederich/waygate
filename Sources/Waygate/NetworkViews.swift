import SwiftUI

private func netIcon(_ n: MacNetwork) -> String {
    switch n.kind {
    case .physical: return (n.ssid != nil || n.name.lowercased().contains("wi-fi")) ? "wifi" : "cable.connector"
    case .vpn, .tunnel: return "lock.shield"
    }
}

struct NetworkRowText: View {
    let n: MacNetwork
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 2) {
            Text(n.title)
                .foregroundStyle(n.up ? .primary : .secondary)
            Text(n.statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(n.facts, id: \.self) { f in
                Text(f)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct NetworksSection: View {
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        let _ = lang.language
        SettingsSection(
            title: L.network.sectionThisMacNetworks,
            footer: L.network.sectionThisMacNetworksNote
        ) {
            if !devices.net.loaded {
                SettingsRow {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L.network.detecting).foregroundStyle(.secondary)
                    }
                }
            } else {
                if let lan = devices.net.primary {
                    SettingsRow {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: "network")
                                .frame(width: 22)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L.network.localNetwork)
                                if let router = devices.net.router {
                                    Text(L.network.localNetworkSubtitle(router: router))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 12)
                            Text("\(lan.cidr) · \(lan.iface)")
                                .font(.callout.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                } else {
                    SettingsRow {
                        Label(
                            L.network.noLocalNetwork,
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.callout)
                        .foregroundStyle(.orange)
                    }
                }

                if devices.net.networks.isEmpty {
                    SettingsDivider()
                    SettingsRow {
                        Text(L.network.noInternetNetworks)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(devices.net.networks) { n in
                        SettingsDivider()
                        SettingsRow {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: netIcon(n))
                                    .frame(width: 22)
                                    .foregroundStyle(n.up ? .secondary : .tertiary)
                                NetworkRowText(n: n)
                                Spacer(minLength: 10)
                                if n.iface == devices.net.macEgressIface {
                                    StatusPill(text: L.network.defaultBadge, color: .green)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

struct BypassConfirmSheet: View {
    let deviceName: String
    let network: String
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        let _ = lang.language
        let cleanNet = network.replacingOccurrences(of: "«", with: "\"").replacingOccurrences(of: "»", with: "\"")
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "exclamationmark.shield.fill",
                iconTint: .orange,
                title: L.network.bypassTitle,
                subtitle: "\(deviceName) · \(network)"
            )

            FittingScroll(maxHeight: 280) {
                SettingsSection(footer: L.network.bypassNote) {
                    SettingsRow {
                        Text(L.network.bypassBody(network: cleanNet, device: deviceName))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SheetFooter {
                Spacer()
                Button(L.common.cancel, action: onCancel)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button(L.network.bypassAllow, role: .destructive, action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 560)
        .frame(maxHeight: 520)
    }
}

private struct PendingPolicy: Identifiable {
    let id = UUID()
    let policy: EgressPolicy
    let network: String
}

struct EgressSection: View {
    let device: Device
    @ObservedObject var devices: DevicesModel
    @ObservedObject var gateway: GatewayModel
    @ObservedObject private var lang = LanguageManager.shared
    @State private var pending: PendingPolicy?

    private var net: NetworkSnapshot { devices.net }
    private var checking: Bool { devices.egressChecking.contains(device.ip) }

    private func setLikeMac(_ like: Bool) {
        if like { devices.setEgress(ip: device.ip, nil); return }
        devices.setEgress(ip: device.ip, net.initialPolicy())
    }

    private func toggle(_ n: MacNetwork, _ on: Bool) {
        let new = devices.policyToggling(device, key: n.id, on: on)
        if on, let old = device.egress, !net.bypassesVPN(old), net.bypassesVPN(new) { pending = PendingPolicy(policy: new, network: n.title); return }
        devices.setEgress(ip: device.ip, new)
    }

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 10) {
            SettingsSection(
                title: L.network.policyTitle,
                footer: device.hasSSHLogin
                    ? L.network.policyNoteWithVerify
                    : L.network.policyNoteGatewayOnly
            ) {
                SettingsToggleRow(
                    title: L.network.policySameAsMac,
                    subtitle: device.egress == nil
                        ? net.macEgress.map { L.network.policySameAsMacDescVia($0.title) } ?? L.network.policySameAsMacDesc
                        : L.network.policyOnlyEnabledNote,
                    isOn: Binding(get: { device.egress == nil }, set: { setLikeMac($0) }),
                    disabled: !net.loaded || checking,
                    helpText: L.network.policyToggleHelp
                )

                if let policy = device.egress {
                    ForEach(net.networks) { n in
                        SettingsDivider()
                        SettingsRow {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: netIcon(n))
                                    .frame(width: 22)
                                    .foregroundStyle(n.up ? .secondary : .tertiary)
                                NetworkRowText(n: n)
                                Spacer(minLength: 12)
                                Toggle("", isOn: Binding(get: { policy.allows(n.id) }, set: { toggle(n, $0) }))
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .labelsHidden()
                                    .disabled(checking)
                            }
                        }
                    }
                    ForEach(net.missing(policy), id: \.key) { m in
                        SettingsDivider()
                        SettingsRow {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: "questionmark.circle")
                                    .frame(width: 22)
                                    .foregroundStyle(.tertiary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.name).foregroundStyle(.secondary)
                                    Text(L.network.notOnThisMac).font(.caption).foregroundStyle(.tertiary)
                                }
                                Spacer(minLength: 12)
                                Toggle("", isOn: Binding(get: { true }, set: {
                                    if !$0 { devices.setEgress(ip: device.ip, devices.policyToggling(device, key: m.key, on: false)) }
                                }))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .labelsHidden()
                                .disabled(checking)
                            }
                        }
                    }
                }
            }

            status
        }
        .animation(.easeInOut(duration: 0.18), value: device.egress == nil)
        .animation(.easeInOut(duration: 0.18), value: checking)
        .sheet(item: $pending) { p in
            BypassConfirmSheet(deviceName: device.name, network: p.network,
                               onConfirm: { devices.setEgress(ip: device.ip, p.policy); pending = nil },
                               onCancel: { pending = nil })
        }
    }

    @ViewBuilder private var status: some View {
        if checking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L.network.policyVerifying)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        } else if devices.egressUnavailable(device) {
            NoticeBanner(
                text: L.network.policyNoneAvailable,
                color: .orange
            )
        } else if device.egress != nil, let now = devices.egressNow(device) {
            if let a = devices.egressVerified[device.ip] {
                NoticeBanner(
                    text: L.network.policyRoutingVerified(network: now, ip: a),
                    color: .green,
                    icon: "checkmark.circle.fill"
                )
            } else {
                Text(L.network.policyRoutingCurrent(now))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
        if let n = devices.egressNotice[device.ip] {
            NoticeBanner(text: n.text, color: .orange)
        }
    }
}
