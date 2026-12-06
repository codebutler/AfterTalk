// PlatinumUI.swift
// AfterTalk
//
// Mac OS 9 Platinum appearance - Complete UI components
// Colors, fonts, buttons, text fields, toggles, and window chrome

import SwiftUI
import AppKit

// MARK: - Colors

enum PlatinumColors {
    // Window background
    static let windowBackground = Color(white: 0.867)  // #DDDDDD

    // Title bar gradient (NOT pinstripes - that's Aqua)
    static let titleBarTop = Color(white: 0.85)        // #D9D9D9
    static let titleBarMiddle = Color(white: 0.70)     // #B3B3B3
    static let titleBarBottom = Color(white: 0.80)     // #CCCCCC

    // Control colors
    static let buttonFace = Color(white: 0.85)         // #D9D9D9
    static let controlBackground = Color.white

    // 3D bevel colors
    static let highlight = Color.white                  // #FFFFFF - top-left highlight
    static let shadow = Color(white: 0.5)              // #808080 - bottom-right shadow
    static let darkShadow = Color(white: 0.333)        // #555555 - outer shadow

    // Text colors
    static let text = Color.black
    static let inactiveText = Color(white: 0.533)      // #888888
    static let disabledText = Color(white: 0.6)

    // Selection
    static let selection = Color(red: 0.2, green: 0.4, blue: 0.8)  // #3366CC

    // Border colors
    static let border = Color.black
    static let innerBorder = Color(white: 0.4)

    // List colors
    static let listBackground = Color.white
    static let listAlternate = Color(white: 0.95)
    static let listSelection = Color(red: 0.2, green: 0.4, blue: 0.8)

    // Inactive window
    static let inactiveTitleBarTop = Color(white: 0.88)
    static let inactiveTitleBarMiddle = Color(white: 0.82)
    static let inactiveTitleBarBottom = Color(white: 0.85)
}

// MARK: - Fonts

enum PlatinumFonts {
    // Geneva is the authentic classic Mac system font
    // Mac OS 9 used 9pt for most UI elements, 10pt for some, 12pt for titles
    // Using slightly larger sizes for Retina displays

    /// Main UI font (labels, list items) - 11pt Geneva
    static let system = Font.custom("Geneva", size: 11, relativeTo: .body)

    /// Bold variant for emphasis
    static let systemBold = Font.custom("Geneva", size: 11, relativeTo: .body).bold()

    /// Smaller text (secondary info, status) - 9pt Geneva
    static let small = Font.custom("Geneva", size: 9, relativeTo: .caption)

    /// Window titles - 11pt Geneva Bold
    static let windowTitle = Font.custom("Geneva", size: 11, relativeTo: .body).bold()

    /// Large titles - 12pt Geneva Bold
    static let title = Font.custom("Geneva", size: 12, relativeTo: .headline).bold()

    /// Monospace font for code/paths - Monaco is the classic Mac monospace
    static let monospace = Font.custom("Monaco", size: 10, relativeTo: .body)
}

// MARK: - Metrics

enum PlatinumMetrics {
    // Window chrome
    static let titleBarHeight: CGFloat = 20
    static let windowBorderWidth: CGFloat = 1
    static let windowCornerRadius: CGFloat = 0  // No rounded corners in Platinum

    // Control boxes
    static let closeBoxSize: CGFloat = 11
    static let zoomBoxSize: CGFloat = 11
    static let boxInset: CGFloat = 5

    // Buttons
    static let buttonHeight: CGFloat = 20
    static let buttonPadding: CGFloat = 12
    static let buttonBorderWidth: CGFloat = 1

    // Text fields
    static let textFieldHeight: CGFloat = 20
    static let textFieldBorderWidth: CGFloat = 2

    // Checkboxes
    static let checkboxSize: CGFloat = 12

    // General spacing
    static let standardPadding: CGFloat = 10
    static let controlSpacing: CGFloat = 8
}

// MARK: - Platinum Window Wrapper

