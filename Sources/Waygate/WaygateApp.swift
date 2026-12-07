import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = GatewayModel()
    lazy var devices = DevicesModel(gateway: model)
    var openMainWindowAction: (() -> Void)?
    private var windowObs: NSObjectProtocol?

    private var hasVisibleMainWindow: Bool {
        NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && !$0.isSheet }
    }

    func showMainWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if let win = NSApp.windows.first(where: { $0.canBecomeMain }) {
            win.makeKeyAndOrderFront(nil)
        } else {
            openMainWindowAction?()
        }
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Updater.shared.gateway = model
        windowObs = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: nil
        ) { [weak self] note in
            let closing = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self else { return }
                if Quit.isStopping { return }
                guard let closing, closing.canBecomeMain, !closing.isSheet else { return }
                let others = NSApp.windows.filter { $0 !== closing && $0.canBecomeMain && $0.isVisible && !$0.isSheet }
                if others.isEmpty {
                    if self.model.keepInMenuBar {
                        DispatchQueue.main.async {
                            if !self.hasVisibleMainWindow && self.model.keepInMenuBar && !Quit.isStopping {
                                NSApp.setActivationPolicy(.accessory)
                            }
                        }
                    } else {
                        Quit.requestTerminate()
                    }
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !model.keepInMenuBar
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Quit.shouldTerminate(
            isAlive: { GatewayModel.isCoreRunning() },
            stop: { [model] in model.turnOff() }
        )
    }
}

struct WaygateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var lang = LanguageManager.shared
    @AppStorage("keepInMenuBar") private var keepInMenuBar = true
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Waygate", id: "main") {
            ContentView(model: delegate.model, devices: delegate.devices)
                .onAppear {
                    delegate.openMainWindowAction = { openWindow(id: "main") }
                }
        }
        .defaultSize(width: 960, height: 640)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(L.about.menuItem) {
                    AboutWindowController.shared.show()
                }
                Button(L.updater.menuItem) {
                    AboutWindowController.shared.show(checkForUpdates: true)
                }
            }
            CommandGroup(after: .appSettings) {
                Menu(L.app.language) {
                    Picker(L.app.language, selection: $lang.language) {
                        ForEach(AppLanguage.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
        }

        MenuBarExtra(isInserted: $keepInMenuBar) {
            MenuBarPopoverView(
                model: delegate.model,
                devices: delegate.devices,
                onOpenMain: {
                    delegate.openMainWindowAction = { openWindow(id: "main") }
                    delegate.showMainWindow()
                }
            )
        } label: {
            MenuBarLabelView(model: delegate.model, devices: delegate.devices)
        }
        .menuBarExtraStyle(.window)
    }
}
