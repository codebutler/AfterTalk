import Foundation

// MARK: - Window Identity Parsing

/// Parses Dear ImGui window titles (`"Visible Title###stable_id"` or `"Visible##suffix"`)
/// into a human-readable OS title and a stable unique lookup key.
public struct NativeWindowIdentity: Equatable, Sendable {
    /// Visible title text (everything before `###` or `##`).
    public let title: String
    /// Stable identifier key used to match the same OS window across frames even if the title changes.
    public let key: String

    public init(title: String, key: String) {
        self.title = title
        self.key = key
    }

    public static func parse(_ name: String) -> NativeWindowIdentity {
        if let range = name.range(of: "###") {
            let visible = String(name[..<range.lowerBound])
            let stableKey = String(name[range.lowerBound...]) // includes "###"
            return NativeWindowIdentity(title: visible, key: stableKey)
        }
        if let range = name.range(of: "##") {
            let visible = String(name[..<range.lowerBound])
            return NativeWindowIdentity(title: visible, key: name)
        }
        return NativeWindowIdentity(title: name, key: name)
    }
}

// MARK: - Platinum WDEF 64 Hit-Test Region Math

/// Classified hit-test region for a Classic Mac OS 9 Platinum WDEF 64 window.
public enum PlatinumHitTestRegion: Equatable, Sendable {
    case normal
    case titleBar
    case closeBox
    case zoomBox
    case collapseBox
    case growBox
}

/// Custom top draggable strip for borderless (`ImGuiWindowFlags_NoTitleBar`) floating panels
/// such as Finder-style Quick Look.
public struct PlatinumDragStrip: Equatable, Sendable {
    public var height: Float
    public var leftExclude: Float
    public var rightExclude: Float

    public init(height: Float, leftExclude: Float = 0, rightExclude: Float = 0) {
        self.height = height
        self.leftExclude = leftExclude
        self.rightExclude = rightExclude
    }
}

/// Finds the part of a window's frame that is at a point, with the WDEF 64 coordinates of `imgui.cpp` and
/// `platinum_wdef.cpp`.
public enum PlatinumHitTest {
    /// WDEF 64 bottom-right grow box width/height in logical points (`platinum_wdef.cpp`: `s - 22`).
    public static let growBoxSize: Float = 22.0
    /// Base WDEF 64 title bar height in logical points (`PLATINUM_TITLEBAR_HEIGHT`).
    public static let baseTitleBarHeight: Float = 19.0
    /// Base WDEF 64 close/zoom/collapse widget box size in logical points (`PLATINUM_WIDGET_SIZE`).
    public static let baseWidgetSize: Float = 13.0
    /// Horizontal outer frame inset applied to titlebar contents (`imgui.cpp`: `tb_inset = 2.0f`).
    public static let titleBarHorizontalInset: Float = 2.0
    /// Horizontal gap between right-side Zoom and Collapse boxes at 1x scale.
    public static let rightWidgetGap: Float = 3.0
    /// Extra pointer slop around close/zoom/collapse boxes so ImGui receives clicks cleanly without accidental drag.
    public static let widgetHitSlop: Float = 2.0

    public struct Metrics: Equatable, Sendable {
        public var windowWidth: Float
        public var windowHeight: Float
        public var titleBarHeight: Float
        public var hasTitleBar: Bool
        public var hasCloseButton: Bool
        public var hasZoomButton: Bool
        public var hasCollapseButton: Bool
        public var isResizable: Bool
        public var isCollapsed: Bool
        public var isActive: Bool
        public var customDragStrip: PlatinumDragStrip?

        public init(
            windowWidth: Float,
            windowHeight: Float,
            titleBarHeight: Float = PlatinumHitTest.baseTitleBarHeight,
            hasTitleBar: Bool = true,
            hasCloseButton: Bool = false,
            hasZoomButton: Bool = false,
            hasCollapseButton: Bool = true,
            isResizable: Bool = false,
            isCollapsed: Bool = false,
            isActive: Bool = true,
            customDragStrip: PlatinumDragStrip? = nil
        ) {
            self.windowWidth = windowWidth
            self.windowHeight = windowHeight
            self.titleBarHeight = titleBarHeight
            self.hasTitleBar = hasTitleBar
            self.hasCloseButton = hasCloseButton
            self.hasZoomButton = hasZoomButton
            self.hasCollapseButton = hasCollapseButton
            self.isResizable = isResizable
            self.isCollapsed = isCollapsed
            self.isActive = isActive
            self.customDragStrip = customDragStrip
        }
    }

