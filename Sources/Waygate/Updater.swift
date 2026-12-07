import Foundation
import AppKit
import CryptoKit

struct SemVer: Comparable, Equatable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    var isPrerelease: Bool { !prerelease.isEmpty }

    var description: String {
        let base = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? base : "\(base)-\(prerelease.joined(separator: "."))"
    }

    init?(parsing raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
        guard !s.isEmpty else { return nil }

        let mainPart: String
        let prePart: String?
        if let dash = s.firstIndex(of: "-") {
            mainPart = String(s[..<dash])
            let after = String(s[s.index(after: dash)...])
            guard !after.isEmpty else { return nil }
            prePart = after
        } else {
            mainPart = s
            prePart = nil
        }

        let nums = mainPart.split(separator: ".", omittingEmptySubsequences: false)
        guard nums.count >= 2, nums.count <= 3 else { return nil }
        guard let maj = Int(nums[0]), maj >= 0,
              let min = Int(nums[1]), min >= 0 else { return nil }
        let pat: Int
        if nums.count == 3 {
            guard let p = Int(nums[2]), p >= 0 else { return nil }
            pat = p
        } else {
            pat = 0
        }

        let pre: [String]
        if let prePart {
            let parts = prePart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            pre = parts
        } else {
            pre = []
        }

        self.major = maj
        self.minor = min
        self.patch = pat
        self.prerelease = pre
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false } // stable > prerelease
        if rhs.prerelease.isEmpty { return true }  // prerelease < stable
        let count = max(lhs.prerelease.count, rhs.prerelease.count)
        for i in 0..<count {
            if i >= lhs.prerelease.count { return true }
            if i >= rhs.prerelease.count { return false }
            let a = lhs.prerelease[i]
            let b = rhs.prerelease[i]
            if a == b { continue }
            if let ai = Int(a), let bi = Int(b) { return ai < bi }
            if Int(a) != nil { return true }  // numeric < alphanumeric per SemVer 2.0.0
            if Int(b) != nil { return false }
            return a < b
        }
        return false
    }
}

struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let browserDownloadURL: String
        let size: Int64?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
        }
    }

    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case prerelease
        case assets
    }
}

