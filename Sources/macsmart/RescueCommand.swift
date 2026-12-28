// macsmart rescue: files off a card or drive that macOS can't mount. Only `macsmart serve`, a process of
// its own, has root's rights; everything that looks at the device's contents runs as the user.

import Darwin
import Foundation
import MacSmartCore
import MacSmartDevices
import MacSmartRescue

func cmdRescue(_ args: ArraySlice<String>) {
    var name: String?, copyPath: String?, target: String?, inside: String?
    var json = false, byContent = false, lowResolution = false, tryingAgain = false
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "--copy": guard let v = it.next(), !v.isEmpty else { fail("--copy needs a file name, like card.img", code: 2) }; copyPath = v
        case "--to": guard let v = it.next(), !v.isEmpty else { fail("--to needs a folder", code: 2) }; target = v
        case "--folder": guard let v = it.next(), !v.isEmpty else { fail("--folder needs a folder on a Linux file system, like home/pi, or / for the top", code: 2) }; inside = v
        case "--try-again": tryingAgain = true
        case "--by-content": byContent = true
        case "--low-resolution": lowResolution = true
        case "--json": json = true
        default:
            if a.hasPrefix("-") { fail("unknown option \(a)\n\(usage)", code: 2) }
            guard name == nil else { fail("only one disk or copy, please", code: 2) }
            name = a
        }
    }
    guard let name else { fail("name a disk, like disk4, or a copy of one, like card.img (see `macsmart list`)", code: 2) }
    let isDevice = isDiskName(name) && !FileManager.default.fileExists(atPath: name)
    if !isDevice, copyPath != nil { fail("--copy goes with a disk. \(name) is a file already", code: 2) }

    if inside != nil, byContent { fail("--folder and --by-content don't go together: files found by content are in no folder", code: 2) }

    if tryingAgain, copyPath == nil { fail("--try-again goes with --copy: it tries the places again that are missing from the copy", code: 2) }

    var served: ServedSource?, source: DeviceCopy, direct = false, scratch: URL?, label = name
    if isDevice {
        // The user's rights come back before anything on the device is looked at, and before any file is made.
        let (s, device, disk) = serveDevice(name, writingTo: [copyPath, target].compactMap { $0 })
        served = s
        dropRoot()
        label = "\(device.name) (\(disk.bsdName), \(Fmt.bytes(disk.sizeBytes)))"
        let known = CopyMap.Device(name: device.name, kind: device.kind.rawValue, key: device.mediumSerial)
        installSignalHandlers()
        // A failing device can keep a read waiting for minutes. Hanging up ends that, and what was copied is kept.
        cancellation.track { DispatchQueue.global().asyncAfter(deadline: .now() + 3) { s.close() } }
        if let copyPath {
            source = copyDevice(s, known, label, to: URL(fileURLWithPath: copyPath), tryingAgain: tryingAgain, target: target)
        } else {
            direct = true
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0
                source = try DeviceCopy.create(at: dir.appendingPathComponent("read"), device: known, size: s.size, live: s, limit: min(2_000_000_000, UInt64(max(0, free)) / 2))
            } catch { fail("\(error)") }
            scratch = dir
            status("Reading straight from \(label). Nothing is written to it. If it is failing, --copy is kinder to it.")
        }
    } else {
        // It takes no root to read a file, and what is in it can't be trusted either.
        dropRoot()
        installSignalHandlers()
        do { source = try DeviceCopy.open(URL(fileURLWithPath: name)) } catch { fail(explain(error), code: 2) }
    }
    let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "rescuing files")
    func leave(_ code: Int32) -> Never {
        ProcessInfo.processInfo.endActivity(awake)
        served?.close()
        source.close()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        exit(code)
    }

    let folder = target.map { URL(fileURLWithPath: $0) }
    if let folder {
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            status("macsmart: could not make the folder \(folder.path): \(error.localizedDescription)")
            leave(1)
        }
    }

    let rescue = Rescue(source, direct: direct)
    if let inside { leave(linuxFolder(inside, of: rescue, label: label, to: folder, json: json)) }
    var items: [RescueItem] = []
    let line = StatusLine()
    let summary = rescue.search(byContent: byContent || rescue.usuallyByContent, cancelled: { cancellation.cancelled }, progress: { p in
        switch p {
        case .looking: line.show("Looking for files")
        case .checking(let done, let all): line.show("Checking files: \(done) of \(all)")
        case .content(let f): line.show("Searching by content: \(Int(f * 100))%")
        }
    }) { items += $0 }
    line.end()

    let shown = lowResolution ? items : items.filter { !$0.lowResolution }
    var report = RescueReport(name: label, items: shown, summary: summary, hidden: items.count - shown.count)
    if let folder, !shown.isEmpty, !cancellation.cancelled {
        let total = shown.reduce(0) { $0 + $1.size }
        report.saved = rescue.save(shown, to: folder, cancelled: { cancellation.cancelled }) { done, bytes in
            line.show("Saving: \(done) of \(shown.count), \(total == 0 ? 100 : min(100, bytes * 100 / total))%")
        }
        line.end()
        // Straight from a device, most of the reading happens here.
        report.summary.unread = rescue.unread
    }
    print(json ? report.renderJSON() : report.render(list: folder == nil), terminator: json ? "\n" : "")
    if !json, !cancellation.cancelled {
        for (n, v) in rescue.linux.enumerated() { print("\n" + LinuxReport.top(v, number: rescue.linux.count > 1 ? n + 1 : nil, saving: folder != nil), terminator: "") }
    }
    if !cancellation.cancelled, report.saved?.ended?.problem == .gone || (direct && summary.unfinished) {
        status("The device stopped responding. Unplug it, wait ten seconds, plug it back in, and use --copy: a copy goes on where it stopped.")
    }
    leave(cancellation.cancelled ? 130 : report.exitCode)
}

