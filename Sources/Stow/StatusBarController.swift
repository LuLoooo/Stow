import AppKit

private final class HoverTrackingHandler: NSResponder {
    var onMouseEntered: (() -> Void)?
    var onMouseExited: (() -> Void)?

    override func mouseEntered(with event: NSEvent) {
        onMouseEntered?()
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
    }
}

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private enum ExpansionState {
        case collapsed
        case expandedNormal
        case expandedAll
    }

    private enum OrderCheckResult {
        case valid
        case reversed
        case indeterminate
    }

    private static let expandedSeparatorLength: CGFloat = 20
    private static let minimumCollapsedLength: CGFloat = 40
    private static let notchOverflowMargin: CGFloat = 16
    private static let hoverExpandDelay: TimeInterval = 0.3
    private static let systemResyncDelay: TimeInterval = 0.5

    private let toggleItem: NSStatusItem
    private let separatorItem: NSStatusItem
    private var alwaysHiddenSeparatorItem: NSStatusItem?

    // On macOS 27 the menu bar drops a single oversized divider.
    // Keep each part below the limit on the narrowest attached display.
    private var normalFillers: [NSStatusItem] = []
    private var permanentFillers: [NSStatusItem] = []
    private var initialLayout: DispatchWorkItem?
    private var suppressHoverUntilExit = false

    private let settings: SettingsManager
    private let onOpenSettings: () -> Void

    private var state: ExpansionState = .expandedNormal
    private var lastExpandedSeparatorMaxX: CGFloat?
    private var lastExpandedAlwaysHiddenMaxX: CGFloat?

    private var autoCollapseTimer: Timer?
    private var hoverExpandWorkItem: DispatchWorkItem?
    private var resyncWorkItem: DispatchWorkItem?
    private var alwaysHiddenCollapseDelayWorkItem: DispatchWorkItem?

    private var isPointerHovering: Bool = false
    private let hoverHandler = HoverTrackingHandler()
    private var trackingArea: NSTrackingArea?
    private var activeMenu: NSMenu?

    init(settings: SettingsManager, onOpenSettings: @escaping () -> Void) {
        self.settings = settings
        self.onOpenSettings = onOpenSettings

        // 1. 创建顺序：先 toggleItem，再 separatorItem，最后按需创建 alwaysHiddenSeparatorItem
        // macOS 会将后创建的图标放在左侧，自然形成 [AlwaysHidden] [Separator] [Toggle]
        self.toggleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.separatorItem = NSStatusBar.system.statusItem(withLength: Self.expandedSeparatorLength)

        super.init()

        // 2. 位置持久化
        toggleItem.autosaveName = "Stow.Toggle"
        separatorItem.autosaveName = "Stow.Separator"

        toggleItem.isVisible = true
        separatorItem.isVisible = true
        if #available(macOS 27.0, *) {
            ensureFillers(forPermanentSection: false)
        }
        if settings.enableAlwaysHiddenSection {
            createAlwaysHiddenSeparatorItem()
        }

        configureButtons()
        setupHoverTracking()
        setupSettingsCallbacks()
        setupSystemObservers()

        // 初始状态
        state = settings.enableAlwaysHiddenSection ? .expandedAll : .expandedNormal
        applyAppearanceForCurrentState(showDeadlockAlert: false)

        if settings.collapseOnLaunch || settings.enableAlwaysHiddenSection {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.initialLayout = nil
                if self.settings.collapseOnLaunch {
                    self.collapse(showDeadlockAlert: false)
                } else {
                    self.expand(includeAlwaysHidden: false)
                }
            }
            initialLayout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Setup

    private func configureButtons() {
        if let toggleButton = toggleItem.button {
            toggleButton.target = self
            toggleButton.action = #selector(handleToggleClick(_:))
            toggleButton.sendAction(on: [.leftMouseUp, .rightMouseUp])
            toggleButton.toolTip = "左键切换展开/收起，⌥+左键全部展开，右键打开菜单"
        }

        if let separatorButton = separatorItem.button {
            separatorButton.action = nil
            separatorButton.target = nil
        }
    }

    private func setupHoverTracking() {
        guard let toggleButton = toggleItem.button else { return }

        hoverHandler.onMouseEntered = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handlePointerEnteredToggle()
            }
        }
        hoverHandler.onMouseExited = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handlePointerExitedToggle()
            }
        }

        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: hoverHandler,
            userInfo: nil
        )
        toggleButton.addTrackingArea(area)
        trackingArea = area
    }

    private func setupSettingsCallbacks() {
        settings.onAutoCollapseDelayChanged = { [weak self] _ in
            guard let self else { return }
            if self.state != .collapsed {
                self.scheduleAutoCollapseIfNeeded()
            }
        }

        settings.onAlwaysHiddenSectionChanged = { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.createAlwaysHiddenSeparatorItem()
                // 新启用时先全部展开，方便用户把永久隐藏图标拖到双竖线左侧
                self.expand(includeAlwaysHidden: true, showDeadlockAlert: false)
            } else {
                self.removeAlwaysHiddenSeparatorItem()
                if self.state == .expandedAll {
                    self.state = .expandedNormal
                }
                self.applyAppearanceForCurrentState(showDeadlockAlert: false)
            }
        }

        settings.onExpandOnHoverChanged = { [weak self] enabled in
            if !enabled {
                self?.cancelHoverExpand()
            }
        }

        settings.onToggleIconStyleChanged = { [weak self] _ in
            self?.updateToggleIcon()
        }
    }

    private func setupSystemObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSystemLayoutEvent),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemLayoutEvent),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    private func createAlwaysHiddenSeparatorItem() {
        guard alwaysHiddenSeparatorItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: Self.expandedSeparatorLength)
        item.autosaveName = "Stow.AlwaysHidden"
        if let button = item.button {
            button.action = nil
            button.target = nil
        }
        item.isVisible = true
        alwaysHiddenSeparatorItem = item
        if #available(macOS 27.0, *) {
            ensureFillers(forPermanentSection: true)
        }
    }

    private func removeAlwaysHiddenSeparatorItem() {
        cancelAlwaysHiddenTimers()
        for filler in permanentFillers { NSStatusBar.system.removeStatusItem(filler) }
        permanentFillers.removeAll()
        if let item = alwaysHiddenSeparatorItem {
            NSStatusBar.system.removeStatusItem(item)
            alwaysHiddenSeparatorItem = nil
        }
        lastExpandedAlwaysHiddenMaxX = nil
    }

    @available(macOS 27.0, *)
    private var overflowWidths: [CGFloat] {
        OverflowPlan.widths(for: NSScreen.screens.map { $0.frame.width })
    }

    @available(macOS 27.0, *)
    private func ensureFillers(forPermanentSection permanent: Bool) {
        let name = permanent ? "Stow.Permanent" : "Stow.Normal"
        let existing = permanent ? permanentFillers.count : normalFillers.count
        let required = overflowWidths.count - 1
        guard existing < required else { return }
        for index in existing..<required {
            let item = NSStatusBar.system.statusItem(withLength: 0)
            item.autosaveName = NSStatusItem.AutosaveName("\(name).Part.\(index + 1)")
            clearSeparatorButton(item.button)
            if permanent { permanentFillers.append(item) }
            else { normalFillers.append(item) }
        }
    }

    @available(macOS 27.0, *)
    private func applyOverflowLayout() {
        // A wider display can be connected after launch. Reuse any surplus
        // parts at zero width to preserve user-defined menu item positions.
        ensureFillers(forPermanentSection: false)
        if alwaysHiddenSeparatorItem != nil { ensureFillers(forPermanentSection: true) }
        let widths = overflowWidths
        func setWidths(_ items: [NSStatusItem], expanded: Bool) {
            for (index, item) in items.enumerated() {
                let width = expanded || index >= widths.count ? 0 : widths[index]
                if item.length != width { item.length = width }
            }
        }
        // No NSWindow geometry here: status items live in MenuBarAgent scenes.
        if state == .collapsed {
            if let permanent = alwaysHiddenSeparatorItem {
                clearSeparatorButton(permanent.button)
                setWidths([permanent] + permanentFillers, expanded: true)
            }
            clearSeparatorButton(separatorItem.button)
            setWidths([separatorItem] + normalFillers, expanded: false)
        } else {
            setWidths(normalFillers, expanded: true)
            applyExpandedSeparatorAppearance()
            if let permanent = alwaysHiddenSeparatorItem {
                if state == .expandedAll {
                    setWidths(permanentFillers, expanded: true)
                    applyExpandedAlwaysHiddenAppearance()
                } else {
                    clearSeparatorButton(permanent.button)
                    setWidths([permanent] + permanentFillers, expanded: false)
                }
            }
        }
        updateToggleIcon()
        scheduleAutoCollapseIfNeeded()
    }

    // MARK: - Actions

    @objc private func handleToggleClick(_ sender: NSStatusBarButton) {
        cancelHoverExpand()

        guard let event = NSApp.currentEvent else {
            toggle()
            return
        }

        let isRightClick = event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))

        if isRightClick {
            showContextMenu()
            return
        }

        // Option + 左键：全部展开（含永久隐藏区）
        if event.modifierFlags.contains(.option), settings.enableAlwaysHiddenSection {
            if state == .expandedAll {
                collapse(showDeadlockAlert: true)
            } else {
                expand(includeAlwaysHidden: true, showDeadlockAlert: false)
            }
            return
        }

        toggle()
    }

    func toggle() {
        cancelHoverExpand()
        switch state {
        case .collapsed:
            expand(includeAlwaysHidden: false, showDeadlockAlert: true)
        case .expandedNormal, .expandedAll:
            collapse(showDeadlockAlert: true)
        }
    }

    func expand(includeAlwaysHidden: Bool, showDeadlockAlert: Bool = false) {
        initialLayout?.cancel()
        initialLayout = nil
        cancelHoverExpand()
        cancelAutoCollapseTimer()
        cancelAlwaysHiddenTimers()

        if #available(macOS 27.0, *) {
            state = includeAlwaysHidden && settings.enableAlwaysHiddenSection ? .expandedAll : .expandedNormal
            applyOverflowLayout()
            return
        }

        if includeAlwaysHidden || !settings.enableAlwaysHiddenSection {
            state = includeAlwaysHidden && settings.enableAlwaysHiddenSection ? .expandedAll : .expandedNormal
            applyExpandedSeparatorAppearance()
            if settings.enableAlwaysHiddenSection {
                applyExpandedAlwaysHiddenAppearance()
            }
            updateToggleIcon()
            scheduleAutoCollapseIfNeeded()
            return
        }

        // 仅展开普通隐藏区，保持永久隐藏区收起
        state = .expandedNormal
        applyExpandedSeparatorAppearance()
        updateToggleIcon()

        // 等待 separatorItem 缩回 20pt、alwaysHiddenSeparatorItem 回到屏幕后再收起永久隐藏区
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.state == .expandedNormal else { return }
            self.collapseAlwaysHiddenIfSafe(showDeadlockAlert: showDeadlockAlert)
            self.scheduleAutoCollapseIfNeeded()
        }
        alwaysHiddenCollapseDelayWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: workItem)
    }

    func collapse(showDeadlockAlert: Bool = true) {
        initialLayout?.cancel()
        initialLayout = nil
        cancelHoverExpand()
        cancelAutoCollapseTimer()
        cancelAlwaysHiddenTimers()

        if isPointerHovering { suppressHoverUntilExit = true }
        if #available(macOS 27.0, *) {
            state = .collapsed
            applyOverflowLayout()
            return
        }

        // 缓存展开状态下的 separatorItem 右边界，确保多图标场景下计算出的占位宽度准确
        if state != .collapsed, let sepWindow = separatorItem.button?.window, sepWindow.isVisible {
            lastExpandedSeparatorMaxX = sepWindow.frame.maxX
        }

        // 防锁死校验（多屏感知）
        switch checkOrder(leftItem: separatorItem, rightItem: toggleItem) {
        case .valid:
            break
        case .reversed:
            state = .expandedNormal
            applyExpandedSeparatorAppearance()
            updateToggleIcon()
            if showDeadlockAlert {
                presentDeadlockAlert(
                    message: "检测到分隔符位于开关按钮右侧。请按住 ⌘ (Command) 键，将分隔符圆点拖动到开关按钮左侧后再尝试收起。"
                )
            }
            return
        case .indeterminate:
            // 多屏切换过渡期或窗口尚未就绪，避免误报死锁弹窗
            return
        }

        state = .collapsed

        // 主分隔符收起时，先将永久隐藏分隔符置为 0 宽，避免与主分隔符互相抢占空间
        if let alwaysItem = alwaysHiddenSeparatorItem {
            clearSeparatorButton(alwaysItem.button)
            alwaysItem.length = 0
        }

        clearSeparatorButton(separatorItem.button)
        updateToggleIcon()

        let targetWidth = computeAdaptiveCollapsedLength(
            for: separatorItem,
            fallbackAnchorMaxX: lastExpandedSeparatorMaxX
        )
        separatorItem.length = targetWidth
    }

    private func collapseAlwaysHiddenIfSafe(showDeadlockAlert: Bool) {
        guard settings.enableAlwaysHiddenSection, let alwaysItem = alwaysHiddenSeparatorItem else {
            return
        }

        if let alwaysWindow = alwaysItem.button?.window, alwaysWindow.isVisible {
            lastExpandedAlwaysHiddenMaxX = alwaysWindow.frame.maxX
        }

        switch checkOrder(leftItem: alwaysItem, rightItem: separatorItem) {
        case .valid:
            clearSeparatorButton(alwaysItem.button)
            let targetWidth = computeAdaptiveCollapsedLength(
                for: alwaysItem,
                fallbackAnchorMaxX: lastExpandedAlwaysHiddenMaxX
            )
            alwaysItem.length = targetWidth
        case .reversed:
            applyExpandedAlwaysHiddenAppearance()
            if showDeadlockAlert {
                presentDeadlockAlert(
                    message: "检测到永久隐藏分隔符位于普通分隔符右侧。请按住 ⌘ (Command) 键，将双竖线分隔符拖动到小圆点左侧。"
                )
            }
        case .indeterminate:
            // 如果刚从收起状态恢复，给系统一点布局时间再尝试一次
            applyExpandedAlwaysHiddenAppearance()
        }
    }

    // MARK: - Geometry & Anti-Deadlock

    private func checkOrder(leftItem: NSStatusItem, rightItem: NSStatusItem) -> OrderCheckResult {
        guard
            let leftWindow = leftItem.button?.window,
            let rightWindow = rightItem.button?.window
        else {
            return .indeterminate
        }

        // 多屏防误判：先判断两个 NSStatusItem 是否在同一个 NSScreen 上
        if let leftScreen = leftWindow.screen,
           let rightScreen = rightWindow.screen,
           leftScreen != rightScreen {
            return .indeterminate
        }

        return leftWindow.frame.origin.x < rightWindow.frame.origin.x ? .valid : .reversed
    }

    /// 以分隔符自身的右边界（而非 toggleItem）为基准计算左侧可用最大宽度，彻底解决图标放多后占位失效问题
    private func computeAdaptiveCollapsedLength(
        for item: NSStatusItem,
        fallbackAnchorMaxX: CGFloat?
    ) -> CGFloat {
        let itemWindow = item.button?.window
        let toggleWindow = toggleItem.button?.window
        let screen = itemWindow?.screen ?? toggleWindow?.screen ?? NSScreen.main

        let anchorMaxX: CGFloat
        if let itemWindow, itemWindow.isVisible, itemWindow.frame.width > 0 {
            anchorMaxX = itemWindow.frame.maxX
        } else if let fallbackAnchorMaxX {
            anchorMaxX = fallbackAnchorMaxX
        } else if let toggleWindow {
            anchorMaxX = toggleWindow.frame.minX
        } else {
            return 600
        }

        guard let screen else {
            return 600
        }

        // 刘海屏：铺满从分隔符右边界到刘海右边缘（并略微超出以稳定触发系统溢出收纳）
        if let auxRight = screen.auxiliaryTopRightArea, auxRight.width > 0 {
            let fullSpan = anchorMaxX - auxRight.minX + Self.notchOverflowMargin
            return max(Self.minimumCollapsedLength, floor(fullSpan))
        }

        // 非刘海屏 / 外接显示器：铺满从分隔符右边界到屏幕最左端，确保无论右侧放几个图标都能把左侧全部挤入溢出区
        let fullSpan = anchorMaxX - screen.frame.minX
        return max(Self.minimumCollapsedLength, floor(fullSpan))
    }

    // MARK: - Appearance

    private func applyAppearanceForCurrentState(showDeadlockAlert: Bool) {
        switch state {
        case .collapsed:
            collapse(showDeadlockAlert: showDeadlockAlert)
        case .expandedNormal:
            expand(includeAlwaysHidden: false, showDeadlockAlert: showDeadlockAlert)
        case .expandedAll:
            expand(includeAlwaysHidden: true, showDeadlockAlert: showDeadlockAlert)
        }
    }

    private func applyExpandedSeparatorAppearance() {
        separatorItem.length = Self.expandedSeparatorLength
        if let separatorButton = separatorItem.button {
            let config = NSImage.SymbolConfiguration(pointSize: 6, weight: .regular)
            let image = NSImage(
                systemSymbolName: "circle.fill",
                accessibilityDescription: "Stow 分隔符"
            )?.withSymbolConfiguration(config)
            image?.isTemplate = true
            separatorButton.image = image
            separatorButton.title = ""
            separatorButton.alphaValue = 0.55
            separatorButton.isEnabled = true
            separatorButton.toolTip = "按住 ⌘ 将图标拖到此符号左侧即可隐藏"
        }
    }

    private func applyExpandedAlwaysHiddenAppearance() {
        guard let alwaysItem = alwaysHiddenSeparatorItem else { return }
        alwaysItem.length = Self.expandedSeparatorLength
        if let button = alwaysItem.button {
            let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .light)
            let image = NSImage(
                systemSymbolName: "pause",
                accessibilityDescription: "Stow 永久隐藏分隔符"
            )?.withSymbolConfiguration(config)
            image?.isTemplate = true
            button.image = image
            button.title = ""
            button.alphaValue = 0.42
            button.isEnabled = true
            button.toolTip = "按住 ⌘ 将永久隐藏的图标拖到此双竖线左侧"
        }
    }

    private func clearSeparatorButton(_ button: NSStatusBarButton?) {
        guard let button else { return }
        button.image = nil
        button.title = ""
        button.toolTip = nil
        button.isEnabled = false
    }

    private func updateToggleIcon() {
        guard let toggleButton = toggleItem.button else { return }

        let isCollapsedState = (state == .collapsed)
        let symbolName: String
        let config: NSImage.SymbolConfiguration
        let accessibilityDesc = isCollapsedState ? "展开菜单栏图标" : "收起菜单栏图标"

        switch settings.toggleIconStyle {
        case .chevron:
            symbolName = isCollapsedState ? "chevron.left" : "chevron.right"
            config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        case .ellipsis:
            symbolName = isCollapsedState ? "ellipsis" : "chevron.right"
            config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        case .dot:
            symbolName = isCollapsedState ? "circle.fill" : "circle"
            config = NSImage.SymbolConfiguration(
                pointSize: isCollapsedState ? 8 : 10,
                weight: .medium
            )
        }

        let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDesc
        )?.withSymbolConfiguration(config)
        image?.isTemplate = true
        toggleButton.image = image
        toggleButton.title = ""
    }

    // MARK: - Hover to Expand

    private func handlePointerEnteredToggle() {
        isPointerHovering = true
        cancelAutoCollapseTimer()

        guard !suppressHoverUntilExit, settings.expandOnHover, state == .collapsed else { return }

        cancelHoverExpand()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isPointerHovering, self.settings.expandOnHover, self.state == .collapsed else {
                return
            }
            self.expand(includeAlwaysHidden: false, showDeadlockAlert: false)
        }
        hoverExpandWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverExpandDelay, execute: workItem)
    }

    private func handlePointerExitedToggle() {
        isPointerHovering = false
        suppressHoverUntilExit = false
        cancelHoverExpand()

        if state != .collapsed {
            scheduleAutoCollapseIfNeeded()
        }
    }

    private func cancelHoverExpand() {
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
    }

    // MARK: - Multi-Display & Sleep/Wake Resync

    @objc private func handleSystemLayoutEvent() {
        resyncWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lastExpandedSeparatorMaxX = nil
            self.lastExpandedAlwaysHiddenMaxX = nil
            self.applyAppearanceForCurrentState(showDeadlockAlert: false)
        }
        resyncWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.systemResyncDelay, execute: workItem)
    }

    // MARK: - Timers

    private func scheduleAutoCollapseIfNeeded() {
        cancelAutoCollapseTimer()
        guard state != .collapsed, !isPointerHovering, let delay = settings.autoCollapseDelay.seconds else {
            return
        }

        autoCollapseTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state != .collapsed, !self.isPointerHovering else { return }
                self.collapse(showDeadlockAlert: false)
            }
        }
    }

    private func cancelAutoCollapseTimer() {
        autoCollapseTimer?.invalidate()
        autoCollapseTimer = nil
    }

    private func cancelAlwaysHiddenTimers() {
        alwaysHiddenCollapseDelayWorkItem?.cancel()
        alwaysHiddenCollapseDelayWorkItem = nil
    }

    // MARK: - Context Menu

    private func showContextMenu() {
        let menu = NSMenu()
        menu.delegate = self

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        menu.addItem(withTitle: "Stow " + version, action: nil, keyEquivalent: "")
        let toggleTitle = (state == .collapsed) ? "展开图标" : "收起图标"
        let toggleMenuItem = NSMenuItem(
            title: toggleTitle,
            action: #selector(menuToggleAction),
            keyEquivalent: ""
        )
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        if settings.enableAlwaysHiddenSection {
            let expandAllItem = NSMenuItem(
                title: "全部展开（含永久隐藏）",
                action: #selector(menuExpandAllAction),
                keyEquivalent: ""
            )
            expandAllItem.target = self
            menu.addItem(expandAllItem)
        }

        menu.addItem(.separator())

        let settingsMenuItem = NSMenuItem(
            title: "偏好设置...",
            action: #selector(menuOpenSettingsAction),
            keyEquivalent: ","
        )
        settingsMenuItem.keyEquivalentModifierMask = .command
        settingsMenuItem.target = self
        menu.addItem(settingsMenuItem)

        menu.addItem(.separator())

        let quitMenuItem = NSMenuItem(
            title: "退出 Stow",
            action: #selector(menuQuitAction),
            keyEquivalent: "q"
        )
        quitMenuItem.keyEquivalentModifierMask = .command
        quitMenuItem.target = self
        menu.addItem(quitMenuItem)

        activeMenu = menu
        toggleItem.menu = menu
        toggleItem.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        toggleItem.menu = nil
        activeMenu = nil
    }

    @objc private func menuToggleAction() {
        toggle()
    }

    @objc private func menuExpandAllAction() {
        expand(includeAlwaysHidden: true, showDeadlockAlert: false)
    }

    @objc private func menuOpenSettingsAction() {
        onOpenSettings()
    }

    @objc private func menuQuitAction() {
        NSApp.terminate(nil)
    }

    // MARK: - Deadlock Alert

    private func presentDeadlockAlert(message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "无法收起菜单栏图标"
        alert.informativeText = message
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }
}
