// macsmart check: read a whole disk once and report what can't be read. Unlike `read`, it leaves the
// device with macOS: it opens the raw disk read-only and reads it like a file. Nothing is unmounted, no
// USB command of our own is sent, and there is nothing to put back afterwards.

import Darwin
import Foundation
import MacSmartCore
import MacSmartDevices

func cmdCheck(_ args: ArraySlice<String>) {
    var name: String? = nil
    var location: Int? = nil
    var json = false
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "--json": json = true
        case "--location":
            guard let v = it.next(), let l = Int(v.lowercased().hasPrefix("0x") ? String(v.dropFirst(2)) : v, radix: 16) else {
                fail("--location needs a value like 0x00200000", code: 2)
            }
            location = l
        default:
            if a.hasPrefix("-") { fail("unknown option \(a)\n\(usage)", code: 2) }
            guard name == nil else { fail("only one disk or serial number, please", code: 2) }
            name = a
        }
    }
    if name != nil && location != nil { fail("give a disk, the USB serial or --location, not more than one of them", code: 2) }

    let (device, disk) = findDisk(name, location: location)
    let info = ReadCheckReport.Device(kind: device.kind, name: device.name, disk: disk.bsdName, capacityBytes: disk.sizeBytes)
    guard disk.sizeBytes > 0 else { fail("macOS doesn't know how big \(disk.bsdName) is, so it can't be checked") }
    let fd = open("/dev/r" + disk.bsdName, O_RDONLY)
    guard fd >= 0 else {
        switch errno {
        case EPERM: denied()
        case EACCES: fail("needs root to read the whole disk: run with sudo")
        default: fail("could not open \(disk.bsdName): \(String(cString: strerror(errno)))")
        }
    }
    defer { close(fd) }
    installSignalHandlers()
    var buffer: UnsafeMutableRawPointer? = nil
    guard posix_memalign(&buffer, 16384, 1 << 20) == 0, let buffer else { fail("out of memory") }
    defer { free(buffer) }

    status("Reading all of \(device.name) (\(disk.bsdName), \(Fmt.bytes(disk.sizeBytes))). Nothing is written or unmounted. Ctrl-C stops it.")
    let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "read check")
    defer { ProcessInfo.processInfo.endActivity(awake) }
    let started = ProcessInfo.processInfo.systemUptime
    let live = isatty(STDERR_FILENO) == 1
    var shown = ReadCheck.Progress(percent: 0, areas: 0)

    let result = ReadCheck.run(size: disk.sizeBytes, read: { offset, length in
        var done = 0
        while done < length {
            let n = pread(fd, buffer + done, length - done, off_t(offset) + off_t(done))
            if n > 0 { done += n; continue }
            if n < 0 && errno == EINTR { continue }
            // A disk that was pulled out fails like a bad one, or just ends.
            return n == 0 || errno == ENXIO || errno == ENODEV || !diskExists(disk.bsdName) ? .gone : .unreadable
        }
        return .data
    }, clock: { ProcessInfo.processInfo.systemUptime }, cancelled: { cancellation.cancelled }, progress: { p in
        guard p.percent != shown.percent || p.areas != shown.areas else { return }
        if p.areas > shown.areas { status("\(live ? "\r" : "")  \(p.areas) unreadable area\(p.areas == 1 ? "" : "s") so far") }
        if p.percent != shown.percent {
            if live {
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                let left = elapsed / Double(p.percent) * Double(100 - p.percent)
                let text = "\r  \(p.percent)% read" + (p.percent < 100 && elapsed > 5 ? ", about \(ReadCheckReport.duration(left)) left      " : "                         ")
                _ = text.withCString { write(STDERR_FILENO, $0, strlen($0)) }
            } else {
                status("  \(p.percent)% read")
            }
        }
        shown = p
    })
    if live { status("") }

    let report = ReadCheckReport(device: info, result: result)
    print(json ? report.renderJSON() : report.render(), terminator: json ? "\n" : "")
    exit(result.ending == .stopped && report.outcome != .errors ? 130 : report.exitCode)
}

/// macOS's privacy settings said no.
func denied() -> Never {
    fail("""
    macOS doesn't let this app use removable volumes, so nothing was touched. Give the app that runs macsmart \
    (your terminal, say) Full Disk Access in System Settings > Privacy & Security, and try again.
    """, code: 77)
}

private func findDisk(_ name: String?, location: Int?) -> (AdapterInfo, DiskInfo) {
    var devices = storageDevices()
    #if DEBUG
    // For tests with a disk image, which needs no root and holds nobody's data.
    if let image = ProcessInfo.processInfo.environment["MACSMART_CHECK_IMAGE"], image == name,
       let size = ProcessInfo.processInfo.environment["MACSMART_CHECK_SIZE"].flatMap(UInt64.init) {
        devices.append(AdapterInfo(product: "Disk image", vendorID: 0, productID: 0, serial: "", locationID: -1,
                                   disks: [DiskInfo(bsdName: image, content: "", isWhole: true, isVirtual: false, sizeBytes: size)], kind: .flashDrive))
    }
    #endif
    var choices = devices.flatMap { d in d.wholeDisks.map { (d, $0) } }
    if let name, isDiskName(name) {
        if let exact = choices.first(where: { $0.1.bsdName == name }) { return exact }
        let d = deviceHolding(name)                           // or says that it isn't on one
        if d.disks.contains(where: { $0.bsdName == name && $0.isVirtual }) {
            fail("\(name) is a volume or a set on top of other disks. Name the disk itself: \(d.wholeDisks.map(\.bsdName).joined(separator: ", ")) (see `macsmart list`)", code: 2)
        }
        let whole = d.wholeDisks.first { name.hasPrefix($0.bsdName + "s") } ?? d.wholeDisks.first
        fail("\(name) is only a part of it. To check all of it, name \(whole?.bsdName ?? "the whole disk")", code: 2)
    }
    if let name { choices = choices.filter { $0.0.serial == name } }
    if let location { choices = choices.filter { $0.0.kind != .builtInCard && $0.0.locationID == location } }
    switch choices.count {
    case 1: return choices[0]
    case 0: fail(name == nil && location == nil ? "no USB drive, flash drive or memory card found" : "no such device, or no card in it (see `macsmart list`)", code: 2)
    default: fail("\(choices.count) disks to choose from: \(choices.map(\.1.bsdName).joined(separator: ", ")). Name one, like `macsmart check \(choices[0].1.bsdName)` (see `macsmart list`)", code: 2)
    }
}
