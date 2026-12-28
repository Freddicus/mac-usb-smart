// macsmart: read SMART health data from a SATA drive in a USB adapter on macOS,
// which smartctl can't do because Apple's USB storage driver has no ATA pass-through.
//
//   macsmart list
//   sudo macsmart read [<USB serial> | --location 0xLOCATION] [--details | --json] [--dump DIR]
//
//   sudo macsmart selftest [<USB serial> | --location 0xLOCATION] [--extended]
//
//   sudo macsmart check [diskN | <USB serial> | --location 0xLOCATION]
//
//   sudo macsmart rescue diskN [--copy FILE] [--to DIR]
//
//   sudo macsmart image diskN FILE
//
//   macsmart show <dump folder>
//
// Read-only: only TEST UNIT READY, INQUIRY, REQUEST SENSE, IDENTIFY DEVICE, SMART READ
// DATA/THRESHOLDS/LOG/RETURN STATUS and READ LOG EXT are ever sent. `selftest` can also
// start a short or extended self-test, and stop it. `check`, `rescue` and `image` send no commands of their own:
// they read the disk through macOS.

import Foundation
import IOKit
import MacSmartCore
import MacSmartDevices

func fail(_ msg: String, code: Int32 = 1) -> Never {
    releaseHeldAdapters()
    status("macsmart: " + msg)
    restoreVolumes()
    exit(code)
}

// Other members of the drive's AppleRAID set, held (captured, no I/O) during the read so
// the whole set goes away and comes back together, like a replug of every drive. Pulling
// just one member makes AppleRAID mark it Failed and leaves the set offline.
var heldAdapters: [CapturedAdapter] = []

func releaseHeldAdapters() {
    for a in heldAdapters { a.close() }
    heldAdapters = []
}

// Volumes `read` unmounted, to bring back on every way out (success, error, Ctrl-C).
var unmountedVolumes: [Volume] = []
var volumeManager: VolumeManager?
var raidInvolved = false

func restoreVolumes() {
    guard !unmountedVolumes.isEmpty, let vm = volumeManager else { return }
    let vs = unmountedVolumes
    unmountedVolumes = []
    status("Waiting for " + vs.map(\.name).joined(separator: ", ") + " to come back...")
    let missing = vm.restore(vs) { status("  " + $0) }
    for v in missing {
        status(raidInvolved
               ? "  \(v.name) did not come back. Unplug and replug all of the AppleRAID set's drives."
               : "  \(v.name) did not come back. Mount it in Disk Utility, or unplug and replug the drive.")
    }
}

/// Ctrl-C, SIGTERM and SIGHUP (terminal closed) only set this flag and abort the transfer
/// in flight; the main thread checks it, releases everything, remounts, and exits.
final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private var interrupters: [() -> Void] = []
    private var held = false
    var cancelled: Bool { lock.withLock { _cancelled } }
    func cancel() {
        let fs: [() -> Void] = lock.withLock {
            // While held, only a second signal cuts transfers off.
            let wait = held && !_cancelled
            _cancelled = true
            return wait ? [] : interrupters
        }
        for f in fs { f() }
    }
    /// Until `resume`, a signal only sets the flag, so the main thread can still use the adapter
    /// to stop a self-test.
    func hold() { lock.withLock { held = true } }
    func resume() {
        let fs: [() -> Void] = lock.withLock { held = false; return _cancelled ? interrupters : [] }
        for f in fs { f() }
    }
    /// Register something to interrupt (abort its transfers) when a signal arrives.
    func track(_ interrupt: @escaping () -> Void) {
        let already: Bool = lock.withLock { interrupters.append(interrupt); return _cancelled }
        if already { interrupt() }
    }
}
let cancellation = Cancellation()
var signalSources: [DispatchSourceSignal] = []

func installSignalHandlers() {
    // A closed terminal or dead pipe must not kill us mid-cleanup.
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler { cancellation.cancel() }
        src.resume()
        signalSources.append(src)
    }
}

/// Called between steps: if a signal arrived, undo everything and exit.
func exitIfCancelled(releasing adapter: CapturedAdapter? = nil) {
    guard cancellation.cancelled else { return }
    adapter?.close()
    releaseHeldAdapters()
    status("interrupted; putting things back")
    restoreVolumes()
    exit(130)
}

