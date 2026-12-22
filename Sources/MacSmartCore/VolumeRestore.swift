// Decide when an unmounted volume is really back. The Disk Arbitration and mount-table calls
// are passed in (see Volumes.swift), so the timing rules can be tested without a disk.

import Foundation

public struct Volume: Equatable, Sendable {
    public let bsdName: String
    public let name: String
    public let uuid: String?
    public let mountPoint: String

    public init(bsdName: String, name: String, uuid: String?, mountPoint: String) {
        self.bsdName = bsdName; self.name = name; self.uuid = uuid; self.mountPoint = mountPoint
    }
}

public struct VolumeRestorer {
    /// Where the volume is now (its BSD name changes on re-attach), and where it's mounted, if it is.
    public var find: (Volume) -> (bsdName: String, mountPoint: String?)?
    /// True while an unmount we stopped waiting for may still complete.
    public var unmountPending: (Volume) -> Bool
    /// Mount a disk and wait for it. Returns an error message, or nil if it worked.
    public var mount: (String) -> String?
    public var now: () -> Date
    public var sleep: (TimeInterval) -> Void

    public init(find: @escaping (Volume) -> (bsdName: String, mountPoint: String?)?,
                unmountPending: @escaping (Volume) -> Bool,
                mount: @escaping (String) -> String?,
                now: @escaping () -> Date = { Date() },
                sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.find = find; self.unmountPending = unmountPending; self.mount = mount; self.now = now; self.sleep = sleep
    }

    /// Wait for each volume to reappear, mount it if macOS didn't, and report.
    /// Returns the volumes that did not come back.
    public func restore(_ volumes: [Volume], timeout: TimeInterval = 45, progress: (String) -> Void) -> [Volume] {
        var pending = volumes
        let deadline = now().addingTimeInterval(timeout)
        var firstSeen: [String: Date] = [:]
        var mountTried = Set<String>()
        while !pending.isEmpty {
            // A mount can outlast the deadline, so there is always one more look after it.
            let lastLook = now() >= deadline
            pending.removeAll { v in
                // Mounted for now, but on its way out: don't call that "back".
                if unmountPending(v) { return false }
                guard let (bsd, mountPoint) = find(v) else { return false }
                if let mountPoint {
                    progress("\(v.name) is back at \(mountPoint)")
                    return true
                }
                // Give automount a moment, then mount it ourselves (once).
                let seen = firstSeen[bsd] ?? now()
                firstSeen[bsd] = seen
                if !lastLook, now().timeIntervalSince(seen) > 3, !mountTried.contains(bsd) {
                    mountTried.insert(bsd)
                    if let e = mount(bsd) { progress("could not mount \(v.name): \(e)") }
                }
                return false
            }
            if lastLook { break }
            if !pending.isEmpty { sleep(0.5) }
        }
        for v in pending where unmountPending(v) { progress("macOS is still unmounting \(v.name)") }
        return pending
    }
}
