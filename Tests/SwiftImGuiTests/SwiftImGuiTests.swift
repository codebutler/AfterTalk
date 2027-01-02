// Import FoundationEssentials on Linux so Swift 6.2.3/6.2.4 does not synthesize the
// `_Testing_Foundation` cross-import overlay under C++ interop into the shared module cache
// (which breaks non-C++ test targets like `SharedTests` when compiled in the same build).
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Testing
import SwiftImGui

// MARK: - Headless ImGui Test Harness

/// Runs `body` inside a fresh, isolated, GPU-free Dear ImGui v1.93.1 context
/// with Classic Mac OS 9 Platinum styling and the default vector font loaded.
@MainActor
private func withHeadlessImGuiContext(
    displaySize: ImVec2 = ImVec2(1280, 720),
    dpiScale: Float = 1.0,
    _ body: () throws -> Void
) rethrows {
    ImGuiBootstrap.configureContext(dpiScale: dpiScale, showsMainWindow: true)
    let ctx = ImGui.GetCurrentContext()
    defer {
        ImGui.DestroyContext(ctx)
    }

    // Single-window headless mode with on-demand CPU font rasterization.
    let io = ImGui.GetIO()
    io.pointee.DisplaySize = displaySize
    io.pointee.DeltaTime = 1.0 / 60.0
    io.pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
    io.pointee.AppFocused = true

    CImGui_LoadDefaultVectorFont(13.0)

    try body()
}

/// Executes a single complete headless ImGui frame (`prepareFrame` -> `NewFrame` -> `body` -> `Render`).
/// Any unbalanced style/clip/ID/disabled/item-flag stack triggers Dear ImGui's internal assertions on `Render()`.
@MainActor
private func runHeadlessFrame(@UIBuilder _ body: () -> Void) {
    ImGuiBootstrap.prepareFrame()
    ImGui.NewFrame()
    body()
    WindowFocusTracker.shared.endFrame()
    ImGui.Render()
}

// MARK: - Binding & DeferredActionQueue Tests

@Suite("SwiftImGui Binding & Deferred Actions", .serialized)
@MainActor
struct BindingAndDeferredQueueTests {
    private struct Person: Equatable {
        var name: String
        var age: Int
    }

    @Test("Binding get/set, constant, keyPath projection, and pointer writeback")
    func bindingOperations() {
        var person = Person(name: "Macintosh", age: 40)
        let binding = Binding(get: { person }, set: { person = $0 })

        #expect(binding.value == Person(name: "Macintosh", age: 40))

        // Dynamic member projection
        let nameBinding = binding.name
        nameBinding.value = "Quadra 800"
        #expect(person.name == "Quadra 800")

        // Pointer writeback
        let ageBinding = binding.age
        let returned: Int = ageBinding.withUnsafeMutablePointer { ptr in
            ptr.pointee += 2
            return ptr.pointee
        }
        #expect(returned == 42)
        #expect(person.age == 42)

        // Constant binding ignores writes
        let constant = Binding.constant("Fixed")
        constant.value = "Ignored"
        #expect(constant.value == "Fixed")
    }

    @Test("Equatable Binding.withUnsafeMutablePointer and setIfChanged skip setter when unchanged")
    func equatablePointerWritebackSkipsUnchanged() {
        var flag = true
        var setCalls = 0
        let binding = Binding<Bool>(
            get: { flag },
            set: { newValue in
                setCalls += 1
                flag = newValue
            }
        )

        // Reading without modifying the pointee must NOT trigger the setter
        binding.withUnsafeMutablePointer { ptr in
            #expect(ptr.pointee == true)
        }
        #expect(setCalls == 0)
        #expect(flag == true)

        // setIfChanged with the same value must NOT trigger the setter
        binding.setIfChanged(true)
        #expect(setCalls == 0)

        // Mutating the pointee to a different value MUST trigger the setter once
        binding.withUnsafeMutablePointer { ptr in
            ptr.pointee = false
        }
        #expect(setCalls == 1)
        #expect(flag == false)

        // setIfChanged with a new value MUST trigger the setter once
        binding.setIfChanged(true)
        #expect(setCalls == 2)
        #expect(flag == true)
    }

    @Test("All Binding-backed SwiftImGui widgets skip setters on idle frames")
    func allBindingWidgetsSkipSettersOnIdleFrames() {
        var setCounts: [String: Int] = [:]
        func tracked<T>(_ name: String, _ box: Box<T>) -> Binding<T> {
            Binding<T>(
                get: { box.value },
                set: { newValue in
                    setCounts[name, default: 0] += 1
                    box.value = newValue
                }
            )
        }
        final class Box<T> {
            var value: T
            init(_ value: T) { self.value = value }
        }

        let windowOpen = Box(true)
        let checked = Box(true)
        let flags = Box(Int32(0b01))
        let radio = Box(Int32(1))
        let comboIdx = Box(Int32(0))
        let selectable = Box(true)
        let listSel = Box(Int32(0))
        let text = Box("Hello")
        let multiline = Box("Line 1\nLine 2")
        let hinted = Box("")
        let tabOpen = Box(true)
        let platinumTab = Box(Int32(0))
        let menuSel = Box(true)
        let popupTrigger = Box(false)
        let closedPopupOpen = Box(false)
        let openPopupOpen = Box(true)

        withHeadlessImGuiContext {
            for frame in 0..<6 {
                runHeadlessFrame {
                    Window(
                        "BindingPurityTest",
                        open: tracked("Window.open", windowOpen),
                        size: ImVec2(520, 420)
                    ) {
                        if frame == 0 {
                            let _ = ImGui.OpenPopup("OpenPurityModal", 0)
                        }
                        Menu("File") {
                            MenuItem("Active", selected: tracked("MenuItem.selected", menuSel))
                        }
                        Checkbox("Enable MCP", value: tracked("Checkbox", checked))
                        CheckboxFlags("Flag Bit 0", flags: tracked("CheckboxFlags", flags), flagsValue: 0b01)
                        RadioButtonInt("Option A", value: tracked("RadioButtonInt", radio), buttonValue: 0)
                        RadioButtonInt("Option B", value: tracked("RadioButtonInt", radio), buttonValue: 1)
                        Combo("##combo_test", currentItem: tracked("Combo", comboIdx), items: ["One", "Two"])
                        Selectable("Row 0", selected: tracked("Selectable", selectable))
                        SelectableList(count: 2, selection: tracked("SelectableList", listSel)) { i in
                            Text("Item \(i)")
                        }
                        InputText("##input_test", text: tracked("InputText", text))
                        InputTextMultiline("##multi_test", text: tracked("InputTextMultiline", multiline), size: ImVec2(200, 48))
                        InputTextWithHint("##hint_test", hint: "Hint", text: tracked("InputTextWithHint", hinted))
                        TabBar("##tabs_test") {
                            TabItem("Tab 1", open: tracked("TabItem.open", tabOpen)) {
                                Text("Tab content")
                            }
                        }
                        PlatinumTabView("##ptab_test", tabs: ["General", "Services"], selection: tracked("PlatinumTabView", platinumTab)) {
                            Text("Platinum tab")
                        }
                        OpenPopupTrigger("ClosedPurityModal", trigger: tracked("OpenPopupTrigger", popupTrigger))
                        PopupModal("ClosedPurityModal", open: tracked("PopupModal.closed", closedPopupOpen)) {
                            Text("Closed Modal")
                        }
                        PopupModal("OpenPurityModal", open: tracked("PopupModal.open", openPopupOpen)) {
                            Text("Open Modal")
                        }
                    }
                }
            }
        }

        #expect(setCounts.isEmpty, "Unexpected idle-frame Binding setter calls: \(setCounts)")
    }

    @Test("DeferredActionQueue executes FIFO and defers re-entrant actions to next flush")
    func deferredActionQueueOrderAndReentrancy() {
        DeferredActionQueue.shared.flush()
        var events: [String] = []

        ImGui.deferAction {
            events.append("first")
            DeferredActionQueue.shared.enqueue {
                events.append("nested-next-frame")
            }
        }
        DeferredActionQueue.shared.enqueue {
            events.append("second")
        }

        #expect(events.isEmpty)

        DeferredActionQueue.shared.flush()
        #expect(events == ["first", "second"])

        DeferredActionQueue.shared.flush()
        #expect(events == ["first", "second", "nested-next-frame"])

        // Flushing an empty queue is a no-op
        DeferredActionQueue.shared.flush()
        #expect(events == ["first", "second", "nested-next-frame"])
    }

    @Test("Binding deferred collection helpers safely mutate on flush")
    func bindingDeferredCollectionMutations() {
        DeferredActionQueue.shared.flush()
        var items = ["Alpha", "Beta", "Gamma"]
        let binding = Binding(get: { items }, set: { items = $0 })

        binding.deferredAppend("Delta")
        binding.deferredRemove(at: 1)       // removes "Beta"
        binding.deferredRemove(at: 999)     // out-of-bounds safely ignored
        binding.deferredRemoveAll { $0 == "Gamma" }

        // No mutation mid-frame
        #expect(items == ["Alpha", "Beta", "Gamma"])

        DeferredActionQueue.shared.flush()
        #expect(items == ["Alpha", "Delta"])
    }
}

// MARK: - Layout Primitive Geometry Tests

@Suite("SwiftImGui Layout Primitives")
@MainActor
struct LayoutPrimitiveTests {
    @Test("FormGrid.computeColumn aligns field column and clamps narrow widths")
    func formGridComputeColumn() {
        let wide = FormGrid.computeColumn(
            maxLabelWidth: 72.3,
            startX: 12,
            rightEdgeX: 360,
            gap: 10,
            minFieldWidth: 80
        )
        #expect(wide.fieldX == 95) // ceil(12 + 72.3 + 10)
        #expect(wide.fieldWidth == 265)

        let narrow = FormGrid.computeColumn(
            maxLabelWidth: 200,
            startX: 12,
            rightEdgeX: 250,
            gap: 10,
            minFieldWidth: 90
        )
        #expect(narrow.fieldX == 222)
        #expect(narrow.fieldWidth == 90)
    }

    @Test("DialogButtonBar.computeLayout right-aligns trailing buttons with default ring inset and prevents overlap")
    func dialogButtonBarComputeLayout() {
        // Trailing-only with 3pt Platinum default ring inset
        let trailingOnly = DialogButtonBar.computeLayout(
            originX: 12,
            availableWidth: 320,
            leadingWidths: [],
            trailingWidths: [72, 84],
            spacing: 10,
            minGroupGap: 16,
            trailingRightInset: 3
        )
        // rightEdge = 12 + 320 - 3 = 329; totalTrailing = 72 + 10 + 84 = 166; start = 163
        #expect(trailingOnly.leadingX.isEmpty)
        #expect(trailingOnly.trailingX == [163, 245])

        // Leading + trailing in roomy dialog
        let both = DialogButtonBar.computeLayout(
            originX: 10,
            availableWidth: 400,
            leadingWidths: [90],
            trailingWidths: [70, 80],
            spacing: 10,
            minGroupGap: 16,
            trailingRightInset: 3
        )
        #expect(both.leadingX == [10])
        #expect(both.trailingX == [247, 327])
        // Leading right edge (10 + 90 = 100) is strictly left of trailing start (247)
        #expect(both.leadingX[0] + 90 + 16 <= both.trailingX[0])

        // Tight width: trailing group is pushed right rather than overlapping leading button
        let tight = DialogButtonBar.computeLayout(
            originX: 10,
            availableWidth: 180,
            leadingWidths: [90],
            trailingWidths: [70, 80],
            spacing: 10,
            minGroupGap: 16,
            trailingRightInset: 3
        )
        #expect(tight.leadingX == [10])
        #expect(tight.trailingX[0] == 10 + 90 + 16)
        #expect(tight.trailingX[1] == tight.trailingX[0] + 70 + 10)
    }

    @Test("DialogButtonBar.computeReservedHeight accounts for topSpacing and 3pt default-button clearance")
    func dialogButtonBarComputeReservedHeight() {
        #expect(DialogButtonBar.dialogWindowPadding.x == 12)
        #expect(DialogButtonBar.dialogWindowPadding.y == 12)
        #expect(DialogButtonBar.defaultTopSpacing == 12)
        #expect(DialogButtonBar.defaultButtonSpacing == 12)
        #expect(DialogButtonBar.defaultRingClearance == 3)

        // Default button bar: 12pt top + 20pt button + 3pt default ring clearance = 35pt
        #expect(DialogButtonBar.computeReservedHeight(frameHeight: 20) == 35)
        // Non-default button bar: 12pt top + 20pt button + 0pt clearance = 32pt
        #expect(DialogButtonBar.computeReservedHeight(frameHeight: 20, hasDefaultButton: false) == 32)
        // Custom topSpacing = 0 and bottomInset = 0 (e.g. Setup Assistant etched chrome footer)
        #expect(DialogButtonBar.computeReservedHeight(frameHeight: 20, topSpacing: 0, hasDefaultButton: true, bottomInset: 0) == 20)
    }

