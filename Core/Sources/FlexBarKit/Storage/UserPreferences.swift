import Foundation
import Observation
import ServiceManagement

/// App-specific language override persisted via macOS's standard `AppleLanguages` user defaults key.
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    public var id: Self { self }

    public static let appleLanguagesKey = "AppleLanguages"

    /// Reads only this app domain's `AppleLanguages` override, ignoring macOS's `NSGlobalDomain` fallback.
    public static func current(in defaults: UserDefaults = .standard,
                               domainName: String? = Bundle.main.bundleIdentifier) -> AppLanguage {
        let stored: [String]?
        if let domainName {
            stored = defaults.persistentDomain(forName: domainName)?[appleLanguagesKey] as? [String]
        } else {
            stored = defaults.stringArray(forKey: appleLanguagesKey)
        }
        return from(appleLanguages: stored)
    }

    public static func from(appleLanguages: [String]?) -> AppLanguage {
        guard let first = appleLanguages?.first?.lowercased(), !first.isEmpty else { return .system }
        if first.hasPrefix("zh") { return .simplifiedChinese }
        if first.hasPrefix("en") { return .english }
        return .system
    }

    /// Writes or clears the app-specific `AppleLanguages` override; takes effect on next app launch.
    public func apply(to defaults: UserDefaults = .standard) {
        switch self {
        case .system:
            defaults.removeObject(forKey: Self.appleLanguagesKey)
        case .english:
            defaults.set(["en"], forKey: Self.appleLanguagesKey)
        case .simplifiedChinese:
            defaults.set(["zh-Hans"], forKey: Self.appleLanguagesKey)
        }
        defaults.synchronize()
    }
}

/// User-facing preferences persisted in `UserDefaults.standard`.
@MainActor
@Observable
public final class UserPreferences {
    private let defaults: UserDefaults

    public var keepItemSections: Bool {
        didSet { defaults.set(keepItemSections, forKey: Keys.keepItemSections) }
    }

    public var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Keys.hasCompletedOnboarding) }
    }

    public var screenRecordingHintDismissed: Bool {
        didSet { defaults.set(screenRecordingHintDismissed, forKey: Keys.screenRecordingHintDismissed) }
    }

    public var selectedSettingsTab: String {
        didSet { defaults.set(selectedSettingsTab, forKey: Keys.selectedSettingsTab) }
    }

    public var launchAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.app.error("failed to update launch at login: \(error, privacy: .public)")
        }
    }

    private enum Keys {
        static let keepItemSections = "keepItemSections"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let screenRecordingHintDismissed = "screenRecordingHintDismissed"
        static let selectedSettingsTab = "settingsTab"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Keys.keepItemSections) == nil {
            self.keepItemSections = true
        } else {
            self.keepItemSections = defaults.bool(forKey: Keys.keepItemSections)
        }
        self.hasCompletedOnboarding = defaults.bool(forKey: Keys.hasCompletedOnboarding)
        self.screenRecordingHintDismissed = defaults.bool(forKey: Keys.screenRecordingHintDismissed)
        self.selectedSettingsTab = defaults.string(forKey: Keys.selectedSettingsTab) ?? "layout"
    }
}