let usage = """
usage:
  macsmart list
      Show USB drives, flash drives and memory cards: USB serial numbers, disks, and what they are.

  sudo macsmart read [<USB serial> | diskN | --location 0xLOCATION] [options]
      Capture the adapter, read the drive's SMART data, then hand the adapter back to macOS.
      Its volumes are unmounted first (never forced; a busy volume stops the read) and
      mounted again afterwards.
      With one drive connected, no serial is needed. Otherwise pick it by USB serial, by disk
      (disk4), or by USB location (from `list`) when serials are missing or shared.
      Flash drives and memory cards have no health data. For those, see `check`.
      --details             every attribute and statistic, not just the summary
      --json                machine-readable report on stdout
      --dump DIR            also save the raw pages to DIR (see `show`)
      --allow-raid-member   proceed even if the drive is in an AppleRAID set (its volume is
                            unmounted too; the set may need a replug afterwards)
      --anyway              ask even if it looks like a flash drive or a memory card
      --no-unmount          refuse instead of unmounting mounted volumes
      --drivedb FILE        attribute names from this smartmontools drivedb.h
      --no-drivedb          use the built-in generic attribute names
      --verbose             trace every USB command and transfer to stderr
      --timeout SEC         per-transfer timeout (default 60)
      --transport T         auto (default: UAS if offered, else Bulk-Only), uas or bot
      --reconfigure         re-select the USB configuration after capture
      --skip-reset          Bulk-Only only: don't send the reset at start

  sudo macsmart check [diskN | <USB serial> | --location 0xLOCATION] [--json]
      Read a whole flash drive, memory card or drive once, and report what can't be read. It writes
      nothing and unmounts nothing. Takes a few minutes for a small one, hours for a big hard drive.
      Ctrl-C stops it.

  sudo macsmart rescue diskN [--copy FILE] [--to DIR] [options]
  macsmart rescue FILE [--to DIR] [options]
      Get files off a card or drive that macOS can't open. Nothing is ever written to it. FILE is a
      copy made with --copy, or any other raw image of a disk. Without --to, it lists what it finds.
      --copy FILE           copy all of it first, and work from the copy: best for a failing one.
                            The same command again goes on with an unfinished copy.
      --try-again           with --copy: also try the places where the device dropped out before
      --to DIR              save the files there. Existing files are never replaced.
      --folder PATH         one folder of a Linux file system (ext2, ext3, ext4), like home/pi, or / for
                            the top: lists it, or with --to saves all that is in it
      --by-content          also look for files that no folder mentions, which reads all of it
                            (with a copy, that is always done, unless it has a Linux file system)
      --low-resolution      include the small copies that security cameras keep of each recording
      --json                machine-readable result on stdout

  sudo macsmart image diskN FILE
      Make an image: one file with every byte of a card or drive, which other programs can write to a new one.
      Volumes that macOS could write to are unmounted first (never forced), and mounted again afterwards.
      If a part can't be read, it says so, and leaves a file beside the image that says where.
      --try-again           also try the places where the device dropped out before

  sudo macsmart selftest [<USB serial> | diskN | --location 0xLOCATION] [--extended] [options]
      Have the drive test itself, then report as `read` does. The short test takes a minute or
      two; the extended test reads the whole drive, which takes hours on a large hard drive.
      The volumes stay unmounted until it ends. Ctrl-C stops the test. Takes the same options as `read`.

  macsmart show DIR [--details | --json] [--drivedb FILE | --no-drivedb]
      Report from a folder saved with --dump. No root or hardware needed.

  macsmart --version

exit codes: 0 healthy, 3 watch, 4 failing, 5 unknown, 1 error, 2 usage, 77 macOS denies access to the drive
      After `check`: 0 all of it could be read, 4 some of it couldn't, 5 not finished.
      After `rescue`: 0 all that was found is fine, 4 something is damaged or unreadable, 5 not finished,
      1 a file could not be written.
      After `image`: 0 every byte is in it, 4 some of it couldn't be read, 5 not finished.
"""

// MARK: list