    @Test("DialogButtonBar headless vertical spacing and PopupModal default 12pt dialog padding")
    func dialogButtonBarAndPopupModalPadding() {
        withHeadlessImGuiContext {
            var defaultDialogH: Float = 0
            var plainDialogH: Float = 0
            var topGapMeasured: Float = 0
            var modalPadding = ImVec2(0, 0)

            for frame in 0..<2 {
                runHeadlessFrame {
                    Window(
                        "DefaultBarDialog",
                        style: .dialog,
                        size: ImVec2(320, 0)
                    ) {
                        Text("Prompt line")
                        let afterPromptY = UI.cursorPos.y - UI.itemSpacing.y
                        DialogButtonBar(trailing: [
                            DialogButton("Cancel") {},
                            DialogButton("OK", isDefault: true) {},
                        ])
                        let frameH = UI.frameHeight
                        // Button top is (cursor after Dummy(3) - itemSpacing - 3 - frameH)
                        let buttonTopY = (UI.cursorPos.y - UI.itemSpacing.y) - DialogButtonBar.defaultRingClearance - frameH
                        topGapMeasured = buttonTopY - afterPromptY
                        defaultDialogH = ImGui.GetWindowSize().y
                    }

                    Window(
                        "PlainBarDialog",
                        style: .dialog,
                        size: ImVec2(320, 0)
                    ) {
                        Text("Prompt line")
                        DialogButtonBar(trailing: [
                            DialogButton("Cancel") {},
                            DialogButton("OK", isDefault: false) {},
                        ])
                        plainDialogH = ImGui.GetWindowSize().y
                    }

                    Window("ModalHost", size: ImVec2(400, 300)) {
                        if frame == 0 {
                            let _ = ImGui.OpenPopup("StandardModal", 0)
                        }
                        PopupModal("StandardModal") {
                            modalPadding = ImGui.GetStyle().pointee.WindowPadding
                            Text("Inside modal")
                            DialogButtonBar(trailing: [DialogButton("Done", isDefault: true) {}])
                        }
                    }
                }
            }

            #expect(abs(topGapMeasured - DialogButtonBar.defaultTopSpacing) < 0.5)
            // Default-ringed button bar adds exactly 3pt bottom clearance over non-default bar
            #expect(abs((defaultDialogH - plainDialogH) - DialogButtonBar.defaultRingClearance) < 0.5)
            #expect(modalPadding.x == 12 && modalPadding.y == 12)

            // Hidden ImGui `##id` suffixes must never inflate measured button width
            var plainBarBtnW: Float = 0
            var idSuffixBarBtnW: Float = 0
            runHeadlessFrame {
                Window("IDMeasureCheck", size: ImVec2(360, 120)) {
                    DialogButtonBar(trailing: [DialogButton("Close", minWidth: 76) {}])
                    plainBarBtnW = ImGui.GetItemRectSize().x
                    DialogButtonBar(trailing: [DialogButton("Close##very_long_unique_imgui_button_id_suffix", minWidth: 76) {}])
                    idSuffixBarBtnW = ImGui.GetItemRectSize().x
                }
            }
            #expect(abs(plainBarBtnW - idSuffixBarBtnW) < 0.5)
        }
    }
}

// MARK: - Headless Dear ImGui v1.93.1 Integration Tests

@Suite("SwiftImGui Headless Frame & Platinum Tests", .serialized)
@MainActor
struct HeadlessImGuiTests {
    @Test("ImGuiBootstrap establishes Classic Mac OS 9 Platinum style and color invariants")
    func bootstrapPlatinumInvariants() {
        withHeadlessImGuiContext(dpiScale: 2.0) {
            let style = ImGui.GetStyle().pointee
            #expect(style.WindowBorderSize == 1.0)
            #expect(style.FrameBorderSize == 1.0)
            #expect(style.PopupBorderSize == 1.0)
            #expect(style.ChildBorderSize == 1.0)
            #expect(style.ScrollbarSize == 15.0)
            #expect(style.WindowRounding == 0.0)
            #expect(style.FrameRounding == 0.0)
            #expect(style.TabRounding == 0.0)
            #expect(style.FontScaleDpi == 0.5)

            // Default vector font was loaded
            #expect(ImGuiBootstrap.loadedFontCount >= 1)

            // Default Lavender accent (#333366)
            var r: UInt8 = 0
            var g: UInt8 = 0
            var b: UInt8 = 0
            PlatinumGetHighlightColor(&r, &g, &b)
            #expect(r == 0x33 && g == 0x33 && b == 0x66)

            // Runtime scheme update (Bondi)
            PlatinumSetColorScheme(
                0x66, 0x99, 0xAA,
                0x88, 0xBB, 0xCC,
                0x44, 0x77, 0x88,
                0x22, 0x55, 0x66,
                0x11, 0x44, 0x55
            )
            let accent = UI.platinumHighlightU32(alpha: 200)
            #expect(accent == (UInt32(0x11) | (UInt32(0x44) << 8) | (UInt32(0x55) << 16) | (UInt32(200) << 24)))
        }
    }

    @Test("Headless frame renders windows, FormGrid, DialogButtonBar, Canvas, and v1.93.1 modifiers with balanced stacks")
    func headlessFrameAndModifiers() {
        withHeadlessImGuiContext {
            var checked = false
            var mixed = false
            var text = "Quadra 800"
            var canvasRect: Canvas.Rect?
            var resizableGutter: Float = -1
            var resizableAvailY: Float = -1
            var resizableUsableAvailY: Float = -1
            var fixedGutter: Float = -1
            var fixedAvailY: Float = -1
            var autoResizeGutter: Float = -1
            var delayedClickCount = -1

            let checkedBinding = Binding(get: { checked }, set: { checked = $0 })
            let mixedBinding = Binding(get: { mixed }, set: { mixed = $0 })
            let textBinding = Binding(get: { text }, set: { text = $0 })

            for _ in 0..<2 {
                runHeadlessFrame {
                    Window("Resizable Document", size: ImVec2(480, 320), sizeCondition: .always) {
                        let _ = {
                            resizableGutter = UI.windowBottomGutter
                            resizableAvailY = UI.contentRegionAvail.y
                            resizableUsableAvailY = UI.usableContentRegionAvail.y
                        }()

                        Text("Platinum Heading")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0, 0, 0, 1))
                            .styleVar(ImGuiStyleVar(ImGuiStyleVar_ItemSpacing.rawValue), ImVec2(6, 4))
                            .id("heading")

                        FormGrid(labels: ["Server:", "Protocol:"]) { form in
                            form.row("Server:") {
                                InputText("##server", text: textBinding)
                                    .liveEdit(false)
                            }
                            form.keyValue("Protocol:", "AFP 2.2")
                        }

                        Checkbox("Active", value: checkedBinding)
                        Checkbox("Mixed", value: mixedBinding).mixedValue()
                        Button("Disabled Action") {}.disabled(true)

                        Canvas(width: 64, height: 24) { _, rect in
                            canvasRect = rect
                        }
                        .pixelArt()
                        .itemWidth(64)

                        let _ = { delayedClickCount = UI.itemClickedCountWithSingleClickDelay() }()

                        Separator()
                        DialogButtonBar(
                            leading: [DialogButton("Help") {}],
                            trailing: [
                                DialogButton("Cancel") {},
                                DialogButton("Connect", isDefault: true) {},
                            ]
                        )
                    }

                    Window("Fixed Dialog", style: .fixed, size: ImVec2(480, 320)) {
                        let _ = {
                            fixedGutter = UI.windowBottomGutter
                            fixedAvailY = UI.contentRegionAvail.y
                        }()
                        Text("No grow box gutter here.")
                    }

                    Window("Auto Dialog", style: .dialog) {
                        let _ = { autoResizeGutter = UI.windowBottomGutter }()
                        Text("Auto-sized dialog.")
                    }
                }
            }

            #expect(Window.currentBottomGutter == 0)
            #expect(resizableGutter == Window.resizableBottomGutter)
            #expect(resizableGutter == 15)
            #expect(fixedGutter == 0)
            #expect(autoResizeGutter == 0)
            // Resizable Platinum windows already reserve the 15pt grow gutter in DecoOuterSizeY2,
            // so contentRegionAvail.y is 15pt smaller than an identical NoResize window and
            // usableContentRegionAvail.y must not double-subtract it.
            #expect(abs((fixedAvailY - resizableAvailY) - Window.resizableBottomGutter) < 0.5)
            #expect(abs(resizableUsableAvailY - resizableAvailY) < 0.01)
            #expect(delayedClickCount == 0)
            #expect(canvasRect != nil)
            #expect(canvasRect?.size.x == 64)
            #expect(canvasRect?.size.y == 24)
        }
    }

    @Test("Platinum semantic color helpers adapt cleanly across Light and Dark modes")
    func platinumSemanticColorHelpersLightAndDark() {
        withHeadlessImGuiContext {
            let wasDark = PlatinumIsDarkMode()
            defer { PlatinumSetDarkMode(wasDark) }

            func luma(_ c: ImVec4) -> Float {
                0.299 * c.x + 0.587 * c.y + 0.114 * c.z
            }

            // Light Platinum
            PlatinumSetDarkMode(false)
            #expect(UI.isDarkMode == false)
            #expect(luma(UI.platinumWindowBgColor) > 0.80)
            #expect(luma(UI.platinumDocumentBgColor) > 0.95)
            #expect(UI.platinumDocumentBgU32 == 0xFFFFFFFF)
            #expect(luma(UI.platinumTableRowAltBgColor) > 0.90)
            #expect(UI.platinumSwatchBorderU32 == 0xFF000000)
            #expect(UI.platinumRecessedBorderU32 == 0xFF000000)
            #expect(UI.platinumRecessedBevelShadowU32 == 0xFF888888)
            #expect(UI.platinumRecessedBevelHighlightU32 == 0xFFDDDDDD)
            #expect(UI.platinumHairlineRuleU32 == 0xFFCCCCCC)
            #expect(luma(UI.platinumErrorTextColor) < 0.45)
            #expect(luma(UI.platinumWarningTextColor) < 0.45)
            let lightUnselected = UI.platinumSelectedIconTintColor(selected: false, active: true)
            #expect(lightUnselected.x == 1.0 && lightUnselected.y == 1.0 && lightUnselected.z == 1.0)
            let lightSelected = UI.platinumSelectedIconTintColor(selected: true, active: true)
            #expect(lightSelected.x < 1.0 && lightSelected.y < 1.0 && lightSelected.z < 1.0)

            // Dark Platinum
            PlatinumSetDarkMode(true)
            #expect(UI.isDarkMode == true)
            #expect(luma(UI.platinumWindowBgColor) < 0.25)
            #expect(luma(UI.platinumDocumentBgColor) < 0.15)
            #expect(UI.platinumDocumentBgU32 == 0xFF1F1B1B)
            #expect(luma(UI.platinumTableRowAltBgColor) < 0.20)
            #expect(UI.platinumSwatchBorderU32 == 0xFF645858)
            #expect(UI.platinumRecessedBorderU32 == 0xFF0A0808)
            #expect(UI.platinumRecessedBevelShadowU32 == 0xFF1A1616)
            #expect(UI.platinumRecessedBevelHighlightU32 == 0xFF4A4242)
            #expect(UI.platinumHairlineRuleU32 == 0xFF524646)
            // Semantic alert/warning colors must remain bright & readable on dark document surfaces
            #expect(luma(UI.platinumErrorTextColor) > 0.55)
            #expect(luma(UI.platinumWarningTextColor) > 0.65)
            let darkRowText = UI.platinumRowTextColor(selected: false)
            #expect(luma(darkRowText) > 0.85)
            let darkSelected = UI.platinumSelectedIconTintColor(selected: true, active: true)
            #expect(darkSelected.x > 0.60 && darkSelected.y > 0.60 && darkSelected.z > 0.60)
        }
    }

    @Test("WindowFocusTracker preserves lastNonPaletteWindowName when a palette window is focused")
    func windowFocusTrackerPaletteBehavior() {
        let tracker = WindowFocusTracker.shared
        tracker.beginFrame()
        tracker.recordFocus(windowName: "Macintosh HD###browser_1", isPalette: false)
        tracker.endFrame()

        #expect(tracker.focusedWindowName == "Macintosh HD###browser_1")
        #expect(tracker.lastNonPaletteWindowName == "Macintosh HD###browser_1")

        // Focusing a floating toolbar palette updates focusedWindowName, NOT lastNonPaletteWindowName
        tracker.beginFrame()
        tracker.recordFocus(windowName: "AfterTalk###toolbar", isPalette: true)
        tracker.endFrame()

        #expect(tracker.focusedWindowName == "AfterTalk###toolbar")
        #expect(tracker.lastNonPaletteWindowName == "Macintosh HD###browser_1")
    }
}

// MARK: - Native Multi-Window Geometry, Constraints & Lifecycle Tests

@Suite("Native Multi-Window Geometry & Constraints")
struct NativeMultiWindowGeometryTests {
    @Test("NativeWindowIdentity parses ### stable IDs, ## suffixes, and plain titles")
    func windowIdentityParsing() {
        let browser = NativeWindowIdentity.parse("Macintosh HD###browser_1")
        #expect(browser.title == "Macintosh HD")
        #expect(browser.key == "###browser_1")

        let renamed = NativeWindowIdentity.parse("Macintosh HD — Mac9###browser_1")
        #expect(renamed.title == "Macintosh HD — Mac9")
        #expect(renamed.key == "###browser_1")
        #expect(browser.key == renamed.key)

        let idOnly = NativeWindowIdentity.parse("###settings")
        #expect(idOnly.title == "")
        #expect(idOnly.key == "###settings")

        let withSuffix = NativeWindowIdentity.parse("Alert##dup")
        #expect(withSuffix.title == "Alert")
        #expect(withSuffix.key == "Alert##dup")

        let plain = NativeWindowIdentity.parse("Chooser")
        #expect(plain.title == "Chooser")
        #expect(plain.key == "Chooser")
    }

    @Test("PlatinumHitTest classifies titlebar, close box, collapse box, grow box, and normal areas")
    func platinumHitTestRegions() {
        let activeResizable = PlatinumHitTest.Metrics(
            windowWidth: 500,
            windowHeight: 320,
            titleBarHeight: 19,
            hasTitleBar: true,
            hasCloseButton: true,
            hasCollapseButton: true,
            isResizable: true,
            isCollapsed: false,
            isActive: true
        )

        // Close box at left=4..17, y=4..17
        #expect(PlatinumHitTest.classify(x: 10, y: 10, metrics: activeResizable) == .closeBox)
        // Collapse box at right - 18 = 482..495, y=4..17
        #expect(PlatinumHitTest.classify(x: 488, y: 10, metrics: activeResizable) == .collapseBox)
        // Center of titlebar -> draggable titleBar
        #expect(PlatinumHitTest.classify(x: 250, y: 10, metrics: activeResizable) == .titleBar)
        // Bottom-right 22x22 grow box (478..500, 298..320)
        #expect(PlatinumHitTest.classify(x: 490, y: 310, metrics: activeResizable) == .growBox)
        // Interior client area
        #expect(PlatinumHitTest.classify(x: 200, y: 150, metrics: activeResizable) == .normal)

        // Inactive windows hide close/collapse boxes so titlebar clicks focus & drag
        var inactive = activeResizable
        inactive.isActive = false
        #expect(PlatinumHitTest.classify(x: 10, y: 10, metrics: inactive) == .titleBar)
        #expect(PlatinumHitTest.classify(x: 488, y: 10, metrics: inactive) == .titleBar)

        // Fixed-size (NoResize) windows never hit-test growBox
        var fixed = activeResizable
        fixed.isResizable = false
        #expect(PlatinumHitTest.classify(x: 490, y: 310, metrics: fixed) == .normal)

        // Collapsed WindowShade windows never hit-test growBox (bottom-right stays collapseBox / titleBar)
        var collapsed = activeResizable
        collapsed.windowHeight = 22
        collapsed.isCollapsed = true
        #expect(PlatinumHitTest.classify(x: 490, y: 18, metrics: collapsed) == .collapseBox)
        #expect(PlatinumHitTest.classify(x: 490, y: 20, metrics: collapsed) == .normal)
        #expect(PlatinumHitTest.classify(x: 250, y: 10, metrics: collapsed) == .titleBar)

        // Borderless floating panel (NoTitleBar) drags from its custom top strip while leaving left/right controls clickable
        let floating = PlatinumHitTest.Metrics(
            windowWidth: 560,
            windowHeight: 400,
            hasTitleBar: false,
            hasCloseButton: false,
            hasCollapseButton: false,
            isResizable: true,
            isCollapsed: false,
            isActive: true,
            customDragStrip: PlatinumDragStrip(height: 28, leftExclude: 68, rightExclude: 140)
        )
        #expect(PlatinumHitTest.classify(x: 12, y: 12, metrics: floating) == .normal)
        #expect(PlatinumHitTest.classify(x: 220, y: 12, metrics: floating) == .titleBar)
        #expect(PlatinumHitTest.classify(x: 500, y: 12, metrics: floating) == .normal)
        #expect(PlatinumHitTest.classify(x: 220, y: 40, metrics: floating) == .normal)
    }

