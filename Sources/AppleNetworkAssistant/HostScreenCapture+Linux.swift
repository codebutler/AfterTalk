// HostScreenCapture+Linux.swift
// AppleNetworkAssistant
//
// Fast native Linux display & window enumeration and real-time streaming capture for
// Apple Network Assistant Share Screen supporting both Wayland and X11:
//
// - **Wayland (`WAYLAND_DISPLAY`)**:
//   - Enumeration: `swaymsg -t get_outputs` + `swaymsg -t get_tree`, `hyprctl monitors -j`
//     + `hyprctl clients -j`, or `wlr-randr`.
//   - Fast capture (one window: see `HostWindowCapture+Linux.swift`): `grim -t ppm [-o <output> | -g "<x>,<y> <w>x<h>"] [-s <scale>] -`
//     streaming uncompressed binary `P6` PPM over stdout pipe directly into `ANAPPMDecoder`
//     (zero disk I/O, zero PNG compression/Inflate overhead!), with clean fallback to
//     `spectacle` / `gnome-screenshot` on GNOME/KDE Wayland.
//
// - **X11 (`DISPLAY`)**:
//   - Enumeration: `xrandr --query` + `wmctrl -lGx` (falling back to `wmctrl -lG`).
//   - Fast streaming: Persistent `ffmpeg -f x11grab -framerate <fps> -video_size <w>x<h>
//     -i <DISPLAY>+<x>,<y> [-vf scale=...] -f rawvideo -pix_fmt rgba pipe:1` (zero per-frame
//     process spawn, raw RGBA frames read directly from stdout!), falling back to
//     `import -window <id|root> ppm:-` (raw P6 PPM pipe!).
//
// Concurrency safety (`AGENTS.md`):
// - Every `Process.waitUntilExit()` and blocking pipe read runs strictly on dedicated
//   non-cooperative `DispatchQueue`s, never on Swift's cooperative thread pool.

#if os(Linux)
import Foundation
import Glibc
import Utilities

extension ANAHostScreenCapture {
    /// Dedicated non-cooperative queue for Linux source enumeration and single-frame subprocesses.
    private static let linuxCaptureQueue = DispatchQueue(
        label: "com.codebutler.aftertalk.ana.linux.hostcapture",
        qos: .userInitiated
    )

    /// Synchronous display fallback prior to async `listCaptureSources()`.
    internal static func listDisplaysSyncLinux() -> [ANAHostDisplay] {
        let env = ProcessInfo.processInfo.environment
        if env["WAYLAND_DISPLAY"] != nil {
            return [ANAHostDisplay(index: 1, name: "This Screen (Wayland)", width: 0, height: 0, isPrimary: true)]
        }
        if env["DISPLAY"] != nil {
            return [ANAHostDisplay(index: 1, name: "This Screen (X11)", width: 0, height: 0, isPrimary: true)]
        }
        return [ANAHostDisplay(index: 1, name: "This Screen", width: 0, height: 0, isPrimary: true)]
    }

    // MARK: - Linux Display & Window Enumeration

    /// Enumerate Linux Wayland (`swaymsg`/`hyprctl`/`wlr-randr`) or X11 (`xrandr`/`wmctrl`)
    /// displays and visible windows strictly off Swift's cooperative pool.
    internal static func listCaptureSourcesLinux() async throws -> ANAHostCaptureSources {
        await withCheckedContinuation { cont in
            linuxCaptureQueue.async {
                cont.resume(returning: enumerateLinuxSourcesSync())
            }
        }
    }