func cmdList() {
    let devices = storageDevices()
    if devices.isEmpty { print("No USB storage adapters found."); return }
    let mounted = mountedBSDNames()
    for a in devices {
        if a.kind == .builtInCard {
            print("\(a.name), in the Mac's SD card slot")
        } else {
            let dupes = devices.filter { $0.kind != .builtInCard && $0.serial == a.serial }.count > 1
            print(String(format: "%@  %04x:%04x  serial %@  location 0x%08x%@", a.product.trimmingCharacters(in: .whitespaces), a.vendorID, a.productID,
                         a.serial.isEmpty ? "(none)" : a.shortSerial, a.locationID,
                         dupes || a.serial.isEmpty || a.shortSerial != a.serial ? "  (use --location)" : ""))
        }
        for d in a.disks where d.isWhole {
            var notes: [String] = []
            if a.kind != .drive { notes.append(a.kind.noun) }
            if d.isVirtual {
                notes.append("virtual disk stacked on this drive")
            } else if a.disks.contains(where: { $0.bsdName.hasPrefix(d.bsdName + "s") && $0.isRAIDSlice }) {
                notes.append("AppleRAID member" + (a.raidSets.isEmpty ? "" : ", set " + a.raidSets.sorted().map { String($0.prefix(8)) }.joined(separator: ", ")))
            }
            let m = a.disks.filter { mounted.contains($0.bsdName) && ($0.bsdName == d.bsdName || $0.bsdName.hasPrefix(d.bsdName + "s")) }
            if !m.isEmpty { notes.append("mounted: " + m.map(\.bsdName).joined(separator: ", ")) }
            // The Mac's own slot counts for every card that was in it, so there it says nothing about this one.
            if d.errors > 0 && a.kind != .builtInCard { notes.append("\(d.errors) read or write errors since it was plugged in") }
            let size = d.sizeBytes > 0 ? "  \(Fmt.bytes(d.sizeBytes))" : ""
            print("    \(d.bsdName)\(size)\(notes.isEmpty ? "" : "  (" + notes.joined(separator: "; ") + ")")")
        }
        if a.wholeDisks.isEmpty && a.kind == .card { print("    no card in it") }
        if let c = a.card, let facts = cardFacts(c) { print("    " + facts) }
    }
    let plain = devices.filter { $0.kind != .drive && !$0.wholeDisks.isEmpty }
    if let first = plain.first?.wholeDisks.first {
        print("\nFlash drives and memory cards have no health data to read. To see whether all of it can be read:\n  sudo macsmart check \(first.bsdName)")
    }
}

/// "made 2016-12, class 10, UHS: SDR104, product ACLCE, maker code 0x03, locked"
func cardFacts(_ c: CardInfo) -> String? {
    var facts: [String] = []
    if let made = c.made { facts.append("made \(made)") }
    if let s = c.speedClass { facts.append("class \(s)") }
    if let m = c.speedMode { facts.append(m) }
    if let p = c.product { facts.append("product \(p)") }
    if let id = c.makerID { facts.append(String(format: "maker code 0x%02x", id)) }
    if c.locked { facts.append("its lock switch is on") }
    return facts.isEmpty ? nil : facts.joined(separator: ", ")
}

func isDiskName(_ s: String) -> Bool { s.hasPrefix("disk") && s.dropFirst(4).first?.isNumber == true }

/// The device that a disk, or one of its partitions, is on.
func deviceHolding(_ disk: String) -> AdapterInfo {
    guard let a = storageDevices().first(where: { $0.disks.contains { $0.bsdName == disk } }) else {
        fail("\(disk) is not on a USB storage device or a card in the Mac's SD slot (see `macsmart list`)", code: 2)
    }
    return a
}

/// What to tell someone who wants a health report from something that has none.
func noHealthData(_ devices: [AdapterInfo]) -> String {
    let disks = devices.flatMap(\.wholeDisks)
    let looks: [DeviceKind: String] = [.flashDrive: "looks like a flash drive", .card: "holds a memory card, not a drive", .builtInCard: "is not a drive"]
    let what = devices.count == 1 ? "\(devices[0].name) \(looks[devices[0].kind] ?? "is not a drive"). \(devices[0].kind.noHealthData ?? "")"
        : "only flash drives and memory cards are connected, and those have no standard way to report their health."
    guard let disk = disks.first else { return what }
    return what + "\nTo see whether all of it can be read, which changes nothing on it:\n  sudo macsmart check \(disks.count == 1 ? disk.bsdName : "diskN     (see `macsmart list`)")"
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
    var unmount = true
    var driveDB = DriveDBChoice.automatic
    /// Ask even a flash drive or a card reader.
    var anyway = false
    /// `selftest` only.
    var extended = false
}