    @Test("WindowSizeConstraints locks min == max for fixed-size and collapsed windows (tiling WM auto-float)")
    func sizeConstraintsAutoFloat() {
        // Fixed-size dialog -> resizable=false and min == max
        let fixed = WindowSizeConstraints.compute(
            isResizable: false,
            currentWidth: 440,
            currentHeight: 280
        )
        #expect(fixed.resizable == false)
        #expect(fixed.minWidth == 440 && fixed.maxWidth == 440)
        #expect(fixed.minHeight == 280 && fixed.maxHeight == 280)

        // Collapsed WindowShade resizable window -> locks min == max at collapsed bar height
        let collapsed = WindowSizeConstraints.compute(
            isResizable: true,
            currentWidth: 580,
            currentHeight: 360,
            isCollapsed: true,
            collapsedHeight: 22
        )
        #expect(collapsed.resizable == false)
        #expect(collapsed.minWidth == 580 && collapsed.maxWidth == 580)
        #expect(collapsed.minHeight == 22 && collapsed.maxHeight == 22)

        // Expanded resizable window -> standard resizable with sensible defaults
        let resizableDefault = WindowSizeConstraints.compute(
            isResizable: true,
            currentWidth: 580,
            currentHeight: 360
        )
        #expect(resizableDefault.resizable == true)
        #expect(resizableDefault.minWidth == 280 && resizableDefault.minHeight == 200)
        #expect(resizableDefault.maxWidth == 0 && resizableDefault.maxHeight == 0)

        // Custom min/max constraints
        let resizableCustom = WindowSizeConstraints.compute(
            isResizable: true,
            currentWidth: 520,
            currentHeight: 310,
            requestedMin: (width: 440, height: 240),
            requestedMax: (width: 1200, height: 900)
        )
        #expect(resizableCustom.resizable == true)
        #expect(resizableCustom.minWidth == 440 && resizableCustom.minHeight == 240)
        #expect(resizableCustom.maxWidth == 1200 && resizableCustom.maxHeight == 900)
    }

    @Test("WindowShadeGeometry preserves top-edge anchor on macOS and resizes height directly on Linux")
    func windowShadeTransitionMath() {
        // macOS (yGrowsUp == true): collapsing 360 -> 22 keeps topEdge (200 + 360 = 560) anchored
        let macCollapse = WindowShadeGeometry.transition(
            currentOriginY: 200,
            currentHeight: 360,
            expandedHeight: 360,
            collapsedHeight: 22,
            collapsing: true,
            yGrowsUp: true
        )
        #expect(macCollapse.height == 22)
        #expect(macCollapse.originY == 538)
        #expect(macCollapse.originY + macCollapse.height == 560)

        // macOS uncollapse round-trips cleanly back to (200, 360)
        let macExpand = WindowShadeGeometry.transition(
            currentOriginY: macCollapse.originY,
            currentHeight: macCollapse.height,
            expandedHeight: 360,
            collapsedHeight: 22,
            collapsing: false,
            yGrowsUp: true
        )
        #expect(macExpand.originY == 200)
        #expect(macExpand.height == 360)

        // Linux (yGrowsUp == false): top origin stays fixed, height changes directly
        let linuxCollapse = WindowShadeGeometry.transition(
            currentOriginY: 120,
            currentHeight: 360,
            expandedHeight: 360,
            collapsedHeight: 22,
            collapsing: true,
            yGrowsUp: false
        )
        #expect(linuxCollapse.originY == 120)
        #expect(linuxCollapse.height == 22)

        let linuxExpand = WindowShadeGeometry.transition(
            currentOriginY: linuxCollapse.originY,
            currentHeight: linuxCollapse.height,
            expandedHeight: 360,
            collapsedHeight: 22,
            collapsing: false,
            yGrowsUp: false
        )
        #expect(linuxExpand.originY == 120)
        #expect(linuxExpand.height == 360)
    }

    @Test("NativePopupPlacement clamps overflowing menus inside screen bounds")
    func popupPlacementClamping() {
        let normal = NativePopupPlacement.computeScreenPosition(
            parentOriginX: 100, parentOriginY: 100,
            relativeAnchorX: 8, relativeAnchorY: 60,
            popupWidth: 200, popupHeight: 150,
            screenMinX: 0, screenMinY: 25, screenMaxX: 1440, screenMaxY: 900
        )
        #expect(normal.x == 108 && normal.y == 160)

        let clamped = NativePopupPlacement.computeScreenPosition(
            parentOriginX: 1320, parentOriginY: 800,
            relativeAnchorX: 10, relativeAnchorY: 50,
            popupWidth: 220, popupHeight: 180,
            screenMinX: 0, screenMinY: 25, screenMaxX: 1440, screenMaxY: 900
        )
        #expect(clamped.x == 1220) // 1440 - 220
        #expect(clamped.y == 720)  // 900 - 180
    }
}

@MainActor
private final class MockNativeWindowHost: NativeWindowHost {
    var dpiScale: Float = 1.0
    var isAppActive: Bool = true
    var focusedWindowKey: String?

    var createdKeys: [String] = []
    var destroyedKeys: [String] = []
    var resizedEvents: [(key: String, size: ImVec2)] = []
    var lastConstraintsByKey: [String: WindowSizeConstraints] = [:]
    var lastHitTestMetricsByKey: [String: PlatinumHitTest.Metrics] = [:]
    var handlesByKey: [String: NativeWindowHandle] = [:]
    var lastModalParentByKey: [String: String?] = [:]
    var popupParentsByKey: [String: String] = [:]

    func createWindow(
        key: String,
        title: String,
        initialSize: ImVec2,
        initialPosition: ImVec2?,
        constraints: WindowSizeConstraints,
        isPalette: Bool,
        isModal: Bool,
        parentKey: String?,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) -> NativeWindowHandle? {
        let prev = ImGui.GetCurrentContext()
        guard let ctx = ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: false,
            sharedFontAtlas: sharedFontAtlas,
            nativeWindowMode: true,
            iniFilename: nil
        ) else {
            ImGui.SetCurrentContext(prev)
            return nil
        }
        let io = ImGui.GetIO()
        io.pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        io.pointee.DisplaySize = initialSize
        io.pointee.DeltaTime = 1.0 / 60.0
        ImGui.SetCurrentContext(prev)

        let handle = NativeWindowHandle(
            key: key,
            title: title,
            imguiContext: ctx,
            initialSize: initialSize,
            isPopup: false,
            isTooltip: false,
            parentKey: parentKey
        )
        createdKeys.append(key)
        handlesByKey[key] = handle
        lastConstraintsByKey[key] = constraints
        if isModal {
            lastModalParentByKey[key] = parentKey
        }
        return handle
    }

    func createPopupWindow(
        key: String,
        parentKey: String,
        relativeAnchor: ImVec2,
        initialSize: ImVec2,
        isTooltip: Bool,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) -> NativeWindowHandle? {
        let prev = ImGui.GetCurrentContext()
        guard let ctx = ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: false,
            sharedFontAtlas: sharedFontAtlas,
            nativeWindowMode: true,
            iniFilename: nil
        ) else {
            ImGui.SetCurrentContext(prev)
            return nil
        }
        let io = ImGui.GetIO()
        io.pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        io.pointee.DisplaySize = initialSize
        io.pointee.DeltaTime = 1.0 / 60.0
        ImGui.SetCurrentContext(prev)

        let handle = NativeWindowHandle(
            key: key,
            title: "",
            imguiContext: ctx,
            initialSize: initialSize,
            isPopup: true,
            isTooltip: isTooltip,
            parentKey: parentKey
        )
        createdKeys.append(key)
        handlesByKey[key] = handle
        popupParentsByKey[key] = parentKey
        return handle
    }

    func destroyWindow(_ handle: NativeWindowHandle) {
        destroyedKeys.append(handle.key)
        let prev = ImGui.GetCurrentContext()
        ImGui.DestroyContext(handle.imguiContext)
        if prev != handle.imguiContext {
            ImGui.SetCurrentContext(prev)
        } else {
            ImGui.SetCurrentContext(nil)
        }
    }

    func beginWindowFrame(_ handle: NativeWindowHandle) -> Bool {
        let io = ImGui.GetIO()
        io.pointee.DisplaySize = handle.currentSize
        io.pointee.DeltaTime = 1.0 / 60.0
        if let mouse = mousePositionByKey[handle.key] {
            io.pointee.AddMousePosEvent(mouse.x, mouse.y)
        }
        if let key = pressedKeysByWindow.removeValue(forKey: handle.key) {
            io.pointee.AddKeyEvent(key, true)
            io.pointee.AddKeyEvent(key, false)
        }
        return true
    }

    func endWindowFrameAndPresent(_ handle: NativeWindowHandle) {}

    func updateWindowMetadata(
        _ handle: NativeWindowHandle,
        title: String,
        constraints: WindowSizeConstraints,
        hitTestMetrics: PlatinumHitTest.Metrics,
        isModal: Bool,
        parentKey: String?
    ) {
        handle.title = title
        handle.hitTestMetrics = hitTestMetrics
        lastConstraintsByKey[handle.key] = constraints
        lastHitTestMetricsByKey[handle.key] = hitTestMetrics
    }

    func resizeWindow(_ handle: NativeWindowHandle, size: ImVec2, keepTopAnchored: Bool) {
        handle.currentSize = size
        resizedEvents.append((handle.key, size))
    }

    func repositionPopup(_ handle: NativeWindowHandle, parentKey: String, relativeAnchor: ImVec2, size: ImVec2) {
        handle.currentSize = size
        popupAnchorByKey[handle.key] = relativeAnchor
    }

    func showWindow(_ handle: NativeWindowHandle, focus: Bool) {
        handle.isVisible = true
        if focus && !handle.isTooltip {
            focusedWindowKey = handle.key
        }
    }

    func focusWindow(_ handle: NativeWindowHandle) {
        focusedWindowKey = handle.key
    }

    func setWindowPosition(_ handle: NativeWindowHandle, x: Float, y: Float) {
        handle.preferredPosition = ImVec2(x, y)
    }

    func bringAllToFront() {}

    var snapshotURLs: [URL] = []
    var mousePositionByKey: [String: ImVec2] = [:]
    var pressedKeysByWindow: [String: ImGuiKey] = [:]
    var popupAnchorByKey: [String: ImVec2] = [:]

    func captureSnapshot(handles: [NativeWindowHandle], focusedKey: String?, focusedOnly: Bool, to url: URL) {
        snapshotURLs.append(url)
    }
}

