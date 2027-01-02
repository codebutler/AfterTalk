// HostWindowCapture+Linux.swift
// AppleNetworkAssistant
//
// Sharing one window must never show what else is on the screen: not a window in front of it, and not what is behind
// when it moves away or goes to another workspace.
//
// - X11: the server keeps a picture of the window of its own (Composite extension, `compositeproto.txt`,
//   "RedirectWindow"). Capture programs that are given the window's ID read that picture.
// - Wayland: `grim` only knows areas of the screen. So the compositor is asked before and after each picture whether
//   the window is there and nothing is in front of it. Otherwise the picture is thrown away.

#if os(Linux)
import Foundation
import Glibc
import Utilities

/// Makes the X server keep the whole picture of a window, also where other windows cover it, until ``end()``.
///
/// Desktops with a compositor do this already. Without one, a capture of the window has the covering windows in it.
/// The libraries are loaded when needed, because `aft` also runs on computers without X11.
///
/// `@unchecked` because `lock` guards the connection to the X server, a C pointer.
@safe
final class X11WindowPicture: @unchecked Sendable {
    private typealias OpenDisplay = @convention(c) (UnsafePointer<CChar>?) -> OpaquePointer?
    private typealias CloseDisplay = @convention(c) (OpaquePointer) -> CInt
    private typealias Synchronize = @convention(c) (OpaquePointer, CInt) -> CInt
    private typealias ErrorHandler = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> CInt
    private typealias SetErrorHandler = @convention(c) (ErrorHandler?) -> ErrorHandler?
    private typealias QueryExtension = @convention(c) (
        OpaquePointer, UnsafeMutablePointer<CInt>, UnsafeMutablePointer<CInt>
    ) -> CInt
    private typealias GetGeometry = @convention(c) (
        OpaquePointer, CUnsignedLong, UnsafeMutablePointer<CUnsignedLong>, UnsafeMutablePointer<CInt>,
        UnsafeMutablePointer<CInt>, UnsafeMutablePointer<CUnsignedInt>, UnsafeMutablePointer<CUnsignedInt>,
        UnsafeMutablePointer<CUnsignedInt>, UnsafeMutablePointer<CUnsignedInt>
    ) -> CInt
    private typealias RedirectWindow = @convention(c) (OpaquePointer, CUnsignedLong, CInt) -> Void

    /// For every use of Xlib here, because its error handler is one for the whole program.
    private static let lock = NSLock()
    private var display: OpaquePointer?
    private let closeDisplay: CloseDisplay
    private let getGeometry: GetGeometry
    private let setErrorHandler: SetErrorHandler
    private let window: CUnsignedLong

    /// Blocks for a moment, so call it on a dispatch queue only.
    init(window: UInt32, display name: String) throws {
        let failure = ANAHostCaptureError.captureFailed(
            "This desktop can't share one window without what covers it. Share the whole screen instead"
        )
        guard let x11 = unsafe dlopen("libX11.so.6", RTLD_NOW),
              let composite = unsafe dlopen("libXcomposite.so.1", RTLD_NOW),
              let open = unsafe dlsym(x11, "XOpenDisplay"), let close = unsafe dlsym(x11, "XCloseDisplay"),
              let sync = unsafe dlsym(x11, "XSync"), let setHandler = unsafe dlsym(x11, "XSetErrorHandler"),
              let geometry = unsafe dlsym(x11, "XGetGeometry"),
              let query = unsafe dlsym(composite, "XCompositeQueryExtension"),
              let redirect = unsafe dlsym(composite, "XCompositeRedirectWindow") else { throw failure }
        let synchronize = unsafe unsafeBitCast(sync, to: Synchronize.self)
        let setErrorHandler = unsafe unsafeBitCast(setHandler, to: SetErrorHandler.self)
        unsafe self.setErrorHandler = setErrorHandler
        unsafe getGeometry = unsafeBitCast(geometry, to: GetGeometry.self)
        self.window = CUnsignedLong(window)
        unsafe closeDisplay = unsafeBitCast(close, to: CloseDisplay.self)
        guard let connection = unsafe unsafeBitCast(open, to: OpenDisplay.self)(name) else { throw failure }

        var event: CInt = 0, error: CInt = 0
        guard unsafe unsafeBitCast(query, to: QueryExtension.self)(connection, &event, &error) != 0 else {
            _ = unsafe closeDisplay(connection)
            throw failure
        }
        Self.lock.withLock {
            // Xlib's own handler ends the program if the window has just been closed. The capture program reports that.
            let previous = unsafe setErrorHandler { _, _ in 0 }
            let automatic: CInt = 0 // CompositeRedirectAutomatic: the window stays on the screen as before.
            unsafe unsafeBitCast(redirect, to: RedirectWindow.self)(connection, CUnsignedLong(window), automatic)
            _ = unsafe synchronize(connection, 0)
            _ = unsafe setErrorHandler(previous)
        }
        unsafe display = connection
        // At first the picture holds what the screen showed there. Give the program time to draw the covered parts.
        usleep(300_000)
    }