enum OutputFormat { case summary, details, json }

func parseReadOptions(_ args: ArraySlice<String>, selfTest: Bool = false) -> ReadOptions {
    var o = ReadOptions()
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "--extended" where selfTest: o.extended = true
        case "--dump": guard let d = it.next() else { fail("--dump needs a directory") }; o.dumpDir = d
        case "--location":
            guard let v = it.next() else { fail("--location needs a value like 0x00200000") }
            let digits = v.hasPrefix("0x") || v.hasPrefix("0X") ? String(v.dropFirst(2)) : v
            guard let loc = Int(digits, radix: 16) else { fail("bad location \(v)") }
            o.location = loc
        case "--allow-raid-member": o.allowRAID = true
        case "--anyway": o.anyway = true
        case "--details": o.format = .details
        case "--json": o.format = .json
        case "--no-unmount": o.unmount = false
        case "--drivedb":
            guard let f = it.next() else { fail("--drivedb needs a file", code: 2) }
            o.driveDB = .file(f)
        case "--no-drivedb": o.driveDB = .off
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
        // No adapter named: fine if there's exactly one, or one that can have health data.
        let all = storageDevices()
        let drives = all.filter { $0.kind == .drive }
        let candidates = drives.isEmpty ? all : drives
        guard candidates.count == 1 else {
            if all.isEmpty { fail("no USB storage adapters found", code: 2) }
            if drives.isEmpty { fail(noHealthData(all), code: 2) }
            fail("\(drives.count) adapters connected; name one by serial or --location (see `macsmart list`)", code: 2)
        }
        if candidates[0].kind == .builtInCard { fail(noHealthData(candidates), code: 2) }
        o.location = candidates[0].locationID
    } else if isDiskName(o.serial) {
        let a = deviceHolding(o.serial)
        if a.kind == .builtInCard { fail(noHealthData([a]), code: 2) }
        // An adapter only lets its first drive be asked, and that must not pass for another one.
        if (a.kind == .drive || o.anyway) && !a.reads(o.serial) {
            fail("can't read \(o.serial) by itself: macsmart reaches only the first drive in an adapter, and \(o.serial) is another one, or a volume on several drives (see `macsmart list`)", code: 2)
        }
        o.location = a.locationID
        o.serial = ""
    }
    return o
}

/// macOS's privacy protection covers removable volumes, for root too. It goes by the app that started
/// us: a terminal that may use them, or a background helper that may not and can't ask. Without the
/// permission macOS still lets us capture the adapter, but then refuses to open its USB interface. By
/// then the volumes are gone, so find out first, by opening the raw disk and the volumes' top folders
/// (read-only, and nothing is read). macOS may ask the user at this point, and this waits for the answer.
func checkPrivacyPermission(_ ds: [DiskInfo], _ mounted: [Volume]) {
    // A Time Machine volume says no for a reason of its own, so its answer means nothing here.
    let backups = Set(ds.filter(\.isBackup).map(\.bsdName))
    let folders = mounted.filter { !backups.contains($0.bsdName) }.map(\.mountPoint)
    let paths = ds.filter { $0.isWhole && !$0.isVirtual }.map { "/dev/r" + $0.bsdName } + folders
    for path in paths {
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        if fd >= 0 { close(fd); continue }
        if errno == EPERM {
            denied()
        }
    }
}