@Suite("NativeWindowManager Headless Multi-Window Lifecycle", .serialized)
@MainActor
struct NativeWindowManagerLifecycleTests {
    @Test("Every snapshot request is completed, also when the manager stops")
    func snapshotRequestsAreQueued() throws {
        let sharedAtlas = try #require(CImGui_CreateSharedFontAtlas())
        let rootCtx = try #require(ImGuiBootstrap.configureContext(
            dpiScale: 1.0, showsMainWindow: false, sharedFontAtlas: sharedAtlas, nativeWindowMode: true
        ))
        ImGui.GetIO().pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        CImGui_LoadDefaultVectorFont(13.0)
        let host = MockNativeWindowHost()
        let mgr = NativeWindowManager.shared
        mgr.start(host: host, rootContext: rootCtx, sharedFontAtlas: sharedAtlas)
        defer {
            mgr.stop()
            ImGui.DestroyContext(rootCtx)
            CImGui_DestroySharedFontAtlas(sharedAtlas)
        }

        var completed: [Int] = []
        let urls = (0..<2).map { URL(fileURLWithPath: "/tmp/snapshot-\($0).png") }
        for (index, url) in urls.enumerated() {
            mgr.requestSnapshot(to: url) { completed.append(index) }
        }
        ImGuiBootstrap.prepareFrame()
        mgr.beginFrame()
        mgr.endFrame()
        #expect(host.snapshotURLs == urls)
        #expect(completed == [0, 1])

        mgr.requestSnapshot(to: urls[0]) { completed.append(2) }
        mgr.stop()
        #expect(completed == [0, 1, 2])
    }

    @Test("Manages per-window contexts with shared ImFontAtlas, dynamic open/close, WindowShade, and child popups")
    func multiWindowLifecycleAndPopups() {
        guard let sharedAtlas = CImGui_CreateSharedFontAtlas(),
              let rootCtx = ImGuiBootstrap.configureContext(
                dpiScale: 1.0,
                showsMainWindow: false,
                sharedFontAtlas: sharedAtlas,
                nativeWindowMode: true
              ) else {
            Issue.record("Failed to create shared atlas or root ImGuiContext")
            return
        }
        ImGui.GetIO().pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        CImGui_LoadDefaultVectorFont(13.0)

        let host = MockNativeWindowHost()
        let mgr = NativeWindowManager.shared
        mgr.start(host: host, rootContext: rootCtx, sharedFontAtlas: sharedAtlas)
        defer {
            mgr.stop()
            ImGui.DestroyContext(rootCtx)
            CImGui_DestroySharedFontAtlas(sharedAtlas)
        }

        @MainActor
        final class LifecycleState {
            var showChooser = true
            var showFinder = true
            var openToolbarPopup = false
            @State var showDeleteModal = false

            func consumeOpenToolbarPopup() -> Bool {
                guard openToolbarPopup else { return false }
                openToolbarPopup = false
                return true
            }
        }
        let state = LifecycleState()

        @MainActor func stepFrame() {
            ImGuiBootstrap.prepareFrame()
            mgr.beginFrame()

            UIBuilder.render {
                Window("AfterTalk###toolbar",
                       style: .dialog,
                       isPalette: true) {
                    if state.consumeOpenToolbarPopup() {
                        OpenPopup("##tb_menu")
                    }
                    Button("Chooser") {}
                    Popup("##tb_menu") {
                        MenuItem("Chooser...") {}
                        MenuItem("Server Address...") {}
                    }
                }

                if state.showChooser {
                    Window("Chooser###chooser",
                           style: .fixed,
                           size: ImVec2(480, 320)) {
                        Text("Select a file server:")
                    }
                }

                if state.showFinder {
                    Window("Macintosh HD###browser_1",
                           size: ImVec2(580, 360),
                           sizeCondition: .firstUseEver) {
                        Text("8 items")
                        OpenPopupTrigger("Delete", trigger: state.$showDeleteModal)
                        PopupModal("Delete", size: ImVec2(320, 0)) {
                            Text("Confirm delete?")
                            Button("Cancel") { CloseCurrentPopup.now() }
                        }
                    }
                }
            }

            WindowFocusTracker.shared.endFrame()
            mgr.endFrame()
        }

        // Frame 1: 3 distinct native OS windows created with separate ImGuiContexts
        stepFrame()
        #expect(mgr.activeWindowCount == 3)
        #expect(host.createdKeys.contains("###toolbar"))
        #expect(host.createdKeys.contains("###chooser"))
        #expect(host.createdKeys.contains("###browser_1"))

        // Fixed-size Chooser has min == max constraints; Resizable Finder has resizable == true
        let chooserConstraints = host.lastConstraintsByKey["###chooser"]
        #expect(chooserConstraints?.resizable == false)
        #expect(chooserConstraints?.minWidth == chooserConstraints?.maxWidth)
        #expect(chooserConstraints?.minHeight == chooserConstraints?.maxHeight)

        let finderConstraints = host.lastConstraintsByKey["###browser_1"]
        #expect(finderConstraints?.resizable == true)

        // Collapse Finder via WindowShade -> OS window shrinks to ~22pt bar & locks min == max
        SetWindowCollapsed.now("Macintosh HD###browser_1", collapsed: true)
        stepFrame()
        let collapsedFinderConstraints = host.lastConstraintsByKey["###browser_1"]
        #expect(collapsedFinderConstraints?.resizable == false)
        #expect((collapsedFinderConstraints?.maxHeight ?? 999) <= 26)

        // Uncollapse Finder -> restores expanded height (360) and resizable == true
        SetWindowCollapsed.now("Macintosh HD###browser_1", collapsed: false)
        stepFrame()
        let expandedFinderConstraints = host.lastConstraintsByKey["###browser_1"]
        #expect(expandedFinderConstraints?.resizable == true)
        #expect(host.resizedEvents.last(where: { $0.key == "###browser_1" })?.size.y == 360)

        // Open overflowing Toolbar dropdown popup -> creates child popup overlay parented to ###toolbar
        state.openToolbarPopup = true
        stepFrame()
        #expect(mgr.activeOverlayCount == 1)
        #expect(host.popupParentsByKey.values.contains("###toolbar"))

        // Dismiss popup -> overlay destroyed on next frame
        mgr.dismissAllPopups()
        stepFrame()
        #expect(mgr.activeOverlayCount == 0)

        // Open Delete PopupModal -> creates modal overlay parented to ###browser_1
        state.showDeleteModal = true
        stepFrame()
        #expect(mgr.activeOverlayCount == 1)

        // Close Chooser dynamically -> pruned cleanly on next frame
        state.showChooser = false
        stepFrame()
        #expect(mgr.activeWindowCount == 2)
        #expect(host.destroyedKeys.contains("###chooser"))

        // Closing Finder also cleans up its owned Delete modal
        state.showFinder = false
        stepFrame()
        #expect(mgr.activeWindowCount == 1)
        #expect(mgr.activeOverlayCount == 0)
        #expect(host.destroyedKeys.contains("###browser_1"))
    }

    @Test("A tooltip shows with padding over a focused window and not over one without focus")
    func tooltipNeedsWindowFocus() {
        guard let sharedAtlas = CImGui_CreateSharedFontAtlas(),
              let rootCtx = ImGuiBootstrap.configureContext(
                dpiScale: 1.0,
                showsMainWindow: false,
                sharedFontAtlas: sharedAtlas,
                nativeWindowMode: true
              ) else {
            Issue.record("Failed to create shared atlas or root ImGuiContext")
            return
        }
        ImGui.GetIO().pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        CImGui_LoadDefaultVectorFont(13.0)

        let host = MockNativeWindowHost()
        let mgr = NativeWindowManager.shared
        mgr.start(host: host, rootContext: rootCtx, sharedFontAtlas: sharedAtlas)
        defer {
            mgr.stop()
            ImGui.DestroyContext(rootCtx)
            CImGui_DestroySharedFontAtlas(sharedAtlas)
        }

        @MainActor func stepFrames() {
            for _ in 0..<4 {
                ImGuiBootstrap.prepareFrame()
                mgr.beginFrame()
                UIBuilder.render {
                    Window("Main###main", size: ImVec2(300, 200)) {
                        Button("Connect", size: ImVec2(200, 100)) {}
                            .tooltip("Connect to Server")
                    }
                    Window("Other###other", size: ImVec2(300, 200)) {
                        Text("Other")
                    }
                }
                WindowFocusTracker.shared.endFrame()
                mgr.endFrame()
            }
        }

        host.mousePositionByKey["###main"] = ImVec2(100, 80)
        stepFrames()
        host.focusedWindowKey = "###main"
        stepFrames()
        #expect(mgr.activeOverlayCount == 1)
        let tooltip = host.handlesByKey.first { $0.key.hasPrefix("__tooltip::") }?.value
        // One line of 13-point text plus 5 points above and below.
        #expect((tooltip?.currentSize.y ?? 0) >= 13 + 10)

        host.focusedWindowKey = "###other"
        stepFrames()
        #expect(mgr.activeOverlayCount == 0)

        host.focusedWindowKey = "###main"
        host.isAppActive = false
        stepFrames()
        #expect(mgr.activeOverlayCount == 0)

        // Tabbing to the button shows its tooltip under it, not at the pointer.
        host.isAppActive = true
        host.mousePositionByKey["###main"] = ImVec2(-500, -500)
        stepFrames()
        #expect(mgr.activeOverlayCount == 0)
        host.popupAnchorByKey.removeAll()
        host.pressedKeysByWindow["###main"] = ImGuiKey_Tab
        stepFrames()
        #expect(mgr.activeOverlayCount == 1)
        #expect((host.popupAnchorByKey.values.first?.y ?? 0) > 100)
    }

    /// Runs `body` with a window manager whose native windows are not shown. It gets a function that
    /// draws one frame.
    private func withNativeWindows(
        @UIBuilder _ content: @escaping () -> Void,
        _ body: (MockNativeWindowHost, NativeWindowManager, () -> Void) throws -> Void
    ) throws {
        let atlas = try #require(CImGui_CreateSharedFontAtlas())
        let root = try #require(ImGuiBootstrap.configureContext(
            dpiScale: 1, showsMainWindow: false, sharedFontAtlas: atlas, nativeWindowMode: true
        ))
        ImGui.GetIO().pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        CImGui_LoadDefaultVectorFont(13.0)
        let host = MockNativeWindowHost()
        let manager = NativeWindowManager.shared
        manager.start(host: host, rootContext: root, sharedFontAtlas: atlas)
        defer {
            manager.stop()
            ImGui.DestroyContext(root)
            CImGui_DestroySharedFontAtlas(atlas)
        }
        try body(host, manager) {
            ImGuiBootstrap.prepareFrame()
            manager.beginFrame()
            UIBuilder.render { content() }
            WindowFocusTracker.shared.endFrame()
            manager.endFrame()
        }
    }

    @Test("The system's close button closes a dialog that has no binding of its own")
    func systemCloseOfModal() throws {
        @MainActor final class Scene {
            @State var opens = false
            var dismissed = 0
        }
        let scene = Scene()
        try withNativeWindows({
            Window("Main###main", size: ImVec2(400, 300)) {
                OpenPopupTrigger("Ask###ask", trigger: scene.$opens)
                PopupModal("Ask###ask", size: ImVec2(200, 0), onDismiss: { scene.dismissed += 1 }) { Text("Really?") }
            }
        }) { host, manager, frame in
            frame()
            scene.opens = true
            for _ in 0..<3 { frame() }
            let dialog = try #require(host.handlesByKey.values.first { $0.key != "###main" })
            dialog.pendingOSClose = true
            for _ in 0..<3 { frame() }
            #expect(scene.dismissed == 1)
            #expect(host.destroyedKeys.contains(dialog.key) && manager.activeWindowCount == 1)
        }
    }

    @Test("A menu that hangs from the right edge of its button stays there when its width changes")
    func menuKeepsItsRightEdge() throws {
        var item = "Short", opens = false
        try withNativeWindows({
            Window("Main###main", size: ImVec2(400, 300)) {
                let _ = {
                    if opens { NativeWindowManager.shared.openPopup(id: "menu", anchor: ImVec2(300, 50), pivotX: 1) }
                    opens = false
                }()
                Popup("menu") { MenuItem(item) {} }
            }
        }) { host, _, frame in
            frame()
            opens = true
            for _ in 0..<4 { frame() }
            let menu = try #require(host.handlesByKey.values.first { $0.isPopup })
            let before = menu.currentSize.x
            item = String(repeating: "Much longer ", count: 6)
            for _ in 0..<4 { frame() }
            #expect(menu.currentSize.x > before)
            let anchor = try #require(host.popupAnchorByKey[menu.key])
            #expect(anchor.x + menu.currentSize.x == 300 && anchor.y == 50)
        }
    }

    @Test("Native combo popup opens, renders, and dismisses without crashing")
    func nativeComboPopupLifecycle() {
        guard let sharedAtlas = CImGui_CreateSharedFontAtlas(),
              let rootCtx = ImGuiBootstrap.configureContext(
                dpiScale: 1.0,
                showsMainWindow: false,
                sharedFontAtlas: sharedAtlas,
                nativeWindowMode: true
              ) else {
            Issue.record("Failed to create shared atlas or root ImGuiContext")
            return
        }
        ImGui.GetIO().pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        CImGui_LoadDefaultVectorFont(13.0)

        let host = MockNativeWindowHost()
        let mgr = NativeWindowManager.shared
        mgr.start(host: host, rootContext: rootCtx, sharedFontAtlas: sharedAtlas)
        defer {
            mgr.stop()
            ImGui.DestroyContext(rootCtx)
            CImGui_DestroySharedFontAtlas(sharedAtlas)
        }

        @MainActor
        final class ComboState {
            @State var selected: Int32 = 0
            var openCombo = false

            func consumeOpenCombo() -> Bool {
                guard openCombo else { return false }
                openCombo = false
                return true
            }
        }
        let state = ComboState()

        @MainActor func stepFrame() {
            ImGuiBootstrap.prepareFrame()
            mgr.beginFrame()

            UIBuilder.render {
                Window("Settings###settings", size: ImVec2(400, 300)) {
                    if state.consumeOpenCombo() {
                        mgr.toggleComboPopup(
                            id: "##native_combo_##transport",
                            anchor: ImVec2(10, 40),
                            minWidth: 160,
                            maxHeight: 160
                        )
                    }
                    Combo(
                        "##transport",
                        currentItem: state.$selected,
                        items: ["EtherTalk", "TCP/IP (DSI)", "LocalTalk"]
                    )
                }
            }

            WindowFocusTracker.shared.endFrame()
            mgr.endFrame()
        }

        // Frame 1: window opens without combo popup
        stepFrame()
        #expect(mgr.activeWindowCount == 1)
        #expect(mgr.activeOverlayCount == 0)

        // Frame 2: opening native combo popup renders via OpenPopup + BeginPopup without asserting
        state.openCombo = true
        stepFrame()
        #expect(mgr.activeOverlayCount == 1)
        #expect(host.popupParentsByKey.values.contains("###settings"))

        // Frame 3: stays open cleanly across subsequent frames
        stepFrame()
        #expect(mgr.activeOverlayCount == 1)

        // Frame 4: dismissing popups destroys the combo overlay
        mgr.dismissAllPopups()
        stepFrame()
        #expect(mgr.activeOverlayCount == 0)
    }

    @Test("Dark Platinum mode toggles global state, bumps generation, and renders all controls cleanly")
    func darkPlatinumModeToggleAndRendering() {
        let originalDark = PlatinumIsDarkMode()
        defer { PlatinumSetDarkMode(originalDark) }

        withHeadlessImGuiContext {
            PlatinumSetDarkMode(false)
            #expect(!UI.isDarkMode)
            #expect(UI.platinumDocumentBgColor.x > 0.9)
            #expect(UI.platinumRowTextColor(selected: false).x < 0.1)

            let genBefore = CImGui_GetPlatinumSchemeGeneration()
            PlatinumSetDarkMode(true)
            #expect(UI.isDarkMode)
            #expect(CImGui_GetPlatinumSchemeGeneration() > genBefore)
            #expect(UI.platinumDocumentBgColor.x < 0.2)
            #expect(UI.platinumRowTextColor(selected: false).x > 0.85)
            #expect(UI.platinumErrorTextColor.x > 0.9)

            // Verify ImGuiStyle updated to dark chrome and light text
            let style = ImGui.GetStyle()
            #expect(style.pointee.Colors.0.x > 0.85)  // ImGuiCol_Text
            #expect(style.pointee.Colors.2.x < 0.25)  // ImGuiCol_WindowBg

            var checked = true
            var radio: Int32 = 1
            var comboIdx: Int32 = 0
            var inputText = "Dark Platinum"
            var tabSel: Int32 = 0

            runHeadlessFrame {
                Window("Dark Platinum Test", size: ImVec2(500, 400)) {
                    PlatinumTabView("##dark_tabs", tabs: ["General", "Appearance"], selection: Binding(get: { tabSel }, set: { tabSel = $0 })) {
                        PlatinumGroupBox("Controls") {
                            Button("OK") {}.isDefault()
                            SameLine()
                            Button("Cancel") {}
                            Checkbox("Enable Dark Mode", value: Binding(get: { checked }, set: { checked = $0 }))
                            RadioButtonInt("Dark", value: Binding(get: { radio }, set: { radio = $0 }), buttonValue: 1)
                            Combo("##dark_combo", currentItem: Binding(get: { comboIdx }, set: { comboIdx = $0 }), items: ["System", "Light", "Dark"])
                            InputText("##dark_input", text: Binding(get: { inputText }, set: { inputText = $0 }))
                            ProgressBar(fraction: 0.65)
                            StatusBar("5 items, Dark Platinum")
                        }
                    }
                }
            }

            // Switching back to Light restores classic light palette
            PlatinumSetDarkMode(false)
            #expect(!UI.isDarkMode)
            #expect(ImGui.GetStyle().pointee.Colors.0.x < 0.1)  // ImGuiCol_Text
            #expect(ImGui.GetStyle().pointee.Colors.2.x > 0.8)  // ImGuiCol_WindowBg
        }
    }
}

