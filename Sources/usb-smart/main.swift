// usb-smart: read SMART health data from a SATA drive in a USB adapter on macOS,
// which smartctl can't do because Apple's USB storage driver has no ATA pass-through.
//
//   usb-smart list
//   sudo usb-smart read <USB serial | --location 0xLOCATION> [--dump DIR] [--allow-raid-member] [--verbose]
//
// Read-only: only INQUIRY, IDENTIFY DEVICE, SMART READ DATA/THRESHOLDS/RETURN STATUS,
// and READ LOG EXT are ever sent.

import Foundation
import IOKit
import USBSmartCore

func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("usb-smart: " + msg + "\n").utf8))
    exit(code)
}

let usage = """
usage:
  usb-smart list
      Show USB storage adapters, their USB serial numbers and the disks on them.
  sudo usb-smart read <USB serial> [--dump DIR] [--allow-raid-member] [--verbose]
  sudo usb-smart read --location 0xLOCATION [...]
      Capture the adapter, read the drive's SMART data, then hand the adapter back to macOS.
      The drive disappears from macOS while this runs, so nothing on it may be mounted.
      Pick the adapter by USB serial, or by USB location (from `list`) when serials are
      missing or shared by several adapters.
      --dump DIR            also save the raw 512-byte sectors to DIR
      --allow-raid-member   proceed even if the drive is part of an AppleRAID set (eject the
                            whole set first; a member pulled from a live set gets marked Failed)
      --verbose             trace every USB command and transfer
      --timeout SEC         per-transfer timeout (default 60; use ~5 when experimenting)
      --transport T         auto (default: UAS if the adapter offers it, else Bulk-Only), uas or bot
      --reconfigure         after capture, re-select the USB configuration to clear state
                            left by macOS's UAS driver
      --skip-reset          don't send the Bulk-Only reset at start
"""

// MARK: list

func cmdList() {
    let adapters = massStorageAdapters()
    if adapters.isEmpty { print("No USB storage adapters found."); return }
    let mounted = mountedBSDNames()
    for a in adapters {
        let dupes = adapters.filter { $0.serial == a.serial }.count > 1
        print(String(format: "%@  %04x:%04x  serial %@  location 0x%08x%@", a.product, a.vendorID, a.productID,
                     a.serial.isEmpty ? "(none)" : a.serial, a.locationID,
                     dupes || a.serial.isEmpty ? "  (use --location)" : ""))
        for d in a.disks where d.isWhole {
            var notes: [String] = []
            if d.isVirtual {
                notes.append("virtual disk stacked on this drive")
            } else if a.disks.contains(where: { $0.bsdName.hasPrefix(d.bsdName + "s") && $0.isRAIDSlice }) {
                notes.append("AppleRAID member")
            }
            let m = a.disks.filter { mounted.contains($0.bsdName) && ($0.bsdName == d.bsdName || $0.bsdName.hasPrefix(d.bsdName + "s")) }
            if !m.isEmpty { notes.append("mounted: " + m.map(\.bsdName).joined(separator: ", ")) }
            print("    \(d.bsdName)\(notes.isEmpty ? "" : "  (" + notes.joined(separator: "; ") + ")")")
        }
    }
}

// MARK: read

struct ReadOptions {
    var serial = ""
    var location: Int? = nil
    var dumpDir: String? = nil
    var allowRAID = false
    var verbose = false
    var capture = CaptureOptions()
    var bot = BOTOptions()
    var transport = "auto"
}

func parseReadOptions(_ args: ArraySlice<String>) -> ReadOptions {
    var o = ReadOptions()
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "--dump": guard let d = it.next() else { fail("--dump needs a directory") }; o.dumpDir = d
        case "--location":
            guard let v = it.next() else { fail("--location needs a value like 0x00200000") }
            let digits = v.hasPrefix("0x") || v.hasPrefix("0X") ? String(v.dropFirst(2)) : v
            guard let loc = Int(digits, radix: 16) else { fail("bad location \(v)") }
            o.location = loc
        case "--allow-raid-member": o.allowRAID = true
        case "--verbose", "-v": o.verbose = true
        case "--timeout":
            guard let v = it.next(), let t = Double(v), t > 0 else { fail("--timeout needs seconds") }
            o.capture.timeout = t
        case "--reconfigure": o.capture.reconfigure = true
        case "--skip-reset": o.bot.skipReset = true
        case "--transport":
            guard let v = it.next(), ["auto", "uas", "bot"].contains(v) else { fail("--transport is auto, uas or bot") }
            o.transport = v
        default:
            if a.hasPrefix("-") { fail("unknown option \(a)\n\(usage)", code: 2) }
            guard o.serial.isEmpty else { fail("only one serial number, please", code: 2) }
            o.serial = a
        }
    }
    if o.serial.isEmpty == (o.location == nil) {
        fail("which adapter? Give its USB serial or --location (see `usb-smart list`), not both.\n\(usage)", code: 2)
    }
    return o
}

