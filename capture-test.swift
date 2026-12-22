// capture-test: can this process take a USB-SATA adapter away from macOS's
// storage driver? Captures the adapter with the given USB serial number, prints
// what it sees, then lets go (macOS resets the device and re-attaches its drivers).
//
// Build: swiftc -O capture-test.swift -o capture-test
// Run:   sudo ./capture-test ADAPTERSERIAL001
//
// Read-only: no commands are sent to the drive.

import Foundation
import IOKit
import IOUSBHost

func prop(_ s: io_service_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

func findDevice(serial: String) -> io_service_t? {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iter) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iter) }
    while case let s = IOIteratorNext(iter), s != 0 {
        if (prop(s, "USB Serial Number") as? String) == serial { return s }
        IOObjectRelease(s)
    }
    return nil
}

func bsdDisksUnder(_ s: io_service_t) -> [String] {
    var out: [String] = []
    var iter: io_iterator_t = 0
    guard IORegistryEntryCreateIterator(s, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iter) == KERN_SUCCESS else { return out }
    defer { IOObjectRelease(iter) }
    while case let e = IOIteratorNext(iter), e != 0 {
        if let n = prop(e, "BSD Name") as? String, n.range(of: #"^disk\d+$"#, options: .regularExpression) != nil { out.append(n) }
        IOObjectRelease(e)
    }
    return out
}

let args = CommandLine.arguments
guard args.count == 2 else { print("usage: capture-test <USB serial number>"); exit(2) }
let serial = args[1]
print("running as uid \(getuid())")

guard let svc = findDevice(serial: serial) else { print("no USB device with serial \(serial)"); exit(1) }
let vid = prop(svc, "idVendor") as? Int ?? -1, pid = prop(svc, "idProduct") as? Int ?? -1
print(String(format: "found %@ (%04x:%04x), disks before capture: %@",
             (prop(svc, "USB Product Name") as? String) ?? "?", vid, pid, bsdDisksUnder(svc).joined(separator: ", ")))

let dev: IOUSBHostDevice
do {
    dev = try IOUSBHostDevice(__ioService: svc, options: [.deviceCapture], queue: nil, interestHandler: nil)
} catch {
    print("CAPTURE FAILED: \(error)")
    exit(1)
}
print("CAPTURED")
Thread.sleep(forTimeInterval: 1.0)
print("disks while captured: \(bsdDisksUnder(svc).isEmpty ? "none (storage driver detached)" : bsdDisksUnder(svc).joined(separator: ", "))")

// Walk the configuration descriptor: interfaces, alternate settings, endpoints.
if let cfg = dev.configurationDescriptor {
    let base = UnsafeRawPointer(cfg)
    let total = Int(cfg.pointee.wTotalLength)
    var off = 0
    while off + 2 <= total {
        let len = Int(base.load(fromByteOffset: off, as: UInt8.self))
        let type = base.load(fromByteOffset: off + 1, as: UInt8.self)
        if len == 0 { break }
        if type == 4 { // interface
            let num = base.load(fromByteOffset: off + 2, as: UInt8.self)
            let alt = base.load(fromByteOffset: off + 3, as: UInt8.self)
            let cls = base.load(fromByteOffset: off + 5, as: UInt8.self)
            let sub = base.load(fromByteOffset: off + 6, as: UInt8.self)
            let proto = base.load(fromByteOffset: off + 7, as: UInt8.self)
            let kind = proto == 0x50 ? "Bulk-Only (BOT)" : proto == 0x62 ? "UAS" : "other"
            print(String(format: "  interface %d alt %d: class %02x sub %02x proto %02x  -> %@", num, alt, cls, sub, proto, kind))
        } else if type == 5 { // endpoint
            let addr = base.load(fromByteOffset: off + 2, as: UInt8.self)
            let attr = base.load(fromByteOffset: off + 3, as: UInt8.self)
            print(String(format: "      endpoint 0x%02x %@ %@", addr, addr & 0x80 != 0 ? "IN " : "OUT", attr & 3 == 2 ? "bulk" : "other"))
        }
        off += len
    }
} else {
    print("no configuration descriptor")
}

print("releasing; macOS should reset the adapter and re-attach its drivers")
dev.destroy()
IOObjectRelease(svc)
Thread.sleep(forTimeInterval: 4.0)
if let again = findDevice(serial: serial) {
    print("after release, disks: \(bsdDisksUnder(again).joined(separator: ", "))")
    IOObjectRelease(again)
} else {
    print("after release: device not re-enumerated yet")
}
