import Foundation
import AppKit

let args = CommandLine.arguments
if args.count == 6, args[1] == "--print-launch-command" {
    print(GatewayModel.launchCommand(script: args[2], hash: args[3], pid: Int32(args[4]) ?? 0, ctl: args[5]))
    exit(0)
}
if args.count >= 2, args[1] == "--self-test-l10n" {
    exit(LocalizationRuntime.runSelfTests())
}
if args.count >= 2, args[1] == "--self-test-quit" {
    LanguageStore.forceLanguageForTests(.en)
    exit(Quit.runSelfTests())
}
if args.count >= 2, args[1] == "--self-test-public-ip" {
    LanguageStore.forceLanguageForTests(.en)
    exit(PublicIP.runSelfTests())
}
if args.count >= 2, args[1] == "--self-test-updater" {
    LanguageStore.forceLanguageForTests(.en)
    exit(Updater.runSelfTests())
}
if args.count >= 2, args[1] == "--self-test-devices" {
    LanguageStore.forceLanguageForTests(.en)
    exit(Discovery.runSelfTests())
}
if args.count >= 2, args[1] == "--self-test-setup" {
    LanguageStore.forceLanguageForTests(.en)
    exit(SetupEngine.runSelfTests())
}
if args.count == 3, args[1] == "--self-test-ui" {
    LanguageStore.forceLanguageForTests(.en)
    exit(MainActor.assumeIsolated { UISelfTest.run(outDir: args[2]) })
}
if args.count == 3, args[1] == "--render-docs" {
    LanguageStore.forceLanguageForTests(.en)
    exit(MainActor.assumeIsolated { UISelfTest.renderDocs(outDir: args[2]) })
}
if args.count == 6, args[1] == "--setup-cli" {
    LanguageStore.forceLanguageForTests(.en)
    exit(SetupCLI.run(mode: args[2], user: args[3], host: args[4], gw: args[5], allowRealSSH: false))
}
if args.count == 6, args[1] == "--setup-device" {
    exit(SetupCLI.run(mode: args[2], user: args[3], host: args[4], gw: args[5], allowRealSSH: true))
}
if args.count == 3, args[1] == "--send-quit", let pid = Int32(args[2]) {
    let ok = NSRunningApplication(processIdentifier: pid)?.terminate() ?? false
    exit(ok ? 0 : 1)
}
if args.count >= 2, args[1] == "--quit-e2e" {
    QuitE2E.run(arguments: args)
}
if args.count >= 2, args[1] == "--list-networks" {
    let g = DispatchGroup()
    g.enter()
    Task {
        await Networks.printNetworkDiagnostics()
        g.leave()
    }
    g.wait()
    exit(0)
}

WaygateApp.main()