/// Wraps content in a Mac OS 9 Platinum-style window with custom title bar and optional toolbar
struct PlatinumWindow<Content: View, Toolbar: View>: View {
    let title: String
    let content: Content
    let toolbar: Toolbar?
    // Default to active - borderless windows have focus detection issues
    @State private var isWindowActive = true
    @State private var windowRef: NSWindow?

    init(title: String, @ViewBuilder content: () -> Content) where Toolbar == EmptyView {
        self.title = title
        self.content = content()
        self.toolbar = nil
    }

    init(title: String, @ViewBuilder toolbar: () -> Toolbar, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
        self.toolbar = toolbar()
    }

    var body: some View {
        VStack(spacing: 0) {
            // Custom title bar
            PlatinumTitleBar(title: title, isActive: isWindowActive)

            // Groove below title bar (dark line then light line)
            PlatinumGroove()

            // Optional toolbar
            if let toolbar = toolbar {
                PlatinumToolbarContainer {
                    toolbar
                }
                PlatinumGroove()  // Groove below toolbar too
            }

            // Content area (individual elements handle their own inset borders)
            content
                .background(PlatinumColors.windowBackground)
        }
        // Classic Mac OS 3D window frame (2px bevel: black + highlight/shadow)
        .padding(2)
        .background(
            PlatinumWindowFrame(isActive: isWindowActive)
        )
        .background(WindowAccessor { window in
            windowRef = window
            configureWindow(window)
        })
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            isWindowActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            isWindowActive = false
        }
    }

    private func configureWindow(_ window: NSWindow) {
        // Remove the title bar entirely - we provide our own
        // Keep resizable, closable, miniaturizable for standard window behaviors
        window.styleMask = [.borderless, .resizable, .closable, .miniaturizable]

        // Set the window background
        window.backgroundColor = NSColor(PlatinumColors.windowBackground)

        // Disable global background dragging - only title bar should drag
        window.isMovableByWindowBackground = false
    }
}

// MARK: - Platinum Window Frame

/// Classic Mac OS 3D beveled window frame - simple bevel like the real thing
struct PlatinumWindowFrame: View {
    let isActive: Bool

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)

            // Colors for active vs inactive
            let black = Color.black
            let white = isActive ? Color.white : Color(white: 0.95)
            let lightGray = Color(white: 0.87)  // Background fill
            let darkGray = isActive ? Color(white: 0.53) : Color(white: 0.70)

            // Fill background
            context.fill(Path(rect), with: .color(lightGray))

            // Outer black border
            context.stroke(Path(rect.insetBy(dx: 0.5, dy: 0.5)), with: .color(black), lineWidth: 1)

            // White highlight on top/left (inside black border)
            var highlight = Path()
            highlight.move(to: CGPoint(x: 1, y: size.height - 1))
            highlight.addLine(to: CGPoint(x: 1, y: 1))
            highlight.addLine(to: CGPoint(x: size.width - 1, y: 1))
            context.stroke(highlight, with: .color(white), lineWidth: 1)

            // Dark shadow on bottom/right (inside black border)
            var shadow = Path()
            shadow.move(to: CGPoint(x: 1, y: size.height - 1))
            shadow.addLine(to: CGPoint(x: size.width - 1, y: size.height - 1))
            shadow.addLine(to: CGPoint(x: size.width - 1, y: 1))
            context.stroke(shadow, with: .color(darkGray), lineWidth: 1)
        }
    }
}

// MARK: - Platinum Toolbar

/// Container for toolbar content with proper Platinum styling
struct PlatinumToolbarContainer<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) {
            content
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(PlatinumColors.windowBackground)
        .overlay(
            // Bottom border (3D groove)
            VStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(PlatinumColors.shadow)
                    .frame(height: 1)
                Rectangle()
                    .fill(PlatinumColors.highlight)
                    .frame(height: 1)
            }
        )
    }
}

/// A toolbar button with icon and optional label
struct PlatinumToolbarButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 16))
                Text(title)
                    .font(PlatinumFonts.small)
            }
            .frame(minWidth: 50)
        }
        .buttonStyle(PlatinumToolbarButtonStyle())
    }
}

