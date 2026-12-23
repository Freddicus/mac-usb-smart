// Which adapters are connected, and when that changes. Needs no root and touches no drive.

import AppCore
import AppKit
import IOKit
import MacSmartDevices

@MainActor protocol DeviceSource: AnyObject {
    func groups() -> [DriveGroup]
    /// Calls back soon after an adapter or volume comes or goes.
    func watch(_ changed: @escaping @MainActor () -> Void)
}

@MainActor final class USBDevices: DeviceSource {
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var changed: (@MainActor () -> Void)?
    private var pending: Task<Void, Never>?

    func groups() -> [DriveGroup] {
        let adapters = massStorageAdapters()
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
                                                                 uuid: known?.volumeUUIDString)
        }
        return DriveList.groups(adapters: adapters, mounted: mounted)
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
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        // This object lives as long as the app does.
        let me = Unmanaged.passUnretained(self).toOpaque()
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
