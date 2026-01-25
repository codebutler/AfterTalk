// PlatinumUI.swift
// ClassicShare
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
    @State private var isWindowActive = true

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

            // Optional toolbar
            if let toolbar = toolbar {
                PlatinumToolbarContainer {
                    toolbar
                }
            }

            // Content area
            content
                .background(PlatinumColors.windowBackground)
        }
        .background(WindowAccessor { window in
            configureWindow(window)
        })
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if let window = notification.object as? NSWindow,
               window == NSApp.keyWindow {
                isWindowActive = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            isWindowActive = false
        }
    }

    private func configureWindow(_ window: NSWindow) {
        // Hide the standard title bar buttons
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true

        // Make title bar transparent so our custom one shows
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden

        // Set the window background
        window.backgroundColor = NSColor(PlatinumColors.windowBackground)

        // Keep standard window behaviors
        window.isMovableByWindowBackground = false  // We handle this ourselves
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

/// Gets access to the NSWindow to configure it
struct WindowAccessor: NSViewRepresentable {
    let callback: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                callback(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window {
                callback(window)
            }
        }
    }
}

// MARK: - Title Bar

struct PlatinumTitleBar: View {
    let title: String
    let isActive: Bool

    var body: some View {
        ZStack {
            // Gradient background (authentic Platinum - NOT pinstripes)
            LinearGradient(
                colors: isActive ? [
                    PlatinumColors.titleBarTop,
                    PlatinumColors.titleBarMiddle,
                    PlatinumColors.titleBarBottom
                ] : [
                    PlatinumColors.inactiveTitleBarTop,
                    PlatinumColors.inactiveTitleBarMiddle,
                    PlatinumColors.inactiveTitleBarBottom
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            HStack(spacing: 0) {
                // Close box on the left
                PlatinumCloseBox(isActive: isActive)
                    .padding(.leading, PlatinumMetrics.boxInset)

                Spacer()

                // Centered title
                Text(title)
                    .font(PlatinumFonts.windowTitle)
                    .foregroundColor(isActive ? PlatinumColors.text : PlatinumColors.inactiveText)

                Spacer()

                // Zoom box on the right
                PlatinumZoomBox(isActive: isActive)
                    .padding(.trailing, PlatinumMetrics.boxInset)
            }
        }
        .frame(height: PlatinumMetrics.titleBarHeight)
        .overlay(
            // Bottom border
            Rectangle()
                .fill(PlatinumColors.darkShadow)
                .frame(height: 1),
            alignment: .bottom
        )
        .gesture(WindowDragGesture())
    }
}

// MARK: - Close Box

struct PlatinumCloseBox: View {
    let isActive: Bool
    @State private var isPressed = false
    @State private var isHovered = false

    var body: some View {
        ZStack {
            // Outer border
            Rectangle()
                .fill(Color.black)
                .frame(width: PlatinumMetrics.closeBoxSize, height: PlatinumMetrics.closeBoxSize)

            // Inner face with 3D bevel
            if isPressed {
                PlatinumInsetBox()
                    .frame(width: PlatinumMetrics.closeBoxSize - 2, height: PlatinumMetrics.closeBoxSize - 2)
            } else {
                PlatinumRaisedBox()
                    .frame(width: PlatinumMetrics.closeBoxSize - 2, height: PlatinumMetrics.closeBoxSize - 2)
            }
        }
        .opacity(isActive ? 1.0 : 0.5)
        .onHover { hovering in
            isHovered = hovering
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    isPressed = true
                }
                .onEnded { _ in
                    isPressed = false
                    if isHovered {
                        NSApp.keyWindow?.close()
                    }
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
        ZStack {
            // Outer border
            Rectangle()
                .fill(Color.black)
                .frame(width: PlatinumMetrics.zoomBoxSize, height: PlatinumMetrics.zoomBoxSize)

            // Inner face with 3D bevel
            if isPressed {
                PlatinumInsetBox()
                    .frame(width: PlatinumMetrics.zoomBoxSize - 2, height: PlatinumMetrics.zoomBoxSize - 2)
            } else {
                PlatinumRaisedBox()
                    .frame(width: PlatinumMetrics.zoomBoxSize - 2, height: PlatinumMetrics.zoomBoxSize - 2)
            }

            // Nested squares icon (zoom indicator)
            ZStack {
                Rectangle()
                    .stroke(Color.black, lineWidth: 1)
                    .frame(width: 5, height: 5)
                    .offset(x: -1, y: -1)

                Rectangle()
                    .stroke(Color.black, lineWidth: 1)
                    .frame(width: 4, height: 4)
                    .offset(x: 1, y: 1)
            }
        }
        .opacity(isActive ? 1.0 : 0.5)
        .onHover { hovering in
            isHovered = hovering
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    isPressed = true
                }
                .onEnded { _ in
                    isPressed = false
                    if isHovered {
                        NSApp.keyWindow?.zoom(nil)
                    }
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

// MARK: - Window Drag Gesture

struct WindowDragGesture: Gesture {
    var body: some Gesture {
        DragGesture()
            .onChanged { value in
                if let window = NSApp.keyWindow {
                    let currentLocation = NSEvent.mouseLocation
                    let newOrigin = CGPoint(
                        x: currentLocation.x - value.startLocation.x,
                        y: currentLocation.y - value.startLocation.y
                    )
                    window.setFrameOrigin(newOrigin)
                }
            }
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
    private let cornerRadius: CGFloat = 4

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(PlatinumFonts.system)
            .foregroundColor(isEnabled ? PlatinumColors.text : PlatinumColors.disabledText)
            .padding(.horizontal, PlatinumMetrics.buttonPadding)
            .padding(.vertical, 4)
            .frame(minHeight: PlatinumMetrics.buttonHeight)
            .background(buttonBackground)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(buttonBorder)
    }

    @ViewBuilder
    private var buttonBackground: some View {
        if configuration.isPressed {
            PlatinumInsetButtonBackground()
        } else {
            PlatinumRaisedButtonBackground()
        }
    }

    @ViewBuilder
    private var buttonBorder: some View {
        if isDefault {
            // Default button has a thicker outer ring
            RoundedRectangle(cornerRadius: cornerRadius + 2)
                .stroke(Color.black, lineWidth: 3)
                .padding(-2)
        }
    }
}

struct PlatinumRaisedButtonBackground: View {
    private let cornerRadius: CGFloat = 4

    var body: some View {
        ZStack {
            // Base fill
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(PlatinumColors.buttonFace)

            // Outer border
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(Color.black, lineWidth: 1)

            // Inner highlight (top-left)
            RoundedRectangle(cornerRadius: cornerRadius - 1)
                .strokeBorder(
                    LinearGradient(
                        colors: [PlatinumColors.highlight, PlatinumColors.highlight, .clear, .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
                .padding(1)

            // Inner shadow (bottom-right)
            RoundedRectangle(cornerRadius: cornerRadius - 1)
                .strokeBorder(
                    LinearGradient(
                        colors: [.clear, .clear, PlatinumColors.shadow, PlatinumColors.shadow],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
                .padding(1)
        }
    }
}

struct PlatinumInsetButtonBackground: View {
    private let cornerRadius: CGFloat = 4

    var body: some View {
        ZStack {
            // Base fill (slightly darker when pressed)
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(PlatinumColors.buttonFace.opacity(0.7))

            // Outer border
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(Color.black, lineWidth: 1)

            // Inner shadow (top-left - inverted from raised)
            RoundedRectangle(cornerRadius: cornerRadius - 1)
                .strokeBorder(
                    LinearGradient(
                        colors: [PlatinumColors.shadow, PlatinumColors.shadow, .clear, .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
                .padding(1)

            // Inner highlight (bottom-right - inverted from raised)
            RoundedRectangle(cornerRadius: cornerRadius - 1)
                .strokeBorder(
                    LinearGradient(
                        colors: [.clear, .clear, PlatinumColors.highlight, PlatinumColors.highlight],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
                .padding(1)
        }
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
