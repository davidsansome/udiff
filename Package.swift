// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "udiff",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "UDiffCore", targets: ["UDiffCore"]),
        .executable(name: "udiff", targets: ["udiff"])
    ],
    dependencies: [
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter", exact: "0.25.0"),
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
            ]
        ),
        .executableTarget(
            name: "udiff",
            dependencies: ["UDiffCore"]
        ),
        .testTarget(
            name: "UDiffCoreTests",
            dependencies: ["UDiffCore"]
        )
    ]
)