/// Style for toolbar buttons - smaller, icon-focused
struct PlatinumToolbarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(PlatinumColors.text)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Group {
                    if configuration.isPressed {
                        PlatinumInsetButtonBackground()
                    } else {
                        PlatinumRaisedButtonBackground()
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Window Accessor

/// Gets one-shot access to the NSWindow when attached (avoids re-running on every SwiftUI layout pass)
struct WindowAccessor: NSViewRepresentable {
    let callback: (NSWindow) -> Void

    final class ObserverView: NSView {
        var callback: ((NSWindow) -> Void)?
        private weak var configuredWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window = self.window, window !== configuredWindow {
                configuredWindow = window
                callback?(window)
            }
        }
    }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.callback = callback
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.callback = callback
    }
}

// MARK: - Title Bar

struct PlatinumTitleBar: View {
    let title: String
    let isActive: Bool

    var body: some View {
        ZStack {
            // Pinstripe background (authentic Platinum)
            // Force active appearance for now - focus detection has issues
            PlatinumPinstripes(isActive: true)

            HStack(spacing: 0) {
                // Close box on the left
                PlatinumCloseBox(isActive: true)
                    .padding(.leading, 7)

                Spacer()

                // Centered title
                Text(title)
                    .font(PlatinumFonts.windowTitle)
                    .foregroundColor(PlatinumColors.text)

                Spacer()

                // Zoom box on the right
                PlatinumZoomBox(isActive: true)
                    .padding(.trailing, 7)
            }
        }
        .frame(height: 20)
        .contentShape(Rectangle())
        .windowDraggable()
    }
}

// MARK: - Groove (Divider Line)

/// Classic Mac OS groove - a dark line followed by a light line
struct PlatinumGroove: View {
    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color(white: 0.5))
                .frame(height: 1)
            Rectangle()
                .fill(Color.white)
                .frame(height: 1)
        }
    }
}

// MARK: - Content Inset Border

/// Inset border for content areas - creates sunken appearance
struct PlatinumContentInset: View {
    var body: some View {
        Canvas { context, size in
                // Top edge - dark (shadow)
                var topEdge = Path()
                topEdge.move(to: CGPoint(x: 0, y: 0.5))
                topEdge.addLine(to: CGPoint(x: size.width, y: 0.5))
                context.stroke(topEdge, with: .color(Color(white: 0.5)), lineWidth: 1)

                // Left edge - dark (shadow)
                var leftEdge = Path()
                leftEdge.move(to: CGPoint(x: 0.5, y: 0))
                leftEdge.addLine(to: CGPoint(x: 0.5, y: size.height))
                context.stroke(leftEdge, with: .color(Color(white: 0.5)), lineWidth: 1)

                // Bottom edge - light (highlight)
                var bottomEdge = Path()
                bottomEdge.move(to: CGPoint(x: 0, y: size.height - 0.5))
                bottomEdge.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
                context.stroke(bottomEdge, with: .color(Color.white), lineWidth: 1)

            // Right edge - light (highlight)
            var rightEdge = Path()
            rightEdge.move(to: CGPoint(x: size.width - 0.5, y: 0))
            rightEdge.addLine(to: CGPoint(x: size.width - 0.5, y: size.height))
            context.stroke(rightEdge, with: .color(Color.white), lineWidth: 1)
        }
    }
}

// MARK: - Pinstripes Background

struct PlatinumPinstripes: View {
    let isActive: Bool

    var body: some View {
        Canvas { context, size in
            // Draw alternating horizontal stripes
            let light = Color(nsColor: NSColor(white: 0.85, alpha: 1.0))
            let dark = Color(nsColor: NSColor(white: 0.65, alpha: 1.0))

            for y in stride(from: 0, to: size.height, by: 1) {
                let color = Int(y) % 2 == 0 ? light : dark
                let rect = CGRect(x: 0, y: y, width: size.width, height: 1)
                context.fill(Path(rect), with: .color(color))
            }
        }
    }
}

