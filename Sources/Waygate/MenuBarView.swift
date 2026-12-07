import SwiftUI
import AppKit

/// Состояние иконки Waygate в системной строке меню macOS.
private enum MenuBarIconState: Hashable {
    case active
    case off
    case warning
}

/// Векторный template-логотип Waygate (арка-портал + уходящая вдаль дорога) для строки меню macOS.
private enum WaygateStatusIcon {
    @MainActor private static var cache: [MenuBarIconState: NSImage] = [:]

    @MainActor
    static func image(for state: MenuBarIconState) -> NSImage {
        if let cached = cache[state] { return cached }
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }

            let scale = min(rect.width, rect.height) / 18.0
            let t = NSAffineTransform()
            t.translateX(by: rect.minX, yBy: rect.minY)
            t.scale(by: scale)
            t.concat()

            let color = NSColor.black
            let archAlpha: CGFloat = (state == .off) ? 0.42 : 1.0
            color.withAlphaComponent(archAlpha).setStroke()

            // Арка-портал (Gate)
            let arch = NSBezierPath()
            arch.lineWidth = 2.05
            arch.lineCapStyle = .round
            arch.lineJoinStyle = .round
            arch.move(to: NSPoint(x: 3.9, y: 4.8))
            arch.line(to: NSPoint(x: 3.9, y: 10.6))
            arch.appendArc(withCenter: NSPoint(x: 9.0, y: 10.6), radius: 5.1, startAngle: 180, endAngle: 0, clockwise: true)
            arch.line(to: NSPoint(x: 14.1, y: 4.8))
            arch.stroke()

            // Дорога (Way), уходящая сквозь портал к горизонту
            let roadAlpha: CGFloat = (state == .off) ? 0.30 : 1.0
            color.withAlphaComponent(roadAlpha).setFill()
            let road = NSBezierPath()
            road.move(to: NSPoint(x: 1.9, y: 1.4))
            road.curve(to: NSPoint(x: 8.6, y: 6.3),
                       controlPoint1: NSPoint(x: 5.8, y: 2.3),
                       controlPoint2: NSPoint(x: 8.6, y: 4.3))
            road.curve(to: NSPoint(x: 7.4, y: 9.7),
                       controlPoint1: NSPoint(x: 8.6, y: 7.9),
                       controlPoint2: NSPoint(x: 7.4, y: 8.7))
            road.curve(to: NSPoint(x: 9.4, y: 11.4),
                       controlPoint1: NSPoint(x: 7.4, y: 10.6),
                       controlPoint2: NSPoint(x: 8.4, y: 11.2))
            road.curve(to: NSPoint(x: 8.5, y: 9.6),
                       controlPoint1: NSPoint(x: 8.8, y: 10.9),
                       controlPoint2: NSPoint(x: 8.5, y: 10.3))
            road.curve(to: NSPoint(x: 10.8, y: 6.0),
                       controlPoint1: NSPoint(x: 8.5, y: 8.4),
                       controlPoint2: NSPoint(x: 10.8, y: 7.8))
            road.curve(to: NSPoint(x: 5.8, y: 1.4),
                       controlPoint1: NSPoint(x: 10.8, y: 3.8),
                       controlPoint2: NSPoint(x: 8.6, y: 2.2))
            road.close()
            road.fill()

            // Индикатор предупреждения (VPN пропал / блокировка / нет отклика)
            if state == .warning {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 13.7, y: 13.7, width: 3.3, height: 3.3)).fill()
            }
            return true
        }
        img.isTemplate = true
        cache[state] = img
        return img
    }
}

/// Иконка Waygate в системной строке меню macOS (обновляется по фазе шлюза и состоянию устройств).
struct MenuBarLabelView: View {
    @ObservedObject var model: GatewayModel
    @ObservedObject var devices: DevicesModel

    private var iconState: MenuBarIconState {
        switch model.phase {
        case .off:
            return .off
        case .blocked, .stale:
            return .warning
        case .direct:
            if !devices.anyEnabled { return .off }
            return model.vpnExpected ? .warning : .active
        case .vpn:
            return devices.anyEnabled ? .active : .off
        case .starting, .stopping:
            return .active
        }
    }

    var body: some View {
        Image(nsImage: WaygateStatusIcon.image(for: iconState))
            .accessibilityLabel("Waygate")
    }
}

/// Компактный popover строки меню: состояние шлюза, главный переключатель, быстрый доступ к устройствам, «Открыть» и «Выйти».
struct MenuBarPopoverView: View {
    @ObservedObject var model: GatewayModel
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared
    let onOpenMain: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var iconTint: Color {
        if model.isOn && !devices.anyEnabled { return .orange }
        return model.isOn ? Color(nsColor: model.iconColor) : .secondary
    }

