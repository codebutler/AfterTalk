// SystemIconTextures.swift
// AfterTalkGUI
//
// Loads system icon PNGs from the resource bundle as Metal textures

import Foundation
import CImGui
import AfterTalkClient
import AFPProtocol
import PAPProtocol
import ClassicMacFormats
import Utilities

/// Pre-loaded system icon textures, created once at startup from bundled PNGs
@MainActor
final class SystemIconTextures {
    static let shared = SystemIconTextures()

    // App logo icons (Liquid Glass hybrid arrows, Light & Dark appearances)
    private(set) var aftertalk32: ImTextureID = ImTextureID_Invalid
    private(set) var aftertalk32Dark: ImTextureID = ImTextureID_Invalid
    private(set) var aftertalk128: ImTextureID = ImTextureID_Invalid
    private(set) var aftertalk128Dark: ImTextureID = ImTextureID_Invalid

    /// Returns the 32pt (@2x 64px) AfterTalk app icon matching the current appearance.
    func aftertalk32(dark: Bool) -> ImTextureID {
        if dark, aftertalk32Dark != ImTextureID_Invalid {
            return aftertalk32Dark
        }
        return aftertalk32
    }

    /// Returns the large (@2x 256px) AfterTalk app icon matching the current appearance.
    func aftertalk128(dark: Bool) -> ImTextureID {
        if dark, aftertalk128Dark != ImTextureID_Invalid {
            return aftertalk128Dark
        }
        return aftertalk128
    }

    // 32x32 icons
    private(set) var folder32: ImTextureID = ImTextureID_Invalid
    private(set) var document32: ImTextureID = ImTextureID_Invalid
    private(set) var application32: ImTextureID = ImTextureID_Invalid
    private(set) var controls32: ImTextureID = ImTextureID_Invalid
    private(set) var deskAccessory32: ImTextureID = ImTextureID_Invalid
    private(set) var suitcase32: ImTextureID = ImTextureID_Invalid
    private(set) var extension32: ImTextureID = ImTextureID_Invalid
    private(set) var openFolder32: ImTextureID = ImTextureID_Invalid
    private(set) var stop32: ImTextureID = ImTextureID_Invalid
    /// Drawn for 16 points: `stop32` blurs when it is made smaller.
    private(set) var stop16: ImTextureID = ImTextureID_Invalid
    private(set) var caution32: ImTextureID = ImTextureID_Invalid
    private(set) var appleShare32: ImTextureID = ImTextureID_Invalid
    private(set) var chooser32: ImTextureID = ImTextureID_Invalid
    private(set) var volume32: ImTextureID = ImTextureID_Invalid
    private(set) var fileSharing32: ImTextureID = ImTextureID_Invalid
    private(set) var appleTalk32: ImTextureID = ImTextureID_Invalid
    private(set) var tools32: ImTextureID = ImTextureID_Invalid
    private(set) var monitor32: ImTextureID = ImTextureID_Invalid
    private(set) var finder32: ImTextureID = ImTextureID_Invalid
    private(set) var devices32: ImTextureID = ImTextureID_Invalid
    private(set) var laserWriter32: ImTextureID = ImTextureID_Invalid
    private(set) var imageWriter32: ImTextureID = ImTextureID_Invalid
    private(set) var styleWriter32: ImTextureID = ImTextureID_Invalid
    private(set) var peers32: ImTextureID = ImTextureID_Invalid
    private(set) var peer32: ImTextureID = ImTextureID_Invalid
    private(set) var macSystem6_32: ImTextureID = ImTextureID_Invalid
    private(set) var macSystem7_32: ImTextureID = ImTextureID_Invalid
    private(set) var macOS9_32: ImTextureID = ImTextureID_Invalid
    // Vintage Mac & Apple IIgs hardware silhouettes (32x32 Platinum pixel art)
    private(set) var macCompact32: ImTextureID = ImTextureID_Invalid
    private var vintageHardware16: [VintageHardwareIcon: ImTextureID] = [:]
    private(set) var macPizzaBox32: ImTextureID = ImTextureID_Invalid
    private(set) var macDesktop32: ImTextureID = ImTextureID_Invalid
    private(set) var macBeigeTower32: ImTextureID = ImTextureID_Invalid
    private(set) var macAllInOne32: ImTextureID = ImTextureID_Invalid
    private(set) var macPowerBook32: ImTextureID = ImTextureID_Invalid
    private(set) var macIMacG3_32: ImTextureID = ImTextureID_Invalid
    private(set) var macIBook32: ImTextureID = ImTextureID_Invalid
    private(set) var macTowerG4_32: ImTextureID = ImTextureID_Invalid
    private(set) var macMiniG4_32: ImTextureID = ImTextureID_Invalid
    private(set) var appleIIgs32: ImTextureID = ImTextureID_Invalid
    private(set) var mcp32: ImTextureID = ImTextureID_Invalid
    private(set) var time32: ImTextureID = ImTextureID_Invalid
    private(set) var chat32: ImTextureID = ImTextureID_Invalid
    private(set) var macip32: ImTextureID = ImTextureID_Invalid
    private(set) var proxy32: ImTextureID = ImTextureID_Invalid
    private(set) var router32: ImTextureID = ImTextureID_Invalid
    private(set) var modem32: ImTextureID = ImTextureID_Invalid
    private(set) var remoteControl32: ImTextureID = ImTextureID_Invalid
    private(set) var remoteManagement32: ImTextureID = ImTextureID_Invalid
    private(set) var connect32: ImTextureID = ImTextureID_Invalid
    private(set) var utilities32: ImTextureID = ImTextureID_Invalid
    private(set) var networkMap32: ImTextureID = ImTextureID_Invalid