// MARK: - Close Box

struct PlatinumCloseBox: View {
    let isActive: Bool
    @State private var isPressed = false
    @State private var isHovered = false

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)

            // Background fill
            let fill = isPressed ? Color(nsColor: .init(white: 0.65, alpha: 1))
                                 : Color(nsColor: .init(white: 0.82, alpha: 1))
            context.fill(Path(CGRect(x: 0, y: 0, width: s, height: s)), with: .color(fill))

            // Black border
            context.stroke(Path(CGRect(x: 0.5, y: 0.5, width: s-1, height: s-1)),
                          with: .color(.black), lineWidth: 1)

            if !isPressed {
                // White highlight on top
                context.fill(Path(CGRect(x: 1, y: 1, width: s-2, height: 1)), with: .color(.white))
                // White highlight on left
                context.fill(Path(CGRect(x: 1, y: 1, width: 1, height: s-2)), with: .color(.white))
                // Dark shadow on bottom
                context.fill(Path(CGRect(x: 1, y: s-2, width: s-2, height: 1)),
                            with: .color(Color(nsColor: .init(white: 0.45, alpha: 1))))
                // Dark shadow on right
                context.fill(Path(CGRect(x: s-2, y: 1, width: 1, height: s-2)),
                            with: .color(Color(nsColor: .init(white: 0.45, alpha: 1))))
            }
        }
        .frame(width: 13, height: 13)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed = true }
                .onEnded { _ in
                    isPressed = false
                    if isHovered { NSApp.keyWindow?.close() }
                }
        )
    }
}

// MARK: - Zoom Box

struct PlatinumZoomBox: View {
    let isActive: Bool
    @State private var isPressed = false
    @State private var isHovered = false

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let fill = isPressed ? Color(nsColor: .init(white: 0.65, alpha: 1))
                                 : Color(nsColor: .init(white: 0.82, alpha: 1))

            // Background fill
            context.fill(Path(CGRect(x: 0, y: 0, width: s, height: s)), with: .color(fill))

            // Black border
            context.stroke(Path(CGRect(x: 0.5, y: 0.5, width: s-1, height: s-1)),
                          with: .color(.black), lineWidth: 1)

            if !isPressed {
                // White highlight on top
                context.fill(Path(CGRect(x: 1, y: 1, width: s-2, height: 1)), with: .color(.white))
                // White highlight on left
                context.fill(Path(CGRect(x: 1, y: 1, width: 1, height: s-2)), with: .color(.white))
                // Dark shadow on bottom
                context.fill(Path(CGRect(x: 1, y: s-2, width: s-2, height: 1)),
                            with: .color(Color(nsColor: .init(white: 0.45, alpha: 1))))
                // Dark shadow on right
                context.fill(Path(CGRect(x: s-2, y: 1, width: 1, height: s-2)),
                            with: .color(Color(nsColor: .init(white: 0.45, alpha: 1))))
            }

            // Zoom icon: two overlapping squares
            // Back square
            context.stroke(Path(CGRect(x: 3, y: 3, width: 5, height: 5)), with: .color(.black), lineWidth: 1)
            // Front square (filled to cover)
            context.fill(Path(CGRect(x: 5, y: 5, width: 5, height: 5)), with: .color(fill))
            context.stroke(Path(CGRect(x: 5, y: 5, width: 5, height: 5)), with: .color(.black), lineWidth: 1)
        }
        .frame(width: 13, height: 13)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed = true }
                .onEnded { _ in
                    isPressed = false
                    if isHovered { NSApp.keyWindow?.zoom(nil) }
                }
        )
    }
}

// MARK: - 3D Box Helpers

/// Raised 3D box (for normal button state)
struct PlatinumRaisedBox: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(PlatinumColors.buttonFace)

            VStack(spacing: 0) {
                Rectangle()
                    .fill(PlatinumColors.highlight)
                    .frame(height: 1)
                Spacer()
            }
            HStack(spacing: 0) {
                Rectangle()
                    .fill(PlatinumColors.highlight)
                    .frame(width: 1)
                Spacer()
            }

            VStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(PlatinumColors.shadow)
                    .frame(height: 1)
            }
            HStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(PlatinumColors.shadow)
                    .frame(width: 1)
            }
        }
    }
}

