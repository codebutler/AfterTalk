// HeadlessCaptureTests.swift
// SwiftImGuiTests
//
// Unit tests for headless offscreen Metal screenshot capture detection,
// offscreen MTLTexture descriptor configuration, and headless active-focus
// rendering with zero NSWindows.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Testing
@testable import SwiftImGui
import CImGui

#if os(macOS)
import AppKit
import ImageIO
import Metal
#endif

@Suite("Headless Offscreen Metal Capture", .serialized)
@MainActor
struct HeadlessCaptureTests {
    @Test("Headless capture mode detection respects AFTERTALK_CAPTURE_DIR, AFTERTALK_IDLE_PURITY_CHECK, and AFTERTALK_VISIBLE_CAPTURE opt-out")
    func headlessCaptureDetection() {
        // Default interactive launch: not capturing, not headless
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: [:]) == false)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: [:]) == false)
        #expect(HeadlessCaptureConfig.effectiveBackingScale(screenScale: 1.0, environment: [:]) == 1.0)
        #expect(HeadlessCaptureConfig.effectiveBackingScale(screenScale: 2.0, environment: [:]) == 2.0)

        // Empty AFTERTALK_CAPTURE_DIR does not activate capture mode
        let emptyDir = ["AFTERTALK_CAPTURE_DIR": ""]
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: emptyDir) == false)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: emptyDir) == false)

        // Non-empty AFTERTALK_CAPTURE_DIR activates headless mode with 2x Retina scale
        let captureEnv = ["AFTERTALK_CAPTURE_DIR": "/tmp/headless-shots"]
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: captureEnv) == true)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: captureEnv) == true)
        #expect(HeadlessCaptureConfig.effectiveBackingScale(screenScale: 1.0, environment: captureEnv) == 2.0)

        // AFTERTALK_IDLE_PURITY_CHECK=1 activates headless mode with 2x Retina scale
        let purityEnv = ["AFTERTALK_IDLE_PURITY_CHECK": "1"]
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: purityEnv) == true)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: purityEnv) == true)
        #expect(HeadlessCaptureConfig.effectiveBackingScale(screenScale: 1.0, environment: purityEnv) == 2.0)

        // AFTERTALK_IDLE_PURITY_CHECK=0 does not activate capture mode
        let purityOffEnv = ["AFTERTALK_IDLE_PURITY_CHECK": "0"]
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: purityOffEnv) == false)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: purityOffEnv) == false)

        // AFTERTALK_VISIBLE_CAPTURE=1 opts out of headless mode while keeping capture active
        let visibleCaptureEnv = [
            "AFTERTALK_CAPTURE_DIR": "/tmp/visible-shots",
            "AFTERTALK_VISIBLE_CAPTURE": "1",
        ]
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: visibleCaptureEnv) == true)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: visibleCaptureEnv) == false)
        #expect(HeadlessCaptureConfig.effectiveBackingScale(screenScale: 1.0, environment: visibleCaptureEnv) == 1.0)

        let visiblePurityEnv = [
            "AFTERTALK_IDLE_PURITY_CHECK": "1",
            "AFTERTALK_VISIBLE_CAPTURE": "1",
        ]
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: visiblePurityEnv) == true)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: visiblePurityEnv) == false)

        // AFTERTALK_VISIBLE_CAPTURE=1 alone does not enable capture
        let visibleOnlyEnv = ["AFTERTALK_VISIBLE_CAPTURE": "1"]
        #expect(HeadlessCaptureConfig.isCaptureOrCheckActive(environment: visibleOnlyEnv) == false)
        #expect(HeadlessCaptureConfig.isHeadlessCaptureMode(environment: visibleOnlyEnv) == false)
    }

    #if os(macOS)
    @Test("Offscreen Metal texture descriptor uses 2x Retina BGRA8Unorm with appropriate storage mode")
    func offscreenTextureDescriptor() {
        let unifiedDesc = HeadlessCaptureConfig.makeOffscreenTextureDescriptor(
            logicalWidth: 640,
            logicalHeight: 440,
            scale: HeadlessCaptureConfig.headlessRetinaScale,
            hasUnifiedMemory: true
        )
        #expect(unifiedDesc.pixelFormat == .bgra8Unorm)
        #expect(unifiedDesc.width == 1280)
        #expect(unifiedDesc.height == 880)
        #expect(unifiedDesc.mipmapLevelCount == 1)
        #expect(unifiedDesc.usage == [.renderTarget, .shaderRead])
        #expect(unifiedDesc.storageMode == .shared)

        let discreteDesc = HeadlessCaptureConfig.makeOffscreenTextureDescriptor(
            logicalWidth: 320,
            logicalHeight: 200,
            scale: 2.0,
            hasUnifiedMemory: false
        )
        #expect(discreteDesc.pixelFormat == .bgra8Unorm)
        #expect(discreteDesc.width == 640)
        #expect(discreteDesc.height == 400)
        #expect(discreteDesc.usage == [.renderTarget, .shaderRead])
        #expect(discreteDesc.storageMode == .managed)

        // Clamps degenerate dimensions safely to >= 1x1
        let clampedDesc = HeadlessCaptureConfig.makeOffscreenTextureDescriptor(
            logicalWidth: 0,
            logicalHeight: -10,
            scale: 0.5,
            hasUnifiedMemory: true
        )
        #expect(clampedDesc.width == 1)
        #expect(clampedDesc.height == 1)
    }

    @Test("Headless MacNativeWindowHost renders 2x Retina offscreen Metal textures with active focus and zero NSWindows")
    func headlessMacNativeWindowHostActiveFocusAndOffscreenSnapshot() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return
        }

        let initialNSWindowCount = NSApp?.windows.count ?? 0
        let scale = HeadlessCaptureConfig.headlessRetinaScale

        ImGui_ImplMetal_Bridge_SetDevice(Unmanaged.passUnretained(device).toOpaque())

        guard let sharedAtlas = CImGui_CreateSharedFontAtlas(),
              let rootCtx = ImGuiBootstrap.configureContext(
                dpiScale: scale,
                showsMainWindow: false,
                sharedFontAtlas: sharedAtlas,
                nativeWindowMode: true,
                iniFilename: nil
              ) else {
            Issue.record("Failed to configure shared font atlas / root ImGuiContext")
            return
        }
        CImGui_LoadDefaultVectorFont(13.0 * scale)

        let host = MacNativeWindowHost(
            device: device,
            commandQueue: commandQueue,
            dpiScale: scale,
            isHeadless: true
        )
        NativeWindowManager.shared.start(
            host: host,
            rootContext: rootCtx,
            sharedFontAtlas: sharedAtlas,
            iniFilename: nil
        )
        defer {
            NativeWindowManager.shared.stop()
            host.shutdown()
            ImGui.DestroyContext(rootCtx)
            CImGui_DestroySharedFontAtlas(sharedAtlas)
        }

        #expect(host.isHeadless == true)
        #expect(host.isAppActive == true)

        func stepFrame(showSecondWindow: Bool) {
            ImGuiBootstrap.prepareFrame()
            NativeWindowManager.shared.beginFrame()
            UIBuilder.render {
                Window("Primary###headless_primary", size: ImVec2(320, 200)) {
                    Text("Headless Primary Window")
                }
                if showSecondWindow {
                    Window("Secondary###headless_secondary", size: ImVec2(280, 160)) {
                        Text("Headless Secondary Window")
                    }
                }
            }
            WindowFocusTracker.shared.endFrame()
            NativeWindowManager.shared.endFrame()
        }

        // Frame 1 & 2: Primary window opens and receives logical active focus
        stepFrame(showSecondWindow: false)
        stepFrame(showSecondWindow: false)

        let primary = try #require(host.handle(forKey: "###headless_primary"))
        #expect(primary.window == nil)
        #expect(primary.metalView == nil)
        #expect(primary.isVisible == true)
        #expect(host.focusedWindowKey == "###headless_primary")
        #expect(primary.hitTestMetrics.isActive == true)
        #expect(primary.offscreenTexture?.width == 640)
        #expect(primary.offscreenTexture?.height == 400)
        #expect(primary.offscreenTexture?.pixelFormat == .bgra8Unorm)

        // Open Secondary window -> Secondary takes logical focus; Primary becomes inactive
        stepFrame(showSecondWindow: true)
        stepFrame(showSecondWindow: true)

        let secondary = try #require(host.handle(forKey: "###headless_secondary"))
        #expect(secondary.window == nil)
        #expect(secondary.metalView == nil)
        #expect(host.focusedWindowKey == "###headless_secondary")
        #expect(secondary.hitTestMetrics.isActive == true)
        #expect(primary.hitTestMetrics.isActive == false)

        // Programmatically focus Primary again -> active pinstripe chrome follows Primary
        SetWindowFocus.now("###headless_primary")
        stepFrame(showSecondWindow: true)
        stepFrame(showSecondWindow: true)
        #expect(host.focusedWindowKey == "###headless_primary")
        #expect(primary.hitTestMetrics.isActive == true)
        #expect(secondary.hitTestMetrics.isActive == false)

        // Capture focused-only offscreen Retina PNG and verify valid 2x dimensions
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-metal-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var snapshotCompleted = false
        NativeWindowManager.shared.requestSnapshot(to: tempURL, focusedOnly: true) {
            snapshotCompleted = true
        }
        stepFrame(showSecondWindow: true)

        #expect(snapshotCompleted == true)
        #expect(FileManager.default.fileExists(atPath: tempURL.path) == true)

        let imageSource = try #require(CGImageSourceCreateWithURL(tempURL as CFURL, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        // Primary window is 320x200pt + 28pt padding on each side = 376x256pt -> 752x512px at 2x Retina
        #expect(cgImage.width == 752)
        #expect(cgImage.height == 512)

        // Confirm zero NSWindows were created or shown during the entire headless run
        #expect((NSApp?.windows.count ?? 0) == initialNSWindowCount)
    }
    #endif
}
