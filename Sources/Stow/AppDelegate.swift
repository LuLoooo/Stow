import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var settingsManager: SettingsManager!
    private var statusBarController: StatusBarController!
    private var globalHotKeyManager: GlobalHotKeyManager!
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenuShortcuts()

        settingsManager = SettingsManager()
        statusBarController = StatusBarController(
            settings: settingsManager,
            onOpenSettings: { [weak self] in
                self?.openSettingsWindow()
            }
        )

        globalHotKeyManager = GlobalHotKeyManager { [weak self] in
            self?.statusBarController.toggle()
        }
        globalHotKeyManager.update(
            enabled: settingsManager.globalHotkeyEnabled,
            preset: settingsManager.globalHotkeyPreset
        )

        settingsManager.onGlobalHotkeyChanged = { [weak self] enabled, preset in
            self?.globalHotKeyManager.update(enabled: enabled, preset: preset)
        }
    }

    func openSettingsWindow() {
        if let window = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hostingController = NSHostingController(
            rootView: SettingsView(settings: settingsManager)
        )

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Stow 偏好设置"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()

        settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// 为 LSUIElement 应用补充基础快捷键（⌘W 关闭窗口、⌘, 打开偏好设置、⌘Q 退出）
    private func setupMainMenuShortcuts() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "Stow")
        let settingsItem = NSMenuItem(
            title: "偏好设置...",
            action: #selector(openSettingsShortcut),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())

        let closeItem = NSMenuItem(
            title: "关闭窗口",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        appMenu.addItem(closeItem)
        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 Stow",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettingsShortcut() {
        openSettingsWindow()
    }
}