    private static func enumerateLinuxSourcesSync() -> ANAHostCaptureSources {
        let env = ProcessInfo.processInfo.environment
        let isWayland = !(env["WAYLAND_DISPLAY"] ?? "").isEmpty
        let isX11 = !(env["DISPLAY"] ?? "").isEmpty

        if isWayland {
            // 1. Sway (`swaymsg -t get_outputs` + `swaymsg -t get_tree`)
            if let swaymsg = SubprocessRunner.findExecutable("swaymsg"),
               let outputsData = runCommandStdout(swaymsg, args: ["-t", "get_outputs"]) {
                let displays = ANALinuxCaptureParser.parseSwayOutputs(outputsData)
                if !displays.isEmpty {
                    let windows: [ANAHostWindow]
                    if let treeData = runCommandStdout(swaymsg, args: ["-t", "get_tree"]) {
                        windows = ANALinuxCaptureParser.parseSwayTreeWindows(treeData, displays: displays)
                    } else {
                        windows = []
                    }
                    let backend = SubprocessRunner.findExecutable("grim") != nil ? "Wayland (grim/sway)" : "Wayland (sway)"
                    return ANAHostCaptureSources(
                        displays: displays,
                        windows: windows,
                        backend: backend,
                        permissionGranted: true
                    )
                }
            }

            // 2. Hyprland (`hyprctl monitors -j` + `hyprctl clients -j`)
            if let hyprctl = SubprocessRunner.findExecutable("hyprctl"),
               let monData = runCommandStdout(hyprctl, args: ["monitors", "-j"]) {
                let displays = ANALinuxCaptureParser.parseHyprlandMonitors(monData)
                if !displays.isEmpty {
                    let windows: [ANAHostWindow]
                    if let cliData = runCommandStdout(hyprctl, args: ["clients", "-j"]) {
                        windows = ANALinuxCaptureParser.parseHyprlandClients(cliData, displays: displays)
                    } else {
                        windows = []
                    }
                    let backend = SubprocessRunner.findExecutable("grim") != nil ? "Wayland (grim/hyprland)" : "Wayland (hyprland)"
                    return ANAHostCaptureSources(
                        displays: displays,
                        windows: windows,
                        backend: backend,
                        permissionGranted: true
                    )
                }
            }

            // 3. Generic wlroots (`wlr-randr`)
            if let wlrRandr = SubprocessRunner.findExecutable("wlr-randr"),
               let outData = runCommandStdout(wlrRandr, args: []),
               let outText = String(data: outData, encoding: .utf8) {
                let displays = ANALinuxCaptureParser.parseWlrRandr(outText)
                if !displays.isEmpty {
                    let backend = SubprocessRunner.findExecutable("grim") != nil ? "Wayland (grim/wlr-randr)" : "Wayland (wlr-randr)"
                    return ANAHostCaptureSources(
                        displays: displays,
                        windows: [],
                        backend: backend,
                        permissionGranted: true
                    )
                }
            }

            let backend = SubprocessRunner.findExecutable("grim") != nil ? "Wayland (grim)" : "Wayland"
            return ANAHostCaptureSources(
                displays: [ANAHostDisplay(index: 1, name: "Wayland Display", width: 0, height: 0, isPrimary: true)],
                windows: [],
                backend: backend,
                permissionGranted: true
            )
        }

        if isX11 {
            var displays: [ANAHostDisplay] = []
            if let xrandr = SubprocessRunner.findExecutable("xrandr"),
               let outData = runCommandStdout(xrandr, args: ["--query"]),
               let outText = String(data: outData, encoding: .utf8) {
                displays = ANALinuxCaptureParser.parseXrandr(outText)
            }
            if displays.isEmpty {
                displays = [ANAHostDisplay(index: 1, name: "X11 Display", width: 0, height: 0, isPrimary: true)]
            }

            var windows: [ANAHostWindow] = []
            if let wmctrl = SubprocessRunner.findExecutable("wmctrl") {
                if let outData = runCommandStdout(wmctrl, args: ["-lGx"]),
                   let outText = String(data: outData, encoding: .utf8) {
                    windows = ANALinuxCaptureParser.parseWmctrl(outText, includesWMClass: true, displays: displays)
                } else if let outData = runCommandStdout(wmctrl, args: ["-lG"]),
                          let outText = String(data: outData, encoding: .utf8) {
                    windows = ANALinuxCaptureParser.parseWmctrl(outText, includesWMClass: false, displays: displays)
                }
            }

            let backend: String
            if SubprocessRunner.findExecutable("ffmpeg") != nil {
                backend = "X11 (ffmpeg x11grab)"
            } else if SubprocessRunner.findExecutable("import") != nil {
                backend = "X11 (import PPM)"
            } else {
                backend = "X11"
            }
            return ANAHostCaptureSources(
                displays: displays,
                windows: windows,
                backend: backend,
                permissionGranted: true
            )
        }

        return ANAHostCaptureSources(
            displays: [],
            windows: [],
            backend: "headless (no WAYLAND_DISPLAY or DISPLAY)",
            permissionGranted: true
        )
    }

