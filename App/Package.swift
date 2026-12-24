// swift-tools-version: 6.0
import PackageDescription

// The Mac app. A package of its own because it needs macOS 13 (SMAppService, NavigationSplitView),
// while the command supports 12. Scripts/build-app.swift turns the two programs into macsmart.app.
let package = Package(
    name: "macsmart-app",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "mac-usb-smart", path: "..")],
    targets: [
        // Everything that can be tested without a window, root or a drive.
        .target(name: "AppCore", dependencies: [
            .product(name: "MacSmartCore", package: "mac-usb-smart"),
            .product(name: "MacSmartDevices", package: "mac-usb-smart"),
        ]),
        .executableTarget(name: "macsmartApp", dependencies: [
            "AppCore",
            .product(name: "MacSmartCore", package: "mac-usb-smart"),
            .product(name: "MacSmartDevices", package: "mac-usb-smart"),
            .product(name: "MacSmartRescue", package: "mac-usb-smart"),
        ]),
        // Runs as root, on request, and only starts the bundled `macsmart` command.
        .executableTarget(name: "macsmartHelper", dependencies: ["AppCore"], linkerSettings: [.linkedFramework("Security")]),
        .testTarget(name: "AppCoreTests", dependencies: ["AppCore"]),
        .testTarget(name: "macsmartAppTests", dependencies: ["macsmartApp"]),
    ],
    swiftLanguageModes: [.v5]
)
