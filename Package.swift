// swift-tools-version: 6.0
import PackageDescription

#if os(Windows)
// Windows Imaging Component wrapper, standing in for ImageIO.
let platformTargets: [Target] = [
    .target(name: "CWinImage", linkerSettings: [.linkedLibrary("windowscodecs"), .linkedLibrary("ole32")])
]
let platformCoreDependencies: [Target.Dependency] = ["CWinImage"]
let platformCoreLinkerSettings: [LinkerSetting] = [.linkedLibrary("advapi32"), .linkedLibrary("bcrypt"), .linkedLibrary("user32")]

// udiff.exe is the console CLI / MCP server. The window is udiff-gui.exe, a Qt app (see windows/) that
// drives the same Swift session code through UDiffBridge.dll's C interface.
let appTargets: [Target] = [
    .executableTarget(name: "udiff", dependencies: ["UDiffCore"], sources: ["main.swift"]),
    .target(
        name: "UDiffBridge",
        dependencies: ["UDiffCore"],
        path: "Sources/udiff",
        sources: ["App/UDiffState.swift", "App/DiffFindController.swift", "App/ImageDiffLayout.swift", "Windows"]
    )
]
let platformProducts: [Product] = [
    .library(name: "UDiffBridge", type: .dynamic, targets: ["UDiffBridge"])
]
#else
let platformTargets: [Target] = []
let platformCoreDependencies: [Target.Dependency] = []
let platformCoreLinkerSettings: [LinkerSetting] = []
let appTargets: [Target] = [
    .executableTarget(name: "udiff", dependencies: ["UDiffCore"], exclude: ["Windows"])
]
let platformProducts: [Product] = []
#endif

let package = Package(
    name: "udiff",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "UDiffCore", targets: ["UDiffCore"]),
        .executable(name: "udiff", targets: ["udiff"])
    ] + platformProducts,
    dependencies: [
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter", revision: "08ef81eb8620617b55b08868126707ad72bf754f"), // 0.25.0 (tag was removed upstream)
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", exact: "0.7.4-with-generated-files"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-cpp", exact: "0.23.4"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-javascript", exact: "0.23.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", exact: "0.23.2")
    ],
    targets: [
        .target(
            name: "UDiffCore",
            dependencies: [
                .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                .product(name: "TreeSitterCPP", package: "tree-sitter-cpp"),
                .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript")
            ] + platformCoreDependencies,
            linkerSettings: platformCoreLinkerSettings
        ),
        .testTarget(
            name: "UDiffCoreTests",
            dependencies: ["UDiffCore"]
        )
    ] + appTargets + platformTargets
)
