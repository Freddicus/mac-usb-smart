// Unmount a drive's volumes before capture and bring them back afterwards, through
// Disk Arbitration (what Finder's Eject uses). Never forces: a busy volume stops the read.

import DiskArbitration
import Foundation
import IOKit

struct Volume {
    let bsdName: String
    let name: String
    let uuid: String?
    let mountPoint: String
}

/// The result box a Disk Arbitration callback fills in.
private final class DAResult {
    let done = DispatchSemaphore(value: 0)
    var error: String?
}

final class VolumeManager {
    private let session: DASession
    private let queue = DispatchQueue(label: "usb-smart.diskarbitration")

    init?() {
        guard let s = DASessionCreate(kCFAllocatorDefault) else { return nil }
        session = s
        DASessionSetDispatchQueue(session, queue)
    }

    deinit { DASessionSetDispatchQueue(session, nil) }

    /// Mounted volumes among these BSD names (from `disks(under:)`, which includes
    /// virtual disks stacked on the drive, such as an AppleRAID set's volume).
    func mountedVolumes(_ bsdNames: [String]) -> [Volume] {
        let mounts = mountPoints()
        return bsdNames.compactMap { bsd in
            guard let mp = mounts[bsd] else { return nil }
            let d = describe(bsd)
            return Volume(bsdName: bsd, name: d.name ?? bsd, uuid: d.uuid, mountPoint: mp)
        }
    }

    enum UnmountResult {
        case unmounted
        /// Disk Arbitration said no (e.g. in use). The volume is still mounted.
        case refused(String)
        /// We stopped waiting (timeout or Ctrl-C); the unmount may still complete later.
        case unfinished(String)
    }

    /// Unmount politely (never forced). Waits in short slices so `cancelled` is noticed.
    func unmount(_ v: Volume, timeout: TimeInterval = 30, cancelled: () -> Bool) -> UnmountResult {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, v.bsdName) else { return .refused("no such disk") }
        let box = DAResult()
        let ctx = Unmanaged.passRetained(box).toOpaque()
        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), { _, dissenter, ctx in
            let box = Unmanaged<DAResult>.fromOpaque(ctx!).takeRetainedValue()
            if let dissenter { box.error = VolumeManager.message(dissenter) }
            box.done.signal()
        }, ctx)
        let deadline = Date().addingTimeInterval(timeout)
        while box.done.wait(timeout: .now() + 0.2) == .timedOut {
            if cancelled() { return .unfinished("interrupted") }
            if Date() > deadline { return .unfinished("timed out") }
        }
        return box.error.map { .refused($0) } ?? .unmounted
    }

    func mount(bsdName: String) -> String? {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else { return "no such disk" }
        let box = DAResult()
        let ctx = Unmanaged.passRetained(box).toOpaque()
        DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), { _, dissenter, ctx in
            let box = Unmanaged<DAResult>.fromOpaque(ctx!).takeRetainedValue()
            if let dissenter { box.error = VolumeManager.message(dissenter) }
            box.done.signal()
        }, ctx)
        if box.done.wait(timeout: .now() + 30) == .timedOut { return "timed out" }
        return box.error
    }

    /// After the adapter is released: wait for each volume (matched by UUID, since BSD
    /// numbers change on re-attach) to reappear, mount it if macOS didn't, and report.
    /// Returns the volumes that did not come back.
    func restore(_ volumes: [Volume], timeout: TimeInterval = 45, progress: (String) -> Void) -> [Volume] {
        var pending = volumes
        let deadline = Date().addingTimeInterval(timeout)
        var firstSeen: [String: Date] = [:]
        var mountTried = Set<String>()
        while !pending.isEmpty && Date() < deadline {
            let mounts = mountPoints()
            let present = allDiskBSDNames()
            pending.removeAll { v in
                // Match by volume UUID (BSD numbers change on re-attach); without one, by the
                // original BSD name if it still holds a volume of the same name.
                let match: String? = v.uuid != nil
                    ? present.first { describe($0).uuid == v.uuid }
                    : present.first { $0 == v.bsdName && describe($0).name == v.name }
                guard let bsd = match else { return false }
                if let mp = mounts[bsd] {
                    progress("\(v.name) is back at \(mp)")
                    return true
                }
                // Give automount a moment, then mount it ourselves (once).
                let seen = firstSeen[bsd] ?? Date()
                firstSeen[bsd] = seen
                if Date().timeIntervalSince(seen) > 3, !mountTried.contains(bsd) {
                    mountTried.insert(bsd)
                    if let e = mount(bsdName: bsd) { progress("could not mount \(v.name): \(e)") }
                }
                return false
            }
            if !pending.isEmpty { Thread.sleep(forTimeInterval: 0.5) }
        }
        return pending
    }

    // MARK: helpers

    private func describe(_ bsd: String) -> (name: String?, uuid: String?) {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
              let desc = DADiskCopyDescription(disk) as? [CFString: Any] else { return (nil, nil) }
        let name = desc[kDADiskDescriptionVolumeNameKey] as? String
        var uuid: String? = nil
        if let u = desc[kDADiskDescriptionVolumeUUIDKey], CFGetTypeID(u as CFTypeRef) == CFUUIDGetTypeID() {
            uuid = CFUUIDCreateString(kCFAllocatorDefault, (u as! CFUUID)) as String?
        }
        return (name, uuid)
    }

    private func mountPoints() -> [String: String] {
        var mounts: UnsafeMutablePointer<statfs>? = nil
        let n = getmntinfo(&mounts, MNT_NOWAIT)
        guard n > 0, let mounts else { return [:] }
        var out: [String: String] = [:]
        for i in 0..<Int(n) {
            var m = mounts[i]
            let from = withUnsafePointer(to: &m.f_mntfromname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            let on = withUnsafePointer(to: &m.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            if from.hasPrefix("/dev/") { out[String(from.dropFirst(5))] = on }
        }
        return out
    }

    private func allDiskBSDNames() -> [String] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var out: [String] = []
        while case let e = IOIteratorNext(it), e != 0 {
            if let bsd = registryProperty(e, "BSD Name") as? String { out.append(bsd) }
            IOObjectRelease(e)
        }
        return out
    }

    private static func message(_ d: DADissenter) -> String {
        let status = UInt32(bitPattern: DADissenterGetStatus(d))
        let text = DADissenterGetStatusString(d).map { $0 as String } ?? ""
        // Disk Arbitration wraps errno values as unix_err(e) = 0xC000 | e (e.g. EBUSY -> 0xC010).
        let errno: Int32? = status & 0xFFFF_C000 == 0xC000 ? Int32(status & 0x3FFF) : nil
        let busy = status == UInt32(truncatingIfNeeded: kDAReturnBusy) || errno == EBUSY
        if busy { return "it is in use by an app" + (text.isEmpty ? "" : " (\(text))") }
        if !text.isEmpty { return text }
        if let errno { return String(cString: strerror(errno)) }
        return String(format: "error 0x%08x", status)
    }

}
