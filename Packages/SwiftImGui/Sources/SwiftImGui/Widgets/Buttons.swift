import CImGui

// MARK: - Button

/// A standard clickable button.
public struct Button: UIComponent {
    private let label: String
    private var size: ImVec2
    private var isDefaultButton: Bool = false
    private var action: (() -> Void)?

    public init(_ label: String, size: ImVec2 = ImVec2(0, 0), action: (() -> Void)? = nil) {
        self.label = label
        self.size = size
        self.action = action
    }

    /// Sets the button size.
    public func size(_ size: ImVec2) -> Button {
        var copy = self
        copy.size = size
        return copy
    }

    /// Renders this button with the Mac OS 9 Platinum 3px default button ring (CDEF 23).
    public func isDefault(_ isDefault: Bool = true) -> Button {
        var copy = self
        copy.isDefaultButton = isDefault
        return copy
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> Button {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        let disabled = CImGui_IsCurrentItemDisabled()
        if isDefaultButton {
            PlatinumSetNextButtonDefault(true)
        }
        let pressed = ImGui.Button(label, size)
        let buttonID = ImGui.GetItemID()
        if pressed {
            MainActor.assumeIsolated {
                KeyboardNavState.shared.markEnterConsumed()
            }
            action?()
        } else if isDefaultButton {
            let shouldAutoSubmit = MainActor.assumeIsolated {
                KeyboardNavState.shared.shouldDefaultButtonFireOnEnter(buttonID: buttonID, isDisabled: disabled)
            }
            if shouldAutoSubmit {
                MainActor.assumeIsolated {
                    KeyboardNavState.shared.markEnterConsumed()
                }
                action?()
            }
        }
    }
}

// MARK: - SmallButton

/// A button with no frame padding, useful for embedding in text.
public struct SmallButton: UIComponent {
    private let label: String
    private var action: (() -> Void)?

    public init(_ label: String, action: (() -> Void)? = nil) {
        self.label = label
        self.action = action
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> SmallButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.SmallButton(label) {
            action?()
        }
    }
}

// MARK: - InvisibleButton

/// A button without visual frame, useful for building custom widgets.
public struct InvisibleButton: UIComponent {
    private let id: String
    private let size: ImVec2
    private var flags: ImGuiButtonFlags
    private var action: (() -> Void)?

    public init(_ id: String, size: ImVec2, flags: ImGuiButtonFlags = ImGuiButtonFlags(0), action: (() -> Void)? = nil) {
        self.id = id
        self.size = size
        self.flags = flags
        self.action = action
    }

    /// Sets the button flags.
    public func flags(_ flags: ImGuiButtonFlags) -> InvisibleButton {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> InvisibleButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.InvisibleButton(id, size, flags) {
            action?()
        }
    }
}

// MARK: - ArrowButton

/// A button with an arrow shape.
public struct ArrowButton: UIComponent {
    private let id: String
    private let direction: ImGuiDir
    private var action: (() -> Void)?

    public init(_ id: String, direction: ImGuiDir, action: (() -> Void)? = nil) {
        self.id = id
        self.direction = direction
        self.action = action
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> ArrowButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.ArrowButton(id, direction) {
            action?()
        }
    }
}

// MARK: - ImageButton

/// A button displaying an image (texture).
/// Displays a texture image.
public struct Image: UIComponent {
    private let textureID: ImTextureID
    private let size: ImVec2
    private var uv0: ImVec2
    private var uv1: ImVec2
    private var tintColor: ImVec4
    private var borderColor: ImVec4

    public init(
        textureID: ImTextureID,
        size: ImVec2,
        uv0: ImVec2 = ImVec2(0, 0),
        uv1: ImVec2 = ImVec2(1, 1),
        tintColor: ImVec4 = ImVec4(1, 1, 1, 1),
        borderColor: ImVec4 = ImVec4(0, 0, 0, 0)
    ) {
        self.textureID = textureID
        self.size = size
        self.uv0 = uv0
        self.uv1 = uv1
        self.tintColor = tintColor
        self.borderColor = borderColor
    }

    public func render() {
        ImGui.Image(ImTextureRef(textureID), size, uv0, uv1, tintColor, borderColor)
    }
}

// MARK: - ImageButton

public struct ImageButton: UIComponent {
    private let id: String
    private let textureID: ImTextureID
    private let imageSize: ImVec2
    private var uv0: ImVec2
    private var uv1: ImVec2
    private var bgColor: ImVec4
    private var tintColor: ImVec4
    private var action: (() -> Void)?

