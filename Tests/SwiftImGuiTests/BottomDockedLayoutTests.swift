// BottomDockedLayoutTests.swift
// SwiftImGuiTests
//
// Headless Dear ImGui layout tests verifying automatic intrinsic footer measurement,
// font-size scaling, multi-line wrapped localizations, dynamic empty<->non-empty footers,
// nested PlatinumGroupBox + BottomDockedLayout alignment, and zero-redraw idle purity.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Testing
@testable import SwiftImGui
import CImGui

@Suite("BottomDockedLayout Automatic Footer Sizing", .serialized)
@MainActor
struct BottomDockedLayoutTests {
    private func withImGui(
        fontSize: Float = 13.0,
        displaySize: ImVec2 = ImVec2(800, 600),
        _ body: () throws -> Void
    ) rethrows {
        BottomDockedLayout.resetCache()
        ImGuiBootstrap.configureContext(dpiScale: 1.0, showsMainWindow: true)
        let ctx = ImGui.GetCurrentContext()
        defer {
            ImGui.DestroyContext(ctx)
            BottomDockedLayout.resetCache()
        }

        let io = ImGui.GetIO()
        io.pointee.DisplaySize = displaySize
        io.pointee.DeltaTime = 1.0 / 60.0
        io.pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        io.pointee.AppFocused = true

        CImGui_LoadDefaultVectorFont(fontSize)
        try body()
    }

    /// What a test draws and measures, one frame after the other. Local variables that the nested closures
    /// change crash Swift 6.3.3 on macOS in optimized builds ("SendNonSendable").
    private final class Frame {
        var footerText = "Short link row"
        var showsError = false
        var contentH: Float = 0
        var contentMaxY: Float = 0
        var footerMinY: Float = 0
        var footerMaxY: Float = 0
        var availBottomY: Float = 0
        var availH: Float = 0
    }

    private func runFrame(@UIBuilder _ body: () -> Void) {
        ImGuiBootstrap.prepareFrame()
        ImGui.NewFrame()
        body()
        WindowFocusTracker.shared.endFrame()
        ImGui.Render()
    }

    @Test("Multi-line wrapped footer automatically shrinks expanding content above without overflow or overlap")
    func multiLineWrappedFooterShrinksContent() {
        withImGui(fontSize: 13.0) {
            let frame = Frame()

            @MainActor func renderStep() {
                runFrame {
                    ImGui.SetNextWindowPos(ImVec2(0, 0), ImGuiCond(ImGuiCond_Always.rawValue), ImVec2(0, 0))
                    ImGui.SetNextWindowSize(ImVec2(320, 300), ImGuiCond(ImGuiCond_Always.rawValue))
                    if ImGui.Begin("WrapTest", nil, ImGuiWindowFlags(ImGuiWindowFlags_NoDecoration.rawValue)) {
                        frame.availBottomY = ImGui.GetCursorScreenPos().y + ImGui.GetContentRegionAvail().y
                        BottomDockedLayout("##wrap_layout", spacing: 8, minContentHeight: 60) { contentH in
                            frame.contentH = contentH
                            ImGui.Dummy(ImVec2(280, contentH))
                            frame.contentMaxY = ImGui.GetItemRectMax().y
                        } footer: {
                            frame.footerMinY = ImGui.GetCursorScreenPos().y
                            TextWrapped(frame.footerText)
                            frame.footerMaxY = ImGui.GetItemRectMax().y
                        }
                    }
                    ImGui.End()
                }
            }

            // Settle 1-line footer
            renderStep()
            renderStep()
            let oneLineContentH = frame.contentH
            let oneLineFooterH = frame.footerMaxY - frame.footerMinY
            #expect(oneLineFooterH > 0)
            #expect(frame.footerMinY >= frame.contentMaxY + 7.5)
            #expect(frame.footerMaxY <= frame.availBottomY + 1.0)

            // Switch to a long localized multi-line footer
            frame.footerText = "Systemsoftware und Startdateien für PowerPC- und Apple-II-Computer herunterladen: NetBoot für Mac OS 9, Mac OS X Server 1.x, AppleShare 3.0, GS/OS System 6.0.1, ProDOS 8."
            renderStep()
            renderStep()
            let multiLineContentH = frame.contentH
            let multiLineFooterH = frame.footerMaxY - frame.footerMinY

            #expect(multiLineFooterH > oneLineFooterH * 2.0)
            #expect(multiLineContentH < oneLineContentH)
            #expect(abs((oneLineContentH - multiLineContentH) - (multiLineFooterH - oneLineFooterH)) <= 2.0)
            #expect(frame.footerMinY >= frame.contentMaxY + 7.5)
            #expect(frame.footerMaxY <= frame.availBottomY + 1.0)
        }
    }

