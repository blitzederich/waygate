import SwiftUI
import AppKit

struct DetailHeader<Trailing: View>: View {
    let icon: String
    let iconTint: Color
    let title: String
    let subtitle: String
    var badgeText: String? = nil
    var badgeColor: Color = .secondary
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(iconTint.opacity(colorScheme == .dark ? 0.18 : 0.12))
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(iconTint.opacity(colorScheme == .dark ? 0.30 : 0.20), lineWidth: 0.5)
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(iconTint)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 8) {
                    Text(title)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let badgeText {
                        StatusPill(text: badgeText, color: badgeColor)
                    }
                }
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            trailing()
        }
        .frame(minHeight: 48)
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(color == .secondary ? .secondary : color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(color.opacity(colorScheme == .dark ? 0.16 : 0.12))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(color.opacity(colorScheme == .dark ? 0.28 : 0.18), lineWidth: 0.5)
        )
        .fixedSize()
    }
}

struct HeaderSwitchControl: View {
    let caption: String
    @Binding var isOn: Bool
    var disabled: Bool = false
    var helpText: String

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.large)
                .labelsHidden()
                .disabled(disabled)
                .help(helpText)
            Text(caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

struct SettingsSection<HeaderTrailing: View, Content: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder var headerTrailing: () -> HeaderTrailing
    @ViewBuilder var content: () -> Content

    init(
        title: String? = nil,
        footer: String? = nil,
        @ViewBuilder headerTrailing: @escaping () -> HeaderTrailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.headerTrailing = headerTrailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.headline)
                    Spacer(minLength: 8)
                    headerTrailing()
                }
                .padding(.horizontal, 4)
            }
            SettingsCard {
                content()
            }
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 1)
            }
        }
    }
}

extension SettingsSection where HeaderTrailing == EmptyView {
    init(
        title: String? = nil,
        footer: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.headerTrailing = { EmptyView() }
        self.content = content
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(colorScheme == .dark
                      ? Color.white.opacity(0.045)
                      : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(colorScheme == .dark
                              ? Color.white.opacity(0.09)
                              : Color.black.opacity(0.08),
                              lineWidth: 0.5)
        )
    }
}

struct SettingsDivider: View {
    var body: some View {
        Divider()
            .padding(.horizontal, 14)
    }
}

struct SettingsRow<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsValueRow: View {
    let label: String
    let value: String
    var monospaced: Bool = false

    var body: some View {
        SettingsRow {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label)
                    .foregroundStyle(.primary)
                Spacer(minLength: 12)
                Text(value)
                    .font(monospaced ? .callout.monospaced() : .body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
        }
    }
}

struct SettingsToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    var disabled: Bool = false
    var helpText: String? = nil

    var body: some View {
        SettingsRow {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(disabled ? .secondary : .primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                Toggle("", isOn: $isOn)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(disabled)
            }
        }
        .help(helpText ?? "")
    }
}

struct NoticeBanner<Actions: View>: View {
    let text: String
    var color: Color = .orange
    var icon: String = "exclamationmark.triangle.fill"
    @ViewBuilder var actions: () -> Actions
    @Environment(\.colorScheme) private var colorScheme

    init(
        text: String,
        color: Color = .orange,
        icon: String = "exclamationmark.triangle.fill",
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.text = text
        self.color = color
        self.icon = icon
        self.actions = actions
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 8) {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(color == .red || color == .orange ? .primary : color)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                actions()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(color.opacity(colorScheme == .dark ? 0.13 : 0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(color.opacity(colorScheme == .dark ? 0.28 : 0.22), lineWidth: 0.5)
        )
    }
}

extension NoticeBanner where Actions == EmptyView {
    init(text: String, color: Color = .orange, icon: String = "exclamationmark.triangle.fill") {
        self.init(text: text, color: color, icon: icon) { EmptyView() }
    }
}

struct SheetHeader: View {
    let icon: String
    let iconTint: Color
    let title: String
    var subtitle: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(iconTint.opacity(colorScheme == .dark ? 0.18 : 0.12))
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(iconTint.opacity(colorScheme == .dark ? 0.30 : 0.20), lineWidth: 0.5)
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(iconTint)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct SheetFieldRow<Field: View>: View {
    let label: String
    @ViewBuilder var field: () -> Field

    var body: some View {
        SettingsRow {
            VStack(alignment: .leading, spacing: 5) {
                Text(label)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                field()
                    .textFieldStyle(.roundedBorder)
            }
        }
    }
}

struct SheetFooter<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 12) {
            Divider()
            HStack(spacing: 10) {
                content()
            }
            .frame(minHeight: 28)
        }
    }
}

enum DeviceIcon {
    static func symbol(name: String?, ssh: Bool? = nil, isRouter: Bool = false) -> String {
        if isRouter { return "wifi.router" }
        let low = (name ?? "").lowercased()
        if low.contains("iphone") { return "iphone" }
        if low.contains("ipad") { return "ipad" }
        if low.contains("appletv") || low.contains("apple-tv") || low.contains("apple tv") { return "appletv" }
        if low.contains("playstation") || low.contains("ps5") || low.contains("ps4")
            || low.contains("xbox") || low.contains("nintendo") || low.contains("switch") {
            return "gamecontroller"
        }
        if low.contains("macbook") { return "laptopcomputer" }
        if low.contains("android") || low.contains("pixel") || low.contains("galaxy") || low.contains("xiaomi") {
            return "smartphone"
        }
        if ssh == false { return "network" }
        return "desktopcomputer"
    }
}

struct CopyableValueRow: View {
    let label: String
    let value: String
    @ObservedObject private var lang = LanguageManager.shared
    @State private var copied = false

    var body: some View {
        let _ = lang.language
        SettingsRow {
            HStack(alignment: .center, spacing: 10) {
                Text(label)
                    .foregroundStyle(.primary)
                Spacer(minLength: 12)
                Text(value)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                    withAnimation(.easeInOut(duration: 0.15)) { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        withAnimation(.easeInOut(duration: 0.15)) { copied = false }
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(copied ? .green : .secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L.common.copy)
                .accessibilityLabel(L.detail.copyNamed(label))
            }
        }
    }
}

struct ManualGatewaySetupSection: View {
    let config: DevicesModel.ManualGatewayConfig
    var title: String? = nil
    var onOpenGuide: (() -> Void)? = nil
    @ObservedObject private var lang = LanguageManager.shared
    @State private var guideHovered = false

    var body: some View {
        let _ = lang.language
        SettingsSection(
            title: title ?? L.detail.deviceNetworkSettings,
            footer: L.detail.deviceNetworkSettingsHint,
            headerTrailing: {
                if let onOpenGuide {
                    Button(action: onOpenGuide) {
                        HStack(spacing: 4) {
                            Image(systemName: "questionmark.circle")
                                .font(.callout)
                            Text(L.detail.setupGuide)
                                .font(.callout)
                                .underline(guideHovered)
                        }
                        .foregroundStyle(Color.accentColor.opacity(guideHovered ? 1.0 : 0.88))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { guideHovered = $0 }
                }
            }
        ) {
            CopyableValueRow(label: L.common.ipAddress, value: config.deviceIP)
            SettingsDivider()
            CopyableValueRow(label: L.common.subnetMask, value: config.subnetMask)
            SettingsDivider()
            CopyableValueRow(label: L.common.routerGateway, value: config.gatewayIP)
            SettingsDivider()
            CopyableValueRow(label: "DNS", value: config.dns)
        }
    }
}