/// Refuse RAID members unless allowed, then unmount whatever is mounted on the drive
/// (or refuse, with --no-unmount). Never forces an unmount.
@discardableResult
func prepareDrive(service: io_service_t, _ o: ReadOptions) -> [AdapterInfo] {
    let ds = disks(under: service)
    if (ds.contains(where: \.isRAIDSlice) || hasAppleRAIDObjects(under: service)) && !o.allowRAID {
        fail("""
        refusing: this drive is a member of an AppleRAID set (\(ds.map(\.bsdName).joined(separator: ", "))).
        Reading it unmounts the set's volume, and capturing one member can take the set offline
        until all of its drives are replugged. Rerun with --allow-raid-member to go ahead.
        """)
    }
    guard let vm = VolumeManager() else { fail("could not start a Disk Arbitration session") }
    volumeManager = vm
    // The other members of the drive's AppleRAID set(s), on other USB adapters. Follow the
    // chain (a sibling may belong to further sets), then check that every member of every set
    // involved is on an adapter we can hold; otherwise the set would be torn apart.
    let myLocation = registryProperty(service, "locationID") as? Int
    var sets = raidSetUUIDs(under: service)
    var members = raidMemberUUIDs(under: service)
    var siblings: [AdapterInfo] = []
    if !sets.isEmpty {
        let all = massStorageAdapters().filter { $0.locationID != myLocation }
        var grew = true
        while grew {
            grew = false
            for a in all where !siblings.contains(where: { $0.locationID == a.locationID }) && !a.raidSets.isDisjoint(with: sets) {
                siblings.append(a)
                sets.formUnion(a.raidSets)
                members.formUnion(a.raidMembers)
                grew = true
            }
        }
        for set in sets {
            guard let expected = raidSetMemberList(set) else {
                status("note: could not read AppleRAID set \(set.prefix(8))'s member list; holding the members found on USB")
                continue
            }
            let missing = expected.subtracting(members)
            if !missing.isEmpty {
                fail("""
                refusing: AppleRAID set \(set.prefix(8)) has \(missing.count) member(s) that are not on a USB adapter this tool \
                can hold (internal, Thunderbolt or disconnected). Reading this drive would take the set offline.
                """)
            }
        }
    }
    let mySets = sets
    let siblingDisks = siblings.flatMap { $0.disks.map(\.bsdName) }
    let mounted = vm.mountedVolumes(Array(Set(ds.map(\.bsdName) + siblingDisks)))
    if !mounted.isEmpty && !o.unmount {
        fail("refusing: \(mounted.map { "\($0.name) (\($0.bsdName))" }.joined(separator: ", ")) is mounted (--no-unmount)")
    }
    checkPrivacyPermission(ds, mounted)
    raidInvolved = !mySets.isEmpty
    for v in mounted {
        exitIfCancelled()
        status("Unmounting \(v.name) (\(v.mountPoint))...")
        switch vm.unmount(v, cancelled: { cancellation.cancelled }) {
        case .unmounted:
            unmountedVolumes.append(v)
        case .refused(let e):
            fail("could not unmount \(v.name): \(e). Close anything using it and try again.")
        case .unfinished(let why):
            // Disk Arbitration may still finish it later; restore waits for that.
            unmountedVolumes.append(v)
            exitIfCancelled()
            fail("could not unmount \(v.name): \(why)")
        }
    }
    return siblings
}

/// Hold the other drives of a captured drive's AppleRAID set, so that all of them go away and come
/// back together. Runs to its end even after a Ctrl-C or a failure: once one drive of a set has been
/// captured, letting it go alone makes AppleRAID mark it Failed and leaves the set offline.
/// Returns what went wrong, if anything.
func holdSiblings(_ siblings: [AdapterInfo]) -> String? {
    var problem: String?
    for s in siblings {
        let label = s.serial.isEmpty ? String(format: "0x%08x", s.locationID) : s.serial
        guard case .found(let svc) = findUSBDevice(serial: nil, location: s.locationID) else {
            problem = problem ?? "could not find the set's other drive (\(label))"
            continue
        }
        defer { IOObjectRelease(svc) }
        status("Holding the set's other drive (\(label)) so the set comes back whole...")

        // Capturing this drive's partner changed the set's state; make sure nothing on this
        // drive got (re)mounted since prepareDrive, and unmount it politely if so.
        var busy = false
        if let vm = volumeManager {
            for v in vm.mountedVolumes(disks(under: svc).map(\.bsdName)) {
                status("Unmounting \(v.name) (\(v.mountPoint))...")
                switch vm.unmount(v, cancelled: { false }) {
                case .unmounted: unmountedVolumes.append(v)
                case .refused(let e):
                    problem = problem ?? "could not unmount \(v.name) on the set's other drive: \(e)"
                    busy = true
                case .unfinished(let why):
                    unmountedVolumes.append(v)
                    problem = problem ?? "could not unmount \(v.name) on the set's other drive: \(why)"
                    busy = true
                }
            }
        }
        if busy { continue }                            // never pull a mounted volume away

        // The set is being dismantled right now; capture can fail transiently. Retry ~3 s.
        var lastError: Error? = nil
        var held: CapturedAdapter? = nil
        for attempt in 0..<10 where held == nil {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.3) }
            do { held = try CapturedAdapter(service: svc, verbose: false, options: CaptureOptions()) } catch { lastError = error }
        }
        if let held { heldAdapters.append(held) } else {
            problem = problem ?? "could not hold the set's other drive (\(label)): \(lastError.map { "\($0)" } ?? "unknown error")"
        }
    }
    return problem.map { $0 + ". The set may stay offline until all of its drives are replugged." }
}