@Suite("Platinum group box layout", .serialized)
@MainActor
struct PlatinumGroupBoxLayoutTests {
    @Test("A list sized with chromeHeight fills its pane without making the pane scroll", arguments: ["Registered Tools", ""])
    func filledPaneDoesNotScroll(title: String) {
        withHeadlessImGuiContext {
            var scrollMax: Float = -1
            var unusedHeight: Float = -1
            // ImGui works out a window's scroll range from the previous frame's content.
            for _ in 0..<3 {
                runHeadlessFrame {
                    Window("Group Box Layout", size: ImVec2(500, 400)) {
                        Text("Above the box")
                        let boxTop = UI.cursorPos.y
                        let avail = UI.contentRegionAvail.y
                        PlatinumGroupBox(title, width: 400) {
                            Child("##list", size: ImVec2(380, avail - PlatinumGroupBox.chromeHeight(titled: !title.isEmpty))) {
                                Text("Row")
                            }
                        }
                        let _ = {
                            unusedHeight = boxTop + avail - ImGui.GetItemRectMax().y + ImGui.GetWindowPos().y
                            scrollMax = ImGui.GetScrollMaxY()
                        }()
                    }
                }
            }
            #expect(scrollMax == 0)
            #expect(abs(unusedHeight) < 0.5)
        }
    }
}

@Suite("SystemTray")
struct SystemTrayTests {
    @Test("TrayIcon validates RGBA buffer dimensions")
    func trayIconValidation() {
        let valid = TrayIcon(rgba: [UInt8](repeating: 255, count: 4 * 4 * 4), width: 4, height: 4, isTemplate: true)
        #expect(valid.isValid)
        #expect(valid.isTemplate)

        let wrongCount = TrayIcon(rgba: [UInt8](repeating: 0, count: 10), width: 4, height: 4)
        #expect(!wrongCount.isValid)

        let zeroSize = TrayIcon(rgba: [], width: 0, height: 4)
        #expect(!zeroSize.isValid)
    }

    @Test("TrayMenuItem signature detects structural and state changes")
    func trayMenuSignature() {
        let base: [TrayMenuItem] = [
            .action(title: "Chooser...") {},
            .action(title: "AppleShare", isChecked: false, isEnabled: true) {},
            .separator,
            .submenu(title: "Tools", items: [
                .action(title: "AppleTalk Tools...") {},
            ]),
        ]
        let identicalClosuresDifferent: [TrayMenuItem] = [
            .action(title: "Chooser...") {},
            .action(title: "AppleShare", isChecked: false, isEnabled: true) {},
            .separator,
            .submenu(title: "Tools", items: [
                .action(title: "AppleTalk Tools...") {},
            ]),
        ]
        #expect(TrayMenuItem.signature(for: base) == TrayMenuItem.signature(for: identicalClosuresDifferent))

        let checkedChanged: [TrayMenuItem] = [
            .action(title: "Chooser...") {},
            .action(title: "AppleShare", isChecked: true, isEnabled: true) {},
            .separator,
            .submenu(title: "Tools", items: [
                .action(title: "AppleTalk Tools...") {},
            ]),
        ]
        #expect(TrayMenuItem.signature(for: base) != TrayMenuItem.signature(for: checkedChanged))

        let buttonVsCheckbox: [TrayMenuItem] = [
            .action(title: "Chooser...") {},
            .action(title: "AppleShare", isChecked: nil, isEnabled: true) {},
            .separator,
            .submenu(title: "Tools", items: [
                .action(title: "AppleTalk Tools...") {},
            ]),
        ]
        #expect(TrayMenuItem.signature(for: base) != TrayMenuItem.signature(for: buttonVsCheckbox))

        let enabledChanged: [TrayMenuItem] = [
            .action(title: "Chooser...") {},
            .action(title: "AppleShare", isChecked: false, isEnabled: false) {},
            .separator,
            .submenu(title: "Tools", items: [
                .action(title: "AppleTalk Tools...") {},
            ]),
        ]
        #expect(TrayMenuItem.signature(for: base) != TrayMenuItem.signature(for: enabledChanged))

        let submenuChanged: [TrayMenuItem] = [
            .action(title: "Chooser...") {},
            .action(title: "AppleShare", isChecked: false, isEnabled: true) {},
            .separator,
            .submenu(title: "Tools", items: [
                .action(title: "AppleTalk Tools...") {},
                .action(title: "Router...") {},
            ]),
        ]
        #expect(TrayMenuItem.signature(for: base) != TrayMenuItem.signature(for: submenuChanged))

        let withSectionHeader: [TrayMenuItem] = [
            .sectionHeader(title: "Services"),
            .action(title: "AppleShare", isChecked: false, isEnabled: true) {},
        ]
        let withRenamedSectionHeader: [TrayMenuItem] = [
            .sectionHeader(title: "Utilities"),
            .action(title: "AppleShare", isChecked: false, isEnabled: true) {},
        ]
        let withSeparatorInstead: [TrayMenuItem] = [
            .separator,
            .action(title: "AppleShare", isChecked: false, isEnabled: true) {},
        ]
        #expect(TrayMenuItem.signature(for: withSectionHeader) != TrayMenuItem.signature(for: withRenamedSectionHeader))
        #expect(TrayMenuItem.signature(for: withSectionHeader) != TrayMenuItem.signature(for: withSeparatorInstead))
    }
}

@Suite("PlatinumBevelButton Popup Toggle", .serialized)
@MainActor
struct PlatinumBevelButtonPopupToggleTests {
    @Test("NativeWindowManager suppresses reopen when popup was dismissed on mouse-down")
    func nativeWindowManagerToggleSuppression() {
        withHeadlessImGuiContext {
            let rootCtx = ImGui.GetCurrentContext()!
            let atlas = ImGui.GetIO().pointee.Fonts!
            let host = MockNativeWindowHost()
            let mgr = NativeWindowManager.shared
            mgr.start(host: host, rootContext: rootCtx, sharedFontAtlas: atlas)
            defer { mgr.stop() }

            // Frame 1: Render toolbar window and open popup on its bevel button
            var openOnFrame = true
            mgr.beginFrame()
            Window("AfterTalk###toolbar_test", size: ImVec2(120, 60)) {
                if openOnFrame {
                    mgr.openPopup(id: "##bevel_menu_tb_test", anchor: ImVec2(4, 46))
                    openOnFrame = false
                }
                #expect(mgr.isPopupOpen(id: "##bevel_menu_tb_test"))
                Popup("##bevel_menu_tb_test") {
                    MenuItem("Action") {}
                }
            }.render()
            mgr.endFrame()

            #expect(mgr.hasOpenMenuOrComboPopup)

            // Mouse-down outside the popup dismisses it and records suppression for toggle-closed
            mgr.dismissAllPopups(recordForToggleSuppression: true)
            #expect(!mgr.hasOpenMenuOrComboPopup)

            // Frame 2: Matching release consumes suppression once so button stays closed
            var firstConsume = false
            var secondConsume = false
            mgr.beginFrame()
            Window("AfterTalk###toolbar_test", size: ImVec2(120, 60)) {
                firstConsume = mgr.consumePopupDismissedOnMouseDown(id: "##bevel_menu_tb_test")
                secondConsume = mgr.consumePopupDismissedOnMouseDown(id: "##bevel_menu_tb_test")
            }.render()
            mgr.endFrame()

            #expect(firstConsume == true)
            #expect(secondConsume == false)
        }
    }
}

@Suite("Linux OpenGL Context Fallback")
struct OpenGLContextProfileTests {
    @Test("Default fallback tries Desktop OpenGL 3.3 Core then OpenGL ES 3.0 (#version 300 es)")
    func defaultFallbackOrder() {
        let profiles = OpenGLContextProfile.fallbackOrder()
        #expect(profiles == [.desktopGL33, .gles30])

        #expect(profiles[0].isES == false)
        #expect(profiles[0].majorVersion == 3)
        #expect(profiles[0].minorVersion == 3)
        #expect(profiles[0].glslVersion == "#version 330")

        #expect(profiles[1].isES == true)
        #expect(profiles[1].majorVersion == 3)
        #expect(profiles[1].minorVersion == 0)
        #expect(profiles[1].glslVersion == "#version 300 es")
    }

    @Test("forceGLES selects OpenGL ES 3.0 directly")
    func forceGLESSelection() {
        let profiles = OpenGLContextProfile.fallbackOrder(forceGLES: true)
        #expect(profiles == [.gles30])
    }
}

// MARK: - Keyboard Navigation, Focus Rings & Type-Ahead Tests

@Suite("SwiftImGui Keyboard Navigation & Focus Rings", .serialized)
@MainActor
struct KeyboardNavigationTests {
    @Test("Platinum focus ring color adapts to Light, Dark, colored, and achromatic schemes")
    func platinumFocusRingColors() {
        withHeadlessImGuiContext {
            defer {
                PlatinumSetDarkMode(false)
                PlatinumSetColorScheme(0x99, 0x99, 0xCC, 0xBB, 0xBB, 0xEE, 0x77, 0x77, 0xAA, 0x55, 0x55, 0x88, 0x33, 0x33, 0x66)
            }

            // Light Lavender
            PlatinumSetDarkMode(false)
            PlatinumSetColorScheme(0x99, 0x99, 0xCC, 0xBB, 0xBB, 0xEE, 0x77, 0x77, 0xAA, 0x55, 0x55, 0x88, 0x33, 0x33, 0x66)
            var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0
            PlatinumGetFocusRingColor(&r, &g, &b)
            #expect(r == 0x77 && g == 0x77 && b == 0xAA)

            // Light Achromatic (Silver) uses classic Appearance Manager indigo focus accent
            PlatinumSetColorScheme(0xCC, 0xCC, 0xCC, 0xEE, 0xEE, 0xEE, 0xAA, 0xAA, 0xAA, 0x77, 0x77, 0x77, 0x55, 0x55, 0x55)
            PlatinumGetFocusRingColor(&r, &g, &b)
            #expect(r == 0x55 && g == 0x66 && b == 0xAA)

            // Dark Lavender boosts luminance for clear visibility on #2B2B2F dark chrome
            PlatinumSetDarkMode(true)
            PlatinumSetColorScheme(0x99, 0x99, 0xCC, 0xBB, 0xBB, 0xEE, 0x77, 0x77, 0xAA, 0x55, 0x55, 0x88, 0x33, 0x33, 0x66)
            PlatinumGetFocusRingColor(&r, &g, &b)
            #expect(b > r)
            #expect(b >= 0xA0)

            // Dark Achromatic (Silver)
            PlatinumSetColorScheme(0xCC, 0xCC, 0xCC, 0xEE, 0xEE, 0xEE, 0xAA, 0xAA, 0xAA, 0x77, 0x77, 0x77, 0x55, 0x55, 0x55)
            PlatinumGetFocusRingColor(&r, &g, &b)
            #expect(r == 0x7A && g == 0x9E && b == 0xD8)
        }
    }

    @Test("Tab and Shift-Tab traverse across Child boundaries and all Platinum control types")
    func tabTraversalAcrossControlsAndChild() {
        withHeadlessImGuiContext {
            var checked = false
            var radio: Int32 = 0
            var tabIdx: Int32 = 0
            var listSel: Int32 = 1
            var triOpen = false
            var tapCount = 0

            let checkedB = Binding(get: { checked }, set: { checked = $0 })
            let radioB = Binding(get: { radio }, set: { radio = $0 })
            let tabB = Binding(get: { tabIdx }, set: { tabIdx = $0 })
            let listB = Binding(get: { listSel }, set: { listSel = $0 })

            var capturedIDs: [String: ImGuiID] = [:]

            @MainActor @UIBuilder func renderForm() -> Void {
                Window("TabTraversalTest", size: ImVec2(520, 420), sizeCondition: .always) {
                    Checkbox("Enable AppleTalk", value: checkedB)
                    let _ = { capturedIDs["checkbox"] = ImGui.GetItemID() }()

                    RadioButtonInt("Option A", value: radioB, buttonValue: 0)
                    let _ = { capturedIDs["radioA"] = ImGui.GetItemID() }()
                    RadioButtonInt("Option B", value: radioB, buttonValue: 1)
                    let _ = { capturedIDs["radioB"] = ImGui.GetItemID() }()

                    Child("##inner_list", size: ImVec2(240, 90), childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                        SelectableList(count: 4, selection: listB) { i in
                            Text("Server \(i)")
                        }
                    }

                    DisclosureTriangle("##tri", isOpen: triOpen) {
                        triOpen.toggle()
                    }
                    let _ = { capturedIDs["tri"] = ImGui.GetItemID() }()

                    TapArea("##tile", size: ImVec2(60, 40)) {
                        Text("Tile")
                    }
                    .onTap { tapCount += 1 }
                    let _ = {
                        capturedIDs["tile"] = "##tile".withCString { cstr in
                            ImGui.GetID(cstr, cstr + strlen(cstr))
                        }
                    }()

                    PlatinumTabView("##tabs", tabs: ["General", "Advanced"], selection: tabB) {
                        Button("Inside Tab") {}
                        let _ = { capturedIDs["insideTabBtn"] = ImGui.GetItemID() }()
                    }

                    Button("Cancel") {}
                    let _ = { capturedIDs["cancel"] = ImGui.GetItemID() }()
                    SameLine()
                    Button("OK") {}.isDefault(true)
                    let _ = { capturedIDs["ok"] = ImGui.GetItemID() }()
                }
            }

            // Warm-up frames (idle: nav cursor must stay hidden)
            for _ in 0..<2 {
                runHeadlessFrame(renderForm)
            }
            #expect(!UI.isNavCursorVisible)

            // Walk forward with Tab and verify every control (including inside Child and PlatinumTabView) is visited
            var visitedNavIDs: [ImGuiID] = []
            for _ in 0..<14 {
                UI.injectKeyPress(ImGuiKey_Tab)
                runHeadlessFrame(renderForm)
                runHeadlessFrame(renderForm)
                #expect(UI.isNavCursorVisible)
                visitedNavIDs.append(UI.navId)
            }

            #expect(visitedNavIDs.contains(capturedIDs["checkbox"]!))
            #expect(visitedNavIDs.contains(capturedIDs["radioA"]!))
            #expect(visitedNavIDs.contains(capturedIDs["radioB"]!))
            #expect(visitedNavIDs.contains(capturedIDs["tri"]!))
            #expect(visitedNavIDs.contains(capturedIDs["tile"]!))
            #expect(visitedNavIDs.contains(capturedIDs["insideTabBtn"]!))
            #expect(visitedNavIDs.contains(capturedIDs["cancel"]!))
            #expect(visitedNavIDs.contains(capturedIDs["ok"]!))

            // Shift-Tab moves backwards to the exact previous control cleanly
            let prevNavID = visitedNavIDs[visitedNavIDs.count - 2]
            let io = ImGui.GetIO()
            io.pointee.AddKeyEvent(ImGuiMod_Shift, true)
            io.pointee.AddKeyEvent(ImGuiKey_Tab, true)
            runHeadlessFrame(renderForm)
            io.pointee.AddKeyEvent(ImGuiKey_Tab, false)
            io.pointee.AddKeyEvent(ImGuiMod_Shift, false)
            runHeadlessFrame(renderForm)
            #expect(UI.navId == prevNavID)
            #expect(UI.isNavCursorVisible)
        }
    }