struct UpdateReleaseInfo: Equatable, Sendable {
    let version: SemVer
    let tagName: String
    let notes: String
    let htmlURL: URL
    let dmgName: String
    let dmgURL: URL
    let checksumURL: URL
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func setContinuation(_ c: CheckedContinuation<URL, Error>) {
        lock.lock()
        continuation = c
        lock.unlock()
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, Updater.isTrustedURL(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(p)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(.failure(NSError(domain: "WaygateUpdater", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])))
            return
        }
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("waygate-dl-\(UUID().uuidString).dmg")
        do {
            try FileManager.default.moveItem(at: location, to: dst)
            finish(.success(dst))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }
}

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    nonisolated static let releasesAPIURL = URL(string: "https://api.github.com/repos/blitzederich/waygate/releases?per_page=15")!

    enum State: Equatable {
        case idle
        case checking
        case upToDate(current: String)
        case available(UpdateReleaseInfo)
        case downloading(progress: Double)
        case verifying
        case installing
        case openedDmg
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    weak var gateway: GatewayModel?
    private var activeTask: Task<Void, Never>?

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing: return true
        default: return false
        }
    }

    nonisolated static func isTrustedURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        if host == "api.github.com" || host == "github.com" { return true }
        if host == "objects.githubusercontent.com" || host == "release-assets.githubusercontent.com" { return true }
        if host.hasSuffix(".githubusercontent.com") { return true }
        return false
    }

    nonisolated static func parseSHA256Sums(_ text: String, filename: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { continue }
            var name = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            let base = URL(fileURLWithPath: name).lastPathComponent
            if name == filename || base == filename { return hash }
        }
        return nil
    }

    nonisolated static func chooseLatestRelease(
        from releases: [GitHubRelease],
        current: SemVer
    ) -> (release: GitHubRelease, version: SemVer)? {
        let published = releases.filter { !$0.draft }
        var candidates: [(GitHubRelease, SemVer)] = []
        for rel in published {
            guard let ver = SemVer(parsing: rel.tagName) else { continue }
            let isPre = rel.prerelease || ver.isPrerelease
            // Stable users only get stable releases; prerelease users also get newer prereleases & stable.
            if !current.isPrerelease && isPre { continue }
            candidates.append((rel, ver))
        }
        return candidates.max { $0.1 < $1.1 }
    }

    nonisolated static func extractAssets(from release: GitHubRelease) -> (dmgName: String, dmgURL: URL, checksumURL: URL)? {
        // Prefer universal DMG, otherwise fall back to arch-matching or any .dmg
        #if arch(arm64)
        let archToken = "arm64"
        #else
        let archToken = "x86_64"
        #endif
        let dmgs = release.assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        let chosen = dmgs.first(where: { $0.name.lowercased().contains("universal") })
            ?? dmgs.first(where: { $0.name.lowercased().contains(archToken) })
            ?? dmgs.first
        let sums = release.assets.first(where: { $0.name == "SHA256SUMS.txt" })
        guard let dmg = chosen,
              let checksum = sums,
              let dmgURL = URL(string: dmg.browserDownloadURL),
              let sumURL = URL(string: checksum.browserDownloadURL) else { return nil }
        return (dmg.name, dmgURL, sumURL)
    }

    nonisolated static func extractDMGMountPoint(plistData: Data) -> String? {
        guard let obj = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entities = obj["system-entities"] as? [[String: Any]] else { return nil }
        for e in entities {
            if let mp = e["mount-point"] as? String, !mp.isEmpty { return mp }
        }
        return nil
    }

    nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = try fh.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func summarizeNotes(_ raw: String?) -> String {
        guard let raw else { return "" }
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("<!--") }
        return lines.prefix(4).joined(separator: "\n")
    }

    func checkForUpdates() {
        guard !isBusy else { return }
        state = .checking
        let currentRaw = WaygateInfo.shortVersion
        let currentVer = SemVer(parsing: currentRaw) ?? SemVer(parsing: "1.0.0-beta.1")!

        activeTask?.cancel()
        activeTask = Task { [weak self] in
            do {
                var req = URLRequest(url: Self.releasesAPIURL)
                req.timeoutInterval = 15
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.setValue("Waygate/\(currentRaw)", forHTTPHeaderField: "User-Agent")

                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse {
                    if http.statusCode == 404 {
                        self?.state = .upToDate(current: currentRaw)
                        return
                    }
                    guard (200...299).contains(http.statusCode) else {
                        self?.state = .failed(L.updater.errorCheck(details: "HTTP \(http.statusCode)"))
                        return
                    }
                }
                let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
                guard let best = Self.chooseLatestRelease(from: releases, current: currentVer) else {
                    self?.state = .upToDate(current: currentRaw)
                    return
                }
                if best.version <= currentVer {
                    self?.state = .upToDate(current: currentRaw)
                    return
                }
                guard let assets = Self.extractAssets(from: best.release),
                      let htmlURL = URL(string: best.release.htmlURL),
                      Self.isTrustedURL(htmlURL) else {
                    self?.state = .failed(L.updater.errorNoAsset)
                    return
                }
                guard Self.isTrustedURL(assets.dmgURL), Self.isTrustedURL(assets.checksumURL) else {
                    self?.state = .failed(L.updater.errorUntrustedHost)
                    return
                }
                let info = UpdateReleaseInfo(
                    version: best.version,
                    tagName: best.release.tagName,
                    notes: Self.summarizeNotes(best.release.body),
                    htmlURL: htmlURL,
                    dmgName: assets.dmgName,
                    dmgURL: assets.dmgURL,
                    checksumURL: assets.checksumURL
                )
                self?.state = .available(info)
            } catch is CancellationError {
                self?.state = .idle
            } catch {
                self?.state = .failed(L.updater.errorCheck(details: error.localizedDescription))
            }
        }
    }

    func resetTransientState() {
        switch state {
        case .upToDate, .failed, .openedDmg:
            state = .idle
        default:
            break
        }
    }

    func install(_ info: UpdateReleaseInfo) {
        guard !isBusy else { return }
        guard Self.isTrustedURL(info.dmgURL), Self.isTrustedURL(info.checksumURL) else {
            state = .failed(L.updater.errorUntrustedHost)
            return
        }

        state = .downloading(progress: 0)
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            var downloadedDMG: URL?
            var mountPoint: String?
            defer {
                if let mp = mountPoint {
                    Task.detached {
                        _ = await Proc.run("/usr/bin/hdiutil", ["detach", mp, "-quiet"], timeout: 10)
                    }
                }
                if let dmg = downloadedDMG {
                    try? FileManager.default.removeItem(at: dmg)
                }
            }

            do {
                // 1. Download SHA256SUMS.txt
                let sumData = try await Self.fetchTrustedData(url: info.checksumURL)
                let sumText = String(decoding: sumData, as: UTF8.self)
                guard let expectedHash = Self.parseSHA256Sums(sumText, filename: info.dmgName) else {
                    self.state = .failed(L.updater.errorNoAsset)
                    return
                }

                // 2. Download DMG with live progress
                let dmgURL = try await Self.downloadTrustedFile(url: info.dmgURL) { [weak self] p in
                    Task { @MainActor in
                        if case .downloading = self?.state {
                            self?.state = .downloading(progress: p)
                        }
                    }
                }
                downloadedDMG = dmgURL

                // 3. Verify SHA-256
                self.state = .verifying
                let actualHash = try await Task.detached(priority: .userInitiated) {
                    try Self.sha256Hex(of: dmgURL)
                }.value
                guard actualHash == expectedHash else {
                    self.state = .failed(L.updater.errorChecksum)
                    return
                }

                // 4. Attach DMG & inspect Waygate.app
                let attach = await Proc.run("/usr/bin/hdiutil", ["attach", dmgURL.path, "-nobrowse", "-readonly", "-plist"], timeout: 45)
                guard attach.code == 0,
                      let plistData = attach.output.data(using: .utf8),
                      let mp = Self.extractDMGMountPoint(plistData: plistData) else {
                    self.state = .failed(L.updater.errorInstall(details: "hdiutil attach failed"))
                    return
                }
                mountPoint = mp

                let fm = FileManager.default
                let mountedApp = URL(fileURLWithPath: mp).appendingPathComponent("Waygate.app")
                guard Self.verifyAppBundle(at: mountedApp) else {
                    self.state = .failed(L.updater.errorVerifyApp)
                    return
                }
                let cs = await Proc.run("/usr/bin/codesign", ["--verify", "--strict", mountedApp.path], timeout: 20)
                guard cs.code == 0 else {
                    self.state = .failed(L.updater.errorVerifyApp)
                    return
                }

                // 5. Check whether we can replace the running .app bundle in place
                let currentApp = Bundle.main.bundleURL.standardizedFileURL
                let parentDir = currentApp.deletingLastPathComponent()
                let canReplaceInPlace = currentApp.pathExtension == "app"
                    && !currentApp.path.hasPrefix("/Volumes/")
                    && fm.isWritableFile(atPath: parentDir.path)
                    && fm.isWritableFile(atPath: currentApp.path)

                if !canReplaceInPlace {
                    // Graceful fallback: detach temporary mount, copy verified DMG to Downloads and open it
                    _ = await Proc.run("/usr/bin/hdiutil", ["detach", mp, "-quiet"], timeout: 10)
                    mountPoint = nil
                    let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
                    let targetDMG = downloads.appendingPathComponent(info.dmgName)
                    try? fm.removeItem(at: targetDMG)
                    try fm.copyItem(at: dmgURL, to: targetDMG)
                    NSWorkspace.shared.open(targetDMG)
                    self.state = .openedDmg
                    return
                }

                // 6. Stage copy next to current Waygate.app & verify staged copy
                self.state = .installing
                let pid = ProcessInfo.processInfo.processIdentifier
                let stagedApp = parentDir.appendingPathComponent(".Waygate-update-\(pid).app")
                try? fm.removeItem(at: stagedApp)
                try fm.copyItem(at: mountedApp, to: stagedApp)

                // Strip quarantine xattr if present (URLSession doesn't add one, but be thorough)
                _ = await Proc.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", stagedApp.path], timeout: 10)
                let csStaged = await Proc.run("/usr/bin/codesign", ["--verify", "--strict", stagedApp.path], timeout: 20)
                guard csStaged.code == 0 else {
                    try? fm.removeItem(at: stagedApp)
                    self.state = .failed(L.updater.errorVerifyApp)
                    return
                }

                // Detach DMG cleanly before swap
                _ = await Proc.run("/usr/bin/hdiutil", ["detach", mp, "-quiet"], timeout: 10)
                mountPoint = nil

                // 7. Gracefully stop active gateway so pf & sysctl are cleanly restored before relaunch
                if let gw = self.gateway, gw.isOn || GatewayModel.isCoreRunning() {
                    gw.turnOff()
                    let deadline = Date().addingTimeInterval(5.0)
                    while GatewayModel.isCoreRunning() && Date() < deadline {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                }

                // 8. Spawn detached swap & relaunch helper, then terminate
                try Self.spawnSwapAndRelaunch(currentApp: currentApp, stagedApp: stagedApp, parentDir: parentDir, pid: pid)
                if let dmg = downloadedDMG {
                    try? fm.removeItem(at: dmg)
                    downloadedDMG = nil
                }
                NSApp.terminate(nil)
            } catch is CancellationError {
                self.state = .idle
            } catch {
                self.state = .failed(L.updater.errorInstall(details: error.localizedDescription))
            }
        }
    }

    nonisolated private static func verifyAppBundle(at appURL: URL) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: appURL.path),
              (attrs[.type] as? FileAttributeType) == .typeDirectory else { return false }
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              (plist["CFBundleIdentifier"] as? String) == "app.waygate.Waygate" else { return false }
        let binURL = appURL.appendingPathComponent("Contents/MacOS/Waygate")
        return fm.isExecutableFile(atPath: binURL.path)
    }

    nonisolated private static func fetchTrustedData(url: URL) async throws -> Data {
        guard isTrustedURL(url) else {
            throw NSError(domain: "WaygateUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: "Untrusted host"])
        }
        let delegate = RedirectGuardDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("Waygate/\(WaygateInfo.shortVersion)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "WaygateUpdater", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return data
    }

    nonisolated private static func downloadTrustedFile(
        url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard isTrustedURL(url) else {
            throw NSError(domain: "WaygateUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: "Untrusted host"])
        }
        let delegate = DownloadDelegate(onProgress: onProgress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.timeoutInterval = 180
        req.setValue("Waygate/\(WaygateInfo.shortVersion)", forHTTPHeaderField: "User-Agent")

        return try await withCheckedThrowingContinuation { cont in
            delegate.setContinuation(cont)
            let task = session.downloadTask(with: req)
            task.resume()
        }
    }

    nonisolated private static func spawnSwapAndRelaunch(
        currentApp: URL,
        stagedApp: URL,
        parentDir: URL,
        pid: Int32
    ) throws {
        let backupApp = parentDir.appendingPathComponent(".Waygate-old-\(pid).app")
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("waygate-swap-\(pid).sh")

        let script = """
        #!/bin/sh
        set -eu
        OLD_PID="$1"
        CUR="$2"
        STAGED="$3"
        BAK="$4"
        SELF="$5"
        trap '/bin/rm -f "$SELF"' EXIT

        i=0
        while kill -0 "$OLD_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
          /bin/sleep 0.1
          i=$((i + 1))
        done

        /bin/rm -rf "$BAK"
        if /bin/mv "$CUR" "$BAK"; then
          if /bin/mv "$STAGED" "$CUR"; then
            /bin/rm -rf "$BAK"
          else
            /bin/mv "$BAK" "$CUR" 2>/dev/null || true
            /bin/rm -rf "$STAGED"
            exit 1
          fi
        else
          /bin/rm -rf "$STAGED"
          exit 1
        fi
        /usr/bin/open -n "$CUR"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path, String(pid), currentApp.path, stagedApp.path, backupApp.path, scriptURL.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    nonisolated static func runSelfTests() -> Int32 {
        var ok = true
        func check(_ name: String, _ cond: Bool) {
            fputs("self-test-updater: \(cond ? "ok" : "FAIL") \(name)\n", stderr)
            if !cond { ok = false }
        }

        // SemVer parsing and ordering
        let v1b1 = SemVer(parsing: "v1.0.0-beta.1")
        let v1b2 = SemVer(parsing: "1.0.0-beta.2")
        let v1b10 = SemVer(parsing: "1.0.0-beta.10")
        let v1rc1 = SemVer(parsing: "1.0.0-rc.1")
        let v100 = SemVer(parsing: "1.0.0")
        let v10 = SemVer(parsing: "1.0")
        let v101 = SemVer(parsing: "v1.0.1")
        let v200 = SemVer(parsing: "2.0.0")

        check("parse v1.0.0-beta.1", v1b1?.description == "1.0.0-beta.1")
        check("parse 1.0 == 1.0.0", v10 == v100)
        check("reject garbage", SemVer(parsing: "not-a-version") == nil && SemVer(parsing: "1.0.0-") == nil)
        if let v1b1, let v1b2, let v1b10, let v1rc1, let v100, let v101, let v200 {
            check("beta.1 < beta.2 < beta.10 < rc.1 < 1.0.0 < 1.0.1 < 2.0.0",
                  v1b1 < v1b2 && v1b2 < v1b10 && v1b10 < v1rc1 && v1rc1 < v100 && v100 < v101 && v101 < v200)
        } else {
            check("all semver parsed", false)
        }

        // Release selection (prerelease visibility vs stable)
        let fakeReleases = [
            GitHubRelease(tagName: "v2.0.0-draft", name: nil, body: nil, htmlURL: "https://github.com/blitzederich/waygate/releases/tag/v2.0.0-draft", draft: true, prerelease: false, assets: []),
            GitHubRelease(tagName: "v1.1.0-beta.1", name: nil, body: nil, htmlURL: "https://github.com/blitzederich/waygate/releases/tag/v1.1.0-beta.1", draft: false, prerelease: true, assets: []),
            GitHubRelease(tagName: "v1.0.0", name: nil, body: nil, htmlURL: "https://github.com/blitzederich/waygate/releases/tag/v1.0.0", draft: false, prerelease: false, assets: []),
            GitHubRelease(tagName: "v1.0.0-beta.2", name: nil, body: nil, htmlURL: "https://github.com/blitzederich/waygate/releases/tag/v1.0.0-beta.2", draft: false, prerelease: true, assets: []),
        ]
        if let curStable = SemVer(parsing: "1.0.0"), let curBeta = SemVer(parsing: "1.0.0-beta.1") {
            let bestForStable = chooseLatestRelease(from: fakeReleases, current: curStable)
            check("stable user ignores 1.1.0-beta.1 and draft", bestForStable?.release.tagName == "v1.0.0")
            let bestForBeta = chooseLatestRelease(from: fakeReleases, current: curBeta)
            check("beta user sees 1.1.0-beta.1 (not draft)", bestForBeta?.release.tagName == "v1.1.0-beta.1")
        }

        // SHA256SUMS.txt parsing
        let hashA = String(repeating: "a", count: 64)
        let hashB = String(repeating: "b", count: 64)
        let sums = "\(hashA)  Waygate-1.0.0-universal.dmg\n\(hashB) *Waygate-1.0.0-arm64.dmg\nbadhash  Waygate-broken.dmg\n"
        check("parse standard sha256 line", parseSHA256Sums(sums, filename: "Waygate-1.0.0-universal.dmg") == hashA)
        check("parse binary-mode asterisk sha256 line", parseSHA256Sums(sums, filename: "Waygate-1.0.0-arm64.dmg") == hashB)
        check("reject malformed hash", parseSHA256Sums(sums, filename: "Waygate-broken.dmg") == nil)
        check("missing filename returns nil", parseSHA256Sums(sums, filename: "Other.dmg") == nil)

        // Trusted hosts
        check("trust github.com https", isTrustedURL(URL(string: "https://github.com/blitzederich/waygate/releases/download/v1.0/a.dmg")!))
        check("trust objects.githubusercontent.com", isTrustedURL(URL(string: "https://objects.githubusercontent.com/foo")!))
        check("reject http github.com", !isTrustedURL(URL(string: "http://github.com/foo")!))
        check("reject lookalike host", !isTrustedURL(URL(string: "https://github.com.evil.example/foo")!))
        check("reject arbitrary host", !isTrustedURL(URL(string: "https://evil.example/Waygate.dmg")!))

        // hdiutil plist mount point parsing
        let samplePlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>system-entities</key><array>
        <dict><key>content-hint</key><string>GUID_partition_scheme</string></dict>
        <dict><key>mount-point</key><string>/Volumes/Waygate 1</string></dict>
        </array></dict></plist>
        """.data(using: .utf8)!
        check("parse hdiutil plist mount-point", extractDMGMountPoint(plistData: samplePlist) == "/Volumes/Waygate 1")

        return ok ? 0 : 1
    }
}

private final class RedirectGuardDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, Updater.isTrustedURL(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}