    // MARK: - Linux Real-Time Streaming Capture

    /// Start a fast real-time Linux capture stream:
    /// - Wayland: `grim -t ppm -` raw P6 PPM pipe loop (with GNOME/KDE fallback)
    /// - X11: Persistent `ffmpeg -f x11grab -f rawvideo -pix_fmt rgba pipe:1` (zero per-frame spawn!)
    ///   with `import -window <id|root> ppm:-` fallback.
    internal static func startStreamLinux(
        configuration: ANAHostCaptureConfiguration
    ) async throws -> ANAHostCaptureStream {
        let sources = try await listCaptureSourcesLinux()
        let env = ProcessInfo.processInfo.environment
        let isWayland = !(env["WAYLAND_DISPLAY"] ?? "").isEmpty
        let resolved = try resolveTarget(configuration.target, in: sources)
        let x11Display = env["DISPLAY"] ?? ""

        // The server keeps the window's own picture while this lives.
        let windowPicture: X11WindowPicture?
        if !isWayland, !x11Display.isEmpty, let window = resolved.window {
            windowPicture = try await withCheckedThrowingContinuation { continuation in
                linuxCaptureQueue.async {
                    continuation.resume(with: Result { try X11WindowPicture(window: window.windowID, display: x11Display) })
                }
            }
        } else {
            windowPicture = nil
        }

        let initialSize: (width: Int, height: Int)? = (resolved.width > 0 && resolved.height > 0)
            ? (resolved.width, resolved.height)
            : nil

        // Prefer persistent `ffmpeg -f x11grab` raw RGBA stream on X11 when geometry is known!
        if !isWayland, !x11Display.isEmpty, let ffmpegPath = SubprocessRunner.findExecutable("ffmpeg") {
            let srcW = resolved.width
            let srcH = resolved.height
            if srcW >= 32 && srcH >= 32 {
                return startFFmpegX11Stream(
                    ffmpegPath: ffmpegPath,
                    x11Display: x11Display,
                    x: resolved.display?.x ?? 0,
                    y: resolved.display?.y ?? 0,
                    window: resolved.window?.windowID,
                    windowPicture: windowPicture,
                    sourceWidth: srcW,
                    sourceHeight: srcH,
                    configuration: configuration
                )
            }
        }

        // Wayland (`grim -t ppm -`) or X11 (`import ppm:-`) paced capture loop on a dedicated queue.
        let backendLabel = isWayland ? "Wayland (grim PPM)" : "X11 (import PPM)"
        let controller = ANALinuxLoopStreamController()
        let stream = AsyncThrowingStream<ANARGBAImage, any Error>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            controller.attach(continuation: continuation)
            continuation.onTermination = { _ in
                controller.stop()
            }
        }

        let intervalSeconds = 1.0 / max(0.5, min(30.0, configuration.framesPerSecond))
        let streamQueue = DispatchQueue(
            label: "com.codebutler.aftertalk.ana.linux.ppmstream",
            qos: .userInitiated
        )
        streamQueue.async {
            defer { windowPicture?.end() }
            while !controller.isStopped {
                let startTime = Date()
                do {
                    // Nothing while a window can't be shown: the vintage Mac keeps the last picture.
                    let frame = try captureLinuxFrameSync(
                        resolved: resolved,
                        maxWidth: configuration.maxWidth,
                        maxHeight: configuration.maxHeight,
                        isWayland: isWayland
                    )
                    if controller.isStopped { break }
                    if let frame { controller.yield(frame) }
                } catch {
                    controller.finish(throwing: error)
                    return
                }
                let elapsed = Date().timeIntervalSince(startTime)
                let remaining = intervalSeconds - elapsed
                if remaining > 0.002 && !controller.isStopped {
                    controller.sleepInterruptible(seconds: remaining)
                }
            }
            controller.finish(throwing: nil)
        }