    @Test("Arrow keys select radio buttons in every window's own context")
    func radioArrowsPerContext() {
        withHeadlessImGuiContext {
            let first = ImGui.GetCurrentContext()
            withHeadlessImGuiContext {
                let second = ImGui.GetCurrentContext()
                var radio: Int32 = 0
                let radioB = Binding(get: { radio }, set: { radio = $0 })
                @MainActor @UIBuilder func render() -> Void {
                    Window("Radios", size: ImVec2(300, 200), sizeCondition: .always) {
                        RadioButtonInt("One", value: radioB, buttonValue: 0)
                        RadioButtonInt("Two", value: radioB, buttonValue: 1)
                    }
                }
                // As the desktop does: the frame starts in the first context, the window has its own.
                @MainActor func frame() {
                    ImGui.SetCurrentContext(first)
                    KeyboardNavState.shared.beginFrame()
                    ImGui.SetCurrentContext(second)
                    ImGui.NewFrame()
                    render()
                    ImGui.Render()
                }
                for _ in 0..<2 { frame() }
                UI.injectKeyPress(ImGuiKey_Tab)
                for _ in 0..<2 { frame() }
                UI.injectKeyPress(ImGuiKey_DownArrow)
                for _ in 0..<3 { frame() }
                #expect(radio == 1)
            }
            ImGui.SetCurrentContext(first)
        }
    }

    // As on a Mac, where ImGui swaps Command and Control, and as elsewhere.
    @Test("Letting go of held keys leaves none down", arguments: [true, false])
    func releaseHeldKeys(macBehaviors: Bool) {
        withHeadlessImGuiContext {
            let io = ImGui.GetIO()
            io.pointee.ConfigMacOSXBehaviors = macBehaviors
            io.pointee.AddKeyEvent(ImGuiMod_Super, true)
            io.pointee.AddKeyEvent(ImGuiKey_I, true)
            for _ in 0..<2 { runHeadlessFrame {} }
            #expect(io.pointee.KeyMods != 0 && ImGui.IsKeyDown(ImGuiKey_I))
            CImGui_ReleaseHeldKeys()
            for _ in 0..<2 { runHeadlessFrame {} }
            #expect(io.pointee.KeyMods == 0 && !ImGui.IsKeyDown(ImGuiKey_I))
        }
    }