    // 32x32 50% checkerboard disabled icons (Classic Mac OS kTransformDisabled)
    private(set) var appleShare32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var laserWriter32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var peers32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var proxy32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var router32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var macip32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var time32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var chat32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var volume32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var modem32Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var mcp32Disabled: ImTextureID = ImTextureID_Invalid

    // 16x16 icons
    private(set) var folder16: ImTextureID = ImTextureID_Invalid
    private(set) var document16: ImTextureID = ImTextureID_Invalid
    private(set) var application16: ImTextureID = ImTextureID_Invalid
    private(set) var controls16: ImTextureID = ImTextureID_Invalid
    private(set) var deskAccessory16: ImTextureID = ImTextureID_Invalid
    private(set) var suitcase16: ImTextureID = ImTextureID_Invalid
    private(set) var extension16: ImTextureID = ImTextureID_Invalid
    private(set) var openFolder16: ImTextureID = ImTextureID_Invalid
    private(set) var caution16: ImTextureID = ImTextureID_Invalid
    private(set) var appleShare16: ImTextureID = ImTextureID_Invalid
    private(set) var chooser16: ImTextureID = ImTextureID_Invalid
    private(set) var volume16: ImTextureID = ImTextureID_Invalid
    private(set) var fileSharing16: ImTextureID = ImTextureID_Invalid
    private(set) var appleTalk16: ImTextureID = ImTextureID_Invalid
    private(set) var tools16: ImTextureID = ImTextureID_Invalid
    private(set) var monitor16: ImTextureID = ImTextureID_Invalid
    private(set) var finder16: ImTextureID = ImTextureID_Invalid
    private(set) var devices16: ImTextureID = ImTextureID_Invalid
    private(set) var laserWriter16: ImTextureID = ImTextureID_Invalid
    private(set) var imageWriter16: ImTextureID = ImTextureID_Invalid
    private(set) var styleWriter16: ImTextureID = ImTextureID_Invalid
    private(set) var peers16: ImTextureID = ImTextureID_Invalid
    private(set) var peer16: ImTextureID = ImTextureID_Invalid
    private(set) var mcp16: ImTextureID = ImTextureID_Invalid
    private(set) var time16: ImTextureID = ImTextureID_Invalid
    private(set) var chat16: ImTextureID = ImTextureID_Invalid
    private(set) var macip16: ImTextureID = ImTextureID_Invalid
    private(set) var proxy16: ImTextureID = ImTextureID_Invalid
    private(set) var router16: ImTextureID = ImTextureID_Invalid
    private(set) var modem16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteControl16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteManagement16: ImTextureID = ImTextureID_Invalid
    private(set) var gameLobby16: ImTextureID = ImTextureID_Invalid
    private(set) var mapTopDown16: ImTextureID = ImTextureID_Invalid
    private(set) var mapTopDown16Dark: ImTextureID = ImTextureID_Invalid
    private(set) var mapLeftRight16: ImTextureID = ImTextureID_Invalid
    private(set) var mapLeftRight16Dark: ImTextureID = ImTextureID_Invalid
    private(set) var mapZoomOut16: ImTextureID = ImTextureID_Invalid
    private(set) var mapZoomOut16Dark: ImTextureID = ImTextureID_Invalid
    private(set) var mapZoomFit16: ImTextureID = ImTextureID_Invalid
    private(set) var mapZoomFit16Dark: ImTextureID = ImTextureID_Invalid
    private(set) var mapZoomIn16: ImTextureID = ImTextureID_Invalid
    private(set) var mapZoomIn16Dark: ImTextureID = ImTextureID_Invalid