        return ANAHostCaptureStream(
            frames: stream,
            initialSourceSize: initialSize,
            backend: backendLabel,
            onStop: {
                controller.stop()
            }
        )
    }

    /// Persistent X11 `ffmpeg -f x11grab -f rawvideo -pix_fmt rgba pipe:1` stream (zero per-frame spawn).
    private static func startFFmpegX11Stream(
        ffmpegPath: String,
        x11Display: String,
        x: Int,
        y: Int,
        window: UInt32?,
        windowPicture: X11WindowPicture?,
        sourceWidth: Int,
        sourceHeight: Int,
        configuration: ANAHostCaptureConfiguration
    ) -> ANAHostCaptureStream {
        let controller = ANALinuxProcessStreamController()
        let stream = AsyncThrowingStream<ANARGBAImage, any Error>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            controller.attach(continuation: continuation)
            continuation.onTermination = { _ in
                controller.stop()
            }
        }

        let readerQueue = DispatchQueue(
            label: "com.codebutler.aftertalk.ana.linux.ffmpeg.x11grab",
            qos: .userInitiated
        )
        readerQueue.async {
            defer { windowPicture?.end() }
            var size = (width: sourceWidth, height: sourceHeight)
            while true {
                let (failure, endedForSize) = runFFmpegX11(
                    path: ffmpegPath, x11Display: x11Display, x: x, y: y, window: window, windowPicture: windowPicture,
                    size: size, configuration: configuration, controller: controller
                )
                // ffmpeg can only record one size. So it starts again for a window that has a new one.
                if !controller.isStopped, let newSize = windowPicture?.size(), endedForSize || newSize != size {
                    size = newSize
                    continue
                }
                let isClosed = windowPicture.map { $0.size() == nil } ?? false
                controller.finish(throwing: isClosed ? .sourceNotFound("The shared window was closed.") : failure)
                return
            }
        }

        return ANAHostCaptureStream(
            frames: stream,
            initialSourceSize: (sourceWidth, sourceHeight),
            backend: "X11 (ffmpeg x11grab)",
            onStop: {
                controller.stop()
            }
        )
    }

    /// Records with ffmpeg until it ends, the stream is stopped, or the window has another size or is closed.
    ///
    /// - Returns: What went wrong, and whether ffmpeg was ended because of the window. By now the window can have its
    ///   old size again.
    private static func runFFmpegX11(
        path: String,
        x11Display: String,
        x: Int,
        y: Int,
        window: UInt32?,
        windowPicture: X11WindowPicture?,
        size: (width: Int, height: Int),
        configuration: ANAHostCaptureConfiguration,
        controller: ANALinuxProcessStreamController
    ) -> (failure: ANAHostCaptureError?, endedForSize: Bool) {
        let outSize = ANAPixelConverter.computeCaptureSize(
            sourceWidth: size.width,
            sourceHeight: size.height,
            maxWidth: configuration.maxWidth,
            maxHeight: configuration.maxHeight
        )
        let frameByteCount = outSize.width * outSize.height * 4

        var args: [String] = [
            "-hide_banner",
            "-loglevel", "error",
            // Otherwise it first collects frames to measure the rate, 3 seconds at 5 a second.
            "-fpsprobesize", "0",
            "-f", "x11grab",
            "-draw_mouse", configuration.showsCursor ? "1" : "0",
            "-framerate", String(format: "%.2f", max(0.5, min(30.0, configuration.framesPerSecond))),
        ]
        if let window {
            // The window itself, wherever it is, and not the area of the screen where it was.
            args += ["-window_id", "\(window)", "-i", x11Display]
        } else {
            args += ["-video_size", "\(size.width)x\(size.height)", "-i", "\(x11Display)+\(max(0, x)),\(max(0, y))"]
        }
        // A window's size may have changed once more, and the frames are read as `outSize`.
        if window != nil || outSize.width != size.width || outSize.height != size.height {
            args += ["-vf", "scale=\(outSize.width):\(outSize.height):flags=bilinear"]
        }
        args += ["-f", "rawvideo", "-pix_fmt", "rgba", "pipe:1"]

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return (.captureFailed("ffmpeg failed to launch: \(error.localizedDescription)"), false)
        }
        controller.attach(process: proc)
        // Read errors while ffmpeg runs: it blocks once 64 KB of them are waiting.
        let errorTail = ChildErrorTail(reading: errPipe.fileHandleForReading)

        let readHandle = outPipe.fileHandleForReading
        var frameBuf = [UInt8]()
        frameBuf.reserveCapacity(frameByteCount)
        // ffmpeg keeps waiting for a window that was closed, and cuts off one that grows.
        let sizeCheck = windowPicture.map { picture in
            let timer = DispatchSource.makeTimerSource(queue: linuxCaptureQueue)
            timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
            timer.setEventHandler {
                if let now = picture.size(), now == size { return }
                // Not terminate(): ffmpeg can take seconds to act on it.
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            }
            timer.resume()
            return timer
        }
        defer { sizeCheck?.cancel() }
        while !controller.isStopped {
            let chunk = readHandle.availableData
            if chunk.isEmpty { break }
            frameBuf.append(contentsOf: chunk)
            while frameBuf.count >= frameByteCount {
                let pixels = Array(frameBuf.prefix(frameByteCount))
                frameBuf.removeFirst(frameByteCount)
                if let image = try? ANARGBAImage(width: outSize.width, height: outSize.height, rgba: pixels) {
                    controller.yield(image)
                }
            }
        }

        // ffmpeg doesn't end while it waits to write a frame that nobody reads.
        try? readHandle.close()
        if proc.isRunning { proc.terminate() }
        proc.waitUntilExit()
        // Only the check above sends this signal.
        if proc.terminationReason == .uncaughtSignal, proc.terminationStatus == SIGKILL { return (nil, true) }
        guard !controller.isStopped, proc.terminationStatus != 0 else { return (nil, false) }
        let message = errorTail.finish()
        return (.captureFailed(
            "ffmpeg x11grab exited \(proc.terminationStatus)\(message.isEmpty ? "" : ": \(message)")"
        ), false)
    }

    // MARK: - Linux One-Shot Capture

    /// Synchronous single-frame Linux capture executed strictly on a dedicated `DispatchQueue`.
    private static func captureLinuxFrameSync(
        resolved: ANAResolvedCaptureTarget,
        maxWidth: Int?,
        maxHeight: Int?,
        isWayland: Bool
    ) throws -> ANARGBAImage? {
        if isWayland, let window = resolved.window {
            guard let grim = SubprocessRunner.findExecutable("grim") else {
                throw ANAHostCaptureError.unsupportedPlatform("Install `grim` to share one window.")
            }
            return try captureWaylandWindow(id: window.id, grim: grim, maxWidth: maxWidth, maxHeight: maxHeight)
        }
        if isWayland {
            // 1. Preferred fast path: `grim -t ppm -` (uncompressed binary P6 PPM directly over stdout, zero disk I/O).
            if let grim = SubprocessRunner.findExecutable("grim") {
                var args: [String] = ["-t", "ppm"]
                if let disp = resolved.display, !disp.nativeID.isEmpty {
                    args.append(contentsOf: ["-o", disp.nativeID])
                }
                // Ask `grim` to downscale natively when capturing large monitors to smaller Classic Mac sizes.
                if let scale = ANALinuxCaptureParser.grimScale(for: resolved, maxWidth: maxWidth, maxHeight: maxHeight),
                   scale > 0.05 {
                    args.append(contentsOf: ["-s", String(format: "%.4f", scale)])
                }
                args.append("-")

                if let ppmData = runCommandStdout(grim, args: args), !ppmData.isEmpty {
                    return try ANAPPMDecoder.decode(ppmData)
                }
            }

            // 2. Clean GNOME / KDE Wayland fallbacks when compositor does not implement `wlr-screencopy`.
            if let fallbackImage = captureWaylandDesktopFallback() {
                return fallbackImage
            }

            throw ANAHostCaptureError.unsupportedPlatform(
                "Wayland capture failed. Install `grim` (for Sway/Hyprland/wlroots), or `spectacle`/`gnome-screenshot` on KDE/GNOME, or pass --image <png>."
            )
        }

        // X11 fast path 1: ImageMagick `import -window <id|root> ppm:-` (raw P6 PPM over stdout, zero disk I/O).
        if let importBin = SubprocessRunner.findExecutable("import") {
            let winArg: String
            var cropArgs: [String] = []
            if let win = resolved.window, !win.id.isEmpty {
                winArg = win.id
            } else {
                winArg = "root"
                if let disp = resolved.display, disp.width > 0 && disp.height > 0 {
                    cropArgs = ["-crop", "\(disp.width)x\(disp.height)+\(disp.x)+\(disp.y)"]
                }
            }
            var args = ["-window", winArg]
            args.append(contentsOf: cropArgs)
            args.append("ppm:-")
            if let ppmData = runCommandStdout(importBin, args: args), !ppmData.isEmpty {
                return try ANAPPMDecoder.decode(ppmData)
            }
        }

        // X11 fast path 2, for a display only: single-frame `ffmpeg -f x11grab -frames:v 1 -f rawvideo -pix_fmt rgba pipe:1`.
        if resolved.window == nil, let ffmpegBin = SubprocessRunner.findExecutable("ffmpeg"),
           let x11Display = ProcessInfo.processInfo.environment["DISPLAY"], !x11Display.isEmpty,
           resolved.width > 0 && resolved.height > 0 {
            let x = resolved.display?.x ?? 0
            let y = resolved.display?.y ?? 0
            let outSize = ANAPixelConverter.computeCaptureSize(
                sourceWidth: resolved.width,
                sourceHeight: resolved.height,
                maxWidth: maxWidth,
                maxHeight: maxHeight
            )
            var args = [
                "-hide_banner", "-loglevel", "error",
                "-f", "x11grab",
                "-video_size", "\(resolved.width)x\(resolved.height)",
                "-i", "\(x11Display)+\(max(0, x)),\(max(0, y))",
                "-frames:v", "1",
            ]
            if outSize.width != resolved.width || outSize.height != resolved.height {
                args.append(contentsOf: ["-vf", "scale=\(outSize.width):\(outSize.height):flags=bilinear"])
            }
            args.append(contentsOf: ["-f", "rawvideo", "-pix_fmt", "rgba", "pipe:1"])
            let expectedBytes = outSize.width * outSize.height * 4
            if let raw = runCommandStdout(ffmpegBin, args: args), raw.count >= expectedBytes {
                return try ANARGBAImage(width: outSize.width, height: outSize.height, rgba: Array(raw.prefix(expectedBytes)))
            }
        }

        throw ANAHostCaptureError.unsupportedPlatform(
            "No X11 capture tool (`ffmpeg` or ImageMagick `import`) available; install `ffmpeg` or `imagemagick`, or pass --image <png>."
        )
    }

    /// Fallback for GNOME / KDE Wayland desktops where `wlr-screencopy` (`grim`) is not available.
    private static func captureWaylandDesktopFallback() -> ANARGBAImage? {
        guard let folder = try? PrivateTemporaryFolder.make(prefix: "aftertalk-ana-wl-") else { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        let tmpURL = folder.appendingPathComponent("screen.png", isDirectory: false)

        let candidates: [(bin: String, args: [String])] = [
            ("spectacle", ["-b", "-n", "-o", tmpURL.path]),
            ("gnome-screenshot", ["-f", tmpURL.path]),
        ]
        for cand in candidates {
            guard let path = SubprocessRunner.findExecutable(cand.bin) else { continue }
            let result = SubprocessRunner.run(
                executablePath: path, arguments: cand.args, limits: .init(timeout: captureToolTimeout)
            )
            if result.succeeded, let data = try? Data(contentsOf: tmpURL), !data.isEmpty,
               let image = try? ANAPNGDecoder.decode(data) {
                return image
            }
        }
        return nil
    }

    // MARK: - Subprocess Utilities

    /// Seconds a tool may take for one screenshot. Some ask the user for permission first.
    static let captureToolTimeout: TimeInterval = 30

    /// Runs a tool and returns what it printed, or nil when it fails or takes longer than `timeout` seconds.
    /// Blocks, so call it on a dispatch queue only.
    static func runCommandStdout(
        _ executablePath: String,
        args: [String],
        timeout: TimeInterval = captureToolTimeout
    ) -> Data? {
        let result = SubprocessRunner.run(
            executablePath: executablePath, arguments: args, limits: .init(timeout: timeout)
        )
        return result.succeeded ? result.stdout : nil
    }
}