    @Test("Space activates Checkbox, RadioButton, DisclosureTriangle, and focused Button")
    func spaceActivationAcrossWidgets() {
        withHeadlessImGuiContext {
            var checked = false
            var radio: Int32 = 0
            var triOpen = false
            var btnClicks = 0

            let checkedB = Binding(get: { checked }, set: { checked = $0 })
            let radioB = Binding(get: { radio }, set: { radio = $0 })

            @MainActor @UIBuilder func renderWidgets() -> Void {
                Window("SpaceActivationTest", size: ImVec2(400, 260), sizeCondition: .always) {
                    Checkbox("Check Me", value: checkedB)
                    RadioButtonInt("First", value: radioB, buttonValue: 0)
                    RadioButtonInt("Second", value: radioB, buttonValue: 1)
                    DisclosureTriangle("##disc", isOpen: triOpen) { triOpen.toggle() }
                    Button("Trigger") { btnClicks += 1 }
                }
            }

            for _ in 0..<2 { runHeadlessFrame(renderWidgets) }

            // Tab 1 -> Checkbox, Space toggles checked == true
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderWidgets)
            runHeadlessFrame(renderWidgets)
            UI.injectKeyPress(ImGuiKey_Space)
            runHeadlessFrame(renderWidgets)
            #expect(checked == true)

            // Tab -> Radio 0 -> Tab -> Radio 1, Space selects radio == 1
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderWidgets)
            runHeadlessFrame(renderWidgets)
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderWidgets)
            runHeadlessFrame(renderWidgets)
            UI.injectKeyPress(ImGuiKey_Space)
            runHeadlessFrame(renderWidgets)
            #expect(radio == 1)

            // Tab -> DisclosureTriangle, Right arrow opens it, Left arrow closes it, Space opens it
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderWidgets)
            runHeadlessFrame(renderWidgets)
            UI.injectKeyPress(ImGuiKey_RightArrow)
            runHeadlessFrame(renderWidgets)
            #expect(triOpen == true)
            UI.injectKeyPress(ImGuiKey_LeftArrow)
            runHeadlessFrame(renderWidgets)
            #expect(triOpen == false)
            UI.injectKeyPress(ImGuiKey_Space)
            runHeadlessFrame(renderWidgets)
            #expect(triOpen == true)

            // Tab -> Button, Space clicks it
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderWidgets)
            runHeadlessFrame(renderWidgets)
            UI.injectKeyPress(ImGuiKey_Space)
            runHeadlessFrame(renderWidgets)
            #expect(btnClicks == 1)
        }
    }

    @Test("Return activates default button when idle, and focused Cancel without double-firing OK")
    func defaultButtonReturnDisambiguation() {
        withHeadlessImGuiContext {
            var cancelCount = 0
            var okCount = 0

            @MainActor @UIBuilder func renderDialog() -> Void {
                Window("DefaultButtonTest", size: ImVec2(320, 140), sizeCondition: .always) {
                    Button("Cancel") { cancelCount += 1 }
                    SameLine()
                    Button("OK") { okCount += 1 }.isDefault(true)
                }
            }

            for _ in 0..<2 { runHeadlessFrame(renderDialog) }

            // No visible nav cursor yet -> Enter activates default OK button ONLY
            UI.injectKeyPress(ImGuiKey_Enter)
            runHeadlessFrame(renderDialog)
            #expect(okCount == 1)
            #expect(cancelCount == 0)

            // Tab onto Cancel (visible focus ring on Cancel) -> Enter activates Cancel ONLY (must NOT fire OK!)
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderDialog)
            runHeadlessFrame(renderDialog)
            UI.injectKeyPress(ImGuiKey_Enter)
            runHeadlessFrame(renderDialog)
            #expect(cancelCount == 1)
            #expect(okCount == 1)
        }
    }

    @Test("Tab then Return in an alert presses the safe button, not the one before it")
    func firstTabGoesToTheFocusedFirstButton() {
        withHeadlessImGuiContext {
            var deleteCount = 0
            var cancelCount = 0
            var opens = true
            let trigger = Binding(get: { opens }, set: { opens = $0 })

            @MainActor @UIBuilder func renderDialog() -> Void {
                Window("AlertOwner", size: ImVec2(320, 140), sizeCondition: .always) {
                    OpenPopupTrigger("Alert", trigger: trigger)
                    PopupModal("Alert") {
                        DialogButtonBar(trailing: [
                            DialogButton("Delete") { deleteCount += 1 },
                            DialogButton("Cancel", isDefault: true, isFocusedFirst: true) { cancelCount += 1 },
                        ])
                    }
                }
            }

            for _ in 0..<4 { runHeadlessFrame(renderDialog) }
            UI.injectKeyPress(ImGuiKey_Tab)
            for _ in 0..<2 { runHeadlessFrame(renderDialog) }
            UI.injectKeyPress(ImGuiKey_Enter)
            runHeadlessFrame(renderDialog)
            #expect(deleteCount == 0)
            #expect(cancelCount == 1)
        }
    }

    @Test("Escape and Cmd+. dismiss PopupModal and trigger Escape KeyboardShortcut")
    func escapeAndCmdPeriodDismissal() {
        withHeadlessImGuiContext {
            var escapeCount = 0
            var triggerModal = false
            var modalDismissed = 0

            let triggerB = Binding(get: { triggerModal }, set: { triggerModal = $0 })

            @MainActor @UIBuilder func renderScene() -> Void {
                Window("CancelKeyTest", size: ImVec2(360, 200), sizeCondition: .always) {
                    KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) {
                        escapeCount += 1
                    }
                    OpenPopupTrigger("ConfirmModal", trigger: triggerB)
                    PopupModal("ConfirmModal", onDismiss: { modalDismissed += 1 }) {
                        Text("Modal body")
                        Button("OK") { CloseCurrentPopup.now() }.isDefault(true)
                    }
                }
            }

            for _ in 0..<2 { runHeadlessFrame(renderScene) }

            // Cmd+. fires Escape KeyboardShortcut on the focused window
            let io = ImGui.GetIO()
            io.pointee.AddKeyEvent(ImGuiMod_Super, true)
            io.pointee.AddKeyEvent(ImGuiKey_Period, true)
            runHeadlessFrame(renderScene)
            io.pointee.AddKeyEvent(ImGuiKey_Period, false)
            io.pointee.AddKeyEvent(ImGuiMod_Super, false)
            runHeadlessFrame(renderScene)
            #expect(escapeCount == 1)

            // Open modal, then dismiss with Cmd+. (must dismiss modal, not fire parent window shortcut)
            triggerModal = true
            runHeadlessFrame(renderScene)
            runHeadlessFrame(renderScene)

            io.pointee.AddKeyEvent(ImGuiMod_Super, true)
            io.pointee.AddKeyEvent(ImGuiKey_Period, true)
            runHeadlessFrame(renderScene)
            io.pointee.AddKeyEvent(ImGuiKey_Period, false)
            io.pointee.AddKeyEvent(ImGuiMod_Super, false)
            runHeadlessFrame(renderScene)
            #expect(modalDismissed == 1)
            #expect(escapeCount == 1)
        }
    }

    @Test("Escape closes an open pop-up menu, and only the next one the dialog around it")
    func escapeClosesMenuFirst() {
        withHeadlessImGuiContext {
            @MainActor final class Scene {
                @State var choice: Int32 = 0
                @State var opensModal = false
                var dismissed = 0
                var menuIsOpen = false
                var menuButton = ImVec2(0, 0)
            }
            let scene = Scene()

            @MainActor @UIBuilder func render() -> Void {
                Window("MenuInDialog", size: ImVec2(500, 300), sizeCondition: .always) {
                    OpenPopupTrigger("Edit###edit", trigger: scene.$opensModal)
                    PopupModal("Edit###edit", size: ImVec2(320, 0), onDismiss: { scene.dismissed += 1 }) {
                        Combo("##schedule", currentItem: scene.$choice, items: ["Manual", "Hourly", "Daily"])
                        let _ = {
                            let low = ImGui.GetItemRectMin(), high = ImGui.GetItemRectMax()
                            scene.menuButton = ImVec2((low.x + high.x) / 2, (low.y + high.y) / 2)
                            scene.menuIsOpen = ImGui.IsPopupOpen("", ImGuiPopupFlags(ImGuiPopupFlags_AnyPopupId.rawValue))
                        }()
                        Button("OK") { CloseCurrentPopup.now() }.isDefault(true)
                    }
                }
            }
            @MainActor func frames(_ count: Int) { for _ in 0..<count { runHeadlessFrame(render) } }
            @MainActor func pressEscape() {
                UI.injectKeyPress(ImGuiKey_Escape)
                frames(3)
            }

            frames(2)
            scene.opensModal = true
            frames(4)
            let io = ImGui.GetIO()
            io.pointee.AddMousePosEvent(scene.menuButton.x, scene.menuButton.y)
            frames(2)
            io.pointee.AddMouseButtonEvent(0, true)
            frames(1)
            io.pointee.AddMouseButtonEvent(0, false)
            frames(3)
            io.pointee.AddMousePosEvent(2, 2)
            frames(2)
            #expect(scene.menuIsOpen)

            pressEscape()
            #expect(!scene.menuIsOpen && scene.dismissed == 0)
            pressEscape()
            #expect(scene.dismissed == 1)
        }
    }

    @Test("An edit in a field keeps a text that is longer than the field's buffer")
    func longTextIsKept() {
        withHeadlessImGuiContext {
            @MainActor final class Scene { @State var text = String(repeating: "a", count: 300) }
            let scene = Scene()
            @MainActor func frame() {
                runHeadlessFrame {
                    Window("LongText", size: ImVec2(300, 200), sizeCondition: .always) {
                        InputText("##field", text: scene.$text, bufferSize: 16)
                    }
                }
            }
            frame()
            UI.injectKeyPress(ImGuiKey_Tab)
            for _ in 0..<3 { frame() }
            UI.injectKeyPress(ImGuiKey_End)
            frame()
            UI.injectKeyPress(ImGuiKey_Backspace)
            for _ in 0..<3 { frame() }
            #expect(scene.text == String(repeating: "a", count: 299))
        }
    }

    @Test("Menus show names as they are", arguments: ["", "###", "A##1", "Mac###x"])
    func namesInMenus(name: String) {
        withHeadlessImGuiContext {
            @MainActor final class Scene { @State var choice: Int32 = 0 }
            let scene = Scene()
            var widths: [Float] = []
            for _ in 0..<2 {
                runHeadlessFrame {
                    Window("Names", size: ImVec2(300, 200), sizeCondition: .always) {
                        Group { MenuItem(name) {} }
                        let _ = widths.append(ImGui.GetItemRectSize().x)
                        Combo("##names", currentItem: scene.$choice, items: [name, name, "Other"])
                    }
                }
            }
            #expect(widths.allSatisfy { $0 > 0 })
        }
    }

    @Test("A window with only a smallest size is not smaller")
    func onlySmallestSize() {
        withHeadlessImGuiContext {
            var size = ImVec2(0, 0)
            for _ in 0..<2 {
                runHeadlessFrame {
                    Window("Small", size: ImVec2(50, 50), sizeCondition: .always, minSize: ImVec2(200, 150)) {
                        let _ = { size = ImGui.GetWindowSize() }()
                    }
                }
            }
            #expect(size.x == 200 && size.y == 150)
        }
    }

    @Test("A menu item's action sees the new state of its check mark")
    func menuItemActionSeesNewValue() {
        withHeadlessImGuiContext {
            @MainActor final class Scene {
                @State var isOn = false
                var seen: [Bool] = []
                var place = ImVec2(0, 0)
            }
            let scene = Scene()

            @MainActor @UIBuilder func render() -> Void {
                Window("CheckedItem", size: ImVec2(300, 200), sizeCondition: .always) {
                    MenuItem("Show Invisible Files", selected: scene.$isOn) { scene.seen.append(scene.isOn) }
                    let _ = {
                        let low = ImGui.GetItemRectMin(), high = ImGui.GetItemRectMax()
                        scene.place = ImVec2((low.x + high.x) / 2, (low.y + high.y) / 2)
                    }()
                }
            }
            for _ in 0..<2 { runHeadlessFrame(render) }
            let io = ImGui.GetIO()
            for _ in 0..<2 {
                io.pointee.AddMousePosEvent(scene.place.x, scene.place.y)
                for _ in 0..<2 { runHeadlessFrame(render) }
                io.pointee.AddMouseButtonEvent(0, true)
                runHeadlessFrame(render)
                io.pointee.AddMouseButtonEvent(0, false)
                for _ in 0..<2 { runHeadlessFrame(render) }
            }
            #expect(scene.seen == [true, false])
        }
    }

    @Test("PlatinumTabView switches tabs with Left/Right/Home/End arrows")
    func platinumTabViewArrowNavigation() {
        withHeadlessImGuiContext {
            var tabSel: Int32 = 0
            let tabB = Binding(get: { tabSel }, set: { tabSel = $0 })

            @MainActor @UIBuilder func renderTabs() -> Void {
                Window("TabNavTest", size: ImVec2(420, 220), sizeCondition: .always) {
                    PlatinumTabView("##ptv", tabs: ["Interfaces", "LocalTalk", "Advanced"], selection: tabB) {
                        Text("Body \(tabSel)")
                    }
                }
            }

            for _ in 0..<2 { runHeadlessFrame(renderTabs) }

            // Tab onto the active tab header
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderTabs)
            runHeadlessFrame(renderTabs)

            // Right arrow -> tab 1 ("LocalTalk")
            UI.injectKeyPress(ImGuiKey_RightArrow)
            runHeadlessFrame(renderTabs)
            #expect(tabSel == 1)

            // End -> tab 2 ("Advanced")
            UI.injectKeyPress(ImGuiKey_End)
            runHeadlessFrame(renderTabs)
            #expect(tabSel == 2)

            // Home -> tab 0 ("Interfaces")
            UI.injectKeyPress(ImGuiKey_Home)
            runHeadlessFrame(renderTabs)
            #expect(tabSel == 0)
        }
    }

    @Test("SelectableList rows keep their own IDs from frame to frame, also with ### in a name")
    func selectableListRowIDsAreStable() {
        withHeadlessImGuiContext {
            var ids: [Int: Set<ImGuiID>] = [:]
            // New strings in each frame, as the Chooser makes them. They stay alive, so each has its own address.
            var strings: [String] = []

            @MainActor @UIBuilder func renderList() -> Void {
                Window("ListRowIDTest", size: ImVec2(360, 260), sizeCondition: .always) {
                    SelectableList(count: 3, selection: .constant(0)) { i in
                        let _ = { ids[i, default: []].insert(ImGui.GetItemID()) }()
                        Text("Server \(i)")
                    }
                    .rowID { i in
                        strings.append("a file server with a long name, number \(i)###Files")
                        return strings[strings.count - 1]
                    }
                }
            }
            for _ in 0..<4 { runHeadlessFrame(renderList) }

            #expect(ids.count == 3)
            #expect(ids.values.allSatisfy { $0.count == 1 })
            #expect(Set(ids.values.flatMap { $0 }).count == 3)
        }
    }

    @Test("SelectableList roving Tab stop, Home/End/Page navigation, and type-ahead selection")
    func selectableListKeyboardNavigationAndTypeAhead() {
        withHeadlessImGuiContext {
            KeyboardNavState.shared.resetTypeAheadBuffers()
            let rows = ["On Network", "AppleShare IP", "Macintosh SE/30", "PowerMac G4", "Quadra 800"]
            var sel: Int32 = 1
            let selB = Binding(get: { sel }, set: { sel = $0 })
            var afterBtnID: ImGuiID = 0

            @MainActor @UIBuilder func renderList() -> Void {
                Window("ListNavTest", size: ImVec2(360, 260), sizeCondition: .always) {
                    Child("##list_well", size: ImVec2(320, 140), childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                        SelectableList(count: rows.count, selection: selB) { i in
                            Text(rows[i])
                        }
                        .rowSectionHeader { $0 == 0 ? rows[0] : nil }
                        .rowDisabled { $0 == 0 }
                        .typeAheadLabels { $0 == 0 ? nil : rows[$0] }
                    }
                    Button("Connect") {}.isDefault(true)
                    let _ = { afterBtnID = ImGui.GetItemID() }()
                }
            }

            for _ in 0..<2 { runHeadlessFrame(renderList) }

            // Tab 1 lands on the single roving Tab stop in the list (row 1)
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderList)
            runHeadlessFrame(renderList)

            // End jumps to last selectable row (4: Quadra 800)
            UI.injectKeyPress(ImGuiKey_End)
            runHeadlessFrame(renderList)
            #expect(sel == 4)

            // Home skips section header 0 and jumps to first selectable row (1: AppleShare IP)
            UI.injectKeyPress(ImGuiKey_Home)
            runHeadlessFrame(renderList)
            #expect(sel == 1)

            // Type-ahead "po" jumps straight to row 3 ("PowerMac G4")
            ImGui.GetIO().pointee.AddInputCharactersUTF8("po")
            runHeadlessFrame(renderList)
            #expect(sel == 3)

            // A single Tab immediately exits the list and lands on the Connect button (roving tabindex!)
            UI.injectKeyPress(ImGuiKey_Tab)
            runHeadlessFrame(renderList)
            runHeadlessFrame(renderList)
            #expect(UI.navId == afterBtnID)
        }
    }

    @Test("TypeAheadMatcher handles prefix matching, single-char cycling, timeout reset, and non-selectable rows")
    func typeAheadMatcherUnitBehavior() {
        var matcher = TypeAheadMatcher(timeout: 0.8)
        let labels = ["Header", "Mac7", "Mac9", "Macintosh SE/30", "PowerMac G4", "Quadra 800"]
        let selectable: (Int) -> Bool = { $0 != 0 }

        // Multi-char prefix: "p" -> PowerMac G4, "po" -> stays PowerMac G4
        #expect(matcher.match(typed: "p", now: 1.0, labels: labels, isSelectable: selectable, currentIndex: 1) == 4)
        #expect(matcher.match(typed: "o", now: 1.2, labels: labels, isSelectable: selectable, currentIndex: 4) == 4)

        // Timeout (> 0.8s) resets buffer: "m" matches Mac7
        #expect(matcher.match(typed: "m", now: 2.5, labels: labels, isSelectable: selectable, currentIndex: 4) == 1)

        // Repeated single-char "m" cycles Mac7 -> Mac9 -> Macintosh SE/30 -> Mac7
        #expect(matcher.match(typed: "m", now: 2.7, labels: labels, isSelectable: selectable, currentIndex: 1) == 2)
        #expect(matcher.match(typed: "m", now: 2.9, labels: labels, isSelectable: selectable, currentIndex: 2) == 3)
        #expect(matcher.match(typed: "m", now: 3.1, labels: labels, isSelectable: selectable, currentIndex: 3) == 1)

        // Multi-char disambiguation after reset: "maci" -> Macintosh SE/30
        #expect(matcher.match(typed: "maci", now: 5.0, labels: labels, isSelectable: selectable, currentIndex: 1) == 3)

        // Non-selectable header is never matched
        #expect(matcher.match(typed: "h", now: 7.0, labels: labels, isSelectable: selectable, currentIndex: 3) == nil)
    }

    @Test("NativeWindowManager restores focus to parent window when child popup closes")
    func nativePopupCloseRestoresParentFocus() {
        withHeadlessImGuiContext {
            let rootCtx = ImGui.GetCurrentContext()!
            let atlas = ImGui.GetIO().pointee.Fonts!
            let host = MockNativeWindowHost()
            let mgr = NativeWindowManager.shared
            mgr.start(host: host, rootContext: rootCtx, sharedFontAtlas: atlas)
            defer { mgr.stop() }

            var openOnFrame = true
            var closePopupNow = false

            @MainActor func step() {
                mgr.beginFrame()
                Window("Parent###parent_win", size: ImVec2(320, 200)) {
                    if openOnFrame {
                        mgr.openPopup(id: "##child_menu", anchor: ImVec2(10, 40))
                        openOnFrame = false
                    }
                    Popup("##child_menu") {
                        if closePopupNow {
                            CloseCurrentPopup.now()
                            closePopupNow = false
                        }
                        MenuItem("Item 1") {}
                    }
                }.render()
                mgr.endFrame()
            }

            // Frame 1: opens popup -> popup becomes focused
            step()
            #expect(mgr.hasOpenMenuOrComboPopup)

            // Frame 2: closes popup -> parent window focus is restored
            closePopupNow = true
            step()
            #expect(!mgr.hasOpenMenuOrComboPopup)
            #expect(host.focusedWindowKey == "###parent_win")
        }
    }

    @Test("PlatinumHitTest classifies WDEF 64 Zoom box alongside and without Collapse box")
    func platinumHitTestZoomBoxClassification() {
        // Active 500x320 window with Close, Zoom, and Collapse buttons (19pt titlebar -> 1x scale)
        // tbMaxX = 498, collapseLeft = 480..493, gap = 3px (477..480), zoomLeft = 464..477
        let withBoth = PlatinumHitTest.Metrics(
            windowWidth: 500,
            windowHeight: 320,
            titleBarHeight: 19,
            hasTitleBar: true,
            hasCloseButton: true,
            hasZoomButton: true,
            hasCollapseButton: true,
            isResizable: true,
            isCollapsed: false,
            isActive: true
        )
        #expect(PlatinumHitTest.classify(x: 470, y: 10, metrics: withBoth) == .zoomBox)
        #expect(PlatinumHitTest.classify(x: 486, y: 10, metrics: withBoth) == .collapseBox)
        #expect(PlatinumHitTest.classify(x: 10, y: 10, metrics: withBoth) == .closeBox)
        #expect(PlatinumHitTest.classify(x: 440, y: 10, metrics: withBoth) == .titleBar)

        // Inactive window hides titlebar widgets (authentic WDEF 64) -> returns .titleBar
        var inactive = withBoth
        inactive.isActive = false
        #expect(PlatinumHitTest.classify(x: 470, y: 10, metrics: inactive) == .titleBar)

        // Window without Zoom box -> same coordinates return .titleBar
        var withoutZoom = withBoth
        withoutZoom.hasZoomButton = false
        #expect(PlatinumHitTest.classify(x: 470, y: 10, metrics: withoutZoom) == .titleBar)
        #expect(PlatinumHitTest.classify(x: 486, y: 10, metrics: withoutZoom) == .collapseBox)

        // Window with Zoom box but NoCollapse -> Zoom shifts cleanly into the rightmost slot (480..493)
        var zoomOnly = withBoth
        zoomOnly.hasCollapseButton = false
        #expect(PlatinumHitTest.classify(x: 486, y: 10, metrics: zoomOnly) == .zoomBox)
        #expect(PlatinumHitTest.classify(x: 468, y: 10, metrics: zoomOnly) == .titleBar)
    }

    @Test("Window onZoom renders WDEF 64 Zoom box and invokes callback in standard and native modes")
    func windowZoomBoxCallbackStandardAndNative() {
        let originalDark = PlatinumIsDarkMode()
        defer { PlatinumSetDarkMode(originalDark) }

        // 1. Standard single-context ImGui mode (Light + Dark Platinum)
        withHeadlessImGuiContext {
            var zoomClicks = 0
            var open = true
            let openBinding = Binding(get: { open }, set: { open = $0 })

            // Window at (0, 0) sized 400x260:
            // titleBarHeight ~19 (or 21), tbMaxX = 398, collapseLeft ~ 380, zoomLeft ~ 364, center ~ (370, 10)
            @MainActor func renderZoomWindow() {
                Window(
                    "AfterTalk###zoom_std_test",
                    open: openBinding,
                    size: ImVec2(400, 260),
                    sizeCondition: .always,
                    position: ImVec2(20, 20),
                    positionCondition: .always,
                    onZoom: { zoomClicks += 1 }
                ) {
                    Text("Body")
                }.render()
            }

            // Initial frame to establish window rect & layout
            PlatinumSetDarkMode(false)
            runHeadlessFrame(renderZoomWindow)
            #expect(zoomClicks == 0)

            // Compute exact Zoom box center from actual window origin, width, and titlebar height
            var zoomCenter = ImVec2(390, 30)
            runHeadlessFrame {
                Window(
                    "AfterTalk###zoom_std_test",
                    open: openBinding,
                    size: ImVec2(400, 260),
                    sizeCondition: .always,
                    position: ImVec2(20, 20),
                    positionCondition: .always,
                    onZoom: { zoomClicks += 1 }
                ) {
                    OnWindowGeometry { pos, sz in
                        let tbH = CImGui_GetCurrentWindowTitleBarHeight()
                        let scale = tbH / 19.0
                        let btnSz = max(13.0, (13.0 * scale).rounded())
                        let collapseLeft = (pos.x + sz.x - 2.0) - (18.0 * scale).rounded()
                        let zoomLeft = collapseLeft - btnSz - (3.0 * scale).rounded()
                        let vTop = (4.0 * scale).rounded()
                        zoomCenter = ImVec2(zoomLeft + btnSz * 0.5, pos.y + vTop + btnSz * 0.5)
                    }
                    Text("Body")
                }
            }

            // Mouse move -> press -> release on Zoom box in Light Platinum
            let io = ImGui.GetIO()
            io.pointee.AddMousePosEvent(zoomCenter.x, zoomCenter.y)
            runHeadlessFrame(renderZoomWindow)
            io.pointee.AddMouseButtonEvent(0, true)
            runHeadlessFrame(renderZoomWindow)
            io.pointee.AddMouseButtonEvent(0, false)
            runHeadlessFrame(renderZoomWindow)
            #expect(zoomClicks == 1)

            // Repeat click in Dark Platinum mode to verify Dark CLUT path and idempotency
            PlatinumSetDarkMode(true)
            io.pointee.AddMouseButtonEvent(0, true)
            runHeadlessFrame(renderZoomWindow)
            io.pointee.AddMouseButtonEvent(0, false)
            runHeadlessFrame(renderZoomWindow)
            #expect(zoomClicks == 2)
        }

        // 2. Native multi-window mode: hitTestMetrics.hasZoomButton & Expanded <-> Compact transition
        guard let sharedAtlas = CImGui_CreateSharedFontAtlas(),
              let rootCtx = ImGuiBootstrap.configureContext(
                dpiScale: 1.0,
                showsMainWindow: false,
                sharedFontAtlas: sharedAtlas,
                nativeWindowMode: true
              ) else {
            Issue.record("Failed to create shared atlas or root ImGuiContext")
            return
        }
        ImGui.GetIO().pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        CImGui_LoadDefaultVectorFont(13.0)

        let host = MockNativeWindowHost()
        let mgr = NativeWindowManager.shared
        mgr.start(host: host, rootContext: rootCtx, sharedFontAtlas: sharedAtlas)
        defer {
            mgr.stop()
            ImGui.DestroyContext(rootCtx)
            CImGui_DestroySharedFontAtlas(sharedAtlas)
        }

        var isCompact = false
        var restoreExpanded = false
        let savedExpandedSize = ImVec2(640, 440)
        var nativeZoomClicks = 0

        @MainActor func stepNative() {
            ImGuiBootstrap.prepareFrame()
            mgr.beginFrame()
            Window(
                "AfterTalk###zoom_native_test",
                style: isCompact ? .fitted : .document,
                size: isCompact ? nil : savedExpandedSize,
                sizeCondition: restoreExpanded ? .always : .firstUseEver,
                onZoom: {
                    nativeZoomClicks += 1
                    isCompact.toggle()
                    if !isCompact { restoreExpanded = true }
                }
            ) {
                Button("ToolbarBtn", size: ImVec2(220, 42)) {}
                if !isCompact {
                    Text("Expanded Chooser Body")
                }
            }.render()
            if !isCompact && restoreExpanded {
                restoreExpanded = false
            }
            WindowFocusTracker.shared.endFrame()
            mgr.endFrame()
        }

        // Frame 1: Expanded mode, resizable == true, hasZoomButton == true
        stepNative()
        #expect(host.lastConstraintsByKey["###zoom_native_test"]?.resizable == true)
        let metrics = host.lastHitTestMetricsByKey["###zoom_native_test"]
        #expect(metrics?.hasZoomButton == true)

        // Click the actual Zoom box inside the native window's own ImGuiContext
        if let handle = host.handlesByKey["###zoom_native_test"], let metrics {
            let scale = max(19.0, metrics.titleBarHeight) / 19.0
            let btnSz = max(13.0, (13.0 * scale).rounded())
            let collapseLeft = (metrics.windowWidth - 2.0) - (18.0 * scale).rounded()
            let zoomLeft = collapseLeft - btnSz - (3.0 * scale).rounded()
            let vTop = (4.0 * scale).rounded()
            let zx = zoomLeft + btnSz * 0.5
            let zy = vTop + btnSz * 0.5
            #expect(PlatinumHitTest.classify(x: zx, y: zy, metrics: metrics) == .zoomBox)

            ImGui.SetCurrentContext(handle.imguiContext)
            ImGui.GetIO().pointee.AddMousePosEvent(zx, zy)
            stepNative()
            ImGui.SetCurrentContext(handle.imguiContext)
            ImGui.GetIO().pointee.AddMouseButtonEvent(0, true)
            stepNative()
            ImGui.SetCurrentContext(handle.imguiContext)
            ImGui.GetIO().pointee.AddMouseButtonEvent(0, false)
            stepNative()
            #expect(nativeZoomClicks == 1)
            #expect(isCompact == true)
        }

        // Next frame renders in compact auto-resized mode -> shrinks cleanly & hides grow box
        stepNative()
        #expect(host.lastConstraintsByKey["###zoom_native_test"]?.resizable == false)
        let compactSize = host.resizedEvents.last(where: { $0.key == "###zoom_native_test" })?.size
        #expect((compactSize?.y ?? 999) < 120)

        // Expand back -> restores exact 640x440 expanded size & resizable == true
        isCompact = false
        restoreExpanded = true
        stepNative()
        #expect(host.lastConstraintsByKey["###zoom_native_test"]?.resizable == true)
        let restoredSize = host.resizedEvents.last(where: { $0.key == "###zoom_native_test" })?.size
        #expect(restoredSize?.x == 640)
        #expect(restoredSize?.y == 440)
    }

    @Test("PlatinumBevelButton compact labeled mode uses exact symmetric padding and renders cleanly in Light & Dark Platinum")
    func compactLabeledBevelButtonWidthAndRendering() {
        let originalDark = PlatinumIsDarkMode()
        defer { PlatinumSetDarkMode(originalDark) }

        // Pure pixel-math symmetry check: totalWidth == 2 * sidePadding + contentWidth, leftPad == rightPad
        let withArrow = PlatinumBevelButton.computeCompactLayout(labelWidth: 44, badgeCount: 0, hasPopupArrow: true, iconSize: 16)
        #expect(withArrow.sidePadding == PlatinumBevelButton.compactSidePadding)
        #expect(withArrow.totalWidth == 2 * withArrow.sidePadding + withArrow.contentWidth)
        let arrowRightEdge = (withArrow.sidePadding + (withArrow.arrowOffsetX ?? 0) + PlatinumBevelButton.compactArrowWidth)
        let leftPad = withArrow.sidePadding + withArrow.iconOffsetX
        let rightPad = withArrow.totalWidth - arrowRightEdge
        #expect(leftPad == rightPad)
        #expect(withArrow.labelOffsetX == 16 + PlatinumBevelButton.compactElementGap)
        #expect((withArrow.arrowOffsetX ?? 0) == withArrow.labelOffsetX + 44 + PlatinumBevelButton.compactElementGap)

        let withBadge = PlatinumBevelButton.computeCompactLayout(labelWidth: 34, badgeCount: 2, hasPopupArrow: true, iconSize: 16)
        #expect(withBadge.totalWidth == 2 * withBadge.sidePadding + withBadge.contentWidth)
        let badgedArrowRightEdge = withBadge.sidePadding + (withBadge.arrowOffsetX ?? 0) + PlatinumBevelButton.compactArrowWidth
        #expect((withBadge.totalWidth - badgedArrowRightEdge) == withBadge.sidePadding)

        let withoutArrow = PlatinumBevelButton.computeCompactLayout(labelWidth: 44, badgeCount: 0, hasPopupArrow: false, iconSize: 16)
        #expect(withoutArrow.arrowOffsetX == nil)
        #expect(withoutArrow.totalWidth == 2 * withoutArrow.sidePadding + withoutArrow.contentWidth)
        #expect(withArrow.totalWidth - withoutArrow.totalWidth == PlatinumBevelButton.compactElementGap + PlatinumBevelButton.compactArrowWidth)

        withHeadlessImGuiContext {
            for dark in [false, true] {
                PlatinumSetDarkMode(dark)
                runHeadlessFrame {
                    let plainW = PlatinumBevelButton.compactWidth(label: "File Sharing", badgeCount: 0, hasPopupArrow: true)
                    let badgedW = PlatinumBevelButton.compactWidth(label: "Peers", badgeCount: 2, hasPopupArrow: true)
                    let unbadgedPeersW = PlatinumBevelButton.compactWidth(label: "Peers", badgeCount: 0, hasPopupArrow: true)
                    #expect(plainW > unbadgedPeersW)
                    #expect(badgedW > unbadgedPeersW)

                    Window("CompactToolbarTest", size: ImVec2(560, 120)) {
                        PlatinumBevelButton(
                            "tb_mounts",
                            label: "Mounts",
                            icon: ImTextureID_Invalid,
                            iconSize: 16,
                            size: ImVec2(PlatinumBevelButton.compactWidth(label: "Mounts"), PlatinumBevelButton.compactHeight)
                        ) {
                            MenuItem("Mounted Volumes...") {}
                        }
                        SameLine(spacing: 2)
                        PlatinumBevelButton(
                            "tb_print",
                            label: "Print Server",
                            dimmedLabel: true,
                            icon: ImTextureID_Invalid,
                            iconSize: 16,
                            size: ImVec2(PlatinumBevelButton.compactWidth(label: "Print Server"), PlatinumBevelButton.compactHeight)
                        ) {
                            MenuItem("Virtual Printers") {}
                        }
                        SameLine(spacing: 2)
                        PlatinumBevelButton(
                            "tb_peers",
                            label: "Peers",
                            icon: ImTextureID_Invalid,
                            iconSize: 16,
                            size: ImVec2(badgedW, PlatinumBevelButton.compactHeight),
                            badgeCount: 2
                        ) {
                            MenuItem("Peer Sharing") {}
                        }
                    }
                }
            }
        }
    }

    @Test("SyntaxHighlightedCodeEditor layout helpers and headless frame rendering")
    @MainActor
    func syntaxHighlightedCodeEditorLayoutAndRender() {
        let sample = "tell application \"Finder\"\n    -- comment ≠\n    return version\nend tell"
        let bytes = Array(sample.utf8)
        let lines = CodeEditorLayout.lineRanges(in: bytes)
        #expect(lines.count == 4)

        let pos = CodeEditorLayout.lineAndColumn(forByteOffset: bytes.count, in: sample)
        #expect(pos.line == 4)
        #expect(pos.column == 9)

        // Multi-line span splits cleanly across line boundaries
        let multiLineSpan = CodeEditorSpan(
            utf8Range: 0..<bytes.count,
            color: IM_COL32(0x00, 0x5A, 0x8D)
        )
        var cursor = 0
        for lineRange in lines {
            let sliced = CodeEditorLayout.spansForLine(
                lineRange: lineRange,
                allSpans: [multiLineSpan],
                startSpanIndex: &cursor
            )
            #expect(sliced.count == 1)
            #expect(sliced[0].utf8Range == lineRange)
        }

        // Render SyntaxHighlightedCodeEditor inside a headless ImGui frame (Light & Dark)
        var buffer = sample
        withHeadlessImGuiContext {
            for dark in [false, true] {
                PlatinumSetDarkMode(dark)
                runHeadlessFrame {
                    Window("CodeEditorTest", size: ImVec2(520, 300)) {
                        let binding = Binding<String>(get: { buffer }, set: { buffer = $0 })
                        SyntaxHighlightedCodeEditor("##test_code", text: binding, size: ImVec2(480, 220)) { src in
                            [CodeEditorSpan(utf8Range: 0..<src.utf8.count, color: IM_COL32(0, 0, 168), isBold: true)]
                        }
                        .errorLine(2)
                    }
                }
            }
        }
        #expect(buffer == sample)
    }

    @Test("HighlightedTextView renders read-only syntax-colored text with context menu in Light & Dark Platinum")
    @MainActor
    func highlightedTextViewHeadlessRender() {
        let prettyResult = """
        {
          version: "9.2.2",
          startup: {
            name: "Macintosh HD",
            control panels: folder "Control Panels" of folder "System Folder" of startup disk
          },
          disks: {"Macintosh HD", "Backup"}
        }
        """
        // Also test >4096-byte content to verify automatic buffer sizing without truncation
        let longLog = String(repeating: "[20:15:01] ← \"Macintosh HD\"\n", count: 200)

        withHeadlessImGuiContext {
            let originalDark = PlatinumIsDarkMode()
            defer { PlatinumSetDarkMode(originalDark) }

            for dark in [false, true] {
                PlatinumSetDarkMode(dark)
                runHeadlessFrame {
                    Window("HighlightedTextViewTest", size: ImVec2(560, 420)) {
                        HighlightedTextView("##test_result_view", text: prettyResult, size: ImVec2(520, 180)) { src in
                            [CodeEditorSpan(
                                utf8Range: 0..<src.utf8.count,
                                color: IM_COL32(0x00, 0x5A, 0x8D)
                            )]
                        }
                        .contextMenu {
                            MenuItem("Copy Result") {}
                        }

                        HighlightedTextView("##test_long_log_view", text: longLog, size: ImVec2(520, 180)) { src in
                            [CodeEditorSpan(
                                utf8Range: 0..<src.utf8.count,
                                color: IM_COL32(0x09, 0x69, 0x5B)
                            )]
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Overlapping Window Tests

@Suite("SwiftImGui Overlapping Windows", .serialized)
@MainActor
struct OverlappingWindowTests {
    @Test("Only the front window is under the pointer")
    func pointerIgnoresCoveredWindows() {
        withHeadlessImGuiContext {
            ImGui.GetIO().pointee.MousePos = ImVec2(200, 200)
            for frame in 0..<4 {
                var backPointer: ImVec2?
                var frontPointer: ImVec2?
                runHeadlessFrame {
                    Window("Back###back", size: ImVec2(400, 300), position: ImVec2(50, 50)) {
                        let _ = backPointer = UI.pointerPositionInCurrentWindow()
                        Text("Back")
                    }
                    Window("Front###front", size: ImVec2(400, 300), position: ImVec2(100, 100)) {
                        let _ = frontPointer = UI.pointerPositionInCurrentWindow()
                        Text("Front")
                    }
                }
                guard frame > 1 else { continue }
                #expect(UI.isPointerOverWindow(key: "###front"))
                #expect(!UI.isPointerOverWindow(key: "###back"))
                #expect(frontPointer != nil)
                #expect(backPointer == nil)
            }
        }
    }
}
