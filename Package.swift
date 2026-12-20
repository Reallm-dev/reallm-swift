// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "Reallm",
    platforms: [
        .macOS(.v12),
        .iOS(.v15),
        .tvOS(.v15),
        .watchOS(.v8)
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "Reallm",
            targets: ["Reallm"]
        ),
        // Apple's on-device model and Private Cloud Compute through `Chat`. Optional:
        // apps that don't add it don't link Apple's Foundation Models framework.
        .library(
            name: "ReallmApple",
            targets: ["ReallmApple"]
        ),
    ],
    dependencies: [
        // A wide range, so an app's other macro packages can agree on one version.
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"700.0.0"),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .macro(
            name: "ReallmMacros",
            dependencies: [
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .target(
            name: "Reallm",
            dependencies: ["ReallmMacros"]
        ),
        .target(
            name: "ReallmApple",
            dependencies: ["Reallm"]
        ),
        .testTarget(
            name: "ReallmTests",
            dependencies: ["Reallm"]
        ),
        .testTarget(
            name: "ReallmAppleTests",
            dependencies: ["ReallmApple", "Reallm"]
        ),
        .testTarget(
            name: "ReallmMacrosTests",
            dependencies: [
                "ReallmMacros",
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