/// Inset 3D box (for pressed button state)
struct PlatinumInsetBox: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(PlatinumColors.shadow.opacity(0.3))

            VStack(spacing: 0) {
                Rectangle()
                    .fill(PlatinumColors.shadow)
                    .frame(height: 1)
                Spacer()
            }
            HStack(spacing: 0) {
                Rectangle()
                    .fill(PlatinumColors.shadow)
                    .frame(width: 1)
                Spacer()
            }

            VStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(PlatinumColors.highlight)
                    .frame(height: 1)
            }
            HStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(PlatinumColors.highlight)
                    .frame(width: 1)
            }
        }
    }
}

// MARK: - Window Drag Modifier

/// A view modifier that enables window dragging via gesture
struct WindowDraggable: ViewModifier {
    // Store initial positions when drag starts, reset when drag ends
    @GestureState private var dragState: DragState = .inactive

    enum DragState {
        case inactive
        case dragging(initialWindowOrigin: CGPoint, initialMouseLocation: CGPoint)
    }

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($dragState) { value, state, _ in
                        guard let window = NSApp.keyWindow else { return }

                        switch state {
                        case .inactive:
                            // Drag just started - capture initial positions
                            state = .dragging(
                                initialWindowOrigin: window.frame.origin,
                                initialMouseLocation: NSEvent.mouseLocation
                            )
                        case .dragging(let initialWindowOrigin, let initialMouseLocation):
                            // Calculate delta from initial mouse position
                            let currentMouse = NSEvent.mouseLocation
                            let deltaX = currentMouse.x - initialMouseLocation.x
                            let deltaY = currentMouse.y - initialMouseLocation.y

                            let newOrigin = CGPoint(
                                x: initialWindowOrigin.x + deltaX,
                                y: initialWindowOrigin.y + deltaY
                            )
                            window.setFrameOrigin(newOrigin)
                        }
                    }
            )
    }
}

extension View {
    func windowDraggable() -> some View {
        modifier(WindowDraggable())
    }
}

// MARK: - Platinum Button Style

struct PlatinumButtonStyle: ButtonStyle {
    var isDefault: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        PlatinumButtonContent(
            configuration: configuration,
            isDefault: isDefault
        )
    }
}

private struct PlatinumButtonContent: View {
    let configuration: ButtonStyle.Configuration
    let isDefault: Bool

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(PlatinumFonts.system)
            .foregroundColor(isEnabled ? PlatinumColors.text : PlatinumColors.disabledText)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .frame(minHeight: 18)
            .background(
                PlatinumButtonBackground(isPressed: configuration.isPressed, isDefault: isDefault)
            )
    }
}

/// Mac OS 9 style button background with proper 3D bevel
struct PlatinumButtonBackground: View {
    let isPressed: Bool
    var isDefault: Bool = false

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let r: CGFloat = 3  // corner radius

            // Colors
            let fillColor = isPressed ? Color(white: 0.75) : Color(white: 0.87)
            let highlightColor = isPressed ? Color(white: 0.5) : Color.white
            let shadowColor = isPressed ? Color.white : Color(white: 0.5)

            // Create rounded rect path
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            let path = Path(roundedRect: rect, cornerRadius: r)

            // Fill
            context.fill(path, with: .color(fillColor))

            // Black border
            context.stroke(path, with: .color(.black), lineWidth: 1)

            // Inner highlight - top (inside border)
            var topHL = Path()
            topHL.move(to: CGPoint(x: r + 1, y: 1))
            topHL.addLine(to: CGPoint(x: w - r - 1, y: 1))
            context.stroke(topHL, with: .color(highlightColor), lineWidth: 1)

