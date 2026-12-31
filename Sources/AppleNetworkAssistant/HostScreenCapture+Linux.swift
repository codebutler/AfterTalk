// HostScreenCapture+Linux.swift
// AppleNetworkAssistant
//
// Fast native Linux display & window enumeration and real-time streaming capture for
// Apple Network Assistant Share Screen supporting both Wayland and X11:
//
// - **Wayland (`WAYLAND_DISPLAY`)**:
//   - Enumeration: `swaymsg -t get_outputs` + `swaymsg -t get_tree`, `hyprctl monitors -j`
//     + `hyprctl clients -j`, or `wlr-randr`.
//   - Fast capture: `grim -t ppm [-o <output> | -g "<x>,<y> <w>x<h>"] [-s <scale>] -`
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
            if let swaymsg = findExecutable("swaymsg"),
               let outputsData = runCommandStdout(swaymsg, args: ["-t", "get_outputs"]) {
                let displays = ANALinuxCaptureParser.parseSwayOutputs(outputsData)
                if !displays.isEmpty {
                    let windows: [ANAHostWindow]
                    if let treeData = runCommandStdout(swaymsg, args: ["-t", "get_tree"]) {
                        windows = ANALinuxCaptureParser.parseSwayTreeWindows(treeData, displays: displays)
                    } else {
                        windows = []
                    }
                    let backend = findExecutable("grim") != nil ? "Wayland (grim/sway)" : "Wayland (sway)"
                    return ANAHostCaptureSources(
                        displays: displays,
                        windows: windows,
                        backend: backend,
                        permissionGranted: true
                    )
                }
            }

            // 2. Hyprland (`hyprctl monitors -j` + `hyprctl clients -j`)
            if let hyprctl = findExecutable("hyprctl"),
               let monData = runCommandStdout(hyprctl, args: ["monitors", "-j"]) {
                let displays = ANALinuxCaptureParser.parseHyprlandMonitors(monData)
                if !displays.isEmpty {
                    let windows: [ANAHostWindow]
                    if let cliData = runCommandStdout(hyprctl, args: ["clients", "-j"]) {
                        windows = ANALinuxCaptureParser.parseHyprlandClients(cliData, displays: displays)
                    } else {
                        windows = []
                    }
                    let backend = findExecutable("grim") != nil ? "Wayland (grim/hyprland)" : "Wayland (hyprland)"
                    return ANAHostCaptureSources(
                        displays: displays,
                        windows: windows,
                        backend: backend,
                        permissionGranted: true
                    )
                }
            }

            // 3. Generic wlroots (`wlr-randr`)
            if let wlrRandr = findExecutable("wlr-randr"),
               let outData = runCommandStdout(wlrRandr, args: []),
               let outText = String(data: outData, encoding: .utf8) {
                let displays = ANALinuxCaptureParser.parseWlrRandr(outText)
                if !displays.isEmpty {
                    let backend = findExecutable("grim") != nil ? "Wayland (grim/wlr-randr)" : "Wayland (wlr-randr)"
                    return ANAHostCaptureSources(
                        displays: displays,
                        windows: [],
                        backend: backend,
                        permissionGranted: true
                    )
                }
            }

            let backend = findExecutable("grim") != nil ? "Wayland (grim)" : "Wayland"
            return ANAHostCaptureSources(
                displays: [ANAHostDisplay(index: 1, name: "Wayland Display", width: 0, height: 0, isPrimary: true)],
                windows: [],
                backend: backend,
                permissionGranted: true
            )
        }

        if isX11 {
            var displays: [ANAHostDisplay] = []
            if let xrandr = findExecutable("xrandr"),
               let outData = runCommandStdout(xrandr, args: ["--query"]),
               let outText = String(data: outData, encoding: .utf8) {
                displays = ANALinuxCaptureParser.parseXrandr(outText)
            }
            if displays.isEmpty {
                displays = [ANAHostDisplay(index: 1, name: "X11 Display", width: 0, height: 0, isPrimary: true)]
            }

            var windows: [ANAHostWindow] = []
            if let wmctrl = findExecutable("wmctrl") {
                if let outData = runCommandStdout(wmctrl, args: ["-lGx"]),
                   let outText = String(data: outData, encoding: .utf8) {
                    windows = ANALinuxCaptureParser.parseWmctrl(outText, includesWMClass: true, displays: displays)
                } else if let outData = runCommandStdout(wmctrl, args: ["-lG"]),
                          let outText = String(data: outData, encoding: .utf8) {
                    windows = ANALinuxCaptureParser.parseWmctrl(outText, includesWMClass: false, displays: displays)
                }
            }

            let backend: String
            if findExecutable("ffmpeg") != nil {
                backend = "X11 (ffmpeg x11grab)"
            } else if findExecutable("import") != nil {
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
        let resolved = try resolveTarget(configuration.target, in: sources)
        let env = ProcessInfo.processInfo.environment
        let isWayland = !(env["WAYLAND_DISPLAY"] ?? "").isEmpty
        let x11Display = env["DISPLAY"] ?? ""

        let initialSize: (width: Int, height: Int)? = (resolved.width > 0 && resolved.height > 0)
            ? (resolved.width, resolved.height)
            : nil

        // Prefer persistent `ffmpeg -f x11grab` raw RGBA stream on X11 when geometry is known!
        if !isWayland, !x11Display.isEmpty, let ffmpegPath = findExecutable("ffmpeg") {
            let srcX = resolved.window?.x ?? resolved.display?.x ?? 0
            let srcY = resolved.window?.y ?? resolved.display?.y ?? 0
            let srcW = resolved.width
            let srcH = resolved.height
            if srcW >= 32 && srcH >= 32 {
                return startFFmpegX11Stream(
                    ffmpegPath: ffmpegPath,
                    x11Display: x11Display,
                    x: srcX,
                    y: srcY,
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
            while !controller.isStopped {
                let startTime = Date()
                do {
                    let frame = try captureLinuxFrameSync(
                        resolved: resolved,
                        maxWidth: configuration.maxWidth,
                        maxHeight: configuration.maxHeight,
                        isWayland: isWayland
                    )
                    if controller.isStopped { break }
                    controller.yield(frame)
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
        sourceWidth: Int,
        sourceHeight: Int,
        configuration: ANAHostCaptureConfiguration
    ) -> ANAHostCaptureStream {
        let outSize = ANAPixelConverter.computeCaptureSize(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            maxWidth: configuration.maxWidth,
            maxHeight: configuration.maxHeight
        )
        let frameByteCount = outSize.width * outSize.height * 4
        let fpsString = String(format: "%.2f", max(0.5, min(30.0, configuration.framesPerSecond)))

        var args: [String] = [
            "-hide_banner",
            "-loglevel", "error",
            "-f", "x11grab",
            "-draw_mouse", configuration.showsCursor ? "1" : "0",
            "-framerate", fpsString,
            "-video_size", "\(sourceWidth)x\(sourceHeight)",
            "-i", "\(x11Display)+\(max(0, x)),\(max(0, y))",
        ]
        if outSize.width != sourceWidth || outSize.height != sourceHeight {
            args.append(contentsOf: ["-vf", "scale=\(outSize.width):\(outSize.height):flags=bilinear"])
        }
        args.append(contentsOf: [
            "-f", "rawvideo",
            "-pix_fmt", "rgba",
            "pipe:1",
        ])
        let ffmpegArgs = args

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
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpegPath)
            proc.arguments = ffmpegArgs
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
            } catch {
                controller.finish(throwing: ANAHostCaptureError.captureFailed("ffmpeg failed to launch: \(error.localizedDescription)"))
                return
            }
            controller.attach(process: proc)
            // Read errors while ffmpeg runs: it blocks once 64 KB of them are waiting.
            let errorTail = ChildErrorTail(reading: errPipe.fileHandleForReading)

            let readHandle = outPipe.fileHandleForReading
            var frameBuf = [UInt8]()
            frameBuf.reserveCapacity(frameByteCount)

            while !controller.isStopped {
                let chunk = readHandle.availableData
                if chunk.isEmpty {
                    break
                }
                frameBuf.append(contentsOf: chunk)
                while frameBuf.count >= frameByteCount {
                    let pixels = Array(frameBuf.prefix(frameByteCount))
                    frameBuf.removeFirst(frameByteCount)
                    if let img = try? ANARGBAImage(width: outSize.width, height: outSize.height, rgba: pixels) {
                        controller.yield(img)
                    }
                }
            }

            if proc.isRunning {
                proc.terminate()
            }
            proc.waitUntilExit()

            if !controller.isStopped && proc.terminationStatus != 0 {
                let errMsg = errorTail.finish()
                controller.finish(throwing: ANAHostCaptureError.captureFailed(
                    "ffmpeg x11grab exited \(proc.terminationStatus)\(errMsg.isEmpty ? "" : ": \(errMsg)")"
                ))
            } else {
                controller.finish(throwing: nil)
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

    // MARK: - Linux One-Shot Capture

    /// Capture a single frame on Linux strictly off Swift's cooperative thread pool.
    internal static func captureFrameLinux(
        target: ANAHostCaptureTarget,
        maxWidth: Int?,
        maxHeight: Int?
    ) async throws -> ANARGBAImage {
        let sources = try await listCaptureSourcesLinux()
        let resolved = try resolveTarget(target, in: sources)
        let isWayland = !(ProcessInfo.processInfo.environment["WAYLAND_DISPLAY"] ?? "").isEmpty

        return try await withCheckedThrowingContinuation { cont in
            linuxCaptureQueue.async {
                do {
                    let image = try captureLinuxFrameSync(
                        resolved: resolved,
                        maxWidth: maxWidth,
                        maxHeight: maxHeight,
                        isWayland: isWayland
                    )
                    cont.resume(returning: image)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Synchronous single-frame Linux capture executed strictly on a dedicated `DispatchQueue`.
    private static func captureLinuxFrameSync(
        resolved: ANAResolvedCaptureTarget,
        maxWidth: Int?,
        maxHeight: Int?,
        isWayland: Bool
    ) throws -> ANARGBAImage {
        if isWayland {
            // 1. Preferred fast path: `grim -t ppm -` (uncompressed binary P6 PPM directly over stdout, zero disk I/O).
            if let grim = findExecutable("grim") {
                var args: [String] = ["-t", "ppm"]
                if let win = resolved.window, win.width > 0 && win.height > 0 {
                    args.append(contentsOf: ["-g", "\(win.x),\(win.y) \(win.width)x\(win.height)"])
                } else if let disp = resolved.display, !disp.nativeID.isEmpty {
                    args.append(contentsOf: ["-o", disp.nativeID])
                }
                // Ask `grim` to downscale natively when capturing large monitors to smaller Classic Mac sizes.
                if resolved.width > 0 && resolved.height > 0, (maxWidth != nil || maxHeight != nil) {
                    let targetSize = ANAPixelConverter.computeCaptureSize(
                        sourceWidth: resolved.width,
                        sourceHeight: resolved.height,
                        maxWidth: maxWidth,
                        maxHeight: maxHeight
                    )
                    let scale = min(
                        Double(targetSize.width) / Double(resolved.width),
                        Double(targetSize.height) / Double(resolved.height)
                    )
                    if scale > 0.05 && scale < 0.98 {
                        args.append(contentsOf: ["-s", String(format: "%.4f", scale)])
                    }
                }
                args.append("-")

                if let ppmData = runCommandStdout(grim, args: args), !ppmData.isEmpty {
                    return try ANAPPMDecoder.decode(ppmData)
                }
            }

            // 2. Clean GNOME / KDE Wayland fallbacks when compositor does not implement `wlr-screencopy`.
            if let fallbackImage = try captureWaylandDesktopFallback() {
                return fallbackImage
            }

            throw ANAHostCaptureError.unsupportedPlatform(
                "Wayland capture failed. Install `grim` (for Sway/Hyprland/wlroots), or `spectacle`/`gnome-screenshot` on KDE/GNOME, or pass --image <png>."
            )
        }

        // X11 fast path 1: ImageMagick `import -window <id|root> ppm:-` (raw P6 PPM over stdout, zero disk I/O).
        if let importBin = findExecutable("import") {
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

        // X11 fast path 2: single-frame `ffmpeg -f x11grab -frames:v 1 -f rawvideo -pix_fmt rgba pipe:1`.
        if let ffmpegBin = findExecutable("ffmpeg"),
           let x11Display = ProcessInfo.processInfo.environment["DISPLAY"], !x11Display.isEmpty,
           resolved.width > 0 && resolved.height > 0 {
            let x = resolved.window?.x ?? resolved.display?.x ?? 0
            let y = resolved.window?.y ?? resolved.display?.y ?? 0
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
    private static func captureWaylandDesktopFallback() throws -> ANARGBAImage? {
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-ana-wl-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let candidates: [(bin: String, args: [String])] = [
            ("spectacle", ["-b", "-n", "-o", tmpURL.path]),
            ("gnome-screenshot", ["-f", tmpURL.path]),
        ]
        for cand in candidates {
            guard let path = findExecutable(cand.bin) else { continue }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = cand.args
            // Nobody reads this output, and a full pipe would block the tool for good.
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0,
                   let data = try? Data(contentsOf: tmpURL), !data.isEmpty {
                    return try ANAPNGDecoder.decode(data)
                }
            } catch {
                continue
            }
        }
        return nil
    }

    // MARK: - Subprocess Utilities

    private static func findExecutable(_ name: String) -> String? {
        let searchPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin")
            .split(separator: ":")
            .map(String.init)
        for dir in searchPaths where !dir.isEmpty {
            let full = dir.hasSuffix("/") ? "\(dir)\(name)" : "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }

    /// Runs a tool and returns what it printed, or nil when it fails or takes longer than `timeout`.
    /// Blocks, so call it on a dispatch queue only.
    static func runCommandStdout(
        _ executablePath: String,
        args: [String],
        timeout: DispatchTimeInterval = .seconds(10)
    ) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = args
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        // An unread pipe would fill up and block the tool.
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            // A tool that hangs, for example because the compositor doesn't answer, is ended. That also closes
            // the pipe, so the read below returns.
            let pid = proc.processIdentifier
            let watchdog = DispatchWorkItem { kill(pid, SIGKILL) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: watchdog)
            defer { watchdog.cancel() }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return proc.terminationReason == .exit && proc.terminationStatus == 0 ? data : nil
        } catch {
            return nil
        }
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