    public init(
        _ id: String,
        textureID: ImTextureID,
        imageSize: ImVec2,
        uv0: ImVec2 = ImVec2(0, 0),
        uv1: ImVec2 = ImVec2(1, 1),
        bgColor: ImVec4 = ImVec4(0, 0, 0, 0),
        tintColor: ImVec4 = ImVec4(1, 1, 1, 1),
        action: (() -> Void)? = nil
    ) {
        self.id = id
        self.textureID = textureID
        self.imageSize = imageSize
        self.uv0 = uv0
        self.uv1 = uv1
        self.bgColor = bgColor
        self.tintColor = tintColor
        self.action = action
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> ImageButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.ImageButton(id, ImTextureRef(textureID), imageSize, uv0, uv1, bgColor, tintColor) {
            action?()
        }
    }
}

// MARK: - RadioButton (Bool-based)

/// A radio button backed by a Bool binding.
public struct RadioButton: UIComponent {
    private let label: String
    private let active: Bool
    private var action: (() -> Void)?

    /// Creates a radio button that displays as active based on the Bool value.
    public init(_ label: String, active: Bool, action: (() -> Void)? = nil) {
        self.label = label
        self.active = active
        self.action = action
    }

    /// Sets the action closure called when the radio button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> RadioButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.RadioButton(label, active) {
            action?()
        }
    }
}

// MARK: - RadioButtonInt (Value-based)

/// A radio button backed by an Int32 binding, selected when the binding matches a specific value.
public struct RadioButtonInt: UIComponent {
    private let label: String
    private let value: Binding<Int32>
    private let buttonValue: Int32

    /// Creates a radio button that is selected when `value` equals `buttonValue`.
    /// Clicking sets `value` to `buttonValue`.
    public init(_ label: String, value: Binding<Int32>, buttonValue: Int32) {
        self.label = label
        self.value = value
        self.buttonValue = buttonValue
    }

    public func render() {
        value.withUnsafeMutablePointer { ptr in
            _ = ImGui.RadioButton(label, ptr, buttonValue)
        }
        let itemID = ImGui.GetItemID()
        let autoSelect = MainActor.assumeIsolated { () -> Bool in
            KeyboardNavState.shared.registerRadioButton(id: itemID)
            return KeyboardNavState.shared.shouldAutoSelectRadioOnArrowMove(id: itemID)
        }
        if autoSelect {
            value.setIfChanged(buttonValue)
        }
    }
}

// MARK: - Checkbox

/// A checkbox toggling a Bool binding.
public struct Checkbox: UIComponent {
    private let label: String
    private let value: Binding<Bool>
    private var onChange: ((Bool) -> Void)?

    public init(_ label: String, value: Binding<Bool>) {
        self.label = label
        self.value = value
    }

    /// Called when the checkbox value changes.
    public func onChange(_ handler: @escaping (Bool) -> Void) -> Checkbox {
        var copy = self
        copy.onChange = handler
        return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.Checkbox(label, ptr)
        }
        if changed {
            onChange?(value.value)
        }
    }
}

// MARK: - CheckboxFlags

/// A checkbox that toggles specific bits in an Int32 flags binding.
public struct CheckboxFlags: UIComponent {
    private let label: String
    private let flags: Binding<Int32>
    private let flagsValue: Int32
    private var onChange: ((Int32) -> Void)?

    public init(_ label: String, flags: Binding<Int32>, flagsValue: Int32) {
        self.label = label
        self.flags = flags
        self.flagsValue = flagsValue
    }

    /// Called when the flags value changes.
    public func onChange(_ handler: @escaping (Int32) -> Void) -> CheckboxFlags {
        var copy = self
        copy.onChange = handler
        return copy
    }

    public func render() {
        let changed = flags.withUnsafeMutablePointer { ptr in
            ImGui.CheckboxFlags(label, ptr, flagsValue)
        }
        if changed {
            onChange?(flags.value)
        }
    }
}

// MARK: - PlatinumBevelButton (CDEF 2 Toolbar Bevel Button with Optional Popup Menu)

/// Classic Mac OS 9 Platinum CDEF 2 bevel button — ideal for floating
/// Crisp 7x7 pixelated-circle Classic Mac LED status jewel for toolbar bevel buttons.
public enum PlatinumStatusDot: Equatable, Sendable {
    /// Service running normally (bright green LED jewel).
    case active
    /// Service starting or transitioning (amber LED jewel).
    case starting
    /// Service encountered an error (red LED jewel).
    case error
    /// Service stopped / idle (muted gray off LED jewel).
    case inactive
}