    func mapTopDown16(dark: Bool) -> ImTextureID { (dark && mapTopDown16Dark != ImTextureID_Invalid) ? mapTopDown16Dark : mapTopDown16 }
    func mapLeftRight16(dark: Bool) -> ImTextureID { (dark && mapLeftRight16Dark != ImTextureID_Invalid) ? mapLeftRight16Dark : mapLeftRight16 }
    func mapZoomOut16(dark: Bool) -> ImTextureID { (dark && mapZoomOut16Dark != ImTextureID_Invalid) ? mapZoomOut16Dark : mapZoomOut16 }
    func mapZoomFit16(dark: Bool) -> ImTextureID { (dark && mapZoomFit16Dark != ImTextureID_Invalid) ? mapZoomFit16Dark : mapZoomFit16 }
    func mapZoomIn16(dark: Bool) -> ImTextureID { (dark && mapZoomIn16Dark != ImTextureID_Invalid) ? mapZoomIn16Dark : mapZoomIn16 }

    // 16x16 Remote Control icon-only toolbar sprites (Classic Mac OS 9 Platinum pixel art)
    private(set) var remoteObserve16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteControlCursor16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteControlCursor16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var remoteCamera16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteCamera16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var remoteRecord16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteRecord16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var remoteStop16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteKeys16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteKeys16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var remoteClipboard16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteFlashNote16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteLock16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteUnlock16: ImTextureID = ImTextureID_Invalid
    private(set) var remoteActions16: ImTextureID = ImTextureID_Invalid

    // 16x16 50% checkerboard disabled icons (Classic Mac OS kTransformDisabled for compact toolbar)
    private(set) var appleShare16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var laserWriter16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var peers16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var proxy16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var router16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var macip16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var time16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var chat16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var volume16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var modem16Disabled: ImTextureID = ImTextureID_Invalid
    private(set) var mcp16Disabled: ImTextureID = ImTextureID_Invalid

    // Classic Mac 2x2 Dither canvas tile textures (128x128 tile of 4x4 repeating 2x2px stipple)
    static let ditherTileSize: Int = 128
    private(set) var ditherCanvasLight: ImTextureID = ImTextureID_Invalid
    private(set) var ditherCanvasDark: ImTextureID = ImTextureID_Invalid

    /// Returns the 128x128 Classic Mac 2x2 Dither tile texture for the active appearance.
    func ditherCanvas(dark: Bool) -> ImTextureID {
        dark ? ditherCanvasDark : ditherCanvasLight
    }

    private var loaded = false

    /// RGBA pixel data stored during loading for hit testing
    private var rgbaStore: [String: (rgba: [UInt8], width: Int, height: Int)] = [:]

