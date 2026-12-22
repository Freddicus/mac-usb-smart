// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mac-usb-smart",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure byte-level logic: SCSI/ATA command building, the read-only allowlist,
        // and parsers. No IOKit, so it is fully unit-testable.
        .target(name: "MacSmartCore"),
        // The command-line tool: finds the adapter, unmounts its volumes, captures it, speaks UAS or Bulk-Only.
        .executableTarget(
            name: "macsmart",
            dependencies: ["MacSmartCore"],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("IOUSBHost"), .linkedFramework("DiskArbitration")]
        ),
        .testTarget(name: "MacSmartCoreTests", dependencies: ["MacSmartCore"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v5]
)