/// Classic Mac OS 9 Platinum Bevel Button (CDEF 2 / Appearance Manager) for
/// AppleShare IP–style icon toolbars with an optional bottom-right popup arrow
/// and anchored dropdown menu.
public struct PlatinumBevelButton: UIComponent {
    /// Per-popup state used in standard single-context ImGui mode so clicking a bevel
    /// button while its popup is open cleanly toggles the popup closed instead of closing
    /// on mouse-down and reopening on mouse-up.
    @MainActor
    private static var standardPopupWasOpen: Set<String> = []
    @MainActor
    private static var standardSuppressReopen: Set<String> = []

    /// Standard height (in logical points) for compact Control-Strip-style labeled bevel buttons.
    public static let compactHeight: Float = 28
    /// Outer bevel frame thickness (in logical points) for small CDEF 2 bevel buttons (`variant = 0`).
    public static let compactBevelInset: Float = 2
    /// Exact symmetric horizontal inset (in logical points) from each outer edge to content
    /// (`4pt` clear interior margin inside the `2pt` bevel on both left and right sides).
    public static let compactSidePadding: Float = 6
    /// Crisp uniform horizontal gap between icon, label, optional pixel badge, and disclosure triangle.
    public static let compactElementGap: Float = 4
    /// Exact pixel width of the small CDEF 12 downward disclosure triangle (`7x4`).
    public static let compactArrowWidth: Float = 7

    /// Pure pixel-exact horizontal layout metrics for a compact labeled `PlatinumBevelButton`.
    public struct CompactLayout: Equatable, Sendable {
        public let sidePadding: Float
        public let iconOffsetX: Float
        public let labelOffsetX: Float
        public let badgeOffsetX: Float?
        public let badgeWidth: Float
        public let arrowOffsetX: Float?
        public let contentWidth: Float
        public let totalWidth: Float
    }

    /// Computes exact pixel-symmetric horizontal layout metrics for a compact labeled bevel button,
    /// guaranteeing `totalWidth == 2 * sidePadding + contentWidth` with zero trailing slack.
    public static func computeCompactLayout(
        labelWidth: Float,
        badgeCount: Int = 0,
        hasPopupArrow: Bool = true,
        iconSize: Float = 16
    ) -> CompactLayout {
        let iconW = iconSize.rounded(.up)
        let textW = max(0, labelWidth).rounded(.up)
        let gap = compactElementGap

        let badgeW: Float
        if badgeCount > 0 {
            let badgeText = badgeCount > 99 ? "99+" : "\(badgeCount)"
            let digitsW = Float(badgeText.count * 3 + max(0, badgeText.count - 1))
            badgeW = max(9.0, digitsW + 6.0)
        } else {
            badgeW = 0.0
        }

        let iconOffsetX: Float = 0.0
        let labelOffsetX: Float = iconW + gap
        var cursor = labelOffsetX + textW

        let badgeOffsetX: Float?
        if badgeW > 0 {
            cursor += gap
            badgeOffsetX = cursor
            cursor += badgeW
        } else {
            badgeOffsetX = nil
        }

        let arrowOffsetX: Float?
        if hasPopupArrow {
            cursor += gap
            arrowOffsetX = cursor
            cursor += compactArrowWidth
        } else {
            arrowOffsetX = nil
        }

        let contentWidth = cursor
        let totalWidth = (2.0 * compactSidePadding + contentWidth).rounded(.up)
        return CompactLayout(
            sidePadding: compactSidePadding,
            iconOffsetX: iconOffsetX,
            labelOffsetX: labelOffsetX,
            badgeOffsetX: badgeOffsetX,
            badgeWidth: badgeW,
            arrowOffsetX: arrowOffsetX,
            contentWidth: contentWidth,
            totalWidth: totalWidth
        )
    }

    private let id: String
    private let label: String?
    private let labelFont: UnsafeMutablePointer<ImFont>?
    private let dimmedLabel: Bool
    private let icon: ImTextureID
    private let iconSize: Float
    private let buttonSize: ImVec2
    private let toggled: Bool
    private let badgeCount: Int
    private let statusDot: PlatinumStatusDot?
    private let hasPopupArrow: Bool
    private let tooltip: String?
    private let action: (() -> Void)?
    private let menuContent: (() -> Void)?