    /// Call after Metal device is initialized (after Application() is created)
    func loadAll() {
        guard !loaded else { return }
        loaded = true

        aftertalk32 = loadIcon("aftertalk_32")
        aftertalk32Dark = loadIcon("aftertalk_32_dark")
        aftertalk128 = loadIcon("aftertalk_128")
        aftertalk128Dark = loadIcon("aftertalk_128_dark")

        folder32 = loadIcon("folder_32")
        document32 = loadIcon("document_32")
        application32 = loadIcon("application_32")
        controls32 = loadIcon("controls_32")
        deskAccessory32 = loadIcon("deskAccessory_32")
        suitcase32 = loadIcon("suitcase_32")
        extension32 = loadIcon("extension_32")
        stop32 = loadIcon("stop_32")
        stop16 = loadIcon("stop_16")
        caution32 = loadIcon("caution_32")
        appleShare32 = loadIcon("appleShare_32")
        chooser32 = loadIcon("chooser_32")
        volume32 = loadIcon("volume_32")
        fileSharing32 = loadIcon("fileSharing_32")
        appleTalk32 = loadIcon("appleTalk_32")
        tools32 = loadIcon("tools_32")
        monitor32 = loadIcon("monitor_32")
        finder32 = loadIcon("finder_32")
        devices32 = loadIcon("devices_32")
        laserWriter32 = loadIcon("laserWriter_32")
        imageWriter32 = loadIcon("imageWriter_32")
        styleWriter32 = loadIcon("styleWriter_32")
        peers32 = loadIcon("peers_32")
        peer32 = loadIcon("peer_32")
        macSystem6_32 = loadIcon("macSystem6_32")
        macSystem7_32 = loadIcon("macSystem7_32")
        macOS9_32 = loadIcon("macOS9_32")
        vintageHardware16 = Dictionary(uniqueKeysWithValues: VintageHardwareIcon.allCases.map { ($0, loadIcon($0.resourceName16)) })
        macCompact32 = loadIcon("macCompact_32")
        macPizzaBox32 = loadIcon("macPizzaBox_32")
        macDesktop32 = loadIcon("macDesktop_32")
        macBeigeTower32 = loadIcon("macBeigeTower_32")
        macAllInOne32 = loadIcon("macAllInOne_32")
        macPowerBook32 = loadIcon("macPowerBook_32")
        macIMacG3_32 = loadIcon("macIMacG3_32")
        macIBook32 = loadIcon("macIBook_32")
        macTowerG4_32 = loadIcon("macTowerG4_32")
        macMiniG4_32 = loadIcon("macMiniG4_32")
        appleIIgs32 = loadIcon("appleIIgs_32")
        mcp32 = loadIcon("mcp_32")
        time32 = loadIcon("time_32")
        chat32 = loadIcon("chat_32")
        macip32 = loadIcon("macip_32")
        proxy32 = loadIcon("proxy_32")
        router32 = loadIcon("router_32")
        modem32 = loadIcon("modem_32")
        remoteControl32 = loadIcon("remoteControl_32")
        remoteManagement32 = loadIcon("remoteManagement_32")
        connect32 = loadIcon("connect_32")
        utilities32 = loadIcon("utilities_32")
        networkMap32 = loadIcon("networkMap_32")

        // Classic Mac OS kTransformDisabled 50% checkerboard-masked 32x32 service icons
        appleShare32Disabled = loadCheckerboardDisabledIcon("appleShare_32")
        laserWriter32Disabled = loadCheckerboardDisabledIcon("laserWriter_32")
        peers32Disabled = loadCheckerboardDisabledIcon("peers_32")
        proxy32Disabled = loadCheckerboardDisabledIcon("proxy_32")
        router32Disabled = loadCheckerboardDisabledIcon("router_32")
        macip32Disabled = loadCheckerboardDisabledIcon("macip_32")
        time32Disabled = loadCheckerboardDisabledIcon("time_32")
        chat32Disabled = loadCheckerboardDisabledIcon("chat_32")
        volume32Disabled = loadCheckerboardDisabledIcon("volume_32")
        modem32Disabled = loadCheckerboardDisabledIcon("modem_32")
        mcp32Disabled = loadCheckerboardDisabledIcon("mcp_32")

        // Open folder: load the normal folder and apply the ttOpen silhouette transform
        if let (rgba, w, h) = loadIconRGBA("folder_32") {
            var transformed = Self.applyTransform(rgba, width: w, height: h, transform: .open)
            openFolder32 = transformed.withUnsafeMutableBufferPointer { ptr in
                CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(w), Int32(h))
            }
        }

        folder16 = loadIcon("folder_16")
        document16 = loadIcon("document_16")
        application16 = loadIcon("application_16")
        controls16 = loadIcon("controls_16")
        deskAccessory16 = loadIcon("deskAccessory_16")
        suitcase16 = loadIcon("suitcase_16")
        extension16 = loadIcon("extension_16")
        caution16 = loadIcon("caution_16")
        appleShare16 = loadIcon("appleShare_16")
        chooser16 = loadIcon("chooser_16")
        volume16 = loadIcon("volume_16")
        fileSharing16 = loadIcon("fileSharing_16")
        appleTalk16 = loadIcon("appleTalk_16")
        tools16 = loadIcon("tools_16")
        monitor16 = loadIcon("monitor_16")
        finder16 = loadIcon("finder_16")
        devices16 = loadIcon("devices_16")
        laserWriter16 = loadIcon("laserWriter_16")
        imageWriter16 = loadIcon("imageWriter_16")
        styleWriter16 = loadIcon("styleWriter_16")
        peers16 = loadIcon("peers_16")
        peer16 = loadIcon("peer_16")
        mcp16 = loadIcon("mcp_16")
        time16 = loadIcon("time_16")
        chat16 = loadIcon("chat_16")
        macip16 = loadIcon("macip_16")
        proxy16 = loadIcon("proxy_16")
        router16 = loadIcon("router_16")
        modem16 = loadIcon("modem_16")
        remoteControl16 = loadIcon("remoteControl_16")
        remoteManagement16 = loadIcon("remoteManagement_16")
        gameLobby16 = loadIcon("gameLobby_16")
        mapTopDown16 = loadIcon("mapTopDown_16")
        mapTopDown16Dark = loadIcon("mapTopDown_16_dark")
        mapLeftRight16 = loadIcon("mapLeftRight_16")
        mapLeftRight16Dark = loadIcon("mapLeftRight_16_dark")
        mapZoomOut16 = loadIcon("mapZoomOut_16")
        mapZoomOut16Dark = loadIcon("mapZoomOut_16_dark")
        mapZoomFit16 = loadIcon("mapZoomFit_16")
        mapZoomFit16Dark = loadIcon("mapZoomFit_16_dark")
        mapZoomIn16 = loadIcon("mapZoomIn_16")
        mapZoomIn16Dark = loadIcon("mapZoomIn_16_dark")