    @Test("Larger font size automatically increases footer reservation and keeps content inside bounds")
    func largerFontSizeReservesExactHeight() {
        @MainActor func measureSettled(fontSize: Float) -> (contentH: Float, footerH: Float, contentMaxY: Float, footerMinY: Float, footerMaxY: Float, availBottomY: Float) {
            var contentH: Float = 0
            var contentMaxY: Float = 0
            var footerMinY: Float = 0
            var footerMaxY: Float = 0
            var availBottomY: Float = 0

            withImGui(fontSize: fontSize) {
                for _ in 0..<2 {
                    runFrame {
                        ImGui.SetNextWindowPos(ImVec2(0, 0), ImGuiCond(ImGuiCond_Always.rawValue), ImVec2(0, 0))
                        ImGui.SetNextWindowSize(ImVec2(480, 320), ImGuiCond(ImGuiCond_Always.rawValue))
                        if ImGui.Begin("FontTest", nil, ImGuiWindowFlags(ImGuiWindowFlags_NoDecoration.rawValue)) {
                            availBottomY = ImGui.GetCursorScreenPos().y + ImGui.GetContentRegionAvail().y
                            BottomDockedLayout("##font_layout", spacing: 8, minContentHeight: 60) { h in
                                contentH = h
                                ImGui.Dummy(ImVec2(440, h))
                                contentMaxY = ImGui.GetItemRectMax().y
                            } footer: {
                                footerMinY = ImGui.GetCursorScreenPos().y
                                TextWrapped("NetBoot images: NetBoot for Mac OS 9, Mac OS X Server 1.x")
                                footerMaxY = ImGui.GetItemRectMax().y
                            }
                        }
                        ImGui.End()
                    }
                }
            }
            return (contentH, footerMaxY - footerMinY, contentMaxY, footerMinY, footerMaxY, availBottomY)
        }

        let small = measureSettled(fontSize: 13.0)
        let large = measureSettled(fontSize: 22.0)

        #expect(large.footerH > small.footerH)
        #expect(large.contentH < small.contentH)
        #expect(large.footerMinY >= large.contentMaxY + 7.5)
        #expect(large.footerMaxY <= large.availBottomY + 1.0)
    }

    @Test("Dynamic footer appearing and disappearing settles cleanly with zero ImGui assertions and idle purity")
    func dynamicEmptyNonEmptyFooterAndIdlePurity() {
        withImGui(fontSize: 13.0) {
            let frame = Frame()

            @MainActor func renderStep() {
                runFrame {
                    ImGui.SetNextWindowPos(ImVec2(0, 0), ImGuiCond(ImGuiCond_Always.rawValue), ImVec2(0, 0))
                    ImGui.SetNextWindowSize(ImVec2(400, 300), ImGuiCond(ImGuiCond_Always.rawValue))
                    if ImGui.Begin("DynamicFooter", nil, ImGuiWindowFlags(ImGuiWindowFlags_NoDecoration.rawValue)) {
                        frame.availH = ImGui.GetContentRegionAvail().y
                        BottomDockedLayout("##dyn_layout", spacing: 8, minContentHeight: 60) { h in
                            frame.contentH = h
                            ImGui.Dummy(ImVec2(360, h))
                        } footer: {
                            if frame.showsError {
                                TextWrapped("Could not bind UDP port 67: Permission denied.")
                            }
                        }
                    }
                    ImGui.End()
                }
            }

            // 1. Empty footer: fills 100% of available height with zero redraws needed
            Application.beginAnimationFrameCycle()
            renderStep()
            #expect(frame.contentH == frame.availH.rounded(.down))
            #expect(Application.hasPendingRedraw == false)

            // 2. Error appears: schedules one settle redraw, then settles to zero redraws
            frame.showsError = true
            Application.beginAnimationFrameCycle()
            renderStep()
            #expect(Application.hasPendingRedraw == true)
            Application.beginAnimationFrameCycle()
            renderStep()
            #expect(frame.contentH < frame.availH.rounded(.down) - 16)
            #expect(Application.hasPendingRedraw == false)

            // 3. Error clears: transitions back cleanly with no SetCursorPos assert and returns to full height
            frame.showsError = false
            Application.beginAnimationFrameCycle()
            renderStep()
            #expect(Application.hasPendingRedraw == true)
            Application.beginAnimationFrameCycle()
            renderStep()
            #expect(frame.contentH == frame.availH.rounded(.down))
            #expect(Application.hasPendingRedraw == false)
        }
    }