    /// Computes the exact logical width of a compact horizontal bevel button containing
    /// a `16x16` icon, short label, optional classic pixel badge, and optional popup arrow.
    @MainActor
    public static func compactWidth(
        label: String,
        badgeCount: Int = 0,
        hasPopupArrow: Bool = true,
        iconSize: Float = 16,
        font: UnsafeMutablePointer<ImFont>? = nil
    ) -> Float {
        let textW: Float
        if font != nil || ImGui.GetFont() != nil {
            if let font {
                ImGui.PushFont(font)
            }
            textW = ImGui.CalcTextSize(label, nil, false, -1.0).x
            if font != nil {
                ImGui.PopFont()
            }
        } else {
            textW = Float(label.count) * 7.0
        }
        return computeCompactLayout(
            labelWidth: textW,
            badgeCount: badgeCount,
            hasPopupArrow: hasPopupArrow,
            iconSize: iconSize
        ).totalWidth
    }

    public init(
        _ id: String,
        label: String? = nil,
        labelFont: UnsafeMutablePointer<ImFont>? = nil,
        dimmedLabel: Bool = false,
        icon: ImTextureID,
        iconSize: Float = 32,
        size: ImVec2 = ImVec2(46, 42),
        toggled: Bool = false,
        badgeCount: Int = 0,
        statusDot: PlatinumStatusDot? = nil,
        hasPopupArrow: Bool = false,
        tooltip: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.id = id
        self.label = label
        self.labelFont = labelFont
        self.dimmedLabel = dimmedLabel
        self.icon = icon
        self.iconSize = iconSize
        self.buttonSize = size
        self.toggled = toggled
        self.badgeCount = badgeCount
        self.statusDot = statusDot
        self.hasPopupArrow = hasPopupArrow
        self.tooltip = tooltip
        self.action = action
        self.menuContent = nil
    }

    public init(
        _ id: String,
        label: String? = nil,
        labelFont: UnsafeMutablePointer<ImFont>? = nil,
        dimmedLabel: Bool = false,
        icon: ImTextureID,
        iconSize: Float = 32,
        size: ImVec2 = ImVec2(46, 42),
        toggled: Bool = false,
        badgeCount: Int = 0,
        statusDot: PlatinumStatusDot? = nil,
        tooltip: String? = nil,
        @UIBuilder menu: @escaping () -> Void
    ) {
        self.id = id
        self.label = label
        self.labelFont = labelFont
        self.dimmedLabel = dimmedLabel
        self.icon = icon
        self.iconSize = iconSize
        self.buttonSize = size
        self.toggled = toggled
        self.badgeCount = badgeCount
        self.statusDot = statusDot
        self.hasPopupArrow = true
        self.tooltip = tooltip
        self.action = nil
        self.menuContent = menu
    }