        // 16x16 Remote Control icon-only toolbar sprites
        remoteObserve16 = loadIcon("remoteObserve_16")
        remoteControlCursor16 = loadIcon("remoteControlCursor_16")
        remoteControlCursor16Disabled = loadCheckerboardDisabledIcon("remoteControlCursor_16")
        remoteCamera16 = loadIcon("remoteCamera_16")
        remoteCamera16Disabled = loadCheckerboardDisabledIcon("remoteCamera_16")
        remoteRecord16 = loadIcon("remoteRecord_16")
        remoteRecord16Disabled = loadCheckerboardDisabledIcon("remoteRecord_16")
        remoteStop16 = loadIcon("remoteStop_16")
        remoteKeys16 = loadIcon("remoteKeys_16")
        remoteKeys16Disabled = loadCheckerboardDisabledIcon("remoteKeys_16")
        remoteClipboard16 = loadIcon("remoteClipboard_16")
        remoteFlashNote16 = loadIcon("remoteFlashNote_16")
        remoteLock16 = loadIcon("remoteLock_16")
        remoteUnlock16 = loadIcon("remoteUnlock_16")
        remoteActions16 = loadIcon("remoteActions_16")

        // Classic Mac OS kTransformDisabled 50% checkerboard-masked 16x16 service icons
        appleShare16Disabled = loadCheckerboardDisabledIcon("appleShare_16")
        laserWriter16Disabled = loadCheckerboardDisabledIcon("laserWriter_16")
        peers16Disabled = loadCheckerboardDisabledIcon("peers_16")
        proxy16Disabled = loadCheckerboardDisabledIcon("proxy_16")
        router16Disabled = loadCheckerboardDisabledIcon("router_16")
        macip16Disabled = loadCheckerboardDisabledIcon("macip_16")
        time16Disabled = loadCheckerboardDisabledIcon("time_16")
        chat16Disabled = loadCheckerboardDisabledIcon("chat_16")
        volume16Disabled = loadCheckerboardDisabledIcon("volume_16")
        modem16Disabled = loadCheckerboardDisabledIcon("modem_16")
        mcp16Disabled = loadCheckerboardDisabledIcon("mcp_16")