/// Under sudo, hand files we create back to the invoking user instead of leaving them root-owned.
func giveToSudoUser(_ path: String) {
    guard let u = ProcessInfo.processInfo.environment["SUDO_UID"].flatMap({ uid_t($0) }),
          let g = ProcessInfo.processInfo.environment["SUDO_GID"].flatMap({ gid_t($0) }) else { return }
    _ = lchown(path, u, g)
}

func openTransport(_ adapter: CapturedAdapter, _ o: ReadOptions) throws -> Transport {
    let hasUAS = Descriptors.uasLayout(adapter.settings) != nil
    let hasBOT = Descriptors.bulkOnlyLayout(adapter.settings) != nil
    switch o.transport {
    case "uas": return try UASTransport(adapter: adapter)
    case "bot": return try BOTTransport(adapter: adapter, options: o.bot)
    default:
        guard hasUAS else { return try BOTTransport(adapter: adapter, options: o.bot) }
        do { return try UASTransport(adapter: adapter) } catch where hasBOT && !adapter.interrupted {
            status("UAS setup failed (\(error)); falling back to Bulk-Only")
            return try BOTTransport(adapter: adapter, options: o.bot)
        }
    }
}

/// Find the drive's adapter, unmount its volumes, capture it and open a transport. Also returns a
/// problem to report if the adapter has more drives. Exits, with everything put back, on failure.
/// Check anything else that can be wrong with the request before calling this.
func openDrive(_ o: ReadOptions) -> (transport: Transport, unreadDrives: String?) {
    let service: io_service_t
    switch findUSBDevice(serial: o.serial.isEmpty ? nil : o.serial, location: o.location) {
    case .none: fail("no USB device matches (see `macsmart list`)")
    case .ambiguous(let n): fail("\(n) USB devices share serial \(o.serial); pick one with --location (see `macsmart list`)")
    case .found(let s): service = s
    }
    defer { IOObjectRelease(service) }
    // Capturing a hub or a keyboard would detach it, and everything behind it.
    guard isMassStorage(service) else {
        fail("\(registryProperty(service, "USB Product Name") as? String ?? "that USB device") is not a USB storage adapter (see `macsmart list`)")
    }
    // Taking it offline to ask for something it doesn't have would help nobody.
    let location = registryProperty(service, "locationID") as? Int
    if !o.anyway, let a = massStorageAdapters().first(where: { $0.locationID == location }), a.kind != .drive {
        fail(noHealthData([a]) + "\nTo ask it anyway, add --anyway.", code: 2)
    }
    guard getuid() == 0 else { fail("needs root to capture the adapter: run with sudo") }
    installSignalHandlers()
    let system = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    if o.format != .json, let notice = SystemSupport.untestedNotice(macOS: system) { status(notice) }
    let unreadDrives = DriveReport.unreadDrivesProblem(
        physicalDisks: disks(under: service).filter { $0.isWhole && !$0.isVirtual }.map(\.bsdName))
    let siblings = prepareDrive(service: service, o)
    exitIfCancelled()

    // Capture this drive and open its transport first; only then hold the set's other drives. If the
    // capture fails, nothing has been pulled out of the set. After it, every way out holds them first.
    let adapter: CapturedAdapter
    do { adapter = try CapturedAdapter(service: service, verbose: o.verbose, options: o.capture) } catch { fail("\(error)") }
    cancellation.track { adapter.interrupt() }
    let opened = Result { try openTransport(adapter, o) }
    let setProblem = holdSiblings(siblings)
    exitIfCancelled(releasing: adapter)
    let bot: Transport
    switch opened {
    case .success(let t): bot = t
    case .failure(let error):
        adapter.close()
        fail("\(error)")
    }
    if let setProblem {
        bot.close()
        fail(setProblem)
    }
    return (bot, unreadDrives)
}

/// Attribute names for the report. A database the user named must be readable.
func loadNames(_ choice: DriveDBChoice) -> DriveReport.NameSource {
    do { return try DriveDBLoader.load(choice, note: status) } catch { fail("\(error)", code: 2) }
}

