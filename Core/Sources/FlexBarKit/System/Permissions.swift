import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Observation

/// Supported macOS check: FlexBar targets macOS 26 window-list status items.
public enum OSSupport: Equatable, Sendable {
    case supported
    case unsupported

    public static func evaluate(version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                                simulateUnsupported: Bool = false) -> OSSupport {
        guard !simulateUnsupported else { return .unsupported }
        // macOS 26 reports majorVersion 26 (or 16 to SDK-older binaries).
        return (version.majorVersion == 26 || version.majorVersion == 16) ? .supported : .unsupported
    }

    public static func versionString(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion)
        -> String {
        version.patchVersion > 0
            ? "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            : "\(version.majorVersion).\(version.minorVersion)"
    }
}

/// Capabilities unlocked by the user's current TCC grants.
public struct CapabilitySet: Equatable, Sendable {
    public var canManageItems: Bool
    public var canCapturePreviews: Bool

    public init(accessibility: Bool, screenRecording: Bool, osSupported: Bool = true) {
        self.canManageItems = osSupported && accessibility
        self.canCapturePreviews = osSupported && screenRecording
    }
}

/// Deep links into macOS System Settings → Privacy & Security.
public enum PrivacyPane: String, CaseIterable, Sendable {
    case accessibility = "Privacy_Accessibility"
    case screenRecording = "Privacy_ScreenCapture"

    public var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")!
    }
}

/// Remembers which window was open before a Screen Recording relaunch so FlexBar reopens it cleanly.
public enum RelaunchTarget: Equatable, Sendable {
    case onboarding
    case settings(tab: String)

    private static let key = "relaunchResume.v1"
    private static let maxAge: TimeInterval = 60

    private struct Record: Codable {
        var target: String
        var recordedAt: TimeInterval
    }

    public var storedValue: String {
        switch self {
        case .onboarding: "onboarding"
        case .settings(let tab): "settings:\(tab)"
        }
    }

    public init?(storedValue: String) {
        if storedValue == "onboarding" {
            self = .onboarding
        } else if storedValue.hasPrefix("settings:") {
            self = .settings(tab: String(storedValue.dropFirst("settings:".count)))
        } else {
            return nil
        }
    }

    public static func save(_ target: RelaunchTarget, now: Date = .now, defaults: UserDefaults = .standard) {
        let record = Record(target: target.storedValue, recordedAt: now.timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: key)
        }
    }

    public static func consume(now: Date = .now, defaults: UserDefaults = .standard) -> RelaunchTarget? {
        defer { defaults.removeObject(forKey: key) }
        guard let data = defaults.data(forKey: key),
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        let age = now.timeIntervalSince1970 - record.recordedAt
        guard age >= 0, age <= maxAge else { return nil }
        return RelaunchTarget(storedValue: record.target)
    }
}

/// Observes TCC Accessibility and Screen Recording grants and drives smart grant requests.
@MainActor
@Observable
public final class PermissionCenter {
    public private(set) var accessibilityGranted: Bool
    public private(set) var screenRecordingGranted: Bool {
        didSet {
            if oldValue && !screenRecordingGranted { onScreenRecordingRevoked?() }
        }
    }
    @ObservationIgnored public var onScreenRecordingRevoked: (() -> Void)?
    public private(set) var screenRecordingRequestedThisRun = false
    public private(set) var isSupportedOS: Bool

    public var capabilities: CapabilitySet {
        CapabilitySet(accessibility: accessibilityGranted, screenRecording: screenRecordingGranted,
                      osSupported: isSupportedOS)
    }

    public var needsRelaunchForScreenRecording: Bool {
        screenRecordingRequestedThisRun && !screenRecordingGranted
    }

    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var pollSubscribers = 0

    public init(isSupportedOS: Bool = OSSupport.evaluate() == .supported) {
        self.isSupportedOS = isSupportedOS
        self.accessibilityGranted = AXIsProcessTrusted()
        self.screenRecordingGranted = CGPreflightScreenCaptureAccess()
    }

    public func refresh(includeScreenRecording: Bool = true) {
        accessibilityGranted = AXIsProcessTrusted()
        if includeScreenRecording {
            refreshScreenRecording()
        }
    }

    public func refreshScreenRecording() {
        let granted = CGPreflightScreenCaptureAccess()
        if granted != screenRecordingGranted { screenRecordingGranted = granted }
    }

    public func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        accessibilityGranted = trusted
        if !trusted {
            openSettings(.accessibility)
        }
    }

    public func requestScreenRecording() {
        guard isSupportedOS, !screenRecordingGranted else { return }
        screenRecordingRequestedThisRun = true
        let alreadyGranted = CGRequestScreenCaptureAccess()
        screenRecordingGranted = alreadyGranted
        if !alreadyGranted {
            // Open Privacy pane after a short beat so any first-time system alert surfaces cleanly.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if !self.screenRecordingGranted {
                    self.openSettings(.screenRecording)
                }
            }
        }
    }

    public func openSettings(_ pane: PrivacyPane) {
        NSWorkspace.shared.open(pane.settingsURL)
    }

    /// Opens macOS 26 System Settings → Menu Bar / Control Center ("Allow in the Menu Bar").
    public func openMenuBarSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    public func beginPolling() {
        pollSubscribers += 1
        guard pollTimer == nil else { return }
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    public func endPolling() {
        pollSubscribers = max(0, pollSubscribers - 1)
        if pollSubscribers == 0 {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }
}