            // Inner highlight - left
            var leftHL = Path()
            leftHL.move(to: CGPoint(x: 1, y: r + 1))
            leftHL.addLine(to: CGPoint(x: 1, y: h - r - 1))
            context.stroke(leftHL, with: .color(highlightColor), lineWidth: 1)

            // Inner shadow - bottom
            var bottomSH = Path()
            bottomSH.move(to: CGPoint(x: r + 1, y: h - 2))
            bottomSH.addLine(to: CGPoint(x: w - r - 1, y: h - 2))
            context.stroke(bottomSH, with: .color(shadowColor), lineWidth: 1)

            // Inner shadow - right
            var rightSH = Path()
            rightSH.move(to: CGPoint(x: w - 2, y: r + 1))
            rightSH.addLine(to: CGPoint(x: w - 2, y: h - r - 1))
            context.stroke(rightSH, with: .color(shadowColor), lineWidth: 1)

            // Default button: outer ring
            if isDefault && !isPressed {
                let ringRect = rect.insetBy(dx: -3, dy: -3)
                let ringPath = Path(roundedRect: ringRect, cornerRadius: r + 3)
                context.stroke(ringPath, with: .color(.black), lineWidth: 2)
            }
        }
        .padding(isDefault ? 3 : 0)
    }
}

// Keep old names for compatibility
struct PlatinumRaisedButtonBackground: View {
    var body: some View {
        PlatinumButtonBackground(isPressed: false)
    }
}

struct PlatinumInsetButtonBackground: View {
    var body: some View {
        PlatinumButtonBackground(isPressed: true)
    }
}

extension ButtonStyle where Self == PlatinumButtonStyle {
    static var platinum: PlatinumButtonStyle {
        PlatinumButtonStyle()
    }

    static var platinumDefault: PlatinumButtonStyle {
        PlatinumButtonStyle(isDefault: true)
    }
}

// MARK: - Platinum Text Field Style

struct PlatinumTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .font(PlatinumFonts.system)
            .textFieldStyle(.plain)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .frame(minHeight: PlatinumMetrics.textFieldHeight)
            .background(PlatinumTextFieldBackground())
    }
}

struct PlatinumTextFieldBackground: View {
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Rectangle()
                    .fill(Color.white)

                Rectangle()
                    .stroke(PlatinumColors.darkShadow, lineWidth: 1)

                Path { path in
                    path.move(to: CGPoint(x: 1, y: 1))
                    path.addLine(to: CGPoint(x: geometry.size.width - 1, y: 1))
                    path.move(to: CGPoint(x: 1, y: 1))
                    path.addLine(to: CGPoint(x: 1, y: geometry.size.height - 1))
                }
                .stroke(PlatinumColors.shadow, lineWidth: 1)

                Path { path in
                    path.move(to: CGPoint(x: 2, y: geometry.size.height - 1))
                    path.addLine(to: CGPoint(x: geometry.size.width - 1, y: geometry.size.height - 1))
                    path.move(to: CGPoint(x: geometry.size.width - 1, y: 2))
                    path.addLine(to: CGPoint(x: geometry.size.width - 1, y: geometry.size.height - 1))
                }
                .stroke(PlatinumColors.highlight, lineWidth: 1)
            }
        }
    }
}

struct PlatinumSecureField: View {
    let title: String
    @Binding var text: String

    var body: some View {
        SecureField(title, text: $text)
            .font(PlatinumFonts.system)
            .textFieldStyle(.plain)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .frame(minHeight: PlatinumMetrics.textFieldHeight)
            .background(PlatinumTextFieldBackground())
    }
}

extension TextFieldStyle where Self == PlatinumTextFieldStyle {
    static var platinum: PlatinumTextFieldStyle {
        PlatinumTextFieldStyle()
    }
}

// MARK: - Platinum Toggle Style (Checkbox)

struct PlatinumToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            PlatinumCheckbox(isOn: configuration.isOn)
                .onTapGesture {
                    configuration.isOn.toggle()
                }

            configuration.label
                .font(PlatinumFonts.system)
                .foregroundColor(PlatinumColors.text)
        }
    }
}

