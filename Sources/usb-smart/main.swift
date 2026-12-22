// usb-smart: read SMART health data from a SATA drive in a USB adapter on macOS,
// which smartctl can't do because Apple's USB storage driver has no ATA pass-through.
//
//   usb-smart list
//   sudo usb-smart read [<USB serial> | --location 0xLOCATION] [--details | --json] [--dump DIR]
//
//   usb-smart show <dump folder>
//
// Read-only: only TEST UNIT READY, INQUIRY, REQUEST SENSE, IDENTIFY DEVICE,
// SMART READ DATA/THRESHOLDS/RETURN STATUS and READ LOG EXT are ever sent.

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

  sudo usb-smart read [<USB serial> | --location 0xLOCATION] [options]
      Capture the adapter, read the drive's SMART data, then hand the adapter back to macOS.
      The drive disappears from macOS while this runs, so nothing on it may be mounted.
      With one adapter connected, no serial is needed. Otherwise pick it by USB serial, or by
      USB location (from `list`) when serials are missing or shared.
      --details             every attribute and statistic, not just the summary
      --json                machine-readable report on stdout
      --dump DIR            also save the raw pages to DIR (see `show`)
      --allow-raid-member   proceed even if the drive is in an AppleRAID set (unmount the
                            set first; the set may need a replug afterwards)
      --verbose             trace every USB command and transfer to stderr
      --timeout SEC         per-transfer timeout (default 60)
      --transport T         auto (default: UAS if offered, else Bulk-Only), uas or bot
      --reconfigure         re-select the USB configuration after capture
      --skip-reset          Bulk-Only only: don't send the reset at start

  usb-smart show DIR [--details | --json]
      Report from a folder saved with --dump. No root or hardware needed.

exit codes: 0 healthy, 3 watch, 4 failing, 5 unknown, 1 error, 2 usage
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
    var format = OutputFormat.summary
}

enum OutputFormat { case summary, details, json }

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
        case "--details": o.format = .details
        case "--json": o.format = .json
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
    if !o.serial.isEmpty && o.location != nil {
        fail("give the adapter's USB serial or --location, not both", code: 2)
    }
    if o.serial.isEmpty && o.location == nil {
        // No adapter named: fine if there's exactly one.
        let all = massStorageAdapters()
        guard all.count == 1 else {
            fail(all.isEmpty ? "no USB storage adapters found"
                 : "\(all.count) adapters connected; name one by serial or --location (see `usb-smart list`)", code: 2)
        }
        o.location = Int(all[0].locationID)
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
                        status("UAS setup failed (\(error)); falling back to Bulk-Only")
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

    // Ctrl-C: the handler only flags and aborts the transfer in flight; this (main)
    // thread notices, releases the adapter, and exits.
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sigint.setEventHandler { bot.interrupt() }
    sigint.resume()

    if o.format != .json { status("Reading through \(bot.name)...") }
    let (pages, problems) = collect(bot)
    bot.close()
    if bot.interrupted { status("interrupted; adapter released"); exit(130) }

    if let d = o.dumpDir { save(pages, to: d) }
    finish(DriveReport.build(transport: bot.name, pages: pages, problems: problems), o.format)
}

