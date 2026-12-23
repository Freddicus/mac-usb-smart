// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mac-usb-smart",
    platforms: [.macOS(.v12)],
    // For the Mac app, which is a package of its own in App/.
    products: [
        .library(name: "MacSmartCore", targets: ["MacSmartCore"]),
        .library(name: "MacSmartDevices", targets: ["MacSmartDevices"]),
        .executable(name: "macsmart", targets: ["macsmart"]),
    ],
    targets: [
        // Pure byte-level logic: SCSI/ATA command building, the read-only allowlist,
        // and parsers. No IOKit, so it is fully unit-testable.
        .target(name: "MacSmartCore"),
        // What needs no root and never touches a drive: finding adapters, and loading drivedb.h.
        .target(name: "MacSmartDevices", dependencies: ["MacSmartCore"], linkerSettings: [.linkedFramework("IOKit")]),
        // The command-line tool: finds the adapter, unmounts its volumes, captures it, speaks UAS or Bulk-Only.
        .executableTarget(
            name: "macsmart",
            dependencies: ["MacSmartCore", "MacSmartDevices"],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("IOUSBHost"), .linkedFramework("DiskArbitration")]
        ),
        .testTarget(name: "MacSmartCoreTests", dependencies: ["MacSmartCore"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v5]
)