/// Refuse to yank a drive macOS is using.
func safetyCheck(service: io_service_t, allowRAID: Bool) {
    let ds = disks(under: service)
    let mounted = mountedBSDNames()
    let busy = ds.filter { mounted.contains($0.bsdName) }.map(\.bsdName)
    if !busy.isEmpty {
        fail("refusing: \(busy.joined(separator: ", ")) is mounted. Eject it first (diskutil eject ...).")
    }
    if (ds.contains(where: \.isRAIDSlice) || hasAppleRAIDObjects(under: service)) && !allowRAID {
        fail("""
        refusing: this drive is a member of an AppleRAID set (\(ds.map(\.bsdName).joined(separator: ", "))).
        Capturing one member marks it Failed and takes the set offline until both drives are replugged.
        Eject every member of the set, then rerun with --allow-raid-member.
        """)
    }
}

func dump(_ dir: String?, _ name: String, _ bytes: [UInt8]) {
    guard let dir else { return }
    let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
    do { try Data(bytes).write(to: url) } catch { FileHandle.standardError.write(Data("  could not save \(url.path): \(error)\n".utf8)) }
    giveToSudoUser(url.path)
}

/// Under sudo, hand files we create back to the invoking user instead of leaving them root-owned.
func giveToSudoUser(_ path: String) {
    guard let u = ProcessInfo.processInfo.environment["SUDO_UID"].flatMap({ uid_t($0) }),
          let g = ProcessInfo.processInfo.environment["SUDO_GID"].flatMap({ gid_t($0) }) else { return }
    _ = chown(path, u, g)
}