    /// Classifies a window-local point `(x, y)` (top-left origin, logical points) into a Platinum WDEF 64 region.
    public static func classify(x: Float, y: Float, metrics: Metrics) -> PlatinumHitTestRegion {
        guard x >= 0, y >= 0, x <= metrics.windowWidth, y <= metrics.windowHeight else {
            // 3. Borderless floating panel custom drag strip (e.g. Quick Look header)
        if !metrics.hasTitleBar, let strip = metrics.customDragStrip,
           y < strip.height,
           x >= strip.leftExclude,
           x <= metrics.windowWidth - strip.rightExclude {
            return .titleBar
        }

        return .normal
        }

        // 1. Bottom-right grow box (only on expanded resizable windows)
        if metrics.isResizable && !metrics.isCollapsed {
            let growMinX = metrics.windowWidth - growBoxSize
            let growMinY = metrics.windowHeight - growBoxSize
            if x >= growMinX && y >= growMinY {
                return .growBox
            }
        }

        // 2. Title bar (excluding close, zoom, and collapse/windowshade boxes when active)
        if metrics.hasTitleBar && y < metrics.titleBarHeight {
            let tbHeight = max(baseTitleBarHeight, metrics.titleBarHeight)
            let tbScale = tbHeight / baseTitleBarHeight
            let buttonSz = max(baseWidgetSize, (baseWidgetSize * tbScale).rounded())
            let vTop = (4.0 * tbScale).rounded()
            let boxMinY = vTop - widgetHitSlop
            let boxMaxY = vTop + buttonSz + widgetHitSlop

            if metrics.isActive && y >= boxMinY && y <= boxMaxY {
                let tbMinX = titleBarHorizontalInset
                let tbMaxX = metrics.windowWidth - titleBarHorizontalInset

                if metrics.hasCloseButton {
                    let closeLeft = tbMinX + (4.0 * tbScale).rounded()
                    if x >= closeLeft - widgetHitSlop && x <= closeLeft + buttonSz + widgetHitSlop {
                        return .closeBox
                    }
                }

                let collapseLeft = tbMaxX - (18.0 * tbScale).rounded()
                let gap = (rightWidgetGap * tbScale).rounded()
                let innerGapSlop = min(widgetHitSlop, max(0.0, (gap - 1.0) * 0.5))

                if metrics.hasCollapseButton {
                    let leftSlop = metrics.hasZoomButton ? innerGapSlop : widgetHitSlop
                    if x >= collapseLeft - leftSlop && x <= collapseLeft + buttonSz + widgetHitSlop {
                        return .collapseBox
                    }
                }

                if metrics.hasZoomButton {
                    let zoomLeft = metrics.hasCollapseButton
                        ? (collapseLeft - buttonSz - gap)
                        : collapseLeft
                    let rightSlop = metrics.hasCollapseButton ? innerGapSlop : widgetHitSlop
                    if x >= zoomLeft - widgetHitSlop && x <= zoomLeft + buttonSz + rightSlop {
                        return .zoomBox
                    }
                }
            }
            return .titleBar
        }

        // 3. Borderless floating panel custom drag strip (e.g. Quick Look header)
        if !metrics.hasTitleBar, let strip = metrics.customDragStrip,
           y < strip.height,
           x >= strip.leftExclude,
           x <= metrics.windowWidth - strip.rightExclude {
            return .titleBar
        }

        return .normal
    }
}

// MARK: - Window Size Constraints (Tiling WM Auto-Float + Resizable Bounds)

/// OS window size constraints applied to `NSWindow` / `SDL_Window`.
///
/// Fixed-size (`NoResize` / `AlwaysAutoResize`) and collapsed windows set `resizable = false`
/// AND `minWidth == maxWidth`, `minHeight == maxHeight` so Linux tiling window managers
/// (Hyprland/Omarchy, Sway, i3, Niri) automatically float them with zero user config.
public struct WindowSizeConstraints: Equatable, Sendable {
    public let resizable: Bool
    public let minWidth: Int32
    public let minHeight: Int32
    public let maxWidth: Int32
    public let maxHeight: Int32

    public static let defaultResizableMinWidth: Float = 280.0
    public static let defaultResizableMinHeight: Float = 200.0

    public init(resizable: Bool, minWidth: Int32, minHeight: Int32, maxWidth: Int32, maxHeight: Int32) {
        self.resizable = resizable
        self.minWidth = minWidth
        self.minHeight = minHeight
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
    }