/// Lists one folder of a Linux file system, or saves everything in it.
private func linuxFolder(_ path: String, of rescue: Rescue, label: String, to target: URL?, json: Bool) -> Int32 {
    var parts = path.split(separator: "/").map(String.init), volumes = rescue.linux
    // "2:home/pi" is on the second one.
    if volumes.count > 1, let first = parts.first, let colon = first.firstIndex(of: ":"), let n = Int(first[..<colon]), volumes.indices.contains(n - 1) {
        volumes = [volumes[n - 1]]
        let rest = String(first[first.index(after: colon)...])
        parts = (rest.isEmpty ? [] : [rest]) + parts.dropFirst()
    }
    guard !volumes.isEmpty else {
        status("macsmart: no Linux file system (ext2, ext3 or ext4) that macsmart can read is on \(label)")
        return 5
    }
    guard let (v, entry) = volumes.lazy.compactMap({ v in v.find(parts).map { (v, $0) } }).first else {
        status("macsmart: there is no \(path) on \(label), or the way there can't be read. The top: --folder /")
        return 5
    }
    let isTop = parts.isEmpty
    guard let target else {
        let list = entry.kind == .folder ? v.list(entry, cancelled: { cancellation.cancelled }) : .init(entries: [entry])
        print(json ? LinuxReport.json(list, in: parts, name: label) : LinuxReport.render(list, on: v, in: parts, name: label), terminator: json ? "\n" : "")
        return cancellation.cancelled ? 130 : list.isCut ? 4 : 0
    }
    let line = StatusLine()
    // What is in the folder goes straight into the target.
    let first = entry.kind == .folder && !isTop ? v.list(entry, cancelled: { cancellation.cancelled }) : .init(entries: [entry])
    var all = rescue.collect(first.entries, on: v, cancelled: { cancellation.cancelled }) { line.show("Looking for files: \(Fmt.int(UInt64($0)))") }
    if first.isCut { all.cut.insert(path, at: 0) }
    line.end()
    if cancellation.cancelled { return 130 }
    if let free = (try? target.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity, UInt64(max(0, free)) < all.bytes {
        status("The files need up to \(Fmt.bytes(all.bytes)), and \(Fmt.bytes(UInt64(max(0, free)))) are free. It stops when the disk is full.")
    }
    var report = RescueReport(name: label, items: all.items, summary: .init(volumes: [FoundVolume(span: v.span, format: .ext)], linux: 1, searchedByContent: true))
    report.summary.isFromSpare = v.isFromSpare
    report.saved = rescue.save(all.items, to: target, cancelled: { cancellation.cancelled }) { done, bytes in
        line.show("Saving: \(done) of \(all.items.count), \(all.bytes == 0 ? 100 : min(100, bytes * 100 / all.bytes))%")
    }
    line.end()
    let notes = [LinuxReport.leftOut(all), LinuxReport.state(v).trimmingCharacters(in: .newlines)].filter { !$0.isEmpty }.joined(separator: "\n\n")
    if json { print(report.renderJSON()); if !notes.isEmpty { status(notes) } } else { print(report.render(list: false) + (notes.isEmpty ? "" : notes + "\n"), terminator: "") }
    if cancellation.cancelled { return 130 }
    if report.saved?.ended == nil, all.items.isEmpty { return all.cut.isEmpty ? 0 : 4 }
    return report.exitCode == 0 && !all.cut.isEmpty ? 4 : report.exitCode
}

/// Shows one line over and over in a terminal, and now and then a new one elsewhere.
private final class StatusLine {
    private let live = isatty(STDERR_FILENO) == 1
    private var last = "", at = -Double.infinity, width = 0
    func show(_ s: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard s != last, now - at > (live ? 0.1 : 5) else { return }
        last = s
        at = now
        guard live else { status("  " + s); return }
        let text = "\r  " + s.padding(toLength: max(width, s.count), withPad: " ", startingAt: 0)
        width = s.count
        _ = text.withCString { write(STDERR_FILENO, $0, strlen($0)) }
    }
    func end() {
        if live, width > 0 { status("") }
        width = 0
        last = ""
        at = -.infinity
    }
}

/// With the command that helps, if there is one.
private func explain(_ error: Error) -> String {
    "\(error)" + ((error as? DeviceCopy.Problem)?.command.map { ":\n  \($0)" } ?? "")
}

/// As a shell wants it. Left alone if it is plain.
func shellQuoted(_ s: String) -> String {
    let plain = !s.isEmpty && s.utf8.allSatisfy { c in
        (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) || "/._-+,:@%".utf8.contains(c)
    }
    return plain ? s : PackedImage.quoted(s)
}

// MARK: Root

/// Whose rights to go on with, and that has to be somebody else than root.
private func callingUser() -> uid_t {
    guard let uid = ProcessInfo.processInfo.environment["SUDO_UID"].flatMap({ uid_t($0) }), uid != 0 else {
        fail("""
        run this from your own account: with sudo for a disk, without it for a copy. What is on a damaged card can't be \
        trusted, so macsmart gives up root's rights before it looks at it, and for that it needs to know whose rights to go on with.
        """, code: 2)
    }
    return uid
}

/// Starts `macsmart serve` as root and gives back this end of the line. `writingTo`: must be on other disks.
func serveDevice(_ name: String, writingTo paths: [String], isImage: Bool = false) -> (ServedSource, AdapterInfo, DiskInfo) {
    let (device, disk) = findDisk(name, location: nil)
    for p in paths {
        if let own = diskHolding(path: p), device.has(volume: own, on: disk) {
            fail("\(p) is on \(disk.bsdName) itself. Nothing may be written there, because that destroys what could still be found. Choose a place on another disk", code: 2)
        }
    }
    if geteuid() == 0 { _ = callingUser() } else if !isTestImage(name) { fail("needs root to read the whole disk: run with sudo") }
    let mounted = mountedBSDNames(), inUse = device.disks.filter { mounted.contains($0.bsdName) && ($0.bsdName == disk.bsdName || $0.bsdName.hasPrefix(disk.bsdName + "s")) }
    if !inUse.isEmpty, !isImage { status("macOS has \(inUse.map(\.bsdName).joined(separator: ", ")) mounted, so you can also copy its files in Finder.") }

    var ends: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { fail("could not start: \(String(cString: strerror(errno)))") }
    for e in ends { _ = fcntl(e, F_SETFD, FD_CLOEXEC) }
    var size = UInt32(MAXPATHLEN), path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard _NSGetExecutablePath(&path, &size) == 0 else { fail("could not find macsmart itself") }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: String(cString: path))
    child.arguments = ["serve", disk.bsdName]
    let far = FileHandle(fileDescriptor: ends[1], closeOnDealloc: false)
    child.standardInput = far
    child.standardOutput = far
    do { try child.run() } catch { fail("could not start the reading part: \(error.localizedDescription)") }
    close(ends[1])
    guard let source = ServedSource(fileDescriptor: ends[0]) else {
        // It has said why.
        child.waitUntilExit()
        exit(child.terminationStatus == 0 ? 1 : child.terminationStatus)
    }
    return (source, device, disk)
}

