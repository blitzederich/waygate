import Foundation

enum SetupCLI {
    static func run(mode: String, user: String, host: String, gw: String, allowRealSSH: Bool = false) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        @Sendable func out(_ s: String) { print(s); fflush(stdout) }
        if mode != "plan" && mode != "plan-rollback" {
            if let bin = env["DG_SSH_BIN"], !bin.isEmpty {
                SSHExec.binary = bin
            } else if !allowRealSSH {
                fputs("setup-cli: DG_SSH_BIN (mock ssh) is required. For real setup use: --setup-device ... (key and sudo -n, password only in DG_SETUP_PW if needed)\n", stderr)
                return 2
            }
        }
        SSHExec.askpassOverride = env["DG_ASKPASS"]
        SSHExec.identityOverride = env["DG_IDENTITY"]
        SSHExec.sshDirOverride = env["DG_SSH_DIR"]
        let scriptPath = env["DG_DEVICE_SCRIPT"] ?? Bundle.main.url(forResource: "device-setup", withExtension: "sh")?.path ?? ""
        let keyPath = env["DG_PUBKEY"] ?? SSHExec.publicKeyFile() ?? (NSHomeDirectory() + "/.ssh/id_ed25519.pub")
        let pubKey = try? String(contentsOfFile: keyPath, encoding: .utf8)
        let needsPubKey = (mode == "apply" || mode == "plan")
        guard let script = FileManager.default.contents(atPath: scriptPath),
              (!needsPubKey || pubKey != nil),
              let e = SetupEngine(user: user, host: host, gw: gw, password: env["DG_SETUP_PW"] ?? "", script: script, pubKey: pubKey) else {
            out("RESULT: error: invalid arguments, script, or key")
            return 2
        }
        e.pollInterval = Double(env["DG_POLL"] ?? "") ?? 3
        let sem = DispatchSemaphore(value: 0)
        var code: Int32 = 0
        Task.detached {
            switch mode {
            case "plan": out(e.dryRun(rollback: false)); out("RESULT: ok")
            case "plan-rollback": out(e.dryRun(rollback: true)); out("RESULT: ok")
            case "preflight":
                switch await e.preflight() {
                case .success(let i): out("blocker=\(i.blocker ?? "none")"); out("profiles=\(i.profiles.count)"); out("RESULT: ok")
                case .failure(let err): out("RESULT: error: \(err.message)"); code = 1
                }
            case "apply":
                switch await e.preflight() {
                case .failure(let err): out("RESULT: error: \(err.message)"); code = 1
                case .success(let i):
                    if let b = i.blocker { out("RESULT: error: \(b)"); code = 1; break }
                    let titles = e.applyStepTitles
                    let r = await e.apply { i, done in if done { out("step \(i + 1)/\(titles.count) ok: \(titles[i])") } }
                    switch r {
                    case .success: out("RESULT: ok")
                    case .failure(let err): out("RESULT: error: \(err.message)"); code = 1
                    }
                }
            case "rollback":
                _ = await e.preflight()
                let titles = e.rollbackStepTitles
                let r = await e.rollback { i, done in if done { out("step \(i + 1)/\(titles.count) ok: \(titles[i])") } }
                switch r {
                case .success: out("RESULT: ok")
                case .failure(let err): out("RESULT: error: \(err.message)"); code = 1
                }
            default: out("RESULT: error: unknown mode"); code = 2
            }
            sem.signal()
        }
        sem.wait()
        return code
    }
}