    /// The window's size now, or `nil` if it was closed.
    func size() -> (width: Int, height: Int)? {
        Self.lock.withLock {
            guard let display = unsafe display else { return nil }
            var root: CUnsignedLong = 0, x: CInt = 0, y: CInt = 0
            var width: CUnsignedInt = 0, height: CUnsignedInt = 0, border: CUnsignedInt = 0, depth: CUnsignedInt = 0
            let previous = unsafe setErrorHandler { _, _ in 0 }
            defer { _ = unsafe setErrorHandler(previous) }
            guard unsafe getGeometry(display, window, &root, &x, &y, &width, &height, &border, &depth) != 0 else { return nil }
            return (Int(width), Int(height))
        }
    }

    /// Lets the server drop the picture.
    func end() {
        let connection = unsafe Self.lock.withLock {
            defer { unsafe display = nil }
            return unsafe display
        }
        if let connection = unsafe connection { _ = unsafe closeDisplay(connection) }
    }

    deinit { end() }
}

extension ANAHostScreenCapture {
    /// Where the window of Sway or Hyprland with the ID `id` is now. Blocks, so call it on a dispatch queue only.
    static func placeOfWaylandWindow(id: String) -> ANALinuxCaptureParser.WindowPlace? {
        // Hyprland's IDs are addresses, Sway's are decimal numbers.
        if id.hasPrefix("0x") {
            guard let hyprctl = SubprocessRunner.findExecutable("hyprctl"),
                  let monitors = runCommandStdout(hyprctl, args: ["monitors", "-j"]),
                  let clients = runCommandStdout(hyprctl, args: ["clients", "-j"]) else { return nil }
            return ANALinuxCaptureParser.placeOfHyprlandWindow(id: id, clients: clients, monitors: monitors)
        }
        guard let swaymsg = SubprocessRunner.findExecutable("swaymsg"),
              let tree = runCommandStdout(swaymsg, args: ["-t", "get_tree"]) else { return nil }
        return ANALinuxCaptureParser.placeOfSwayWindow(id: id, tree: tree)
    }

    /// A picture of one window, or `nil` while another window covers it or its workspace isn't shown.
    static func captureWaylandWindow(id: String, grim: String, maxWidth: Int?, maxHeight: Int?) throws -> ANARGBAImage? {
        func visibleWindow() throws -> ANAHostWindow? {
            switch placeOfWaylandWindow(id: id) {
            case .visible(let window): return window
            case .hidden: return nil
            case .closed: throw ANAHostCaptureError.sourceNotFound("The shared window was closed.")
            case nil: throw ANAHostCaptureError.captureFailed("The desktop doesn't say where the shared window is.")
            }
        }
        guard let window = try visibleWindow() else { return nil }
        let target = ANAResolvedCaptureTarget(
            window: window, width: window.width, height: window.height, label: window.displayName
        )
        var args = ["-t", "ppm", "-g", "\(window.x),\(window.y) \(window.width)x\(window.height)"]
        if let scale = ANALinuxCaptureParser.grimScale(for: target, maxWidth: maxWidth, maxHeight: maxHeight), scale > 0.05 {
            args += ["-s", String(format: "%.4f", scale)]
        }
        guard let picture = runCommandStdout(grim, args: args + ["-"]), !picture.isEmpty else {
            throw ANAHostCaptureError.captureFailed("grim could not capture the shared window.")
        }
        // It may have been covered or moved while grim ran.
        guard let after = try visibleWindow(),
              [after.x, after.y, after.width, after.height] == [window.x, window.y, window.width, window.height]
        else { return nil }
        return try ANAPPMDecoder.decode(picture)
    }
}
#endif