// MARK: - Linux Stream Controllers

/// Reads a child process's error output as it arrives and keeps the last part for error messages.
private final class ChildErrorTail: @unchecked Sendable {
    private static let maximumBytes = 4096
    private let lock = NSLock()
    private var tail = Data()
    private let done = DispatchGroup()

    init(reading handle: FileHandle) {
        done.enter()
        DispatchQueue(label: "com.codebutler.aftertalk.ana.linux.stderr").async { [self] in
            while case let chunk = handle.availableData, !chunk.isEmpty {
                lock.withLock { tail = Data((tail + chunk).suffix(Self.maximumBytes)) }
            }
            done.leave()
        }
    }

    /// The text read so far, after giving the last output of an ended process a moment to arrive.
    /// Blocks, so call it on a dispatch queue only.
    func finish() -> String {
        _ = done.wait(timeout: .now() + 1)
        return lock.withLock { String(decoding: tail, as: UTF8.self) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Thread-safe stop/yield coordinator for paced `grim` / `import` PPM streaming loops.
private final class ANALinuxLoopStreamController: @unchecked Sendable {
    private let lock = NSLock()
    private let stopSignal = DispatchSemaphore(value: 0)
    private var continuation: AsyncThrowingStream<ANARGBAImage, any Error>.Continuation?
    private var _stopped = false

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }

    func attach(continuation: AsyncThrowingStream<ANARGBAImage, any Error>.Continuation) {
        lock.lock()
        self.continuation = continuation
        let alreadyStopped = _stopped
        lock.unlock()
        if alreadyStopped {
            continuation.finish()
        }
    }

    func yield(_ frame: ANARGBAImage) {
        lock.lock()
        let cont = _stopped ? nil : continuation
        lock.unlock()
        cont?.yield(frame)
    }

    func finish(throwing error: (any Error)?) {
        lock.lock()
        _stopped = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        if let error {
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }

    func stop() {
        lock.lock()
        if _stopped {
            lock.unlock()
            return
        }
        _stopped = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        stopSignal.signal()
        cont?.finish()
    }

    /// Sleep on the dedicated non-cooperative capture queue, waking immediately on `stop()`.
    func sleepInterruptible(seconds: Double) {
        let nanos = Int(max(0, seconds) * 1_000_000_000)
        _ = stopSignal.wait(timeout: .now() + .nanoseconds(nanos))
    }
}

/// Thread-safe process & stream coordinator for persistent `ffmpeg -f x11grab` raw RGBA capture.
private final class ANALinuxProcessStreamController: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<ANARGBAImage, any Error>.Continuation?
    private var process: Process?
    private var _stopped = false

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }

    func attach(continuation: AsyncThrowingStream<ANARGBAImage, any Error>.Continuation) {
        lock.lock()
        self.continuation = continuation
        let alreadyStopped = _stopped
        lock.unlock()
        if alreadyStopped {
            continuation.finish()
        }
    }

    func attach(process: Process) {
        lock.lock()
        self.process = process
        let alreadyStopped = _stopped
        lock.unlock()
        if alreadyStopped && process.isRunning {
            process.terminate()
        }
    }

    func yield(_ frame: ANARGBAImage) {
        lock.lock()
        let cont = _stopped ? nil : continuation
        lock.unlock()
        cont?.yield(frame)
    }

    func finish(throwing error: (any Error)?) {
        lock.lock()
        _stopped = true
        let cont = continuation
        continuation = nil
        process = nil
        lock.unlock()
        if let error {
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }

    func stop() {
        lock.lock()
        if _stopped {
            lock.unlock()
            return
        }
        _stopped = true
        let cont = continuation
        continuation = nil
        let proc = process
        process = nil
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        cont?.finish()
    }
}
#endif // os(Linux)
