// swift-tools-version:5.9
import PackageDescription

let cimguiCoreSources: [String] = [
    "imgui/imgui.cpp",
    "imgui/imgui_demo.cpp",
    "imgui/imgui_draw.cpp",
    "imgui/imgui_tables.cpp",
    "imgui/imgui_widgets.cpp",
    "platinum_quickdraw.cpp",
    "platinum_cdef.cpp",
]

#if os(macOS)
let backendSources: [String] = [
    "backends/imgui_impl_metal.mm",
    "backends/imgui_impl_osx.mm",
    "backends/imgui_impl_metal_bridge.mm",
]
let cimguiDeps: [Target.Dependency] = []
let cimguiLinker: [LinkerSetting] = [
    .linkedFramework("Metal"),
    .linkedFramework("MetalKit"),
    .linkedFramework("AppKit"),
    .linkedFramework("QuartzCore"),
    .linkedFramework("GameController"),
]
let swiftImGuiDeps: [Target.Dependency] = ["CImGui"]
#else
let backendSources: [String] = [
    "backends/imgui_impl_sdl3.cpp",
    "backends/imgui_impl_opengl3.cpp",
    "backends/imgui_impl_opengl3_bridge.cpp",
]
let cimguiDeps: [Target.Dependency] = ["CSDL3"]
let cimguiLinker: [LinkerSetting] = [
    .linkedLibrary("m"),
    .linkedLibrary("GL"),
    .linkedLibrary("png"),
]
let swiftImGuiDeps: [Target.Dependency] = ["CImGui", "CSDL3"]
#endif

let package = Package(
    name: "SwiftImGui",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SwiftImGui", targets: ["SwiftImGui"]),
        .executable(name: "Demo", targets: ["Demo"]),
        .executable(name: "TodoApp", targets: ["TodoApp"]),
        .executable(name: "NodeEditor", targets: ["NodeEditor"]),
        .executable(name: "ViewportDemo", targets: ["ViewportDemo"])
    ],
    targets: [
        .systemLibrary(
            name: "CSDL3",
            pkgConfig: "sdl3",
            providers: [
                .brew(["sdl3"]),
                .apt(["libsdl3-dev"])
            ]
        ),
        .target(
            name: "CImGui",
            dependencies: cimguiDeps,
            path: "Sources/CImGui",
            sources: cimguiCoreSources + backendSources,
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("imgui"),
                .headerSearchPath("backends"),
            ],
            linkerSettings: cimguiLinker
        ),
        .target(
            name: "SwiftImGui",
            dependencies: swiftImGuiDeps,
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .executableTarget(
            name: "Demo",
            dependencies: ["SwiftImGui"],
            path: "Examples/Demo",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .executableTarget(
            name: "TodoApp",
            dependencies: ["SwiftImGui"],
            path: "Examples/TodoApp",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .executableTarget(
            name: "NodeEditor",
            dependencies: ["SwiftImGui"],
            path: "Examples/NodeEditor",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .executableTarget(
            name: "ViewportDemo",
            dependencies: ["SwiftImGui"],
            path: "Examples/ViewportDemo",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        )
    ],
    cxxLanguageStandard: .cxx17
)
