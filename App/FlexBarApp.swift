import AppKit
import FlexBarKit
import SwiftUI

@main
enum FlexBarMain {
    static let openSettingsNotification = Notification.Name("com.aououou.FlexBar.openSettings")

    static func main() {
        MainActor.assumeIsolated {
            if let bundleID = Bundle.main.bundleIdentifier {
                let currentPID = ProcessInfo.processInfo.processIdentifier
                let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .filter { !$0.isTerminated && $0.processIdentifier != currentPID }
                if let existing = others.first {
                    DistributedNotificationCenter.default().postNotificationName(
                        openSettingsNotification, object: bundleID, userInfo: nil, deliverImmediately: true
                    )
                    existing.activate()
                    return
                }
            }
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let coordinator = BarCoordinator()
    private var settingsController: SettingsWindowController?
    private var onboardingController: OnboardingWindowController?
    private var reopenObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        Log.app.notice("FlexBar \(version, privacy: .public) launched")

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: FlexBarMain.openSettingsNotification,
            object: Bundle.main.bundleIdentifier,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleReopenRequest() }
        }

        coordinator.onOpenSettings = { [weak self] tab in
            self?.openSettings(tab: tab)
        }
        coordinator.onOpenOnboarding = { [weak self] in
            self?.openOnboarding()
        }
        coordinator.isSettingsWindowKey = { [weak self] in
            self?.settingsController?.window?.isKeyWindow ?? false
        }

        installMainMenu()
        coordinator.start()

        if !coordinator.isSupportedOS {
            Log.app.notice("macOS \(OSSupport.versionString(), privacy: .public) unsupported: running icon-only notice mode")
            if case .settings(let tab) = RelaunchTarget.consume() {
                openSettings(tab: tab)
            }
            return
        }

        let resume = RelaunchTarget.consume()
        switch resume {
        case .settings(let tab):
            openSettings(tab: tab)
        case .onboarding:
            openOnboarding()
        case nil:
            if !coordinator.preferences.hasCompletedOnboarding {
                openOnboarding()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handleReopenRequest()
        return true
    }

    private func handleReopenRequest() {
        if !coordinator.preferences.hasCompletedOnboarding && coordinator.isSupportedOS {
            openOnboarding()
        } else {
            openSettings()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if coordinator.permissions.needsRelaunchForScreenRecording {
            if let onboardingWin = onboardingController?.window, onboardingWin.isVisible {
                RelaunchTarget.save(.onboarding)
            } else if let settingsWin = settingsController?.window, settingsWin.isVisible {
                RelaunchTarget.save(.settings(tab: coordinator.preferences.selectedSettingsTab))
            }
        }

        if coordinator.prepareForTermination() {
            return .terminateNow
        }

        Log.app.notice("deferring termination until in-flight drag finishes")
        Task { @MainActor in
            await coordinator.waitForIdleBeforeTermination()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func openSettings(tab: String? = nil) {
        if let tab {
            coordinator.preferences.selectedSettingsTab = tab
        }
        if settingsController == nil {
            let controller = SettingsWindowController(coordinator: coordinator)
            controller.onWindowClosed = { [weak self, weak controller] in
                Task { @MainActor in
                    guard let self, let controller, self.settingsController === controller,
                          controller.window?.isVisible != true else { return }
                    self.settingsController = nil
                }
            }
            settingsController = controller
        }
        settingsController?.show()
    }

    func openOnboarding() {
        if !coordinator.isSupportedOS {
            openSettings(tab: "about")
            return
        }
        if onboardingController == nil {
            let controller = OnboardingWindowController(coordinator: coordinator) { [weak self] in
                self?.coordinator.preferences.hasCompletedOnboarding = true
                self?.onboardingController?.close()
            }
            controller.onWindowClosed = { [weak self, weak controller] in
                Task { @MainActor in
                    guard let self, let controller, self.onboardingController === controller,
                          controller.window?.isVisible != true else { return }
                    self.onboardingController = nil
                }
            }
            onboardingController = controller
        }
        onboardingController?.show()
    }

    @objc func menuOpenSettings(_ sender: Any?) { openSettings() }
    @objc func menuOpenAbout(_ sender: Any?) { openSettings(tab: "about") }
    @objc func menuHideFlexBar(_ sender: Any?) { NSApp.hide(sender) }
    @objc func menuHideOthers(_ sender: Any?) { NSApp.hideOtherApplications(sender) }
    @objc func menuShowAll(_ sender: Any?) { NSApp.unhideAllApplications(sender) }

    private func installMainMenu() {
        let main = NSMenu()

        let appMenu = NSMenu(title: "FlexBar")
        let appHolder = NSMenuItem(title: "FlexBar", action: nil, keyEquivalent: "")
        appHolder.submenu = appMenu
        appMenu.addItem(makeMenuItem(String(localized: "About FlexBar"), #selector(menuOpenAbout(_:)), target: self))
        appMenu.addItem(.separator())
        appMenu.addItem(makeMenuItem(String(localized: "Settings…"), #selector(menuOpenSettings(_:)), target: self))
        appMenu.addItem(.separator())
        appMenu.addItem(makeMenuItem(String(localized: "Hide FlexBar"), #selector(menuHideFlexBar(_:)), target: self))
        appMenu.addItem(makeMenuItem(String(localized: "Hide Others"), #selector(menuHideOthers(_:)), target: self))
        appMenu.addItem(makeMenuItem(String(localized: "Show All"), #selector(menuShowAll(_:)), target: self))
        appMenu.addItem(.separator())
        appMenu.addItem(makeMenuItem(String(localized: "Quit FlexBar"), #selector(NSApplication.terminate(_:))))
        main.addItem(appHolder)

        let editMenu = NSMenu(title: String(localized: "Edit"))
        let editHolder = NSMenuItem(title: String(localized: "Edit"), action: nil, keyEquivalent: "")
        editHolder.submenu = editMenu
        editMenu.addItem(makeMenuItem(String(localized: "Copy"), #selector(NSText.copy(_:))))
        editMenu.addItem(makeMenuItem(String(localized: "Paste"), #selector(NSText.paste(_:))))
        editMenu.addItem(makeMenuItem(String(localized: "Select All"), #selector(NSText.selectAll(_:))))
        main.addItem(editHolder)

        let winMenu = NSMenu(title: String(localized: "Window"))
        let winHolder = NSMenuItem(title: String(localized: "Window"), action: nil, keyEquivalent: "")
        winHolder.submenu = winMenu
        winMenu.addItem(makeMenuItem(String(localized: "Close Window"), #selector(NSWindow.performClose(_:))))
        main.addItem(winHolder)

        NSApp.mainMenu = main
        NSApp.windowsMenu = winMenu
    }

    private func makeMenuItem(_ title: String, _ action: Selector, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.keyEquivalentModifierMask = []
        item.target = target
        return item
    }
}