    public func render() {
        let pos = ImGui.GetCursorScreenPos()
        let popupId = "##bevel_menu_\(id)"

        let isNativeMultiWindow = NativeWindowManager.shared.isEnabled
            && NativeWindowManager.shared.currentRenderingWindowKey != nil
        let anchor = ImVec2(pos.x, pos.y + buttonSize.y)

        let wasOpenBeforeClick: Bool = {
            guard menuContent != nil else { return false }
            if isNativeMultiWindow {
                return NativeWindowManager.shared.isPopupOpen(id: popupId)
            }
            return Self.standardPopupWasOpen.contains(popupId) || ImGui.IsPopupOpen(popupId, 0)
        }()

        let btnSize = ImVec2(buttonSize.x, buttonSize.y)
        let clicked = ImGui.InvisibleButton(id, btnSize, ImGuiButtonFlags(ImGuiButtonFlags_EnableNav.rawValue))
        let itemID = ImGui.GetItemID()
        let held = ImGui.IsItemActive()
        let hovered = ImGui.IsItemHovered(0)
        let activated = ImGui.IsItemActivated()
        let keyboardOpenMenu = menuContent != nil
            && CImGui_IsNavFocusOnItem(itemID)
            && !wasOpenBeforeClick
            && (ImGui.IsKeyPressed(ImGuiKey_DownArrow, false) || ImGui.IsKeyPressed(ImGuiKey_UpArrow, false))

        if menuContent != nil && !isNativeMultiWindow {
            // In standard ImGui mode, clicking outside a popup dismisses it on mouse-down
            // during NewFrame() before InvisibleButton sees the click. Record that the press
            // began while our popup was open so the matching release does not reopen it.
            if wasOpenBeforeClick && (activated || (hovered && ImGui.IsMouseClicked(0, false))) {
                Self.standardSuppressReopen.insert(popupId)
            }
        }

        if clicked || keyboardOpenMenu {
            if menuContent != nil {
                if isNativeMultiWindow {
                    let dismissedOnMouseDown = NativeWindowManager.shared.consumePopupDismissedOnMouseDown(id: popupId)
                    if dismissedOnMouseDown && !keyboardOpenMenu {
                        // Already dismissed by the mouse-down that began this click; keep closed.
                    } else if NativeWindowManager.shared.isPopupOpen(id: popupId) {
                        NativeWindowManager.shared.dismissAllPopups()
                    } else {
                        NativeWindowManager.shared.openPopup(id: popupId, anchor: anchor)
                    }
                } else {
                    let suppressed = Self.standardSuppressReopen.remove(popupId) != nil
                    if (suppressed || wasOpenBeforeClick) && !keyboardOpenMenu {
                        // Keep closed when clicking the already-open bevel button again.
                    } else {
                        ImGui.OpenPopup(popupId, 0)
                    }
                }
            } else {
                action?()
            }
        } else if menuContent != nil && !held && !ImGui.IsMouseDown(0) {
            if isNativeMultiWindow {
                NativeWindowManager.shared.clearPopupDismissedOnMouseDown(id: popupId)
            } else {
                Self.standardSuppressReopen.remove(popupId)
            }
        }

        let popupOpen: Bool = {
            guard menuContent != nil else { return false }
            if isNativeMultiWindow {
                return NativeWindowManager.shared.isPopupOpen(id: popupId)
            }
            return ImGui.IsPopupOpen(popupId, 0)
        }()
        if menuContent != nil && !isNativeMultiWindow {
            if popupOpen {
                Self.standardPopupWasOpen.insert(popupId)
            } else {
                Self.standardPopupWasOpen.remove(popupId)
            }
        }
        let isPressed = (held && hovered) || popupOpen

        if let dl = ImGui.GetWindowDrawList() {
            let l = Int32(pos.x.rounded())
            let t = Int32(pos.y.rounded())
            let r = Int32((pos.x + buttonSize.x).rounded())
            let b = Int32((pos.y + buttonSize.y).rounded())

            let winActive = PlatinumIsWindowActive()
            let pressedVisual = isPressed && winActive
            let pressShift: Float = pressedVisual ? 1.0 : 0.0
            platinum_draw_bevel_button(dl, l, t, r, b, winActive, pressedVisual, toggled, 0)

            let tint: ImU32 = !winActive ? 0x99FFFFFF : (isPressed ? 0xFFBBBBBB : 0xFFFFFFFF)

            if let label {
                renderCompactLabeled(
                    dl: dl,
                    label: label,
                    posX: pos.x,
                    posY: pos.y,
                    winActive: winActive,
                    pressedVisual: pressedVisual,
                    pressShift: pressShift,
                    tint: tint
                )
            } else {
                renderIconOnly(
                    dl: dl,
                    posX: pos.x,
                    posY: pos.y,
                    left: l,
                    top: t,
                    right: r,
                    bottom: b,
                    winActive: winActive,
                    pressedVisual: pressedVisual,
                    pressShift: pressShift,
                    tint: tint
                )
            }

            // Classic Mac OS 9 Appearance Manager keyboard focus ring when keyboard-focused
            if winActive && CImGui_IsNavFocusOnItem(itemID) {
                PlatinumDrawFocusRing(dl, ImVec2(pos.x, pos.y), ImVec2(pos.x + btnSize.x, pos.y + btnSize.y), true)
            }
        }

        if let tooltip, hovered && !popupOpen {
            if isNativeMultiWindow {
                NativeWindowManager.shared.enqueueTooltip(anchor: ImVec2(pos.x, pos.y + buttonSize.y + 4)) {
                    ImGui.TextUnformatted(tooltip, nil)
                }
            } else if ImGui.BeginTooltip() {
                ImGui.TextUnformatted(tooltip, nil)
                ImGui.EndTooltip()
            }
        }

        if let menuContent {
            if isNativeMultiWindow {
                if popupOpen {
                    NativeWindowManager.shared.updatePopupAnchorIfNeeded(id: popupId, anchor: anchor)
                    NativeWindowManager.shared.enqueueMenuPopup(id: popupId, anchor: anchor, content: menuContent)
                }
            } else {
                ImGui.SetNextWindowPos(ImVec2(anchor.x, anchor.y), 0, ImVec2(0, 0))
                if ImGui.BeginPopup(popupId, 0) {
                    menuContent()
                    ImGui.EndPopup()
                }
            }
        }
    }