        // Open folder 16: apply ttOpen silhouette transform
        if let (rgba, w, h) = loadIconRGBA("folder_16") {
            var transformed = Self.applyTransform(rgba, width: w, height: h, transform: .open)
            openFolder16 = transformed.withUnsafeMutableBufferPointer { ptr in
                CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(w), Int32(h))
            }
        }

        // Classic Mac 2x2 Dither canvas background tiles (Light #E8E8EE / Dark #1F212A, ~3.2% contrast stipple)
        ditherCanvasLight = Self.makeDitherTileTexture(
            size: Self.ditherTileSize,
            base: (0xE8, 0xE8, 0xEE),
            stipple: (0xE0, 0xE0, 0xE6)
        )
        ditherCanvasDark = Self.makeDitherTileTexture(
            size: Self.ditherTileSize,
            base: (0x1F, 0x21, 0x2A),
            stipple: (0x26, 0x28, 0x31)
        )
    }

    /// Creates a crisp repeating 2x2 pixel checkerboard texture (4x4 period) for the Network Map canvas.
    private static func makeDitherTileTexture(
        size: Int,
        base: (UInt8, UInt8, UInt8),
        stipple: (UInt8, UInt8, UInt8)
    ) -> ImTextureID {
        var rgba = [UInt8](repeating: 0xFF, count: size * size * 4)
        for y in 0..<size {
            let cy = (y >> 1) & 1
            for x in 0..<size {
                let cx = (x >> 1) & 1
                let col = (cx ^ cy) == 1 ? stipple : base
                let idx = (y * size + x) * 4
                rgba[idx] = col.0
                rgba[idx + 1] = col.1
                rgba[idx + 2] = col.2
                rgba[idx + 3] = 0xFF
            }
        }
        return rgba.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(size), Int32(size))
        }
    }

    /// Returns the 32x32 Classic Mac Platinum hardware silhouette texture for any `VintageHardwareIcon`.
    func vintageHardwareIcon32(for icon: VintageHardwareIcon) -> ImTextureID {
        let tex: ImTextureID
        switch icon {
        case .macCompact: tex = macCompact32
        case .macPizzaBox: tex = macPizzaBox32
        case .macDesktop: tex = macDesktop32
        case .macBeigeTower: tex = macBeigeTower32
        case .macAllInOne: tex = macAllInOne32
        case .macPowerBook: tex = macPowerBook32
        case .macIMacG3: tex = macIMacG3_32
        case .macIBook: tex = macIBook32
        case .macTowerG4: tex = macTowerG4_32
        case .macMiniG4: tex = macMiniG4_32
        case .appleIIgs: tex = appleIIgs32
        case .laserWriter: tex = laserWriter32
        case .imageWriter: tex = imageWriter32
        case .styleWriter: tex = styleWriter32
        }
        if tex != ImTextureID_Invalid { return tex }
        return icon.category == .printers ? laserWriter32 : macSystem7_32
    }

    /// The same pictures drawn for lists, 16x16. A Mac of an unknown model is a compact one.
    func vintageHardwareIcon16(for icon: VintageHardwareIcon?) -> ImTextureID {
        vintageHardware16[icon ?? .macCompact] ?? ImTextureID_Invalid
    }

    /// Returns the 32x32 or 16x16 Classic Mac Platinum printer icon for a `ClassicPrinterType`
    /// (ImageWriter II / LQ dot-matrix, StyleWriter / DeskWriter inkjet, or LaserWriter PostScript).
    func printerIcon(for printerType: ClassicPrinterType, large: Bool) -> ImTextureID {
        switch printerType {
        case .imageWriterII, .imageWriterLQ:
            let tex = large ? imageWriter32 : imageWriter16
            if tex != ImTextureID_Invalid { return tex }
            return large ? laserWriter32 : laserWriter16
        case .deskWriter, .styleWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .colorStyleWriter6500:
            let tex = large ? styleWriter32 : styleWriter16
            if tex != ImTextureID_Invalid { return tex }
            if styleWriter32 != ImTextureID_Invalid { return styleWriter32 }
            return large ? laserWriter32 : laserWriter16
        case .laserWriter, .laserWriter300:
            return large ? laserWriter32 : laserWriter16
        }
    }

    /// Returns the 32x32 or 16x16 Classic Mac Platinum printer icon matching an AppleTalk NBP type string
    /// (ImageWriter / LQ -> ImageWriter icon; StyleWriter / DeskWriter / GrayShare -> StyleWriter icon;
    /// LaserWriter -> LaserWriter icon).
    func printerIcon(forNBPType nbpType: String, large: Bool) -> ImTextureID {
        if let printerType = ClassicPrinterType.from(nbpType: nbpType) {
            return printerIcon(for: printerType, large: large)
        }
        if NetworkMapSnapshot.isImageWriterNBPType(nbpType) {
            let tex = large ? imageWriter32 : imageWriter16
            if tex != ImTextureID_Invalid { return tex }
        }
        if VintageHardwareIconCatalog.isStyleWriterOrDeskWriterNBPType(nbpType) {
            let tex = large ? styleWriter32 : styleWriter16
            if tex != ImTextureID_Invalid { return tex }
            if styleWriter32 != ImTextureID_Invalid { return styleWriter32 }
        }
        return large ? laserWriter32 : laserWriter16
    }

    /// Returns the 32x32 full-color icon when a toolbar service is running/starting,
    /// or the Classic Mac OS `kTransformDisabled` 50% checkerboard icon when stopped.
    func serviceIcon32(for service: ToolbarServiceButton, active: Bool) -> ImTextureID {
        switch service {
        case .appleShare: return active ? appleShare32 : appleShare32Disabled
        case .printing: return active ? laserWriter32 : laserWriter32Disabled
        case .peers: return active ? peers32 : peers32Disabled
        case .proxy: return active ? proxy32 : proxy32Disabled
        case .router: return active ? router32 : router32Disabled
        case .macIP: return active ? macip32 : macip32Disabled
        case .time: return active ? time32 : time32Disabled
        case .chat: return active ? chat32 : chat32Disabled
        case .netBoot: return active ? volume32 : volume32Disabled
        case .dialIn: return active ? modem32 : modem32Disabled
        case .mcp: return active ? mcp32 : mcp32Disabled
        }
    }

    /// Returns the 16x16 full-color icon when a compact toolbar service is running/starting,
    /// or the Classic Mac OS `kTransformDisabled` 50% checkerboard icon when stopped.
    func serviceIcon16(for service: ToolbarServiceButton, active: Bool = true) -> ImTextureID {
        switch service {
        case .appleShare: return active ? appleShare16 : appleShare16Disabled
        case .printing: return active ? laserWriter16 : laserWriter16Disabled
        case .peers: return active ? peers16 : peers16Disabled
        case .proxy: return active ? proxy16 : proxy16Disabled
        case .router: return active ? router16 : router16Disabled
        case .macIP: return active ? macip16 : macip16Disabled
        case .time: return active ? time16 : time16Disabled
        case .chat: return active ? chat16 : chat16Disabled
        case .netBoot: return active ? volume16 : volume16Disabled
        case .dialIn: return active ? modem16 : modem16Disabled
        case .mcp: return active ? mcp16 : mcp16Disabled
        }
    }

    /// Get the appropriate fallback icon for a file info entry
    func textureFor(item: AFPFileInfo, large: Bool, transform: IconTransform = []) -> ImTextureID {
        if item.isDirectory {
            if transform.contains(.open) {
                return large ? openFolder32 : openFolder16
            }
            return large ? folder32 : folder16
        }

        if let fi = item.finderInfo {
            let typeStr = fi.fileType.stringValue
            switch typeStr {
            case "APPL":
                return large ? application32 : application16
            case "INIT":
                return large ? extension32 : extension16
            case "cdev", "DFIL":
                return large ? deskAccessory32 : deskAccessory16
            case "FFIL", "sfil":
                return large ? suitcase32 : suitcase16
            default:
                break
            }
        }

        return large ? document32 : document16
    }

    // MARK: - PNG Loading

    /// Load a PNG from the Icons resource bundle and create a GPU texture
    private func loadIcon(_ name: String) -> ImTextureID {
        guard let (rgba, w, h) = loadIconRGBA(name) else { return ImTextureID_Invalid }
        rgbaStore[name] = (rgba, w, h)
        return rgba.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(w), Int32(h))
        }
    }

    /// Create a Classic Mac OS `kTransformDisabled` 50% checkerboard-masked GPU texture
    /// from an already-loaded (or bundled) icon PNG.
    private func loadCheckerboardDisabledIcon(_ name: String) -> ImTextureID {
        guard let source = rgbaStore[name] ?? loadIconRGBA(name) else { return ImTextureID_Invalid }
        let masked = Self.applyCheckerboardDisabledMask(source.rgba, width: source.width, height: source.height)
        return masked.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(source.width), Int32(source.height))
        }
    }

    /// Applies the Classic Mac OS `kTransformDisabled` 50% checkerboard alpha mask:
    /// every odd pixel `((x + y) & 1) == 1` becomes fully transparent (`rgba = 0, 0, 0, 0`),
    /// leaving even icon pixels crisp and completely untouched with zero chrome bleed.
    static func applyCheckerboardDisabledMask(_ rgba: [UInt8], width: Int, height: Int) -> [UInt8] {
        var result = rgba
        for y in 0..<height {
            for x in 0..<width where ((x + y) & 1) == 1 {
                let i = (y * width + x) * 4
                if i + 3 < result.count {
                    result[i] = 0
                    result[i + 1] = 0
                    result[i + 2] = 0
                    result[i + 3] = 0
                }
            }
        }
        return result
    }

    /// Get RGBA pixel data for a system icon (for hit testing)
    func getRGBA(for item: AFPFileInfo, large: Bool) -> (rgba: [UInt8], width: Int, height: Int)? {
        let name = systemIconName(for: item, large: large)
        return rgbaStore[name]
    }

    private func systemIconName(for item: AFPFileInfo, large: Bool) -> String {
        let suffix = large ? "32" : "16"
        if item.isDirectory { return "folder_\(suffix)" }
        if let fi = item.finderInfo {
            switch fi.fileType.stringValue {
            case "APPL": return "application_\(suffix)"
            case "INIT": return "extension_\(suffix)"
            case "cdev", "DFIL": return "deskAccessory_\(suffix)"
            case "FFIL", "sfil": return "suitcase_\(suffix)"
            default: break
            }
        }
        return "document_\(suffix)"
    }

    /// Load a PNG from the Icons resource bundle as RGBA pixel data
    private func loadIconRGBA(_ name: String) -> (rgba: [UInt8], width: Int, height: Int)? {
        PlatformBridge.loadBundledIconRGBA(named: name)
    }

    // MARK: - Icon Transforms (per ICON_TRANSFORM_SPEC.md)

    /// Apply icon transforms per the Icon Utilities spec.
    /// Base transforms (open/disabled) are applied first, then selected on top.
    /// Note: selected is typically handled via ImGui tint, so this is mainly
    /// for open/disabled pixel transforms.
    static func applyTransform(_ rgba: [UInt8], width: Int, height: Int, transform: IconTransform) -> [UInt8] {
        guard !transform.isEmpty else { return rgba }
        var result = rgba

        if transform.contains(.open) {
            // ttOpen: silhouette with fixed CLUT -20233 colors (do NOT vary with theme)
            let dark:  (r: UInt8, g: UInt8, b: UInt8) = (0x33, 0x33, 0x99)  // CLUT index 4
            let light: (r: UInt8, g: UInt8, b: UInt8) = (0xCC, 0xCC, 0xFF)  // CLUT index 1
            result = applySilhouetteTransform(result, width: width, height: height,
                                              dark: dark, light: light)
        } else if transform.contains(.disabled) {
            // ttDisabled: silhouette with gray checkerboard + black outline
            let dark:  (r: UInt8, g: UInt8, b: UInt8) = (0x88, 0x88, 0x88)
            let light: (r: UInt8, g: UInt8, b: UInt8) = (0xCC, 0xCC, 0xCC)
            result = applySilhouetteTransform(result, width: width, height: height,
                                              dark: dark, light: light)
        }

        if transform.contains(.selected) {
            result = applySelectedTransform(result, width: width, height: height)
        }

        return result
    }

    /// ttOpen/ttDisabled silhouette: replace icon pixels with mask shape filled
    /// with checkerboard dither of dark/light colors + 1px black outline on edges.
    private static func applySilhouetteTransform(
        _ rgba: [UInt8], width: Int, height: Int,
        dark: (r: UInt8, g: UInt8, b: UInt8),
        light: (r: UInt8, g: UInt8, b: UInt8)
    ) -> [UInt8] {
        var result = rgba

        // Step 1: fill mask shape with checkerboard dither
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                guard result[i + 3] > 0 else { continue }
                if (x + y) % 2 == 0 {
                    result[i]     = dark.r
                    result[i + 1] = dark.g
                    result[i + 2] = dark.b
                } else {
                    result[i]     = light.r
                    result[i + 1] = light.g
                    result[i + 2] = light.b
                }
                result[i + 3] = 255
            }
        }

        // Step 2: 1px black outline — visible pixels adjacent to transparent
        // Build edge mask first, then apply (avoids order-dependent overwrite)
        var isEdge = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                guard result[i + 3] > 0 else { continue }
                let neighbors: [(Int, Int)] = [(x-1, y), (x+1, y), (x, y-1), (x, y+1)]
                for (nx, ny) in neighbors {
                    if nx < 0 || nx >= width || ny < 0 || ny >= height {
                        isEdge[y * width + x] = true
                        break
                    }
                    let ni = (ny * width + nx) * 4
                    if result[ni + 3] == 0 {
                        isEdge[y * width + x] = true
                        break
                    }
                }
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                guard isEdge[y * width + x] else { continue }
                let i = (y * width + x) * 4
                result[i]     = 0  // R
                result[i + 1] = 0  // G
                result[i + 2] = 0  // B
            }
        }

        return result
    }

    /// ttSelected: darken all visible pixels by multiplying each channel by 0.45.
    private static func applySelectedTransform(_ rgba: [UInt8], width: Int, height: Int) -> [UInt8] {
        var result = rgba
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                guard result[i + 3] > 0 else { continue }
                result[i]     = UInt8(Float(result[i])     * 0.45)
                result[i + 1] = UInt8(Float(result[i + 1]) * 0.45)
                result[i + 2] = UInt8(Float(result[i + 2]) * 0.45)
            }
        }
        return result
    }
}
