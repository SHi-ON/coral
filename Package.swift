// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "coral",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "coral", targets: ["coral"])],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.3"),
        .package(url: "https://github.com/dduan/TOMLDecoder.git", exact: "0.4.5"),
    ],
    targets: [
        .target(
            name: "CoralCore",
            dependencies: [.product(name: "TOMLDecoder", package: "TOMLDecoder")]),
        .target(
            name: "CoralMac",
            dependencies: ["CoralCore", .product(name: "Subprocess", package: "swift-subprocess")],
            resources: [.embedInCode("Licenses.txt")]),
        .executableTarget(
            name: "coral",
            dependencies: [
                "CoralCore", "CoralMac",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]),
        .target(name: "CoralTestSupport", dependencies: ["CoralCore"]),
        .testTarget(name: "CoralCoreTests", dependencies: ["CoralCore", "CoralTestSupport"]),
        .testTarget(
            name: "CoralMacTests",
            dependencies: [
                "coral", "CoralMac", "CoralTestSupport",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]),
    ],
    swiftLanguageModes: [.v6]
)
