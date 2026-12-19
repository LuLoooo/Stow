import Foundation
import ServiceManagement

enum AutoCollapseDelay: Int, CaseIterable, Identifiable {
    case never = 0
    case fiveSeconds = 5
    case tenSeconds = 10
    case thirtySeconds = 30

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .never:
            return "从不"
        case .fiveSeconds:
            return "5 秒"
        case .tenSeconds:
            return "10 秒"
        case .thirtySeconds:
            return "30 秒"
        }
    }

    var seconds: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue) : nil
    }
}

enum ToggleIconStyle: String, CaseIterable, Identifiable {
    case chevron = "chevron"
    case ellipsis = "ellipsis"
    case dot = "dot"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .chevron:
            return "极简箭头"
        case .ellipsis:
            return "省略号"
        case .dot:
            return "极简圆点"
        }
    }
}

@MainActor
final class SettingsManager: ObservableObject {
    private enum Keys {
        static let collapseOnLaunch = "Stow.collapseOnLaunch"
        static let autoCollapseDelay = "Stow.autoCollapseDelay"
        static let enableAlwaysHiddenSection = "Stow.enableAlwaysHiddenSection"
        static let expandOnHover = "Stow.expandOnHover"
        static let globalHotkeyEnabled = "Stow.globalHotkeyEnabled"
        static let globalHotkeyPreset = "Stow.globalHotkeyPreset"
        static let toggleIconStyle = "Stow.toggleIconStyle"
        static let layoutGeneration = "Stow.layoutGeneration"
    }

    private let defaults: UserDefaults

    @Published var collapseOnLaunch: Bool {
        didSet {
            defaults.set(collapseOnLaunch, forKey: Keys.collapseOnLaunch)
        }
    }

    @Published var autoCollapseDelay: AutoCollapseDelay {
        didSet {
            defaults.set(autoCollapseDelay.rawValue, forKey: Keys.autoCollapseDelay)
            onAutoCollapseDelayChanged?(autoCollapseDelay)
        }
    }

    @Published var enableAlwaysHiddenSection: Bool {
        didSet {
            defaults.set(enableAlwaysHiddenSection, forKey: Keys.enableAlwaysHiddenSection)
            onAlwaysHiddenSectionChanged?(enableAlwaysHiddenSection)
        }
    }

    @Published var expandOnHover: Bool {
        didSet {
            defaults.set(expandOnHover, forKey: Keys.expandOnHover)
            onExpandOnHoverChanged?(expandOnHover)
        }
    }

    @Published var globalHotkeyEnabled: Bool {
        didSet {
            defaults.set(globalHotkeyEnabled, forKey: Keys.globalHotkeyEnabled)
            onGlobalHotkeyChanged?(globalHotkeyEnabled, globalHotkeyPreset)
        }
    }

    @Published var globalHotkeyPreset: HotKeyPreset {
        didSet {
            defaults.set(globalHotkeyPreset.rawValue, forKey: Keys.globalHotkeyPreset)
            onGlobalHotkeyChanged?(globalHotkeyEnabled, globalHotkeyPreset)
        }
    }

    @Published var toggleIconStyle: ToggleIconStyle {
        didSet {
            defaults.set(toggleIconStyle.rawValue, forKey: Keys.toggleIconStyle)
            onToggleIconStyleChanged?(toggleIconStyle)
        }
    }

    @Published var launchAtLogin: Bool = false
    @Published var launchAtLoginError: String?

    var onAutoCollapseDelayChanged: ((AutoCollapseDelay) -> Void)?
    var onAlwaysHiddenSectionChanged: ((Bool) -> Void)?
    var onExpandOnHoverChanged: ((Bool) -> Void)?
    var onGlobalHotkeyChanged: ((Bool, HotKeyPreset) -> Void)?
    var onToggleIconStyleChanged: ((ToggleIconStyle) -> Void)?
    var onResetStatusItemPositions: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if defaults.object(forKey: Keys.collapseOnLaunch) == nil {
            defaults.set(false, forKey: Keys.collapseOnLaunch)
        }
        if defaults.object(forKey: Keys.autoCollapseDelay) == nil {
            defaults.set(AutoCollapseDelay.tenSeconds.rawValue, forKey: Keys.autoCollapseDelay)
        }
        if defaults.object(forKey: Keys.enableAlwaysHiddenSection) == nil {
            defaults.set(false, forKey: Keys.enableAlwaysHiddenSection)
        }
        if defaults.object(forKey: Keys.expandOnHover) == nil {
            defaults.set(false, forKey: Keys.expandOnHover)
        }
        if defaults.object(forKey: Keys.globalHotkeyEnabled) == nil {
            defaults.set(true, forKey: Keys.globalHotkeyEnabled)
        }
        if defaults.object(forKey: Keys.globalHotkeyPreset) == nil {
            defaults.set(HotKeyPreset.controlOptionS.rawValue, forKey: Keys.globalHotkeyPreset)
        }
        if defaults.object(forKey: Keys.toggleIconStyle) == nil {
            defaults.set(ToggleIconStyle.chevron.rawValue, forKey: Keys.toggleIconStyle)
        }

        self.collapseOnLaunch = defaults.bool(forKey: Keys.collapseOnLaunch)
        let savedDelay = defaults.integer(forKey: Keys.autoCollapseDelay)
        self.autoCollapseDelay = AutoCollapseDelay(rawValue: savedDelay) ?? .tenSeconds
        self.enableAlwaysHiddenSection = defaults.bool(forKey: Keys.enableAlwaysHiddenSection)
        self.expandOnHover = defaults.bool(forKey: Keys.expandOnHover)
        self.globalHotkeyEnabled = defaults.bool(forKey: Keys.globalHotkeyEnabled)
        let savedPreset = defaults.string(forKey: Keys.globalHotkeyPreset) ?? ""
        self.globalHotkeyPreset = HotKeyPreset(rawValue: savedPreset) ?? .controlOptionS
        let savedStyle = defaults.string(forKey: Keys.toggleIconStyle) ?? ""
        self.toggleIconStyle = ToggleIconStyle(rawValue: savedStyle) ?? .chevron
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func resetStatusItemPositions() {
        onResetStatusItemPositions?()
    }

    var layoutGeneration: Int {
        get { defaults.integer(forKey: Keys.layoutGeneration) }
        set { defaults.set(newValue, forKey: Keys.layoutGeneration) }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            launchAtLoginError = "更新开机自启失败：\(error.localizedDescription)"
        }
    }
}
