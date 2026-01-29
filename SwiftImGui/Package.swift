// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SwiftImGui",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SwiftImGui", targets: ["SwiftImGui"]),
        .executable(name: "Demo", targets: ["Demo"]),
        .executable(name: "TodoApp", targets: ["TodoApp"]),
        .executable(name: "NodeEditor", targets: ["NodeEditor"])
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
            dependencies: ["CSDL3"],
            path: "Sources/CImGui",
            sources: [
                "imgui/imgui.cpp",
                "imgui/imgui_demo.cpp",
                "imgui/imgui_draw.cpp",
                "imgui/imgui_tables.cpp",
                "imgui/imgui_widgets.cpp",
                "backends/imgui_impl_sdl3.cpp",
                "backends/imgui_impl_opengl3.cpp"
            ],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("imgui"),
                .headerSearchPath("backends")
            ],
            linkerSettings: [
                .linkedLibrary("m"),
                .linkedLibrary("GL")
            ]
        ),
        .target(
            name: "SwiftImGui",
            dependencies: ["CImGui", "CSDL3"],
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
        )
    ],
    cxxLanguageStandard: .cxx17
)
