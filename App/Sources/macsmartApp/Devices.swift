// Which adapters are connected, and when that changes. Needs no root and touches no drive.

import AppCore
import AppKit
import DiskArbitration
import IOKit
import MacSmartDevices

@MainActor protocol DeviceSource: AnyObject {
    func groups() -> [DriveGroup]
    /// Calls back soon after an adapter or volume comes or goes.
    func watch(_ changed: @escaping @MainActor () -> Void)
    /// Asks macOS for a normal mount of one volume. nil once it is mounted, or Disk Arbitration's reason.
    func mount(_ disk: String) async -> UInt32?
    /// Never forced: macOS refuses while a file on it is open.
    func unmount(_ disk: String) async -> UInt32?
}

@MainActor final class USBDevices: DeviceSource {
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var changed: (@MainActor () -> Void)?
    private var pending: Task<Void, Never>?
    private lazy var session: DASession? = {
        let s = DASessionCreate(kCFAllocatorDefault)
        s.map { DASessionSetDispatchQueue($0, .main) }
        return s
    }()

    func groups() -> [DriveGroup] {
        let adapters = storageDevices()
        let ours = Set(adapters.flatMap(\.disks).map(\.bsdName))
        // What the kernel already knows, without asking each file system: a network share whose server
        // is gone would keep us waiting. Only our own volumes are asked for their names.
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        var mounted: [String: MountedVolume] = [:]
        for i in 0..<Int(max(0, count)) {
            guard var m = list?[i] else { break }
            let device = USBDevices.string(&m.f_mntfromname)
            guard device.hasPrefix("/dev/"), ours.contains(String(device.dropFirst(5))) else { continue }
            let url = URL(fileURLWithPath: USBDevices.string(&m.f_mntonname))
            let known = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            mounted[String(device.dropFirst(5))] = MountedVolume(name: known?.volumeName ?? url.lastPathComponent, path: url.path,
                                                                 uuid: known?.volumeUUIDString, canReturn: isMountable(String(device.dropFirst(5))), isReadOnly: m.f_flags & UInt32(MNT_RDONLY) != 0)
        }
        var waiting: [String: WaitingVolume] = [:]
        for d in adapters.flatMap(\.disks) where mounted[d.bsdName] == nil && !d.isRAIDSlice { waiting[d.bsdName] = volume(d.bsdName) }
        return DriveList.groups(adapters: adapters, mounted: mounted, waiting: waiting)
    }

    private func isMountable(_ disk: String) -> Bool {
        guard let session, let d = DADiskCreateFromBSDName(kCFAllocatorDefault, session, disk), let info = DADiskCopyDescription(d) as? [CFString: Any] else { return false }
        return info[kDADiskDescriptionVolumeMountableKey] as? Bool == true
    }

    /// What macOS already found out about a volume that isn't mounted. nil if it couldn't mount it, because it
    /// doesn't know the file system.
    func volume(_ disk: String) -> WaitingVolume? {
        guard let session, let d = DADiskCreateFromBSDName(kCFAllocatorDefault, session, disk), let info = DADiskCopyDescription(d) as? [CFString: Any],
              info[kDADiskDescriptionVolumeMountableKey] as? Bool == true, info[kDADiskDescriptionVolumePathKey] == nil,
              let kind = info[kDADiskDescriptionVolumeKindKey] as? String else { return nil }
        let uuid = info[kDADiskDescriptionVolumeUUIDKey].flatMap { CFGetTypeID($0 as CFTypeRef) == CFUUIDGetTypeID() ? CFUUIDCreateString(kCFAllocatorDefault, ($0 as! CFUUID)) as String? : nil }
        return WaitingVolume(disk: disk, kind: kind, name: info[kDADiskDescriptionVolumeNameKey] as? String,
                             isEncrypted: info[kDADiskDescriptionMediaEncryptedKey] as? Bool ?? false, uuid: uuid)
    }

    func mount(_ disk: String) async -> UInt32? {
        await ask(disk) { DADiskMount($0, nil, DADiskMountOptions(kDADiskMountOptionDefault), $1, $2) }
    }

    func unmount(_ disk: String) async -> UInt32? {
        await ask(disk) { DADiskUnmount($0, DADiskUnmountOptions(kDADiskUnmountOptionDefault), $1, $2) }
    }

    /// Disk Arbitration's callbacks for both have the same shape.
    private func ask(_ disk: String, _ what: (DADisk, @escaping DADiskMountCallback, UnsafeMutableRawPointer) -> Void) async -> UInt32? {
        guard let session, let d = DADiskCreateFromBSDName(kCFAllocatorDefault, session, disk) else { return UInt32(bitPattern: Int32(kDAReturnNotFound)) }
        final class Answer { let body: (UInt32?) -> Void; init(_ b: @escaping (UInt32?) -> Void) { body = b } }
        return await withCheckedContinuation { go in
            let answer = Unmanaged.passRetained(Answer { go.resume(returning: $0) }).toOpaque()
            what(d, { _, dissenter, answer in
                Unmanaged<Answer>.fromOpaque(answer!).takeRetainedValue().body(dissenter.map { UInt32(bitPattern: DADissenterGetStatus($0)) })
            }, answer)
        }
    }

    private static func string<T>(_ field: inout T) -> String {
        withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
    }

    func watch(_ changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.soon() }
            }
        }
        // This object lives as long as the app does.
        let me = Unmanaged.passUnretained(self).toOpaque()
        // macOS may take a while to recognize a file system, and says so here.
        if let session {
            let keys = [kDADiskDescriptionVolumeKindKey, kDADiskDescriptionVolumeMountableKey, kDADiskDescriptionVolumePathKey] as CFArray
            DARegisterDiskDescriptionChangedCallback(session, nil, keys, { _, _, me in
                let source = Unmanaged<USBDevices>.fromOpaque(me!).takeUnretainedValue()
                MainActor.assumeIsolated { source.soon() }
            }, me)
        }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let callback: IOServiceMatchingCallback = { me, iterator in
            while case let e = IOIteratorNext(iterator), e != 0 { IOObjectRelease(e) }
            let source = Unmanaged<USBDevices>.fromOpaque(me!).takeUnretainedValue()
            MainActor.assumeIsolated { source.soon() }
        }
        for kind in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            for type in ["IOUSBHostDevice", "IOMedia"] {
                var iterator: io_iterator_t = 0
                guard IOServiceAddMatchingNotification(port, kind, IOServiceMatching(type), callback, me, &iterator) == KERN_SUCCESS else { continue }
                while case let e = IOIteratorNext(iterator), e != 0 { IOObjectRelease(e) }     // arms it
                iterators.append(iterator)
            }
        }
    }

    /// A plugged-in drive arrives as a burst of events. Look once it has settled.
    private func soon() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            self?.changed?()
        }
    }
}
