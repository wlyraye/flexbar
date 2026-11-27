import Foundation
import Observation
import ServiceManagement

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