/// For good: there is no way back to root from here, and that is tried out.
func dropRoot() {
    guard geteuid() == 0 else { return }
    let uid = callingUser()
    guard let user = getpwuid(uid) else { fail("there is no user with the number \(uid)", code: 2) }
    let gid = ProcessInfo.processInfo.environment["SUDO_GID"].flatMap { gid_t($0) } ?? user.pointee.pw_gid
    guard initgroups(user.pointee.pw_name, Int32(bitPattern: gid)) == 0, setgid(gid) == 0, setuid(uid) == 0,
          getuid() == uid, geteuid() == uid, getegid() == gid, setuid(0) != 0, seteuid(0) != 0, setegid(0) != 0 || gid == 0 else {
        fail("could not give up root's rights, so the device wasn't looked at")
    }
}

private func isTestImage(_ name: String) -> Bool {
    #if DEBUG
    return ProcessInfo.processInfo.environment["MACSMART_CHECK_IMAGE"] == name
    #else
    return false
    #endif
}

// MARK: Copying

/// What `macsmart image` wants said and noted.
struct ImageWish { let comesBack: Bool }

func copyDevice(_ s: ServedSource, _ known: CopyMap.Device, _ label: String, to url: URL, tryingAgain: Bool, target: String? = nil, image: ImageWish? = nil) -> DeviceCopy {
    let copy: DeviceCopy
    do {
        if FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.fileExists(atPath: DeviceCopy.mapURL(for: url).path) else {
                fail("\(url.path) exists already, and isn't an unfinished copy. Choose another name, or list what is on it: macsmart rescue \(url.path)", code: 2)
            }
            copy = try DeviceCopy.open(url)
            let old = copy.map
            switch old.compare(known, size: s.size) {
            case .same: break
            case .different: fail("\(url.lastPathComponent) is a copy of another device (\(old.device.name), \(Fmt.bytes(old.size))). Choose another name", code: 2)
            case .unsure:
                guard isatty(STDIN_FILENO) == 1 else { fail("\(url.lastPathComponent) may be a copy of another device of the same kind and size: it has no serial number to tell by. Run this in a terminal to confirm", code: 2) }
                status("\(url.lastPathComponent) is a copy of a \(old.device.name) of this size, but there is no serial number to tell whether it was this one. Is it the same? [y/N]")
                guard let a = readLine(), a.lowercased().hasPrefix("y") else { fail("nothing was changed. Choose another name for a new copy", code: 2) }
            }
        } else {
            copy = try DeviceCopy.create(at: url, device: known, size: s.size)
            let free = (try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
            if let free, UInt64(max(0, free)) < s.size {
                status("The copy may need up to \(Fmt.bytes(s.size)), and \(Fmt.bytes(UInt64(max(0, free)))) are free. Empty areas take no room, so it may still fit.")
            }
        }
    } catch { fail(explain(error)) }

    // Begun with its volumes unmounted, and macOS had them since.
    if image == nil, copy.map.comesBack, copy.map.done.total > 0 { copy.markMixed() }
    if image?.comesBack == true { copy.markComesBack() }
    // Once its volumes were mounted again, an image has to start over.
    let goesOn = image?.comesBack != true
    status("Copying \(label) to \(url.path). Nothing is written to the device. Ctrl-C stops it" + (goesOn ? ", and the same command goes on later." : "."))
    let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "copying a device")
    defer { ProcessInfo.processInfo.endActivity(awake) }
    let line = StatusLine(), started = ProcessInfo.processInfo.systemUptime, before = copy.map.done.total
    var badShown: UInt64 = 0
    let ending = copy.fill(from: s, tryingAgain: tryingAgain, cancelled: { cancellation.cancelled }) { p in
        let elapsed = ProcessInfo.processInfo.systemUptime - started, new = p.done - min(p.done, before)
        var text = "\(p.size == 0 ? 100 : p.done * 100 / p.size)% copied"
        if elapsed > 5, new > 0, !p.retrying { text += ", about \(ReadCheckReport.duration(elapsed / Double(new) * Double(p.size - p.done))) left" }
        if p.retrying { text += ", trying the difficult places again" }
        if p.unreadable > 0 { text += ", \(Fmt.bytes(p.unreadable)) unreadable" }
        badShown = p.unreadable
        line.show(text)
    }
    line.end()
    let again = goesOn ? "Run the same command again to go on." : "To try again, start a new image: this one can't go on, because \(label) is mounted again.", map = copy.map
    let percent = map.size == 0 ? 100 : Int(Double(map.done.total) / Double(map.size) * 100)
    switch ending {
    case .finished where !map.isComplete:
        let place = map.dropouts.map { " (\($0.place(of: map.size)))" } ?? ""
        status("""
        \(percent)% is copied. \(Fmt.bytes(map.left)) were left out: where the device dropped out\(place), and what lies between those places. Going on with what there is.
        To try those places too, add --try-again. Each try can make it drop out once more. Don't use this device for anything you want to keep.
        """)
        return copy
    case .finished:
        status(badShown > 0 || !copy.map.unreadable.isEmpty ? "Copied, but \(Fmt.bytes(copy.map.unreadable.total)) could not be read. Don't use this device for anything you want to keep." : "All of it is copied.")
        return copy
    case .stopped: copy.close(); s.close(); status("Stopped at \(copy.map.done.total * 100 / max(1, s.size))%. \(again)"); restoreVolumes(); exit(130)
    case .gone:
        copy.close(); s.close()
        if !goesOn {
            fail("the device stopped responding at \(percent)%, so there is no complete image. If that happens again, it may be failing. Then get its files off first: sudo macsmart rescue \(shellQuoted(CommandLine.arguments.dropFirst(2).first ?? "diskN")) --copy another.img --to Rescued", code: 5)
        }
        if tryingAgain {
            fail("""
            the device dropped out again. \(percent)% is copied. Each of those places can cost another replug, so stop whenever you like, and save the files from what there is:
              macsmart rescue \(shellQuoted(url.path)) --to \(shellQuoted(target ?? "Rescued"))
            To go on: unplug the device, wait ten seconds, plug it back in, and run the same command again. It goes on with the next place (the disk may have another number then, see `macsmart list`).
            """, code: 5)
        }
        if let area = map.dropouts {
            fail("""
            the device keeps dropping out \(area.place(of: map.size)): \(area.count) times so far. \(percent)% is copied, and more may not come. Save the files from that first. It takes no sudo and not the device:
              macsmart rescue \(shellQuoted(url.path)) --to \(shellQuoted(target ?? "Rescued"))
            To go on afterwards: unplug the device, wait ten seconds, plug it back in, and run the same command again. It skips more of that area each time (the disk may have another number then, see `macsmart list`).
            """, code: 5)
        }
        fail("the device stopped responding. Unplug it, wait ten seconds, plug it back in, and run the same command again: it goes on where it stopped (the disk may have another number then, see `macsmart list`). Or work with what there is: macsmart rescue \(url.path)", code: 5)
    case .noSpace: copy.close(); s.close(); fail("the disk is full. What was copied is kept. Make room, or move the copy and the file beside it to a bigger disk. \(again)", code: 5)
    case .tooLarge: copy.close(); s.close(); fail("the disk with \(url.lastPathComponent) can't hold files this big (FAT32 stops at 4 GB). Choose another disk", code: 5)
    case .writeFailed: copy.close(); s.close(); fail("could not write to \(url.path). What was copied is kept. \(again)", code: 5)
    }
}