    private var statusBadge: (text: String, color: Color) {
        switch model.phase {
        case .off: return (L.common.off, .secondary)
        case .starting: return (L.common.starting, .secondary)
        case .stopping: return (L.common.stopping, .secondary)
        case .vpn:
            return devices.anyEnabled
                ? (L.main.statusRunningVpn, .green)
                : (L.common.offForAll, .orange)
        case .direct:
            if !devices.anyEnabled { return (L.common.offForAll, .orange) }
            return model.vpnExpected
                ? (L.main.statusDirectNoVpn, .orange)
                : (L.main.statusRunning, .green)
        case .blocked: return (L.main.statusBlockedNoVpn, .red)
        case .stale: return (L.main.statusNotResponding, .orange)
        }
    }

    private var statusSubline: String {
        if model.isOn, devices.anyEnabled, !model.egress.isEmpty {
            return "\(statusBadge.text) · \(model.egress)"
        }
        return statusBadge.text
    }

    var body: some View {
        let _ = lang.language
        VStack(alignment: .leading, spacing: 10) {
            // Шапка: статус + главный переключатель шлюза
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(iconTint.opacity(colorScheme == .dark ? 0.22 : 0.14))
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(iconTint.opacity(colorScheme == .dark ? 0.34 : 0.22), lineWidth: 0.5)
                    Image(systemName: model.iconName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(iconTint)
                }
                .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Waygate")
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusBadge.color)
                            .frame(width: 6, height: 6)
                        Text(statusSubline)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if model.busy {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 38, alignment: .trailing)
                } else {
                    Toggle("", isOn: Binding(
                        get: { devices.anyEnabled && (model.isOn || model.phase == .starting || model.phase == .stopping) },
                        set: { $0 ? devices.enableAll() : devices.disableAll() }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(model.busy || devices.managed.isEmpty)
                    .help(L.main.allComputersHelp)
                }
            }

            if let msg = model.message, !msg.isEmpty {
                NoticeBanner(text: msg, color: .orange)
            } else if model.phase == .blocked {
                NoticeBanner(text: L.gateway.descBlockedNoVpn, color: .red)
            } else if model.isOn && !devices.anyEnabled && !devices.managed.isEmpty {
                NoticeBanner(text: L.main.allDevicesOffBanner, color: .orange)
            }

            Divider()

            // Быстрый список устройств
            VStack(alignment: .leading, spacing: 6) {
                Text(L.sidebar.myComputers)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                if devices.managed.isEmpty {
                    Text(L.menubar.noDevices)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                } else if devices.managed.count <= 5 {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(devices.managed) { device in
                            MenuBarDeviceRow(device: device, devices: devices)
                        }
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(devices.managed) { device in
                                MenuBarDeviceRow(device: device, devices: devices)
                            }
                        }
                    }
                    .frame(height: 220)
                }
            }

            Divider()

            // Нижние действия: открыть окно / выйти
            HStack(spacing: 8) {
                MenuBarActionButton(title: L.menubar.openWaygate, systemImage: "macwindow", action: onOpenMain)
                Spacer(minLength: 4)
                MenuBarActionButton(title: L.menubar.quitWaygate, systemImage: "power", role: .destructive) {
                    Quit.requestTerminate()
                }
            }
        }
        .padding(12)
        .frame(width: 304)
    }
}

private struct MenuBarDeviceRow: View {
    let device: Device
    @ObservedObject var devices: DevicesModel
    @ObservedObject private var lang = LanguageManager.shared
    @State private var hovered = false
    @State private var terminalHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = lang.language
        let st = devices.state(device.ip)
        let dot = DeviceStatus.dot(enabled: device.enabled, reachable: st.reachable)
        let statusText: String? = {
            if !device.enabled { return L.device.statusOffLower }
            if st.reachable == true { return L.device.statusOnlineLower }
            if st.reachable == false { return L.device.statusOfflineLower }
            return nil
        }()
        let subtitle = statusText.map { "\(device.ip) · \($0)" } ?? device.ip

        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(dot.opacity(colorScheme == .dark ? 0.18 : 0.12))
                Image(systemName: DeviceIcon.symbol(name: device.name, ssh: device.hasSSHLogin))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(device.enabled ? dot : .secondary)
            }
            .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if let url = device.sshURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "terminal")
                        .font(.caption)
                        .foregroundStyle(terminalHovered ? Color.primary : Color.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { terminalHovered = $0 }
                .animation(.easeInOut(duration: 0.12), value: terminalHovered)
                .help(L.main.terminalHelp(user: device.user, ip: device.ip))
            }

            Toggle("", isOn: Binding(
                get: { device.enabled },
                set: { devices.setEnabled(ip: device.ip, $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovered ? (colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)) : .clear)
        )
        .onHover { hovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: hovered)
    }
}

private struct MenuBarActionButton: View {
    let title: String
    let systemImage: String
    var role: ButtonRole? = nil
    let action: () -> Void
    @State private var hovered = false
    @State private var terminalHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.medium))
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
            }
            .foregroundStyle(role == .destructive && hovered ? Color.red : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered ? (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.06)) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: hovered)
    }
}