func cmdRead(_ o: ReadOptions) {
    guard getuid() == 0 else { fail("needs root to capture the adapter: run with sudo") }
    let service: io_service_t
    switch findUSBDevice(serial: o.serial.isEmpty ? nil : o.serial, location: o.location) {
    case .none: fail("no USB device matches (see `usb-smart list`)")
    case .ambiguous(let n): fail("\(n) USB devices share serial \(o.serial); pick one with --location (see `usb-smart list`)")
    case .found(let s): service = s
    }
    defer { IOObjectRelease(service) }
    safetyCheck(service: service, allowRAID: o.allowRAID)
    if let d = o.dumpDir { try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true); giveToSudoUser(d) }

    let bot: Transport
    do {
        let adapter = try CapturedAdapter(service: service, verbose: o.verbose, options: o.capture)
        do {
            let hasUAS = Descriptors.uasLayout(adapter.settings) != nil
            let hasBOT = Descriptors.bulkOnlyLayout(adapter.settings) != nil
            switch o.transport {
            case "uas": bot = try UASTransport(adapter: adapter)
            case "bot": bot = try BOTTransport(adapter: adapter, options: o.bot)
            default:
                if hasUAS {
                    do {
                        bot = try UASTransport(adapter: adapter)
                    } catch where hasBOT && !adapter.interrupted {
                        print("UAS setup failed (\(error)); falling back to Bulk-Only")
                        bot = try BOTTransport(adapter: adapter, options: o.bot)
                    }
                } else {
                    bot = try BOTTransport(adapter: adapter, options: o.bot)
                }
            }
        } catch {
            adapter.close()
            throw error
        }
    } catch { fail("\(error)") }
    print("Transport:         \(bot.name)")

    // Ctrl-C: the handler only flags and aborts the transfer in flight; this (main)
    // thread notices, releases the adapter, and exits.
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sigint.setEventHandler { bot.interrupt() }
    sigint.resume()
    defer { bot.close() }

    func run(_ c: Command, expectCheckCondition: Bool = false) -> CommandResult? {
        defer {
            if bot.interrupted {
                print("\ninterrupted; releasing the adapter")
                bot.close()
                exit(130)
            }
        }
        do {
            let r = try bot.execute(c)
            if r.status != .passed && !expectCheckCondition { print("  \(c.name): device reported failure") }
            return r
        } catch {
            if !bot.interrupted { print("  \(c.name): \(error)") }
            return nil
        }
    }

    // 0. Does the adapter answer a command with no data phase at all?
    print("=== Transport")
    if let r = run(Commands.testUnitReady()) {
        print("TEST UNIT READY:   status \(r.status)  (any status means the transport works)")
    }

    // 1. The bridge chip itself (proves data-in works).
    print("\n=== USB bridge")
    if let r = run(Commands.inquiry()), r.status == .passed, let inq = InquiryData(r.data) {
        print("Bridge:            \(inq.vendor) \(inq.product) rev \(inq.revision)")
        dump(o.dumpDir, "inquiry.bin", r.data)
    }

    // 2. The drive (proves SAT pass-through works).
    print("\n=== Drive")
    guard let idr = run(Commands.identifyDevice()), idr.status == .passed, let id = IdentifyData(idr.data) else {
        print("IDENTIFY DEVICE failed: this adapter may not support SAT ATA pass-through.")
        return
    }
    dump(o.dumpDir, "identify.bin", idr.data)
    print("Model:             \(id.model)")
    print("Serial:            \(id.serial)")
    print("Firmware:          \(id.firmware)")
    print("Capacity:          \(id.capacityBytes.formatted()) bytes [\(ByteCountFormatter.string(fromByteCount: Int64(clamping: id.capacityBytes), countStyle: .decimal))]")
    print("Rotation:          \(id.rotationRate == 1 ? "Solid State Device" : id.rotationRate == 0 ? "not reported" : "\(id.rotationRate) rpm")")
    print("SMART:             \(id.smartSupported ? "supported" : "NOT supported"), \(id.smartEnabled ? "enabled" : "disabled")")
    if id.checksumValid == false { print("WARNING: IDENTIFY checksum is wrong; data may be garbled") }
    guard id.smartSupported, id.smartEnabled else { return }

    // 3. Overall health (SMART RETURN STATUS; the answer comes back in sense data).
    print("\n=== Health")
    // With CK_COND set the CSW is usually "failed" on purpose; the registers are in the sense data.
    // UAS hands the sense data back with the status; Bulk-Only needs a REQUEST SENSE.
    if let r = run(Commands.smartReturnStatus(), expectCheckCondition: true) {
        let senseBytes: [UInt8]? = r.sense.flatMap { $0.isEmpty ? nil : $0 } ?? run(Commands.requestSense())?.data
        if let senseBytes, let regs = Sense.ataRegisters(senseBytes) {
            dump(o.dumpDir, "return-status-sense.bin", senseBytes)
            switch Sense.health(from: regs) {
            case .passed: print("SMART overall-health self-assessment: PASSED")
            case .failing: print("SMART overall-health self-assessment: FAILED (a prefailure threshold was exceeded)")
            case .unknown(let mid, let high): print(String(format: "SMART overall-health: unknown (LBA mid/high = %02x/%02x)", mid, high))
            }
        } else {
            print("SMART overall-health: the adapter didn't return the ATA registers")
        }
    }

    // 4. Attributes.
    print("\n=== SMART attributes")
    guard let sd = run(Commands.smartReadData()), sd.status == .passed, var smart = SMARTData(sd.data) else {
        print("SMART READ DATA failed")
        return
    }
    dump(o.dumpDir, "smart-data.bin", sd.data)
    if let th = run(Commands.smartReadThresholds()), th.status == .passed {
        smart.applyThresholds(th.data)
        dump(o.dumpDir, "smart-thresholds.bin", th.data)
    }
    if !smart.checksumValid { print("WARNING: SMART data checksum is wrong; values may be garbled") }
    print("ID# ATTRIBUTE_NAME           VALUE WORST THRESH FAIL     RAW_VALUE")
    for a in smart.attributes {
        let thresh = a.threshold.map { String(format: "%03d", $0) } ?? "---"
        let failCol = a.failingNow ? "NOW" : a.failedInPast ? "Past" : "-"
        print(String(format: "%3d %@ %03d   %03d   %@    %@  %@",
                     a.id, AttributeNames.name(a.id).padding(toLength: 24, withPad: " ", startingAt: 0),
                     a.current, a.worst, thresh, failCol.padding(toLength: 6, withPad: " ", startingAt: 0),
                     rawDisplay(a)))
    }

    // 5. Device Statistics log (GPL 0x04), if the drive has it.
    guard id.gplSupported else { return }
    var stats: [DeviceStatistic] = []
    for page in [1, 4, 7] {
        if let r = run(Commands.readLogExt(log: 0x04, page: UInt16(page))), r.status == .passed {
            dump(o.dumpDir, "devstat-page\(page).bin", r.data)
            stats += DeviceStatistics.parse(page: page, r.data)
        }
    }
    if !stats.isEmpty {
        print("\n=== Device statistics")
        for s in stats { print("\(s.name.padding(toLength: 46, withPad: " ", startingAt: 0)) \(s.value)") }
    }
}

/// Raw value display: temperatures show just the current reading like smartctl does.
func rawDisplay(_ a: SMARTAttribute) -> String {
    switch a.id {
    case 190, 194: return "\(a.rawBytes[0])"
    default: return "\(a.raw)"
    }
}

// MARK: main

setvbuf(stdout, nil, _IONBF, 0)   // keep stdout and the stderr trace in order
let args = CommandLine.arguments
switch args.dropFirst().first {
case "list": cmdList()
case "read": cmdRead(parseReadOptions(args.dropFirst(2)))
case "-h", "--help", "help", nil: print(usage)
default: fail("unknown command \(args[1])\n\(usage)", code: 2)
}