    /// Renders a compact Control-Strip labeled bevel button (`[icon] [label] [badge] [▾]`)
    /// with pixel-symmetric horizontal padding (`leftPad == rightPad == compactSidePadding`).
    private func renderCompactLabeled(
        dl: UnsafeMutablePointer<ImDrawList>,
        label: String,
        posX: Float,
        posY: Float,
        winActive: Bool,
        pressedVisual: Bool,
        pressShift: Float,
        tint: ImU32
    ) {
        if let labelFont {
            ImGui.PushFont(labelFont)
        }
        let textSz = ImGui.CalcTextSize(label, nil, false, -1.0)
        let layout = Self.computeCompactLayout(
            labelWidth: textSz.x,
            badgeCount: badgeCount,
            hasPopupArrow: hasPopupArrow,
            iconSize: iconSize
        )
        let contentOriginX = (posX + max(layout.sidePadding, (buttonSize.x - layout.contentWidth) * 0.5)).rounded() + pressShift

        // 1. Crisp 16x16 icon vertically centered inside the bevel
        let ix = (contentOriginX + layout.iconOffsetX).rounded()
        let iy = (posY + (buttonSize.y - iconSize) * 0.5).rounded() + pressShift
        CImGui_DrawListAddImage(dl, icon, ix, iy, ix + iconSize, iy + iconSize, tint)

        // 2. Crisp label optically centered vertically (aligns Charcoal cap-height midline
        //    to the exact vertical center of the 16x16 icon and 7x4 disclosure arrow).
        let textX = (contentOriginX + layout.labelOffsetX).rounded()
        let textY = (posY + (buttonSize.y - textSz.y) * 0.5 - 0.5).rounded() + pressShift
        let textCol: ImU32
        if pressedVisual {
            textCol = 0xFFFFFFFF
        } else if !winActive || dimmedLabel {
            textCol = ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue), 1.0)
        } else {
            textCol = ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1.0)
        }
        let activeFont = ImGui.GetFont()
        let activeFontSize = ImGui.GetFontSize()
        CImGui_DrawListAddText(dl, activeFont, activeFontSize, textX, textY, textCol, label)
        if labelFont != nil {
            ImGui.PopFont()
        }

        // 3. Inline Classic Mac OS 9 3x5 bitmap pixel badge right after the label
        if let badgeOffsetX = layout.badgeOffsetX, badgeCount > 0 {
            let badgeLabel = badgeCount > 99 ? "99+" : "\(badgeCount)"
            let badgeLeft = (contentOriginX + badgeOffsetX).rounded()
            let badgeTop = (posY + (buttonSize.y - 9.0) * 0.5).rounded() + pressShift
            Self.drawClassicPixelBadge(dl: dl, label: badgeLabel, leftEdge: badgeLeft, topEdge: badgeTop, active: winActive)
        }

        // 4. Centered 7x4 CDEF 12 downward disclosure triangle (exact [arrowLeft .. arrowLeft+6])
        if let arrowOffsetX = layout.arrowOffsetX {
            let arrowLeft = Int32((contentOriginX + arrowOffsetX).rounded())
            let arrowTop = Int32((posY + (buttonSize.y - 4.0) * 0.5).rounded()) + Int32(pressShift)
            platinum_draw_popup_arrow(
                dl,
                arrowLeft,
                arrowTop,
                arrowLeft + 6,
                arrowTop + 4,
                3,
                true,
                winActive && (!dimmedLabel || pressedVisual),
                pressedVisual
            )
        }
    }

    /// Renders a classic centered icon-only Platinum bevel button (e.g. 32x32 toolbar button).
    private func renderIconOnly(
        dl: UnsafeMutablePointer<ImDrawList>,
        posX: Float,
        posY: Float,
        left: Int32,
        top: Int32,
        right: Int32,
        bottom: Int32,
        winActive: Bool,
        pressedVisual: Bool,
        pressShift: Float,
        tint: ImU32
    ) {
        let ix = (posX + (buttonSize.x - iconSize) * 0.5).rounded() + pressShift
        let iy = (posY + (buttonSize.y - iconSize) * 0.5).rounded() + pressShift
        CImGui_DrawListAddImage(dl, icon, ix, iy, ix + iconSize, iy + iconSize, tint)

        // Classic AppleShare IP bottom-right downward disclosure arrow (7x4 CDEF 12 triangle)
        if hasPopupArrow {
            let ax = right - 12
            let ay = bottom - 9
            platinum_draw_popup_arrow(dl, ax, ay, ax + 8, ay + 6, 3, true, winActive, pressedVisual)
        }

        // Top-right indicator slot: mutually exclusive — show non-green status LED dot OR red pixel badge count
        if let statusDot {
            Self.drawPixelCircleStatusDot(
                dl: dl,
                x: Float(right) - 4 - 7 + pressShift,
                y: Float(top) + 4 + pressShift,
                status: statusDot,
                active: winActive,
                isDark: UI.isDarkMode
            )
        } else if badgeCount > 0 {
            let badgeLabel = badgeCount > 99 ? "99+" : "\(badgeCount)"
            Self.drawClassicPixelBadge(dl: dl, label: badgeLabel, rightEdge: Float(right) - 3, topEdge: Float(top) + 3, active: winActive)
        }
    }

    private static func col32(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) -> ImU32 {
        (ImU32(a) << 24) | (ImU32(b) << 16) | (ImU32(g) << 8) | ImU32(r)
    }

    /// Draws a crisp 7x7 pixelated-circle Classic Mac LED status jewel (`led-pixelcircle`, zero anti-aliasing).
    private static func drawPixelCircleStatusDot(
        dl: UnsafeMutablePointer<ImDrawList>,
        x: Float,
        y: Float,
        status: PlatinumStatusDot,
        active: Bool,
        isDark: Bool
    ) {
        let alpha: UInt8 = active ? 0xFF : 0xA8
        let outline: ImU32
        let fill: ImU32
        let glint: ImU32
        switch status {
        case .active:
            outline = col32(0x0B, 0x59, 0x22, alpha)
            fill = col32(0x22, 0xD6, 0x5A, alpha)
            glint = col32(0xD4, 0xFF, 0xE0, alpha)
        case .starting:
            outline = col32(0x78, 0x48, 0x00, alpha)
            fill = col32(0xF5, 0xA6, 0x18, alpha)
            glint = col32(0xFF, 0xF2, 0xB8, alpha)
        case .error:
            outline = col32(0x6E, 0x11, 0x11, alpha)
            fill = col32(0xE6, 0x39, 0x39, alpha)
            glint = col32(0xFF, 0xD4, 0xD4, alpha)
        case .inactive:
            let dimAlpha: UInt8 = active ? 0xC8 : 0x88
            if isDark {
                outline = col32(0x10, 0x12, 0x18, dimAlpha)
                fill = col32(0x56, 0x5C, 0x70, dimAlpha)
                glint = col32(0x8C, 0x93, 0xAB, dimAlpha)
            } else {
                outline = col32(0x4A, 0x4E, 0x5C, dimAlpha)
                fill = col32(0xB2, 0xB6, 0xC2, dimAlpha)
                glint = col32(0xFF, 0xFF, 0xFF, dimAlpha)
            }
        }

        // Outer 7x7 stepped 1px ring
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 0, x + 5, y + 1, outline)
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 6, x + 5, y + 7, outline)
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 1, x + 2, y + 2, outline)
        CImGui_DrawListAddRectFilled(dl, x + 5, y + 1, x + 6, y + 2, outline)
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 5, x + 2, y + 6, outline)
        CImGui_DrawListAddRectFilled(dl, x + 5, y + 5, x + 6, y + 6, outline)
        CImGui_DrawListAddRectFilled(dl, x + 0, y + 2, x + 1, y + 5, outline)
        CImGui_DrawListAddRectFilled(dl, x + 6, y + 2, x + 7, y + 5, outline)

        // Inner stepped fill
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 1, x + 5, y + 2, fill)
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 2, x + 6, y + 5, fill)
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 5, x + 5, y + 6, fill)

        // Crisp 1x1 specular highlight glint at (x+2, y+2)
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 2, x + 3, y + 3, glint)
    }

    /// Tiny, sharp-cornered Classic Mac OS 9 pixel-art badge with crisp 3x5 bitmap digits,
    /// positioned by its left edge (for inline use right after a list row label).
    public static func drawClassicPixelBadge(
        dl: UnsafeMutablePointer<ImDrawList>,
        label: String,
        leftEdge: Float,
        topEdge: Float,
        active: Bool
    ) {
        let chars = Array(label)
        let textW = Float(chars.count * 3 + max(0, chars.count - 1))
        let w = max(9.0, textW + 6.0)
        drawClassicPixelBadge(dl: dl, label: label, rightEdge: leftEdge + w, topEdge: topEdge, active: active)
    }

    /// Tiny, sharp-cornered Classic Mac OS 9 pixel-art corner badge with crisp 3x5 bitmap digits.
    public static func drawClassicPixelBadge(
        dl: UnsafeMutablePointer<ImDrawList>,
        label: String,
        rightEdge: Float,
        topEdge: Float,
        active: Bool
    ) {
        let glyphs: [Character: [UInt8]] = [
            "0": [0b111, 0b101, 0b101, 0b101, 0b111],
            "1": [0b010, 0b110, 0b010, 0b010, 0b111],
            "2": [0b111, 0b001, 0b111, 0b100, 0b111],
            "3": [0b111, 0b001, 0b111, 0b001, 0b111],
            "4": [0b101, 0b101, 0b111, 0b001, 0b001],
            "5": [0b111, 0b100, 0b111, 0b001, 0b111],
            "6": [0b111, 0b100, 0b111, 0b101, 0b111],
            "7": [0b111, 0b001, 0b010, 0b010, 0b010],
            "8": [0b111, 0b101, 0b111, 0b101, 0b111],
            "9": [0b111, 0b101, 0b111, 0b001, 0b111],
            "+": [0b000, 0b010, 0b111, 0b010, 0b000],
        ]
        let chars = Array(label)
        let textW = Float(chars.count * 3 + max(0, chars.count - 1))
        let w = max(9.0, textW + 6.0)
        let h: Float = 9.0
        let x2 = rightEdge.rounded()
        let y1 = topEdge.rounded()
        let x1 = x2 - w
        let y2 = y1 + h

        let shadowCol: ImU32 = active ? 0x66000000 : 0x33000000
        let borderCol: ImU32 = active ? 0xFF000000 : 0xFF666666
        let fillCol: ImU32   = active ? 0xFF2222CC : 0xFF888899 // Classic Mac OS red (ABGR)
        let hiCol: ImU32     = active ? 0xFF6666EE : 0xFFAAAABB // 1px top/left highlight
        let loCol: ImU32     = active ? 0xFF111188 : 0xFF666677 // 1px bottom/right shade
        let fgCol: ImU32     = active ? 0xFFFFFFFF : 0xFFEEEEEE

        // 1px hard Classic Mac drop shadow
        dl.pointee.AddRectFilled(ImVec2(x1 + 1, y1 + 1), ImVec2(x2 + 1, y2 + 1), shadowCol, 0, 0)
        // Sharp 1px black outer frame
        dl.pointee.AddRectFilled(ImVec2(x1, y1), ImVec2(x2, y2), borderCol, 0, 0)
        // Interior fill + subtle 1px Platinum bevel
        dl.pointee.AddRectFilled(ImVec2(x1 + 1, y1 + 1), ImVec2(x2 - 1, y2 - 1), fillCol, 0, 0)
        dl.pointee.AddRectFilled(ImVec2(x1 + 1, y1 + 1), ImVec2(x2 - 1, y1 + 2), hiCol, 0, 0)
        dl.pointee.AddRectFilled(ImVec2(x1 + 1, y1 + 1), ImVec2(x1 + 2, y2 - 1), hiCol, 0, 0)
        dl.pointee.AddRectFilled(ImVec2(x1 + 1, y2 - 2), ImVec2(x2 - 1, y2 - 1), loCol, 0, 0)
        dl.pointee.AddRectFilled(ImVec2(x2 - 2, y1 + 1), ImVec2(x2 - 1, y2 - 1), loCol, 0, 0)

        // Crisp 3x5 bitmap digits centered inside the tag
        var cx = (x1 + (w - textW) * 0.5).rounded()
        let cy = (y1 + (h - 5.0) * 0.5).rounded()
        for ch in chars {
            if let rows = glyphs[ch] {
                for ry in 0..<5 {
                    let bits = rows[ry]
                    for rx in 0..<3 where (bits & (1 << (2 - rx))) != 0 {
                        let px = cx + Float(rx)
                        let py = cy + Float(ry)
                        dl.pointee.AddRectFilled(ImVec2(px, py), ImVec2(px + 1, py + 1), fgCol, 0, 0)
                    }
                }
            }
            cx += 4
        }
    }
}