struct PlatinumCheckbox: View {
    let isOn: Bool

    var body: some View {
        ZStack {
            PlatinumCheckboxBackground()
                .frame(width: PlatinumMetrics.checkboxSize, height: PlatinumMetrics.checkboxSize)

            if isOn {
                PlatinumCheckMark()
                    .frame(width: PlatinumMetrics.checkboxSize - 4, height: PlatinumMetrics.checkboxSize - 4)
            }
        }
    }
}

struct PlatinumCheckboxBackground: View {
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Rectangle()
                    .fill(Color.white)

                Rectangle()
                    .stroke(Color.black, lineWidth: 1)

                Path { path in
                    path.move(to: CGPoint(x: 1, y: 1))
                    path.addLine(to: CGPoint(x: geometry.size.width - 1, y: 1))
                    path.move(to: CGPoint(x: 1, y: 1))
                    path.addLine(to: CGPoint(x: 1, y: geometry.size.height - 1))
                }
                .stroke(PlatinumColors.shadow, lineWidth: 1)

                Path { path in
                    path.move(to: CGPoint(x: 2, y: geometry.size.height - 1))
                    path.addLine(to: CGPoint(x: geometry.size.width - 1, y: geometry.size.height - 1))
                    path.move(to: CGPoint(x: geometry.size.width - 1, y: 2))
                    path.addLine(to: CGPoint(x: geometry.size.width - 1, y: geometry.size.height - 1))
                }
                .stroke(PlatinumColors.highlight, lineWidth: 1)
            }
        }
    }
}

/// Classic Mac OS used an X mark rather than a checkmark
struct PlatinumCheckMark: View {
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                let inset: CGFloat = 1
                let width = geometry.size.width
                let height = geometry.size.height

                path.move(to: CGPoint(x: inset, y: inset))
                path.addLine(to: CGPoint(x: width - inset, y: height - inset))

                path.move(to: CGPoint(x: width - inset, y: inset))
                path.addLine(to: CGPoint(x: inset, y: height - inset))
            }
            .stroke(Color.black, lineWidth: 1.5)
        }
    }
}

struct PlatinumRadioButtonStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            PlatinumRadioButton(isOn: configuration.isOn)
                .onTapGesture {
                    configuration.isOn.toggle()
                }

            configuration.label
                .font(PlatinumFonts.system)
                .foregroundColor(PlatinumColors.text)
        }
    }
}

struct PlatinumRadioButton: View {
    let isOn: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.white)
                .frame(width: PlatinumMetrics.checkboxSize, height: PlatinumMetrics.checkboxSize)
                .overlay(
                    Circle()
                        .stroke(Color.black, lineWidth: 1)
                )
                .overlay(
                    Circle()
                        .trim(from: 0.125, to: 0.625)
                        .stroke(PlatinumColors.shadow, lineWidth: 1)
                        .padding(1)
                )
                .overlay(
                    Circle()
                        .trim(from: 0.625, to: 1.125)
                        .stroke(PlatinumColors.highlight, lineWidth: 1)
                        .padding(1)
                )

            if isOn {
                Circle()
                    .fill(Color.black)
                    .frame(width: 6, height: 6)
            }
        }
    }
}

extension ToggleStyle where Self == PlatinumToggleStyle {
    static var platinum: PlatinumToggleStyle {
        PlatinumToggleStyle()
    }
}

extension ToggleStyle where Self == PlatinumRadioButtonStyle {
    static var platinumRadio: PlatinumRadioButtonStyle {
        PlatinumRadioButtonStyle()
    }
}

// MARK: - View Extension

extension View {
    /// Wraps the view in a Platinum-style window
    func platinumWindow(title: String) -> some View {
        PlatinumWindow(title: title) {
            self
        }
    }

    /// Wraps the view in a Platinum-style window with a toolbar
    func platinumWindow<Toolbar: View>(title: String, @ViewBuilder toolbar: () -> Toolbar) -> some View {
        PlatinumWindow(title: title, toolbar: toolbar) {
            self
        }
    }
}