/// Read everything the report needs. Failures are recorded, not fatal: a partial report
/// (say, attributes but no statistics) is still worth showing.
func collect(_ t: Transport) -> (RawPages, [String]) {
    var p = RawPages()
    var problems: [String] = []

    func run(_ c: Command, expectCheckCondition: Bool = false) -> CommandResult? {
        guard !t.interrupted else { return nil }
        do {
            let r = try t.execute(c)
            if r.status != .passed && !expectCheckCondition { problems.append("\(c.name): the device reported failure") }
            return r
        } catch {
            if !t.interrupted { problems.append("\(c.name): \(error)") }
            return nil
        }
    }
    func passed(_ c: Command) -> [UInt8]? {
        guard let r = run(c), r.status == .passed else { return nil }
        return r.data
    }

    // TEST UNIT READY first: any answer proves the transport works. A transport error here is
    // recorded but not fatal; Bulk-Only has already run reset recovery, so later commands may work.
    _ = run(Commands.testUnitReady(), expectCheckCondition: true)
    guard !t.interrupted else { return (p, problems) }
    p.inquiry = passed(Commands.inquiry())
    guard let idBytes = passed(Commands.identifyDevice()), let id = IdentifyData(idBytes) else {
        problems.append("IDENTIFY DEVICE failed: this adapter may not support SAT ATA pass-through")
        return (p, problems)
    }
    p.identify = idBytes
    guard id.smartSupported, id.smartEnabled else { return (p, problems) }

    // SMART RETURN STATUS answers in the ATA registers, inside sense data. CK_COND makes the
    // status "failed" on purpose. UAS returns sense with the status; Bulk-Only needs REQUEST SENSE.
    if let r = run(Commands.smartReturnStatus(), expectCheckCondition: true) {
        let sense = r.sense.flatMap { $0.isEmpty ? nil : $0 } ?? passed(Commands.requestSense())
        if let sense, Sense.ataRegisters(sense) != nil { p.returnStatusSense = sense }
        else { problems.append("SMART RETURN STATUS: the adapter didn't return the ATA registers") }
    }
    p.smartData = passed(Commands.smartReadData())
    if p.smartData != nil { p.smartThresholds = passed(Commands.smartReadThresholds()) }
    if id.gplSupported {
        for page in RawPages.File.statisticsPages {
            if let b = passed(Commands.readLogExt(log: 0x04, page: UInt16(page))) { p.deviceStatistics[page] = b }
        }
    }
    return (p, problems)
}

func save(_ p: RawPages, to dir: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    giveToSudoUser(dir)
    typealias F = RawPages.File
    // Remove page files from an earlier read so `show` never mixes two reads.
    for name in [F.inquiry, F.identify, F.returnStatusSense, F.smartData, F.smartThresholds]
        + (1...7).map({ F.deviceStatistics(page: $0) }) {
        try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: dir).appendingPathComponent(name).path)
    }
    let files: [(String, [UInt8]?)] = [(F.inquiry, p.inquiry), (F.identify, p.identify), (F.returnStatusSense, p.returnStatusSense),
                                       (F.smartData, p.smartData), (F.smartThresholds, p.smartThresholds)]
        + p.deviceStatistics.map { (F.deviceStatistics(page: $0.key), $0.value) }
    for (name, bytes) in files {
        guard let bytes else { continue }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
        do { try Data(bytes).write(to: url); giveToSudoUser(url.path) }
        catch { status("could not save \(url.path): \(error)") }
    }
}

/// Print the report and exit with a code scripts can use.
func finish(_ r: DriveReport, _ format: OutputFormat) -> Never {
    switch format {
    case .summary: print(r.render(.summary), terminator: "")
    case .details: print(r.render(.details), terminator: "")
    case .json: print(r.renderJSON())
    }
    if format == .summary { status("\nMore: --details for every attribute, --json for scripts.") }
    switch r.summary.verdict {
    case "healthy": exit(0)
    case "watch": exit(3)
    case "failing": exit(4)
    default: exit(5)
    }
}

func cmdShow(_ args: ArraySlice<String>) {
    var format = OutputFormat.summary
    var dir: String? = nil
    for a in args {
        switch a {
        case "--details": format = .details
        case "--json": format = .json
        default:
            if a.hasPrefix("-") { fail("unknown option \(a)\n\(usage)", code: 2) }
            dir = a
        }
    }
    guard let dir else { fail("show needs the folder a --dump wrote\n\(usage)", code: 2) }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { fail("no such folder: \(dir)") }
    let pages = RawPages.load(directory: URL(fileURLWithPath: dir))
    guard pages.identify != nil || pages.smartData != nil else { fail("\(dir) has no identify.bin or smart-data.bin") }
    finish(DriveReport.build(transport: nil, pages: pages), format)
}

func status(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

// MARK: main

setvbuf(stdout, nil, _IONBF, 0)   // keep stdout and the stderr trace in order
let args = CommandLine.arguments
switch args.dropFirst().first {
case "list": cmdList()
case "read": cmdRead(parseReadOptions(args.dropFirst(2)))
case "show": cmdShow(args.dropFirst(2))
case "-h", "--help", "help", nil: print(usage)
default: fail("unknown command \(args[1])\n\(usage)", code: 2)
}