    public static func compute(
        isResizable: Bool,
        currentWidth: Float,
        currentHeight: Float,
        requestedMin: (width: Float, height: Float)? = nil,
        requestedMax: (width: Float, height: Float)? = nil,
        isCollapsed: Bool = false,
        collapsedHeight: Float = WindowShadeGeometry.defaultCollapsedHeight
    ) -> WindowSizeConstraints {
        let clampedW = max(1, Int32(currentWidth.rounded()))
        let clampedH = max(1, Int32((isCollapsed ? collapsedHeight : currentHeight).rounded()))

        if !isResizable || isCollapsed {
            // Fixed-size or collapsed WindowShade: min == max so tiling WMs auto-float cleanly.
            return WindowSizeConstraints(
                resizable: false,
                minWidth: clampedW,
                minHeight: clampedH,
                maxWidth: clampedW,
                maxHeight: clampedH
            )
        }

        let minW = max(120, Int32((requestedMin?.width ?? defaultResizableMinWidth).rounded()))
        let minH = max(80, Int32((requestedMin?.height ?? defaultResizableMinHeight).rounded()))

        let maxW: Int32
        if let reqMaxW = requestedMax?.width, reqMaxW.isFinite, reqMaxW > 0, reqMaxW < 100_000 {
            maxW = max(minW, Int32(reqMaxW.rounded()))
        } else {
            maxW = 0 // unconstrained in SDL3
        }

        let maxH: Int32
        if let reqMaxH = requestedMax?.height, reqMaxH.isFinite, reqMaxH > 0, reqMaxH < 100_000 {
            maxH = max(minH, Int32(reqMaxH.rounded()))
        } else {
            maxH = 0 // unconstrained in SDL3
        }

        return WindowSizeConstraints(
            resizable: true,
            minWidth: minW,
            minHeight: minH,
            maxWidth: maxW,
            maxHeight: maxH
        )
    }
}

// MARK: - WindowShade Collapse Geometry

/// Computes OS window frame adjustments when toggling Classic Mac OS 9 WindowShade collapse.
public struct WindowShadeGeometry: Equatable, Sendable {
    public let originY: Float
    public let height: Float

    /// Platinum collapsed WindowShade bar height (19pt titlebar + 3pt bottom bevel/border = 22pt).
    public static let defaultCollapsedHeight: Float = 22.0

    public init(originY: Float, height: Float) {
        self.originY = originY
        self.height = height
    }

    /// Computes the target `(originY, height)` when transitioning between expanded and collapsed states.
    /// - Parameter yGrowsUp: `true` for AppKit (`NSWindow` bottom-left origin) to keep the top edge anchored;
    ///   `false` for SDL3/Wayland/X11 (top-left origin) where `originY` stays fixed.
    public static func transition(
        currentOriginY: Float,
        currentHeight: Float,
        expandedHeight: Float,
        collapsedHeight: Float = defaultCollapsedHeight,
        collapsing: Bool,
        yGrowsUp: Bool
    ) -> WindowShadeGeometry {
        let safeCollapsed = max(16.0, collapsedHeight.rounded())
        let targetHeight = collapsing ? safeCollapsed : max(safeCollapsed, expandedHeight.rounded())
        if yGrowsUp {
            // Keep top edge (originY + height) fixed in AppKit screen coordinates.
            let topEdge = currentOriginY + currentHeight
            return WindowShadeGeometry(originY: topEdge - targetHeight, height: targetHeight)
        } else {
            return WindowShadeGeometry(originY: currentOriginY, height: targetHeight)
        }
    }
}

// MARK: - Child Popup Placement

/// Computes onscreen placement for overflowing child popup windows (Toolbar menus, Combos, context menus).
public struct NativePopupPlacement: Equatable, Sendable {
    public let x: Float
    public let y: Float

    public init(x: Float, y: Float) {
        self.x = x
        self.y = y
    }

    /// Computes a clamped top-left screen position for a popup anchored at `relativeAnchor`
    /// inside a parent window at `parentOrigin`, staying within `screenBounds`.
    public static func computeScreenPosition(
        parentOriginX: Float,
        parentOriginY: Float,
        relativeAnchorX: Float,
        relativeAnchorY: Float,
        popupWidth: Float,
        popupHeight: Float,
        screenMinX: Float,
        screenMinY: Float,
        screenMaxX: Float,
        screenMaxY: Float
    ) -> NativePopupPlacement {
        var x = parentOriginX + relativeAnchorX
        var y = parentOriginY + relativeAnchorY

        if x + popupWidth > screenMaxX {
            x = max(screenMinX, screenMaxX - popupWidth)
        }
        if x < screenMinX {
            x = screenMinX
        }
        if y + popupHeight > screenMaxY {
            y = max(screenMinY, screenMaxY - popupHeight)
        }
        if y < screenMinY {
            y = screenMinY
        }
        return NativePopupPlacement(x: x.rounded(), y: y.rounded())
    }
}
