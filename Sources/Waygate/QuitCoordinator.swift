import Foundation
import AppKit

// Synchronously stops the root gateway and waits for it to exit on app quit,
// with a hard fallback exit if termination stalls.
enum Quit {
    static let timeout: TimeInterval = 8
    static let fallbackAfter: TimeInterval = 10

    private static let lock = NSLock()
    private static var fallbackArmed = false
    private static var stopping = false

    static var isStopping: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopping
    }

    static func markStopping() {
        lock.lock(); stopping = true; lock.unlock()
    }

    static func armFallback(after: TimeInterval = fallbackAfter, exitFn: @escaping () -> Void = { _exit(0) }) {
        lock.lock()
        let already = fallbackArmed
        if !already { fallbackArmed = true }
        lock.unlock()
        if already { return }
        let t = Thread {
            Thread.sleep(forTimeInterval: after)
            exitFn()
        }
        t.name = "waygate-quit-fallback"
        t.qualityOfService = .userInitiated
        t.start()
    }

    static func stopAndWait(
        isAlive: () -> Bool,
        stop: () -> Void,
        timeout: TimeInterval = timeout,
        poll: TimeInterval = 0.1
    ) {
        if !isAlive() { return }
        stop()
        let deadline = Date().addingTimeInterval(timeout)
        while isAlive() && Date() < deadline {
            Thread.sleep(forTimeInterval: poll)
        }
    }

    static func requestTerminate() {
        armFallback()
        if Thread.isMainThread {
            NSApp.terminate(nil)
        } else {
            DispatchQueue.main.sync { NSApp.terminate(nil) }
        }
    }

    static func shouldTerminate(isAlive: () -> Bool, stop: () -> Void) -> NSApplication.TerminateReply {
        armFallback()
        if isStopping { return .terminateNow }
        markStopping()
        stopAndWait(isAlive: isAlive, stop: stop)
        return .terminateNow
    }

    static func runSelfTests() -> Int32 {
        var failures = 0
        func fail(_ m: String) { failures += 1; fputs("self-test-quit: FAIL \(m)\n", stderr) }
        func ok(_ m: String) { fputs("self-test-quit: ok \(m)\n", stderr) }

        do {
            var alive = true
            var stop = false
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { alive = false }
            let t0 = Date()
            stopAndWait(isAlive: { alive }, stop: { stop = true }, timeout: 1.5, poll: 0.05)
            let dt = Date().timeIntervalSince(t0)
            if !stop { fail("1: stop() not called") }
            else if alive { fail("1: gateway still alive after wait") }
            else if dt > 0.8 { fail("1: waited too long (\(dt) s)") }
            else { ok("stopAndWait returned in \(String(format: "%.2f", dt)) s") }
        }

        do {
            let t0 = Date()
            stopAndWait(isAlive: { true }, stop: {}, timeout: 0.35, poll: 0.05)
            let dt = Date().timeIntervalSince(t0)
            if dt < 0.30 || dt > 0.80 { fail("2: timeout \(dt) s, expected ~0.35") }
            else { ok("stopAndWait timed out in \(String(format: "%.2f", dt)) s") }
        }

        do {
            var stop = false
            let t0 = Date()
            stopAndWait(isAlive: { false }, stop: { stop = true }, timeout: 1, poll: 0.05)
            if stop { fail("3: stop() should not be called") }
            else if Date().timeIntervalSince(t0) > 0.2 { fail("3: did not return immediately") }
            else { ok("already stopped — returned immediately") }
        }

        do {
            let sem = DispatchSemaphore(value: 0)
            var firedAt: Date?
            let t0 = Date()
            armFallback(after: 0.25) { firedAt = Date(); sem.signal() }
            let rc = sem.wait(timeout: .now() + 1.0)
            if rc == .timedOut { fail("4: fallback did not fire within 1 s") }
            else if let f = firedAt, f.timeIntervalSince(t0) < 0.20 { fail("4: fallback fired too early") }
            else { ok("fallback thread fired in \(String(format: "%.2f", firedAt!.timeIntervalSince(t0))) s") }
        }

        return failures == 0 ? 0 : 1
    }
}
