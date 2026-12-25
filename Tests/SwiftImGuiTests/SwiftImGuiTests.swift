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

    // Single-viewport headless mode with on-demand CPU font rasterization.
    ImGuiBootstrap.setViewportsEnabled(false)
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

            // Viewports helper toggles cleanly
            ImGuiBootstrap.setViewportsEnabled(true)
            #expect(ImGuiBootstrap.isViewportsEnabled == true)
            ImGuiBootstrap.setViewportsEnabled(false)
            #expect(ImGuiBootstrap.isViewportsEnabled == false)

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
            var fixedGutter: Float = -1
            var autoResizeGutter: Float = -1
            var delayedClickCount = -1

            let checkedBinding = Binding(get: { checked }, set: { checked = $0 })
            let mixedBinding = Binding(get: { mixed }, set: { mixed = $0 })
            let textBinding = Binding(get: { text }, set: { text = $0 })

            for _ in 0..<2 {
                runHeadlessFrame {
                    Window("Resizable Document", size: ImVec2(480, 320), sizeCondition: .always) {
                        let _ = { resizableGutter = UI.windowBottomGutter }()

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

                    Window("Fixed Dialog", size: ImVec2(300, 180), flags: ImGuiWindowFlags(ImGuiWindowFlags_NoResize.rawValue)) {
                        let _ = { fixedGutter = UI.windowBottomGutter }()
                        Text("No grow box gutter here.")
                    }

                    Window("Auto Dialog", flags: ImGuiWindowFlags(ImGuiWindowFlags_AlwaysAutoResize.rawValue)) {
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
            #expect(delayedClickCount == 0)
            #expect(canvasRect != nil)
            #expect(canvasRect?.size.x == 64)
            #expect(canvasRect?.size.y == 24)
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
