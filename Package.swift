// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "usb-smart",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure byte-level logic: SCSI/ATA command building, the read-only allowlist,
        // and parsers. No IOKit, so it is fully unit-testable.
        .target(name: "USBSmartCore"),
        // The command-line tool: finds the adapter, unmounts its volumes, captures it, speaks UAS or Bulk-Only.
        .executableTarget(
            name: "usb-smart",
            dependencies: ["USBSmartCore"],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("IOUSBHost"), .linkedFramework("DiskArbitration")]
        ),
        .testTarget(name: "USBSmartCoreTests", dependencies: ["USBSmartCore"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v5]
)
