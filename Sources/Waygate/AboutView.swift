import SwiftUI
import AppKit

enum WaygateInfo {
    static let repoURL = URL(string: "https://github.com/blitzederich/waygate")!
    static let issuesURL = URL(string: "https://github.com/blitzederich/waygate/issues/new")!
    static let releasesURL = URL(string: "https://github.com/blitzederich/waygate/releases")!
    static let authorName = "Alexander Samorodov"
    static let contactEmail = "blitzederich@gmail.com"
    static let copyrightLine = "© 2026 \(authorName)"

    static var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    static var displayVersion: String {
        "\(shortVersion) (\(buildNumber))"
    }

    static var mailtoURL: URL {
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = contactEmail
        c.queryItems = [URLQueryItem(name: "subject", value: "Waygate \(shortVersion)")]
        return c.url ?? URL(string: "mailto:\(contactEmail)")!
    }

    static var diagnosticSummary: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        return "Waygate \(shortVersion) (\(buildNumber)) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) (\(arch))"
    }
}

@MainActor
final class AboutWindowController: NSObject, NSWindowDelegate {
    static let shared = AboutWindowController()
    private var panel: NSPanel?

    func show(checkForUpdates: Bool = false) {
        if let panel {
            panel.title = L.about.menuItem
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if checkForUpdates { Updater.shared.checkForUpdates() }
            return
        }

        let host = NSHostingView(rootView: AboutWindowView())
        host.sizingOptions = [.intrinsicContentSize]
        let size = host.fittingSize
        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        p.title = L.about.menuItem
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.isFloatingPanel = false
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.contentView = host
        p.delegate = self
        p.center()
        panel = p

        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if checkForUpdates { Updater.shared.checkForUpdates() }
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        Updater.shared.resetTransientState()
    }
}

struct AboutWindowView: View {
    @ObservedObject private var lang = LanguageManager.shared
    @ObservedObject private var updater = Updater.shared
    @State private var copied = false
    @State private var hoverVersion = false
    @State private var hoverEmail = false

    private var appIcon: NSImage {
        NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()
    }

    var body: some View {
        let _ = lang.language
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 84, height: 84)
                    .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 4)

                Text("Waygate")
                    .font(.system(size: 22, weight: .bold))

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(WaygateInfo.diagnosticSummary, forType: .string)
                    withAnimation(.easeInOut(duration: 0.15)) { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        withAnimation(.easeInOut(duration: 0.2)) { copied = false }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if copied {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.green)
                            Text(L.about.copied)
                                .foregroundStyle(.green)
                        } else {
                            Text(L.about.version(version: WaygateInfo.displayVersion))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(hoverVersion ? 0.09 : 0.05))
                    )
                }
                .buttonStyle(.plain)
                .onHover { hoverVersion = $0 }
                .help(L.about.copyVersionHelp)

                Text(L.about.tagline)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }

            // Warm dedication block
            VStack(spacing: 7) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(red: 0.95, green: 0.36, blue: 0.46))

                Text(L.about.dedication)
                    .font(.callout.italic())
                    .foregroundStyle(.primary.opacity(0.88))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
            )

            // Quick links
            HStack(spacing: 8) {
                AboutLinkButton(title: L.about.github, systemImage: "chevron.left.forwardslash.chevron.right") {
                    NSWorkspace.shared.open(WaygateInfo.repoURL)
                }
                AboutLinkButton(title: L.about.reportIssue, systemImage: "exclamationmark.bubble") {
                    NSWorkspace.shared.open(WaygateInfo.issuesURL)
                }
                AboutLinkButton(title: L.about.releases, systemImage: "arrow.down.circle") {
                    NSWorkspace.shared.open(WaygateInfo.releasesURL)
                }
            }

            // On-demand software update section (zero background requests)
            AboutUpdateSection(updater: updater)

            Divider()
                .opacity(0.5)

            // Author & direct email
            VStack(spacing: 5) {
                Text(WaygateInfo.copyrightLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    NSWorkspace.shared.open(WaygateInfo.mailtoURL)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "envelope")
                            .font(.system(size: 11))
                        Text(WaygateInfo.contactEmail)
                            .underline(hoverEmail)
                    }
                    .font(.caption)
                    .foregroundStyle(hoverEmail ? .primary : .secondary)
                }
                .buttonStyle(.plain)
                .onHover { hoverEmail = $0 }
                .help(L.about.emailHelp)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 22)
        .frame(width: 390)
        .animation(.easeInOut(duration: 0.16), value: updater.state)
    }
}

private struct AboutUpdateSection: View {
    @ObservedObject var updater: Updater
    @ObservedObject private var lang = LanguageManager.shared

    var body: some View {
        let _ = lang.language
        switch updater.state {
        case .idle, .checking, .upToDate:
            VStack(spacing: 8) {
                Button {
                    updater.checkForUpdates()
                } label: {
                    Label(L.updater.checkButton, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(updater.isBusy)

                ZStack {
                    switch updater.state {
                    case .checking:
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(L.updater.checking)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .transition(.opacity)
                    case .upToDate(let current):
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.system(size: 12))
                            Text(L.updater.upToDate(version: current))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .transition(.opacity)
                    default:
                        Color.clear
                    }
                }
                .frame(height: 16)
            }

        case .available(let info):
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.blue)
                    Text(L.updater.availableTitle(version: info.version.description))
                        .font(.callout.weight(.semibold))
                }
                if !info.notes.isEmpty {
                    Text(info.notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button(L.updater.installButton) {
                        updater.install(info)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(L.updater.openInBrowser) {
                        NSWorkspace.shared.open(info.htmlURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 1)
                    )
            )

        case .downloading(let progress):
            VStack(spacing: 6) {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                Text(L.updater.downloading(percent: Int((progress * 100).rounded())))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

        case .verifying:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(L.updater.verifying)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

        case .installing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(L.updater.installing)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

        case .openedDmg:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.system(size: 13))
                Text(L.updater.openedDmg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

        case .failed(let message):
            VStack(spacing: 6) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L.updater.retry) {
                    updater.checkForUpdates()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.vertical, 2)
        }
    }
}

private struct AboutLinkButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.primary.opacity(hovered ? 1.0 : 0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.11 : 0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8)
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

/// Subtle pinned footer at the bottom of the sidebar for quick access to About Waygate.
struct SidebarFooterBar: View {
    @ObservedObject private var lang = LanguageManager.shared
    @State private var hovered = false

    var body: some View {
        let _ = lang.language
        VStack(spacing: 0) {
            Divider()
                .opacity(0.35)
                .padding(.horizontal, 12)

            Button {
                AboutWindowController.shared.show()
            } label: {
                HStack(spacing: 6) {
                    Text("Waygate \(WaygateInfo.shortVersion)")
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(hovered ? .primary : .secondary)
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Text(L.about.button)
                            .font(.caption)
                            .lineLimit(1)
                        Image(systemName: "info.circle")
                            .font(.system(size: 12))
                    }
                    .foregroundStyle(hovered ? .primary : .secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.07 : 0.0))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(L.about.menuItem)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }
}
