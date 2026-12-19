import AppKit
import QuartzCore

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

    private enum SectionSafetyResult {
        case safe(itemsToWiden: [NSStatusItem])
        case reversed(reason: String)
        case indeterminate
    }

    private static let expandedSeparatorLength: CGFloat = 20
    private static let expandedFillerLength: CGFloat = 12
    private static let minimumCollapsedLength: CGFloat = 40
    private static let notchOverflowMargin: CGFloat = 16
    private static let hoverExpandDelay: TimeInterval = 0.3
    private static let systemResyncDelay: TimeInterval = 0.5
    private static let preferredPositionPrefix = "NSStatusItem Preferred Position"
    private static let preferredPositionKeyPrefix = "NSStatusItem Preferred Position "

    private var toggleItem: NSStatusItem
    private var separatorItem: NSStatusItem
    private var alwaysHiddenSeparatorItem: NSStatusItem?

    // On macOS 27 the menu bar drops a single oversized divider.
    // Keep each part below the limit on the narrowest attached display.
    private var normalFillers: [NSStatusItem] = []
    private var permanentFillers: [NSStatusItem] = []
    private var cleanCreationRank: [ObjectIdentifier: Int] = [:]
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

    private lazy var separatorSymbolImage: NSImage? = Self.makeTemplateSymbolImage(
        name: "circle.fill",
        pointSize: 6,
        weight: .regular,
        accessibilityDescription: "Stow 分隔符"
    )

    private lazy var alwaysHiddenSymbolImage: NSImage? = Self.makeTemplateSymbolImage(
        name: "pause",
        pointSize: 9,
        weight: .light,
        accessibilityDescription: "Stow 永久隐藏分隔符"
    )

    private lazy var normalFillerSymbolImage: NSImage? = Self.makeTemplateSymbolImage(
        name: "circle.fill",
        pointSize: 4,
        weight: .regular,
        accessibilityDescription: "Stow 辅助分隔点"
    )

    private lazy var permanentFillerSymbolImage: NSImage? = Self.makeTemplateSymbolImage(
        name: "circle.fill",
        pointSize: 4,
        weight: .regular,
        accessibilityDescription: "Stow 永久隐藏辅助分隔点"
    )

    init(settings: SettingsManager, onOpenSettings: @escaping () -> Void) {
        self.settings = settings
        self.onOpenSettings = onOpenSettings

        // 1. 创建顺序：先 toggleItem，再 separatorItem，最后按需创建 alwaysHiddenSeparatorItem
        // macOS 会将后创建的图标放在左侧，自然形成 [AlwaysHidden] [Separator] [Toggle]
        self.toggleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.separatorItem = NSStatusBar.system.statusItem(withLength: Self.expandedSeparatorLength)

        super.init()

        // 2. 位置持久化
        toggleItem.autosaveName = statusItemAutosaveName("Toggle")
        separatorItem.autosaveName = statusItemAutosaveName("Separator")

        toggleItem.isVisible = true
        separatorItem.isVisible = true
        cleanCreationRank[ObjectIdentifier(toggleItem)] = 0
        cleanCreationRank[ObjectIdentifier(separatorItem)] = 1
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

        settings.onResetStatusItemPositions = { [weak self] in
            self?.resetStatusItemPositions()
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

    private func statusItemAutosaveName(_ base: String) -> NSStatusItem.AutosaveName {
        let gen = settings.layoutGeneration
        let raw = gen > 0 ? "Stow.G\(gen).\(base)" : "Stow.\(base)"
        return NSStatusItem.AutosaveName(raw)
    }

    private func createAlwaysHiddenSeparatorItem() {
        guard alwaysHiddenSeparatorItem == nil else { return }
        let autosaveName = statusItemAutosaveName("AlwaysHidden")
        let anchors = [toggleItem, separatorItem] + normalFillers
        sanitizePreferredPosition(for: autosaveName, mustBeLeftOf: anchors, extraOffset: 24)

        let item = NSStatusBar.system.statusItem(withLength: Self.expandedSeparatorLength)
        item.autosaveName = autosaveName
        if let button = item.button {
            button.action = nil
            button.target = nil
        }
        item.isVisible = true
        cleanCreationRank[ObjectIdentifier(item)] = 100
        alwaysHiddenSeparatorItem = item
        if #available(macOS 27.0, *) {
            ensureFillers(forPermanentSection: true)
        }
    }

    private func removeAlwaysHiddenSeparatorItem() {
        cancelAlwaysHiddenTimers()
        for filler in permanentFillers {
            cleanCreationRank.removeValue(forKey: ObjectIdentifier(filler))
            if let name = filler.autosaveName, !name.isEmpty {
                UserDefaults.standard.removeObject(forKey: preferredPositionKey(for: name))
            }
            NSStatusBar.system.removeStatusItem(filler)
        }
        permanentFillers.removeAll()
        if let item = alwaysHiddenSeparatorItem {
            cleanCreationRank.removeValue(forKey: ObjectIdentifier(item))
            NSStatusBar.system.removeStatusItem(item)
            alwaysHiddenSeparatorItem = nil
        }
        lastExpandedAlwaysHiddenMaxX = nil
    }

    func resetStatusItemPositions() {
        initialLayout?.cancel()
        initialLayout = nil
        cancelHoverExpand()
        cancelAutoCollapseTimer()
        cancelAlwaysHiddenTimers()
        resyncWorkItem?.cancel()
        resyncWorkItem = nil

        if let area = trackingArea, let button = toggleItem.button {
            button.removeTrackingArea(area)
        }
        trackingArea = nil
        toggleItem.menu = nil
        activeMenu = nil

        for filler in permanentFillers {
            NSStatusBar.system.removeStatusItem(filler)
        }
        permanentFillers.removeAll()

        if let item = alwaysHiddenSeparatorItem {
            NSStatusBar.system.removeStatusItem(item)
            alwaysHiddenSeparatorItem = nil
        }

        for filler in normalFillers {
            NSStatusBar.system.removeStatusItem(filler)
        }
        normalFillers.removeAll()

        NSStatusBar.system.removeStatusItem(separatorItem)
        NSStatusBar.system.removeStatusItem(toggleItem)

        lastExpandedSeparatorMaxX = nil
        lastExpandedAlwaysHiddenMaxX = nil
        cleanCreationRank.removeAll()

        clearAllSavedStatusItemPositions()
        // 递增 layoutGeneration：macOS 27 由 MenuBarAgent 按 autosaveName 缓存位置，
        // 仅清 UserDefaults 无法抹除旧位置，必须换用新的 autosaveName 代际
        settings.layoutGeneration += 1

        // macOS 会将后创建的 NSStatusItem 放在更左侧，按此顺序创建自然形成：
        // [AlwaysHidden + permanentFillers] -> [Separator + normalFillers] -> [Toggle]
        let newToggle = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        newToggle.autosaveName = statusItemAutosaveName("Toggle")
        newToggle.isVisible = true
        cleanCreationRank[ObjectIdentifier(newToggle)] = 0
        toggleItem = newToggle

        let newSeparator = NSStatusBar.system.statusItem(withLength: Self.expandedSeparatorLength)
        newSeparator.autosaveName = statusItemAutosaveName("Separator")
        newSeparator.isVisible = true
        cleanCreationRank[ObjectIdentifier(newSeparator)] = 1
        separatorItem = newSeparator

        if #available(macOS 27.0, *) {
            ensureFillers(forPermanentSection: false)
        }
        if settings.enableAlwaysHiddenSection {
            createAlwaysHiddenSeparatorItem()
        }

        configureButtons()
        setupHoverTracking()

        // 重置后先全部展开显示小圆点/双竖线，便于用户确认位置
        state = settings.enableAlwaysHiddenSection ? .expandedAll : .expandedNormal
        if #available(macOS 27.0, *) {
            var lengthUpdates: [(item: NSStatusItem, length: CGFloat)] = []
            if settings.enableAlwaysHiddenSection, let permanent = alwaysHiddenSeparatorItem {
                lengthUpdates.append(contentsOf: permanentFillers.reversed().map { ($0, Self.expandedFillerLength) })
                lengthUpdates.append((permanent, Self.expandedSeparatorLength))
            }
            lengthUpdates.append(contentsOf: normalFillers.reversed().map { ($0, Self.expandedFillerLength) })
            lengthUpdates.append((separatorItem, Self.expandedSeparatorLength))
            applyStatusItemLengths(lengthUpdates)

            applyExpandedSeparatorButtonAppearance()
            applyExpandedFillersButtonAppearance(normalFillers, permanent: false)
            if settings.enableAlwaysHiddenSection {
                applyExpandedAlwaysHiddenButtonAppearance()
                applyExpandedFillersButtonAppearance(permanentFillers, permanent: true)
            }
        } else {
            applyExpandedSeparatorAppearance()
            setLengths(normalFillers, to: 0)
            if settings.enableAlwaysHiddenSection {
                applyExpandedAlwaysHiddenAppearance()
                setLengths(permanentFillers, to: 0)
            }
        }
        updateToggleIcon()
    }

    private func setLengths(_ items: [NSStatusItem], to width: CGFloat) {
        for item in items {
            if item.length != width {
                item.length = width
            }
        }
    }

    private func applyStatusItemLengths(_ updates: [(item: NSStatusItem, length: CGFloat)]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (item, length) in updates {
            if item.length != length {
                item.length = length
            }
        }
        CATransaction.commit()
    }

    private func preferredPositionKey(for autosaveName: String) -> String {
        Self.preferredPositionKeyPrefix + autosaveName
    }

    private func preferredPosition(for item: NSStatusItem) -> Double? {
        guard let name = item.autosaveName, !name.isEmpty else { return nil }
        let key = preferredPositionKey(for: name)
        guard let number = UserDefaults.standard.object(forKey: key) as? NSNumber else {
            return nil
        }
        return number.doubleValue
    }

    private func clearAllSavedStatusItemPositions() {
        let defaults = UserDefaults.standard
        let keysToRemove = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix(Self.preferredPositionPrefix)
        }
        for key in keysToRemove {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
    }

    /// 避免新创建的分隔符或隐藏分片因为历史残留的 Preferred Position 落到锚点右侧
    private func sanitizePreferredPosition(
        for autosaveName: String,
        mustBeLeftOf anchors: [NSStatusItem],
        extraOffset: Double
    ) {
        let key = preferredPositionKey(for: autosaveName)
        let defaults = UserDefaults.standard
        let existing = (defaults.object(forKey: key) as? NSNumber)?.doubleValue
        let anchorPositions = anchors.compactMap { preferredPosition(for: $0) }

        if let maxAnchorPos = anchorPositions.max() {
            // macOS 中 Preferred Position 越大越靠左；仅当已保存位置严格位于所有锚点左侧时才保留
            if let existing, existing > maxAnchorPos {
                return
            }
            defaults.set(maxAnchorPos + extraOffset, forKey: key)
        } else if existing != nil {
            defaults.removeObject(forKey: key)
        }
    }

    @available(macOS 27.0, *)
    private var overflowMaxPartCount: Int {
        OverflowPlan.maxPartCount(for: NSScreen.screens.map { $0.frame.width })
    }

    @available(macOS 27.0, *)
    private func ensureFillers(forPermanentSection permanent: Bool) {
        let base = permanent ? "Permanent" : "Normal"
        let existing = permanent ? permanentFillers.count : normalFillers.count
        let required = max(0, overflowMaxPartCount - 1)
        guard existing < required else { return }

        var anchors: [NSStatusItem] = [toggleItem, separatorItem] + normalFillers
        if permanent {
            if let alwaysItem = alwaysHiddenSeparatorItem {
                anchors.append(alwaysItem)
            }
            anchors.append(contentsOf: permanentFillers)
        }

        for index in existing..<required {
            let autosaveName = statusItemAutosaveName("\(base).Part.\(index + 1)")
            sanitizePreferredPosition(
                for: autosaveName,
                mustBeLeftOf: anchors,
                extraOffset: Double(index + 1) * 2.0
            )
            // 使用非零初始宽度创建，确保 macOS 27 MenuBarAgent 立即将其排在主分隔符左侧，
            // 且展开态可见小辅助点，避免用户按住 ⌘ 拖动开关时隐形分片滞留在开关右侧。
            let item = NSStatusBar.system.statusItem(withLength: Self.expandedFillerLength)
            item.autosaveName = autosaveName
            item.isVisible = true
            applyExpandedFillerButtonAppearance(item, permanent: permanent)
            cleanCreationRank[ObjectIdentifier(item)] = (permanent ? 101 : 2) + index
            if permanent {
                permanentFillers.append(item)
            } else {
                normalFillers.append(item)
            }
            anchors.append(item)
        }
    }

    @available(macOS 27.0, *)
    private func applyExpandedFillerButtonAppearance(_ item: NSStatusItem, permanent: Bool) {
        if let button = item.button {
            button.image = permanent ? permanentFillerSymbolImage : normalFillerSymbolImage
            button.title = ""
            button.alphaValue = permanent ? 0.28 : 0.35
            button.isEnabled = true
            button.toolTip = permanent
                ? "宽屏辅助分隔点：请按住 ⌘ 保持它在双竖线左侧（勿移到开关右侧）"
                : "宽屏辅助分隔点：请按住 ⌘ 保持它在小圆点左侧（勿移到开关右侧）"
        }
    }

    @available(macOS 27.0, *)
    private func applyExpandedFillersButtonAppearance(_ fillers: [NSStatusItem], permanent: Bool) {
        for filler in fillers {
            applyExpandedFillerButtonAppearance(filler, permanent: permanent)
        }
    }

    @available(macOS 27.0, *)
    private func evaluateSectionSafety(
        separator: NSStatusItem,
        fillers: [NSStatusItem],
        rightAnchors: [(item: NSStatusItem, name: String)],
        sectionName: String
    ) -> SectionSafetyResult {
        for (anchor, anchorName) in rightAnchors {
            switch checkOrder(leftItem: separator, rightItem: anchor, allowCreationOrderFallback: true) {
            case .valid:
                continue
            case .reversed:
                return .reversed(reason: "检测到\(sectionName)位于\(anchorName)右侧。")
            case .indeterminate:
                return .indeterminate
            }
        }

        var safeItems: [NSStatusItem] = [separator]
        for filler in fillers {
            var isIndeterminate = false
            for (anchor, anchorName) in rightAnchors {
                switch checkOrder(leftItem: filler, rightItem: anchor, allowCreationOrderFallback: true) {
                case .valid:
                    continue
                case .reversed:
                    return .reversed(reason: "检测到\(sectionName)的隐藏分片位于\(anchorName)右侧。")
                case .indeterminate:
                    isIndeterminate = true
                }
            }
            if !isIndeterminate {
                safeItems.append(filler)
            }
        }

        return .safe(itemsToWiden: safeItems)
    }

    @available(macOS 27.0, *)
    private func computeNeededOverflowWidth(
        for item: NSStatusItem,
        fallbackAnchorMaxX: CGFloat?
    ) -> CGFloat? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }

        let itemRect = statusItemScreenRect(for: item)
        let toggleRect = statusItemScreenRect(for: toggleItem)
        let currentScreen = itemRect?.screen ?? toggleRect?.screen ?? NSScreen.main ?? screens.first

        let anchorMaxX: CGFloat?
        if let itemRect, itemRect.frame.width > 0 {
            anchorMaxX = itemRect.frame.maxX
        } else if let fallbackAnchorMaxX {
            anchorMaxX = fallbackAnchorMaxX
        } else if let toggleRect {
            anchorMaxX = toggleRect.frame.minX
        } else {
            anchorMaxX = nil
        }

        guard let currentScreen, let anchorMaxX else {
            var maxFallbackSpan: CGFloat = 0
            for screen in screens {
                if let auxRight = screen.auxiliaryTopRightArea, auxRight.width > 0 {
                    maxFallbackSpan = max(maxFallbackSpan, auxRight.width + Self.notchOverflowMargin)
                } else {
                    maxFallbackSpan = max(maxFallbackSpan, screen.frame.width - 64)
                }
            }
            return maxFallbackSpan > 0 ? max(Self.minimumCollapsedLength, ceil(maxFallbackSpan)) : nil
        }

        // 分隔符右边界距所在屏幕右边缘的距离在多屏下保持一致
        let rightOffset = max(0, currentScreen.frame.maxX - anchorMaxX)

        var maxSpan: CGFloat = 0
        for screen in screens {
            let projectedMaxX = screen.frame.maxX - rightOffset
            let span: CGFloat
            if let auxRight = screen.auxiliaryTopRightArea, auxRight.width > 0 {
                // 刘海屏：从分隔符右边界到刘海右边缘并保留少量余量
                span = projectedMaxX - auxRight.minX + Self.notchOverflowMargin
            } else {
                // 非刘海屏 / 外接显示器：从分隔符右边界到屏幕左边缘并保留少量余量
                span = projectedMaxX - screen.frame.minX + Self.notchOverflowMargin
            }
            maxSpan = max(maxSpan, span)
        }

        return max(Self.minimumCollapsedLength, ceil(maxSpan))
    }

    @available(macOS 27.0, *)
    private func computeSafeOverflowLengthUpdates(
        allItems: [NSStatusItem],
        safeItems: [NSStatusItem],
        neededWidth: CGFloat?
    ) -> [(item: NSStatusItem, length: CGFloat)] {
        let widths = OverflowPlan.widths(
            for: NSScreen.screens.map { $0.frame.width },
            neededWidth: neededWidth,
            slotCount: safeItems.count,
            inactiveWidth: Self.expandedFillerLength
        )
        let safeIndexByID = Dictionary(
            uniqueKeysWithValues: safeItems.enumerated().map { (ObjectIdentifier($0.element), $0.offset) }
        )

        return allItems.map { item in
            let targetWidth: CGFloat
            if let idx = safeIndexByID[ObjectIdentifier(item)], idx < widths.count {
                targetWidth = widths[idx]
            } else {
                targetWidth = 0
            }
            return (item, targetWidth)
        }
    }

    @available(macOS 27.0, *)
    private func applyOverflowCollapse(showDeadlockAlert: Bool) {
        ensureFillers(forPermanentSection: false)
        if alwaysHiddenSeparatorItem != nil {
            ensureFillers(forPermanentSection: true)
        }

        if state != .collapsed, let sepRect = statusItemScreenRect(for: separatorItem) {
            lastExpandedSeparatorMaxX = sepRect.frame.maxX
        }

        let safety = evaluateSectionSafety(
            separator: separatorItem,
            fillers: normalFillers,
            rightAnchors: [(toggleItem, "开关按钮")],
            sectionName: "分隔符"
        )

        switch safety {
        case .safe(let safeItems):
            state = .collapsed
            let neededWidth = computeNeededOverflowWidth(
                for: separatorItem,
                fallbackAnchorMaxX: lastExpandedSeparatorMaxX
            )

            var lengthUpdates: [(item: NSStatusItem, length: CGFloat)] = []
            if let permanent = alwaysHiddenSeparatorItem {
                lengthUpdates.append((permanent, 0))
                lengthUpdates.append(contentsOf: permanentFillers.map { ($0, 0) })
            }
            lengthUpdates.append(contentsOf: computeSafeOverflowLengthUpdates(
                allItems: [separatorItem] + normalFillers,
                safeItems: safeItems,
                neededWidth: neededWidth
            ))

            applyStatusItemLengths(lengthUpdates)

            if let permanent = alwaysHiddenSeparatorItem {
                clearSeparatorButton(permanent.button)
                for filler in permanentFillers { clearSeparatorButton(filler.button) }
            }
            clearSeparatorButton(separatorItem.button)
            for filler in normalFillers { clearSeparatorButton(filler.button) }
            updateToggleIcon()

        case .reversed(let reason):
            state = settings.enableAlwaysHiddenSection ? .expandedAll : .expandedNormal
            var lengthUpdates: [(item: NSStatusItem, length: CGFloat)] = []
            if settings.enableAlwaysHiddenSection, let permanent = alwaysHiddenSeparatorItem {
                lengthUpdates.append(contentsOf: permanentFillers.reversed().map { ($0, Self.expandedFillerLength) })
                lengthUpdates.append((permanent, Self.expandedSeparatorLength))
            }
            lengthUpdates.append(contentsOf: normalFillers.reversed().map { ($0, Self.expandedFillerLength) })
            lengthUpdates.append((separatorItem, Self.expandedSeparatorLength))
            applyStatusItemLengths(lengthUpdates)

            applyExpandedSeparatorButtonAppearance()
            applyExpandedFillersButtonAppearance(normalFillers, permanent: false)
            if settings.enableAlwaysHiddenSection {
                applyExpandedAlwaysHiddenButtonAppearance()
                applyExpandedFillersButtonAppearance(permanentFillers, permanent: true)
            }
            updateToggleIcon()
            if showDeadlockAlert {
                presentPositionResetAlert(
                    message: "\(reason)为避免菜单栏出现空白，已阻止收起。请点击「重置图标位置」一键恢复默认顺序，或在偏好设置中点击「重置菜单栏图标位置」。"
                )
            }

        case .indeterminate:
            // 无法确认顺序时保底不撑开异常项
            if state == .collapsed {
                state = .expandedNormal
            }
            var lengthUpdates: [(item: NSStatusItem, length: CGFloat)] = normalFillers.reversed().map {
                ($0, Self.expandedFillerLength)
            }
            lengthUpdates.append((separatorItem, Self.expandedSeparatorLength))
            applyStatusItemLengths(lengthUpdates)

            applyExpandedSeparatorButtonAppearance()
            applyExpandedFillersButtonAppearance(normalFillers, permanent: false)
            updateToggleIcon()
        }
    }

    @available(macOS 27.0, *)
    private func applyOverflowExpand(
        includeAlwaysHidden: Bool,
        wasCollapsed: Bool,
        showDeadlockAlert: Bool
    ) {
        ensureFillers(forPermanentSection: false)
        if alwaysHiddenSeparatorItem != nil {
            ensureFillers(forPermanentSection: true)
        }

        let shouldExpandAlwaysHidden = (includeAlwaysHidden || !settings.enableAlwaysHiddenSection)
            && alwaysHiddenSeparatorItem != nil

        // 先在单一事务内连续缩回所有分片：小余量辅助分片在前，主片在最后，避免中间帧提前放出半批图标
        var lengthUpdates: [(item: NSStatusItem, length: CGFloat)] = []
        if shouldExpandAlwaysHidden, let permanent = alwaysHiddenSeparatorItem {
            lengthUpdates.append(contentsOf: permanentFillers.reversed().map { ($0, Self.expandedFillerLength) })
            lengthUpdates.append((permanent, Self.expandedSeparatorLength))
        }
        lengthUpdates.append(contentsOf: normalFillers.reversed().map { ($0, Self.expandedFillerLength) })
        lengthUpdates.append((separatorItem, Self.expandedSeparatorLength))
        applyStatusItemLengths(lengthUpdates)

        // 所有 .length 修改完成后再统一更新按钮图标、透明度与 tooltip
        applyExpandedSeparatorButtonAppearance()
        applyExpandedFillersButtonAppearance(normalFillers, permanent: false)

        if includeAlwaysHidden || !settings.enableAlwaysHiddenSection || alwaysHiddenSeparatorItem == nil {
            state = includeAlwaysHidden && settings.enableAlwaysHiddenSection ? .expandedAll : .expandedNormal
            if alwaysHiddenSeparatorItem != nil {
                applyExpandedAlwaysHiddenButtonAppearance()
                applyExpandedFillersButtonAppearance(permanentFillers, permanent: true)
            }
            updateToggleIcon()
            scheduleAutoCollapseIfNeeded()
            return
        }

        state = .expandedNormal
        updateToggleIcon()

        if wasCollapsed {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, self.state == .expandedNormal else { return }
                self.collapseAlwaysHiddenOverflowIfSafe(showDeadlockAlert: showDeadlockAlert)
                self.scheduleAutoCollapseIfNeeded()
            }
            alwaysHiddenCollapseDelayWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: workItem)
        } else {
            collapseAlwaysHiddenOverflowIfSafe(showDeadlockAlert: showDeadlockAlert)
            scheduleAutoCollapseIfNeeded()
        }
    }

    @available(macOS 27.0, *)
    private func collapseAlwaysHiddenOverflowIfSafe(showDeadlockAlert: Bool) {
        guard settings.enableAlwaysHiddenSection, let permanent = alwaysHiddenSeparatorItem else {
            return
        }

        ensureFillers(forPermanentSection: true)

        if let permRect = statusItemScreenRect(for: permanent) {
            lastExpandedAlwaysHiddenMaxX = permRect.frame.maxX
        }

        let safety = evaluateSectionSafety(
            separator: permanent,
            fillers: permanentFillers,
            rightAnchors: [
                (toggleItem, "开关按钮"),
                (separatorItem, "普通分隔符")
            ],
            sectionName: "永久隐藏分隔符"
        )

        switch safety {
        case .safe(let safeItems):
            let neededWidth = computeNeededOverflowWidth(
                for: permanent,
                fallbackAnchorMaxX: lastExpandedAlwaysHiddenMaxX
            )
            let lengthUpdates = computeSafeOverflowLengthUpdates(
                allItems: [permanent] + permanentFillers,
                safeItems: safeItems,
                neededWidth: neededWidth
            )
            applyStatusItemLengths(lengthUpdates)

            clearSeparatorButton(permanent.button)
            for filler in permanentFillers { clearSeparatorButton(filler.button) }

        case .reversed(let reason):
            var lengthUpdates: [(item: NSStatusItem, length: CGFloat)] = permanentFillers.reversed().map {
                ($0, Self.expandedFillerLength)
            }
            lengthUpdates.append((permanent, Self.expandedSeparatorLength))
            applyStatusItemLengths(lengthUpdates)

            applyExpandedAlwaysHiddenButtonAppearance()
            applyExpandedFillersButtonAppearance(permanentFillers, permanent: true)
            if showDeadlockAlert {
                presentPositionResetAlert(
                    message: "\(reason)为避免菜单栏出现空白，已阻止收起永久隐藏区。请点击「重置图标位置」一键恢复默认顺序，或在偏好设置中点击「重置菜单栏图标位置」。"
                )
            }

        case .indeterminate:
            // 无法确认顺序时保底不撑开永久隐藏区
            var lengthUpdates: [(item: NSStatusItem, length: CGFloat)] = permanentFillers.reversed().map {
                ($0, Self.expandedFillerLength)
            }
            lengthUpdates.append((permanent, Self.expandedSeparatorLength))
            applyStatusItemLengths(lengthUpdates)

            applyExpandedAlwaysHiddenButtonAppearance()
            applyExpandedFillersButtonAppearance(permanentFillers, permanent: true)
        }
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
            let wasCollapsed = (state == .collapsed)
            applyOverflowExpand(
                includeAlwaysHidden: includeAlwaysHidden,
                wasCollapsed: wasCollapsed,
                showDeadlockAlert: showDeadlockAlert
            )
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
            applyOverflowCollapse(showDeadlockAlert: showDeadlockAlert)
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

    private func checkOrder(
        leftItem: NSStatusItem,
        rightItem: NSStatusItem,
        allowCreationOrderFallback: Bool = false
    ) -> OrderCheckResult {
        if let windowResult = checkOrderByWindowGeometry(leftItem: leftItem, rightItem: rightItem) {
            return windowResult
        }

        if let prefResult = checkOrderByPreferredPosition(leftItem: leftItem, rightItem: rightItem) {
            return prefResult
        }

        // 仅对可见主分隔符在 macOS 27 无法读取 MenuBarAgent 真实坐标时回退到创建顺序；
        // 不可见分片（allowCreationOrderFallback == false）无法确认顺序时一律返回 .indeterminate 保底不撑开。
        if allowCreationOrderFallback,
           preferredPosition(for: leftItem) == nil,
           preferredPosition(for: rightItem) == nil,
           let leftRank = cleanCreationRank[ObjectIdentifier(leftItem)],
           let rightRank = cleanCreationRank[ObjectIdentifier(rightItem)] {
            return leftRank > rightRank ? .valid : .reversed
        }

        return .indeterminate
    }

    private func checkOrderByWindowGeometry(leftItem: NSStatusItem, rightItem: NSStatusItem) -> OrderCheckResult? {
        guard
            let leftRect = statusItemScreenRect(for: leftItem),
            let rightRect = statusItemScreenRect(for: rightItem)
        else {
            return nil
        }

        // 多屏防误判：先判断两个 NSStatusItem 是否在同一个 NSScreen 上
        if let leftScreen = leftRect.screen,
           let rightScreen = rightRect.screen,
           leftScreen != rightScreen {
            return .indeterminate
        }

        if leftRect.frame.maxX <= rightRect.frame.minX + 1 {
            return .valid
        }
        if leftRect.frame.minX >= rightRect.frame.maxX - 1 {
            return .reversed
        }
        if leftRect.frame.midX < rightRect.frame.midX {
            return .valid
        }
        if leftRect.frame.midX > rightRect.frame.midX {
            return .reversed
        }
        return nil
    }

    private func statusItemScreenRect(for item: NSStatusItem) -> (frame: CGRect, screen: NSScreen?)? {
        guard let window = item.button?.window else { return nil }

        if window.isVisible, isValidMenuBarFrame(window.frame, on: window.screen) {
            return (window.frame, window.screen)
        }

        if let cgBounds = ownProcessCGWindowBounds(windowNumber: window.windowNumber) {
            return (cgBounds, window.screen)
        }

        return nil
    }

    private func isValidMenuBarFrame(_ frame: CGRect, on screen: NSScreen?) -> Bool {
        guard frame.height > 0 else { return false }
        if frame.origin == .zero { return false }
        if let screen {
            let inHorizontalBounds = frame.maxX >= screen.frame.minX - 2 && frame.minX <= screen.frame.maxX + 2
            let inMenuBarBand = frame.maxY >= screen.frame.maxY - 80 && frame.minY <= screen.frame.maxY + 2
            return inHorizontalBounds && inMenuBarBand
        }
        return frame.origin.y > 0
    }

    private func ownProcessCGWindowBounds(windowNumber: Int) -> CGRect? {
        guard windowNumber > 0 else { return nil }
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        for info in infoList {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == currentPID,
                  let number = info[kCGWindowNumber as String] as? Int, number == windowNumber,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.height > 0,
                  rect.origin != .zero else {
                continue
            }
            return rect
        }
        return nil
    }

    private func checkOrderByPreferredPosition(leftItem: NSStatusItem, rightItem: NSStatusItem) -> OrderCheckResult? {
        guard let leftPos = preferredPosition(for: leftItem),
              let rightPos = preferredPosition(for: rightItem) else {
            return nil
        }

        // macOS 中 NSStatusItem Preferred Position 表示距菜单栏右边缘的距离，越大越靠左
        if leftPos > rightPos {
            return .valid
        } else if leftPos < rightPos {
            return .reversed
        } else {
            return .indeterminate
        }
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

    private static func makeTemplateSymbolImage(
        name: String,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        accessibilityDescription: String
    ) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let image = NSImage(
            systemSymbolName: name,
            accessibilityDescription: accessibilityDescription
        )?.withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    private func applyExpandedSeparatorButtonAppearance() {
        if let separatorButton = separatorItem.button {
            separatorButton.image = separatorSymbolImage
            separatorButton.title = ""
            separatorButton.alphaValue = 0.55
            separatorButton.isEnabled = true
            separatorButton.toolTip = "按住 ⌘ 将图标拖到此符号左侧即可隐藏"
        }
    }

    private func applyExpandedSeparatorAppearance() {
        if separatorItem.length != Self.expandedSeparatorLength {
            separatorItem.length = Self.expandedSeparatorLength
        }
        applyExpandedSeparatorButtonAppearance()
    }

    private func applyExpandedAlwaysHiddenButtonAppearance() {
        guard let alwaysItem = alwaysHiddenSeparatorItem, let button = alwaysItem.button else { return }
        button.image = alwaysHiddenSymbolImage
        button.title = ""
        button.alphaValue = 0.42
        button.isEnabled = true
        button.toolTip = "按住 ⌘ 将永久隐藏的图标拖到此双竖线左侧"
    }

    private func applyExpandedAlwaysHiddenAppearance() {
        guard let alwaysItem = alwaysHiddenSeparatorItem else { return }
        if alwaysItem.length != Self.expandedSeparatorLength {
            alwaysItem.length = Self.expandedSeparatorLength
        }
        applyExpandedAlwaysHiddenButtonAppearance()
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
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let versionTitle = build.isEmpty ? "Stow \(version)" : "Stow \(version) (\(build))"
        menu.addItem(withTitle: versionTitle, action: nil, keyEquivalent: "")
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

    private func presentPositionResetAlert(message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "菜单栏图标顺序异常"
        alert.informativeText = message
        alert.addButton(withTitle: "重置图标位置")
        alert.addButton(withTitle: "知道了")
        if alert.runModal() == .alertFirstButtonReturn {
            resetStatusItemPositions()
        }
    }
}