    @Test("Nested BottomDockedLayout inside PlatinumGroupBox aligns group-box bottom identically across tabs")
    func nestedPlatinumGroupBoxAlignsIdentically() {
        withImGui(fontSize: 13.0) {
            @MainActor func measureTab(id: String, innerCaption: String?) -> (boxBottomY: Float, footerTopY: Float, innerTableH: Float) {
                var boxBottomY: Float = 0
                var footerTopY: Float = 0
                var innerTableH: Float = 0

                for _ in 0..<2 {
                    runFrame {
                        ImGui.SetNextWindowPos(ImVec2(0, 0), ImGuiCond(ImGuiCond_Always.rawValue), ImVec2(0, 0))
                        ImGui.SetNextWindowSize(ImVec2(540, 360), ImGuiCond(ImGuiCond_Always.rawValue))
                        if ImGui.Begin("NestedTabs", nil, ImGuiWindowFlags(ImGuiWindowFlags_NoDecoration.rawValue)) {
                            let innerW = ImGui.GetContentRegionAvail().x
                            BottomDockedLayout("##outer_\(id)", spacing: 8, minContentHeight: 120) { boxH in
                                PlatinumGroupBox("Files", width: innerW, height: boxH) {
                                    Text("Folder:")
                                    Spacing()
                                    BottomDockedLayout(
                                        "##inner_\(id)",
                                        spacing: 4,
                                        minContentHeight: 60,
                                        anchorFooterToBottom: false
                                    ) { tableH in
                                        innerTableH = tableH
                                        ImGui.Dummy(ImVec2(innerW - 20, tableH))
                                    } footer: {
                                        if let innerCaption {
                                            TextWrapped(innerCaption)
                                        }
                                    }
                                }
                                boxBottomY = ImGui.GetItemRectMax().y
                            } footer: {
                                footerTopY = ImGui.GetCursorScreenPos().y
                                Text("Bottom software links")
                            }
                        }
                        ImGui.End()
                    }
                }
                return (boxBottomY, footerTopY, innerTableH)
            }

            let tabWithoutCaption = measureTab(id: "ppc", innerCaption: nil)
            let tabWithTwoLineCaption = measureTab(
                id: "a2",
                innerCaption: "Place 'ProDOS16 Boot Blocks', 'Apple //e Boot Blocks', and 'ProDOS16 Image' in the Boot Folder. Paired AFP startup files are served from an A2FILES subfolder."
            )

            // Both tabs must have the EXACT same group-box bottom Y and gap to the footer links!
            #expect(abs(tabWithoutCaption.boxBottomY - tabWithTwoLineCaption.boxBottomY) <= 0.5)
            #expect(abs(tabWithoutCaption.footerTopY - tabWithTwoLineCaption.footerTopY) <= 0.5)
            #expect(tabWithTwoLineCaption.innerTableH < tabWithoutCaption.innerTableH - 20)
        }
    }
}
