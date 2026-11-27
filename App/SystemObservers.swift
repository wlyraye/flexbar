import AppKit
import FlexBarKit
import Foundation

/// RAII pair of global + local `NSEvent` monitors delivering events on the main thread.
@MainActor
final class EventMonitorPair {
    private nonisolated(unsafe) var globalMonitor: Any?
    private nonisolated(unsafe) var localMonitor: Any?

    init(mask: NSEvent.EventTypeMask, onGlobal: @escaping @MainActor (NSEvent) -> Void,
         onLocal: (@MainActor (NSEvent) -> Void)? = nil) {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            MainActor.assumeIsolated { onGlobal(event) }
        }
        if let onLocal {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
                MainActor.assumeIsolated { onLocal(event) }
                return event
            }
        }
    }

    func invalidate() {
        if let g = globalMonitor { NSEvent.removeMonitor(g) }
        if let l = localMonitor { NSEvent.removeMonitor(l) }
        globalMonitor = nil
        localMonitor = nil
    }

    deinit {
        nonisolated(unsafe) let g = globalMonitor
        nonisolated(unsafe) let l = localMonitor
        guard g != nil || l != nil else { return }
        if Thread.isMainThread {
            if let g { NSEvent.removeMonitor(g) }
            if let l { NSEvent.removeMonitor(l) }
        } else {
            DispatchQueue.main.async {
                if let g { NSEvent.removeMonitor(g) }
                if let l { NSEvent.removeMonitor(l) }
            }
        }
    }
}

/// Identifies mouse events synthesized by FlexBar's own process.
enum SyntheticEventFilter {
    static func isFromSelf(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        return cg.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier)
    }
}

/// Observes macOS sleep, display sleep, screen lock, and fast-user-switching notifications.
@MainActor
final class PresenceObserver {
    private nonisolated(unsafe) var workspaceTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var distributedTokens: [NSObjectProtocol] = []

    init(onReasonChanged: @escaping @MainActor (AwayReason, Bool) -> Void) {
        let ws = NSWorkspace.shared.notificationCenter
        let pairs: [(Notification.Name, AwayReason, Bool)] = [
            (NSWorkspace.screensDidSleepNotification, .displayAsleep, true),
            (NSWorkspace.screensDidWakeNotification, .displayAsleep, false),
            (NSWorkspace.willSleepNotification, .systemAsleep, true),
            (NSWorkspace.didWakeNotification, .systemAsleep, false),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionInactive, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionInactive, false),
        ]
        for (name, reason, active) in pairs {
            workspaceTokens.append(ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onReasonChanged(reason, active) }
            })
        }

        let dnc = DistributedNotificationCenter.default()
        let lockPairs: [(Notification.Name, Bool)] = [
            (.init("com.apple.screenIsLocked"), true),
            (.init("com.apple.screenIsUnlocked"), false),
        ]
        for (name, active) in lockPairs {
            distributedTokens.append(dnc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onReasonChanged(.screenLocked, active) }
            })
        }
    }

    deinit {
        nonisolated(unsafe) let wsTokens = workspaceTokens
        nonisolated(unsafe) let distTokens = distributedTokens
        guard !wsTokens.isEmpty || !distTokens.isEmpty else { return }
        if Thread.isMainThread {
            let ws = NSWorkspace.shared.notificationCenter
            for t in wsTokens { ws.removeObserver(t) }
            let dnc = DistributedNotificationCenter.default()
            for t in distTokens { dnc.removeObserver(t) }
        } else {
            DispatchQueue.main.async {
                let ws = NSWorkspace.shared.notificationCenter
                for t in wsTokens { ws.removeObserver(t) }
                let dnc = DistributedNotificationCenter.default()
                for t in distTokens { dnc.removeObserver(t) }
            }
        }
    }
}

/// Reliably activates windows belonging to an `.accessory` app above other foreground apps.
@MainActor
enum AppActivator {
    static func bringToFront(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

/// Relaunches the current app bundle cleanly (required for macOS Screen Recording grants to take effect).
@MainActor
enum AppRelauncher {
    static func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundlePath = Bundle.main.bundleURL.path
        let script = "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; open -n \"$1\""
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "--", bundlePath]
        do {
            try proc.run()
            NSApp.terminate(nil)
        } catch {
            Log.app.error("relaunch failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
