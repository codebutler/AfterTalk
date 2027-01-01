// swift-tools-version: 6.2
import PackageDescription
import Foundation

let isWasmGUI = ProcessInfo.processInfo.environment["AFTERTALK_ENABLE_WASM_GUI"] == "1"

let cimguiCoreSources: [String] = [
    "imgui/imgui.cpp",
    "imgui/imgui_demo.cpp",
    "imgui/imgui_draw.cpp",
    "imgui/imgui_tables.cpp",
    "imgui/imgui_widgets.cpp",
    "picture_font.cpp",
    "platinum_quickdraw.cpp",
    "platinum_cdef.cpp",
    "platinum_wdef.cpp",
    "platinum_widgets.cpp",
    "styled_text.cpp",
]

let backendSources: [String]
let cimguiDeps: [Target.Dependency]
let cimguiLinker: [LinkerSetting]
let swiftImGuiDeps: [Target.Dependency]

if isWasmGUI {
    backendSources = [
        "backends/imgui_impl_wasi_bridge.cpp",
    ]
    cimguiDeps = []
    cimguiLinker = []
    swiftImGuiDeps = ["CImGui"]
} else {
    #if os(macOS)
    backendSources = [
        "backends/imgui_impl_metal.mm",
        "backends/imgui_impl_osx.mm",
        "backends/imgui_impl_metal_bridge.mm",
    ]
    cimguiDeps = []
    cimguiLinker = [
        .linkedFramework("Metal"),
        .linkedFramework("MetalKit"),
        .linkedFramework("AppKit"),
        .linkedFramework("QuartzCore"),
        .linkedFramework("GameController"),
    ]
    swiftImGuiDeps = ["CImGui"]
    #else
    backendSources = [
        "backends/imgui_impl_sdl3.cpp",
        "backends/imgui_impl_opengl3.cpp",
        "backends/imgui_impl_opengl3_bridge.cpp",
    ]
    cimguiDeps = ["CSDL3"]
    cimguiLinker = [
        .linkedLibrary("m"),
        .linkedLibrary("GL"),
        .linkedLibrary("png"),
    ]
    swiftImGuiDeps = ["CImGui", "CSDL3"]
    #endif
}

let swiftImGuiTargets: [Target] = (isWasmGUI ? [] : [
    .systemLibrary(
        name: "CSDL3",
        pkgConfig: "sdl3",
        providers: [
            .brew(["sdl3"]),
            .apt(["libsdl3-dev"])
        ]
    ),
]) + [
    .target(
        name: "CImGui",
        dependencies: cimguiDeps,
        path: "Sources/CImGui",
        sources: cimguiCoreSources + backendSources,
        publicHeadersPath: "include",
        cxxSettings: [
            .headerSearchPath("imgui"),
            .headerSearchPath("backends"),
            .define("IMGUI_DISABLE_DEFAULT_SHELL_FUNCTIONS", .when(platforms: [.wasi])),
            .unsafeFlags(["-fno-exceptions"], .when(platforms: [.wasi])),
        ],
        linkerSettings: cimguiLinker
    ),
    .target(
        name: "SwiftImGui",
        dependencies: swiftImGuiDeps,
        swiftSettings: [
            .interoperabilityMode(.Cxx),
            .treatAllWarnings(as: .error),
        ] + (ProcessInfo.processInfo.environment["AFTERTALK_WASM_LIBC_INCLUDE"].map { inc in
            [SwiftSetting.unsafeFlags(["-Xcc", "-isystem", "-Xcc", inc], .when(platforms: [.wasi]))]
        } ?? [])
    ),
]

let package = Package(
    name: "SwiftImGui",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SwiftImGui", targets: ["SwiftImGui"]),
    ],
    targets: swiftImGuiTargets,
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx17
)
