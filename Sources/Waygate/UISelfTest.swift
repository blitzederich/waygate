import SwiftUI
import AppKit

@MainActor
enum UISelfTest {
    static func render<V: View>(_ v: V, to path: String) -> Bool {
        let root = v.preferredColorScheme(.light).background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .aqua)
        let size = host.fittingSize
        guard size.width > 100, size.height > 50 else { return false }
        host.frame = NSRect(origin: .zero, size: size)
        let win = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .aqua)
        win.backgroundColor = .windowBackgroundColor
        win.contentView = host
        // Offscreen NSWindow is required so SwiftUI actually lays out and renders text.
        win.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        win.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        win.orderOut(nil)
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    static func run(outDir: String) -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dg-ui-\(getpid())")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("ctl"), withIntermediateDirectories: true)
        let gw = GatewayModel(testBase: tmp)
        let dev = DevicesModel(gateway: gw, passive: true)
        let lan = LANSubnet(iface: "en0", address: "192.168.1.50", net: Networks.int("192.168.1.0")!, mask: Networks.int("255.255.255.0")!)
        let ifs = [Networks.Iface(name: "en0", ip: "192.168.1.50", mask: 0xffffff00, up: true),
                   Networks.Iface(name: "utun4", ip: "10.8.0.2", mask: 0xffffff00, up: true),
                   Networks.Iface(name: "utun5", ip: "10.66.0.2", mask: 0xffffffff, up: true)]
        let services = Networks.parseServiceOrder("(1) USB 10/100 LAN\n(Hardware Port: USB 10/100 LAN, Device: en6)\n\n(2) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n")
        let vpns = Networks.parseNCList("* (Connected)  11111111-2222-3333-4444-555555555555 VPN (com.example.vpn) \"Office VPN\"  [VPN:com.example.vpn]\n* (Disconnected) AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE PPP --> L2TP \"Home L2TP\"  [PPP:L2TP]\n")
        let nets = Networks.build(Networks.Inputs(ifaces: ifs, services: services, vpns: [(vpns[0], "utun4"), (vpns[1], nil)],
                                                 routes: ["utun5": ["0/1"], "utun4": ["10.20.0/24", "203.0.113.9/32"]], gateways: ["en0": "192.168.1.1"],
                                                 ssids: ["en0": "HomeNet"], macEgress: "utun5", primary: lan,
                                                 vpnPrograms: [vpns[0].uuid: "Example Client"],
                                                 tunnelPrograms: ["utun5": Networks.TunnelProgram(iface: "utun5", name: "Studio VPN", bundleId: "org.example.studio", hide: false)]))
        dev.testSetNetworks(NetworkSnapshot(lans: [lan], primary: lan, router: "192.168.1.1", networks: nets, macEgressIface: "utun5", loaded: true))
        _ = dev.addManaged(Device(ip: "192.168.1.115", name: "lab1", user: "alice", mac: nil, viaApp: true))
        _ = dev.addManaged(Device(ip: "192.168.1.120", name: "lab2", user: "bob", mac: "aa:bb:cc:dd:ee:ff", viaApp: true, enabled: false, egress: EgressPolicy(allowed: [AllowedNet(key: "vpn:Office VPN", name: "Office VPN", kind: .vpn), AllowedNet(key: "app:org.example.studio", name: "Studio VPN", kind: .tunnel), AllowedNet(key: "svc:Old Ethernet", name: "Old Ethernet", kind: .physical)])))
        if let d = dev.managed.first(where: { $0.ip == "192.168.1.120" }) { dev.setEnabled(ip: d.ip, false) }
        dev.testFill(discovered: [
            DiscoveredHost(ip: "192.168.1.1", mac: "4c:9e:ff:aa:bb:cc", name: nil, ssh: false),
            DiscoveredHost(ip: "192.168.1.131", mac: "00:11:22:33:44:55", name: "new-laptop", ssh: true),
            DiscoveredHost(ip: "192.168.1.140", mac: "00:11:22:33:44:66", name: nil, ssh: false),
        ], states: ["192.168.1.115": DeviceState(reachable: true, publicIP: .value("203.0.113.45")), "192.168.1.120": DeviceState(reachable: false, publicIP: .idle)])
        var ok = true
        func r<V: View>(_ name: String, _ v: V) { let good = render(v, to: outDir + "/\(name).png"); fputs("self-test-ui: \(good ? "ok" : "FAIL") \(name)\n", stderr); ok = ok && good }
        r("main", ContentView(model: gw, devices: dev).frame(width: 960, height: 640))
        if let d = dev.managed.first(where: { $0.ip == "192.168.1.120" }) {
            r("detail-device", ManagedDetailView(device: d, devices: dev, gateway: gw, askRemove: {}).frame(width: 640, height: 900))
        }
        if let h = dev.discoveredUnmanaged.first(where: { $0.ip == "192.168.1.131" }) {
            r("detail-found", FoundDetailView(host: h, devices: dev).frame(width: 640, height: 420))
        }
        r("sheet-bypass-confirm", BypassConfirmSheet(deviceName: "lab2", network: "Wi-Fi — «HomeNet»", onConfirm: {}, onCancel: {}))
        r("detail-empty", EmptyDetailView(devices: dev).frame(width: 640, height: 420))
        let info = PreflightInfo(parsing: "hostname=lab2\nos=Ubuntu 24.04\nnm_active=1\ngw_ping=1\nprofile=u1|HomeWiFi|802-11-wireless|wlp4s0|x\nprofile=u2|Wired connection 1|802-3-ethernet||y\nprofiles_n=2")
        func sheet(_ name: String, mode: SetupSession.Mode, _ f: (SetupSession) -> Void) {
            let s = SetupSession(mode: mode, ip: "192.168.1.131", user: "bob", name: "new-laptop", mac: nil, owner: nil)
            f(s); r(name, SetupSheet(session: s))
        }
        sheet("sheet-credentials", mode: .setup) { $0.testSet(stage: .credentials, error: "Incorrect SSH username or password.") }
        sheet("sheet-review", mode: .setup) { $0.testSet(stage: .review, info: info, needsPassword: false, authHint: "Signed in with SSH key — no password needed.") }
        sheet("sheet-running", mode: .setup) { $0.testSet(stage: .running, steps: (0..<4).map { SetupSession.Step(id: $0, title: "Step \($0 + 1)", state: $0 < 2 ? .done : ($0 == 2 ? .running : .pending)) }) }
        sheet("sheet-failed", mode: .setup) { $0.testSet(stage: .failed, error: "Connection via this Mac could not be confirmed: failed to apply network settings on the computer. Original settings were restored.") }
        let titles = ["Authorizing login from this Mac", "Verifying login from this Mac", "Uploading setup tool", "Installing setup tool",
                      "Backing up current network settings", "Routing internet through this Mac (auto-rollback in 180 s if unreachable)", "Waiting and verifying connectivity", "Confirming setup"]
        sheet("sheet-failed-steps", mode: .setup) {
            $0.testSet(stage: .failed, steps: titles.enumerated().map { SetupSession.Step(id: $0.offset, title: $0.element, state: $0.offset < 3 ? .done : ($0.offset == 3 ? .failed : .pending)) },
                       error: "Installing setup tool: Incorrect sudo password on the computer. Enter the remote user password, not your Mac password; check keyboard layout and Caps Lock.\nComputer output (exit 1): sudo: 1 incorrect password attempt",
                       canRetryWithPassword: true)
        }
        sheet("sheet-review-gateway-off", mode: .setup) {
            $0.testSet(stage: .review, info: info, error: DevicesModel.gatewayOffText, needsPassword: false, authHint: "Signed in with SSH key — no password needed.", gatewayOff: true)
        }
        sheet("sheet-rollback", mode: .rollback) { $0.testSet(stage: .credentials) }
        sheet("sheet-adopt", mode: .adopt) { $0.testSet(stage: .credentials) }
        return ok ? 0 : 1
    }

    private final class KeyRenderWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        override var backingScaleFactor: CGFloat { 2.0 }
    }

    private static func forceRetinaScale(in view: NSView, scale: CGFloat) {
        view.wantsLayer = true
        if let layer = view.layer {
            forceRetinaLayerScale(layer, scale: scale)
        }
        for sub in view.subviews {
            forceRetinaScale(in: sub, scale: scale)
        }
    }

    private static func forceRetinaLayerScale(_ layer: CALayer, scale: CGFloat) {
        if layer.contentsScale != scale {
            layer.contentsScale = scale
            layer.setNeedsDisplay()
        }
        for sub in layer.sublayers ?? [] {
            forceRetinaLayerScale(sub, scale: scale)
        }
    }

    private static func makeRetinaRep(size: NSSize) -> NSBitmapImageRep? {
        let scale = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(ceil(size.width)) * scale),
            pixelsHigh: max(1, Int(ceil(size.height)) * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = size
        return rep
    }

    private struct DocSplitWindow<Detail: View>: View {
        let model: GatewayModel
        let devices: DevicesModel
        let selection: SidebarID
        let title: String
        let showTerminal: Bool
        @ViewBuilder let detail: () -> Detail

        var body: some View {
            HStack(spacing: 0) {
                // Sidebar column (macOS Tahoe Dark Glass tone)
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Circle().fill(Color(red: 1.0, green: 0.373, blue: 0.341)).frame(width: 12, height: 12)
                        Circle().fill(Color(red: 0.996, green: 0.737, blue: 0.180)).frame(width: 12, height: 12)
                        Circle().fill(Color(red: 0.157, green: 0.784, blue: 0.251)).frame(width: 12, height: 12)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 46)

                    SidebarView(
                        devices: devices,
                        model: model,
                        selection: .constant(selection),
                        manualAdd: .constant(false)
                    )
                }
                .frame(width: 266)
                .background(Color(nsColor: NSColor(calibratedWhite: 0.145, alpha: 1.0)))

                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 1)

                // Detail column
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "sidebar.leading")
                            .font(.system(size: 14.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.11), lineWidth: 0.8))
                            )
                        Text(title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        if showTerminal {
                            Image(systemName: "terminal")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.88))
                                .frame(width: 32, height: 32)
                                .background(
                                    Circle()
                                        .fill(Color.white.opacity(0.07))
                                        .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8))
                                )
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 48)

                    detail()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .background(Color(nsColor: NSColor(calibratedWhite: 0.115, alpha: 1.0)))
            }
            .preferredColorScheme(.dark)
            .tint(.blue)
        }
    }

    private static func collectSwitches(in view: NSView, out: inout [NSSwitch]) {
        if let sw = view as? NSSwitch { out.append(sw) }
        for sub in view.subviews { collectSwitches(in: sub, out: &out) }
    }

    /// Offscreen AppKit renders NSSwitch in its unfocused gray state because background CLI processes
    /// cannot become the active foreground app. Redraw ON switches in authentic macOS dark-mode blue.
    private static func tintActiveSwitches(in host: NSView, onto rep: NSBitmapImageRep) {
        var switches: [NSSwitch] = []
        collectSwitches(in: host, out: &switches)
        let activeSwitches = switches.filter { $0.state == .on && !$0.isHiddenOrHasHiddenAncestor }
        guard !activeSwitches.isEmpty,
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        let hostHeight = host.bounds.height

        for sw in activeSwitches {
            let alignBounds = sw.alignmentRect(forFrame: sw.bounds)
            var r = sw.convert(alignBounds, to: host)
            if host.isFlipped {
                r.origin.y = hostHeight - r.maxY
            }
            guard r.width >= 16, r.height >= 10 else { continue }

            // Fill the exact alignmentRect of NSSwitch edge-to-edge so no inactive gray rim peeks out
            let trackRect = r
            let trackH = trackRect.height
            let trackW = trackRect.width
            let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: trackH / 2, yRadius: trackH / 2)

            // Vibrant macOS dark-mode system blue (#0A84FF) with subtle top sheen
            let blueGrad = NSGradient(
                starting: NSColor(srgbRed: 0.10, green: 0.56, blue: 1.0, alpha: 1.0),
                ending: NSColor(srgbRed: 0.039, green: 0.49, blue: 0.98, alpha: 1.0)
            )
            blueGrad?.draw(in: trackPath, angle: -90)

            // Subtle inner highlight ring
            NSColor.white.withAlphaComponent(0.14).setStroke()
            let strokePath = NSBezierPath(roundedRect: trackRect.insetBy(dx: 0.5, dy: 0.5), xRadius: (trackH - 1) / 2, yRadius: (trackH - 1) / 2)
            strokePath.lineWidth = 0.8
            strokePath.stroke()

            // Crisp white Tahoe pill knob on the right (matches native NSSwitch proportions)
            let inset = max(1.5, trackH * 0.095)
            let knobH = trackH - inset * 2
            let knobW = min(trackW * 0.58, max(knobH, knobH * 1.42))
            let knobRect = NSRect(
                x: trackRect.maxX - inset - knobW,
                y: trackRect.minY + inset,
                width: knobW,
                height: knobH
            )
            NSGraphicsContext.saveGraphicsState()
            let knobShadow = NSShadow()
            knobShadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            knobShadow.shadowOffset = NSSize(width: 0, height: -0.8)
            knobShadow.shadowBlurRadius = 2.0
            knobShadow.set()
            NSColor.white.setFill()
            NSBezierPath(roundedRect: knobRect, xRadius: knobH / 2, yRadius: knobH / 2).fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        NSGraphicsContext.restoreGraphicsState()
    }

    private static func renderDarkWindow<V: View>(_ v: V, size: NSSize, to path: String) -> Bool {
        let dark = NSAppearance(named: .darkAqua)
        NSApp.appearance = dark
        let root = v
            .frame(width: size.width, height: size.height)
            .preferredColorScheme(.dark)
            .environment(\.displayScale, 2.0)
        let host = NSHostingView(rootView: root)
        host.appearance = dark
        host.wantsLayer = true
        host.frame = NSRect(origin: .zero, size: size)

        let win = KeyRenderWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.appearance = dark
        win.isOpaque = false
        win.backgroundColor = .clear
        win.contentView = host
        win.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        win.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        forceRetinaScale(in: host, scale: 2.0)
        host.layoutSubtreeIfNeeded()
        win.displayIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        forceRetinaScale(in: host, scale: 2.0)
        CATransaction.flush()

        let bounds = host.bounds
        guard let rep = makeRetinaRep(size: bounds.size) else {
            win.orderOut(nil)
            return false
        }
        host.cacheDisplay(in: bounds, to: rep)
        tintActiveSwitches(in: host, onto: rep)
        win.orderOut(nil)

        let pad: CGFloat = 28
        let canvasSize = NSSize(width: bounds.width + pad * 2, height: bounds.height + pad * 2)
        guard let outRep = makeRetinaRep(size: canvasSize),
              let ctx = NSGraphicsContext(bitmapImageRep: outRep) else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high

        let img = NSImage(size: bounds.size)
        img.addRepresentation(rep)

        let winRect = NSRect(x: pad, y: pad + 4, width: bounds.width, height: bounds.height)
        let cornerRadius: CGFloat = 16

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowOffset = NSSize(width: 0, height: -10)
        shadow.shadowBlurRadius = 22
        shadow.set()
        NSColor(white: 0.12, alpha: 1.0).setFill()
        NSBezierPath(roundedRect: winRect, xRadius: cornerRadius, yRadius: cornerRadius).fill()

        NSGraphicsContext.current?.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
        NSBezierPath(roundedRect: winRect, xRadius: cornerRadius, yRadius: cornerRadius).addClip()
        img.draw(in: winRect, from: NSRect(origin: .zero, size: bounds.size), operation: .sourceOver, fraction: 1.0)

        NSColor.white.withAlphaComponent(0.14).setStroke()
        let border = NSBezierPath(roundedRect: winRect.insetBy(dx: 0.5, dy: 0.5), xRadius: cornerRadius, yRadius: cornerRadius)
        border.lineWidth = 1
        border.stroke()

        NSGraphicsContext.restoreGraphicsState()
        guard let png = outRep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    private static func renderDarkPopover(model: GatewayModel, devices: DevicesModel, to path: String) -> Bool {
        let dark = NSAppearance(named: .darkAqua)
        NSApp.appearance = dark
        let popoverContent = MenuBarPopoverView(model: model, devices: devices, onOpenMain: {})
            .preferredColorScheme(.dark)
            .tint(.blue)
            .background(Color(nsColor: NSColor(calibratedWhite: 0.145, alpha: 1.0)))

        let card = VStack(spacing: 0) {
            // Subtle dark macOS menu bar strip above the popover
            HStack {
                Spacer()
                HStack(spacing: 6) {
                    MenuBarLabelView(model: model, devices: devices)
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.16))
                )
                .padding(.trailing, 22)
            }
            .frame(height: 30)
            .background(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.96)))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            )
            .padding(.bottom, 8)

            popoverContent
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 10)
        }
        .padding(28)
        .frame(width: 356)
        .preferredColorScheme(.dark)
        .tint(.blue)

        let host = NSHostingView(rootView: card.environment(\.displayScale, 2.0))
        host.appearance = dark
        host.wantsLayer = true
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)

        let win = KeyRenderWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = dark
        win.isOpaque = false
        win.backgroundColor = .clear
        win.contentView = host
        win.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        win.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        forceRetinaScale(in: host, scale: 2.0)
        host.layoutSubtreeIfNeeded()
        win.displayIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        forceRetinaScale(in: host, scale: 2.0)
        CATransaction.flush()

        guard let rep = makeRetinaRep(size: host.bounds.size) else {
            win.orderOut(nil)
            return false
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        tintActiveSwitches(in: host, onto: rep)
        win.orderOut(nil)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }

    static func renderDocs(outDir: String) -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("waygate-docs-\(getpid())")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try? FileManager.default.createDirectory(at: tmp.appendingPathComponent("ctl"), withIntermediateDirectories: true)

        let gw = GatewayModel(testBase: tmp)
        gw.testSetDemoState(
            phase: .vpn,
            egress: "utun5",
            natIfs: "utun4 utun5",
            vpn: true,
            vpnExpected: true,
            allow: [
                "192.168.1.105": "utun5",
                "192.168.1.112": "utun4",
                "192.168.1.124": "utun5"
            ],
            via: [
                "192.168.1.105": "utun5",
                "192.168.1.112": "utun4",
                "192.168.1.124": "utun5"
            ]
        )

        let dev = DevicesModel(gateway: gw, passive: true)
        let lan = LANSubnet(iface: "en0", address: "192.168.1.50", net: Networks.int("192.168.1.0")!, mask: Networks.int("255.255.255.0")!)
        let ifs = [
            Networks.Iface(name: "en0", ip: "192.168.1.50", mask: 0xffffff00, up: true),
            Networks.Iface(name: "utun4", ip: "10.20.4.18", mask: 0xffffff00, up: true),
            Networks.Iface(name: "utun5", ip: "10.66.0.2", mask: 0xffffffff, up: true),
        ]
        let services = Networks.parseServiceOrder("(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n")
        let vpns = Networks.parseNCList("* (Connected)  11111111-2222-3333-4444-555555555555 VPN (com.example.corp) \"Corporate VPN\"  [VPN:com.example.corp]\n")
        let nets = Networks.build(Networks.Inputs(
            ifaces: ifs,
            services: services,
            vpns: [(vpns[0], "utun4")],
            routes: ["utun5": ["0/1"], "utun4": ["10.20.0/24", "203.0.113.10/32"]],
            gateways: ["en0": "192.168.1.1"],
            ssids: ["en0": "Home Wi-Fi"],
            macEgress: "utun5",
            primary: lan,
            vpnPrograms: [vpns[0].uuid: "Corporate Client"],
            tunnelPrograms: ["utun5": Networks.TunnelProgram(iface: "utun5", name: "Personal VPN", bundleId: "org.example.personalvpn", hide: false)]
        ))
        dev.testSetNetworks(NetworkSnapshot(lans: [lan], primary: lan, router: "192.168.1.1", networks: nets, macEgressIface: "utun5", loaded: true))

        let corpNet = AllowedNet(key: "vpn:Corporate VPN", name: "Corporate VPN", kind: .vpn)
        let personalNet = AllowedNet(key: "app:org.example.personalvpn", name: "Personal VPN", kind: .tunnel)

        let ws = Device(
            ip: "192.168.1.105",
            name: "ubuntu-workstation",
            user: "dev",
            mac: "aa:bb:cc:11:22:33",
            viaApp: true,
            enabled: true,
            egress: EgressPolicy(allowed: [corpNet, personalNet])
        )
        _ = dev.addManaged(ws)
        _ = dev.addManaged(Device(
            ip: "192.168.1.112",
            name: "linux-build-box",
            user: "dev",
            mac: "aa:bb:cc:11:22:44",
            viaApp: true,
            enabled: true,
            egress: EgressPolicy(allowed: [corpNet])
        ))
        _ = dev.addManaged(Device(
            ip: "192.168.1.124",
            name: "iPad Pro",
            user: "",
            mac: "aa:bb:cc:11:22:55",
            viaApp: false,
            enabled: true,
            egress: EgressPolicy(allowed: [personalNet])
        ))
        dev.testFill(discovered: [
            DiscoveredHost(ip: "192.168.1.131", mac: "00:11:22:33:44:55", name: "raspberry-pi", ssh: true),
            DiscoveredHost(ip: "192.168.1.140", mac: "00:11:22:33:44:66", name: "Apple TV", ssh: false),
        ], states: [
            "192.168.1.105": DeviceState(reachable: true, publicIP: .value("198.51.100.42")),
            "192.168.1.112": DeviceState(reachable: true, publicIP: .value("198.51.100.42")),
            "192.168.1.124": DeviceState(reachable: true, publicIP: .idle),
        ])

        var ok = true
        let overviewOK = renderDarkWindow(
            DocSplitWindow(model: gw, devices: dev, selection: .mac, title: L.common.thisMac, showTerminal: false) {
                MacDetailView(model: gw, devices: dev)
            },
            size: NSSize(width: 940, height: 590),
            to: outDir + "/overview-dark.png"
        )
        fputs("render-docs: \(overviewOK ? "ok" : "FAIL") overview-dark.png\n", stderr)
        ok = ok && overviewOK

        let deviceOK = renderDarkWindow(
            DocSplitWindow(model: gw, devices: dev, selection: .managed(ws.ip), title: ws.name, showTerminal: true) {
                ManagedDetailView(device: ws, devices: dev, gateway: gw, askRemove: {})
            },
            size: NSSize(width: 940, height: 598),
            to: outDir + "/device-routing-dark.png"
        )
        fputs("render-docs: \(deviceOK ? "ok" : "FAIL") device-routing-dark.png\n", stderr)
        ok = ok && deviceOK

        let popoverOK = renderDarkPopover(model: gw, devices: dev, to: outDir + "/menubar-dark.png")
        fputs("render-docs: \(popoverOK ? "ok" : "FAIL") menubar-dark.png\n", stderr)
        ok = ok && popoverOK

        return ok ? 0 : 1
    }
}