func cmdRead(_ o: ReadOptions) {
    let names = loadNames(o.driveDB)
    let (bot, unreadDrives) = openDrive(o)
    if o.format != .json { status("Reading through \(bot.name)...") }
    var (pages, problems) = collect(bot)
    if let unreadDrives { problems.append(unreadDrives) }
    bot.close()
    releaseHeldAdapters()
    if bot.interrupted || cancellation.cancelled { status("interrupted; adapter released"); restoreVolumes(); exit(130) }
    restoreVolumes()

    if let d = o.dumpDir { save(pages, to: d) }
    finish(DriveReport.build(transport: bot.name, pages: pages, problems: problems, names: names), o.format)
}

/// Read everything the report needs. Failures are recorded, not fatal: a partial report
/// (say, attributes but no statistics) is still worth showing. Pages that arrive short are kept
/// as they are: `DriveReport.build` reports them.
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
    let tur = run(Commands.testUnitReady(), expectCheckCondition: true)
    guard !t.interrupted else { return (p, problems) }
    let inq = run(Commands.inquiry())
    if let inq, inq.status == .passed { p.inquiry = inq.data }
    if tur == nil && inq == nil {
        // Two transport-level failures in a row: the adapter isn't answering at all. Stop
        // rather than wait out a timeout on every remaining command.
        problems.append("the adapter is not answering over \(t.name); try again, or try --transport uas / bot")
        p.adapterSilent = true
        return (p, problems)
    }
    let idr = run(Commands.identifyDevice())
    if let idr, idr.status == .passed { p.identify = idr.data }
    guard let id = p.identify.flatMap(IdentifyData.init) else {
        // Only blame SAT support when the adapter refused; a transfer error is already recorded.
        if let idr, idr.status != .passed { problems.append("IDENTIFY DEVICE was refused: this adapter may not support SAT ATA pass-through") }
        return (p, problems)
    }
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
    // Last, so an adapter that chokes on it has already answered everything else.
    if p.smartData.flatMap(SMARTData.init)?.selfTestsSupported == true {
        p.selfTestLog = passed(Commands.smartReadSelfTestLog())
        if id.gplSupported && SelfTestLogs(p).needsExtended {
            p.selfTestLogExtended = passed(Commands.readLogExt(log: 0x07, page: 0))
        }
    }
    return (p, problems)
}

func save(_ p: RawPages, to dir: String) {
    do {
        for created in try p.save(to: URL(fileURLWithPath: dir)) { giveToSudoUser(created.path) }
    } catch RawPages.SaveError.nothingRead {
        status("not saving to \(dir): nothing was read from the drive")
    } catch {
        status("could not save to \(dir): \(error.localizedDescription)")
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
    var choice = DriveDBChoice.automatic
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "--details": format = .details
        case "--json": format = .json
        case "--drivedb":
            guard let f = it.next() else { fail("--drivedb needs a file", code: 2) }
            choice = .file(f)
        case "--no-drivedb": choice = .off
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
    finish(DriveReport.build(transport: nil, pages: pages, names: loadNames(choice)), format)
}

/// Progress and errors to stderr. Plain write(2), ignoring errors: FileHandle.write raises an
/// exception if the terminal is gone, which would abort cleanup.
func status(_ s: String) {
    let bytes = Array((s + "\n").utf8)
    _ = bytes.withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress, $0.count) }
}

// MARK: main

setvbuf(stdout, nil, _IONBF, 0)   // keep stdout and the stderr trace in order
let args = CommandLine.arguments
switch args.dropFirst().first {
case "list": cmdList()
case "read": cmdRead(parseReadOptions(args.dropFirst(2)))
case "check": cmdCheck(args.dropFirst(2))
case "serve": cmdServe(args.dropFirst(2))
case "rescue": cmdRescue(args.dropFirst(2))
case "image": cmdImage(args.dropFirst(2))
case "selftest": cmdSelfTest(parseReadOptions(args.dropFirst(2), selfTest: true))
case "show": cmdShow(args.dropFirst(2))
case "-h", "--help", "help", nil: print(usage)
case "-V", "--version", "version": print("macsmart \(macsmartVersion)")
default: fail("unknown command \(args[1])\n\(usage)", code: 2)
}
