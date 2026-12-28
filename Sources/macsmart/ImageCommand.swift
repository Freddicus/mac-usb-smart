// macsmart image: one file with every byte of a card or drive that still works. It is copied as in a rescue,
// but the volumes that macOS could write to are unmounted meanwhile, or old and new data would get mixed.

import Darwin
import Foundation
import MacSmartCore
import MacSmartDevices
import MacSmartRescue

func cmdImage(_ args: ArraySlice<String>) {
    var names: [String] = [], tryingAgain = false
    for a in args {
        if a == "--try-again" { tryingAgain = true } else if a.hasPrefix("-") { fail("unknown option \(a)\n\(usage)", code: 2) } else { names.append(a) }
    }
    guard names.count == 2, isDiskName(names[0]), !isDiskName(names[1]) else {
        fail("name a disk and a file for the image, like: sudo macsmart image disk4 card.img (see `macsmart list`)", code: 2)
    }
    let url = URL(fileURLWithPath: names[1])
    var isFolder: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue { fail("\(names[1]) is a folder. Name a file in it, like \(names[1])/card.img", code: 2) }
    if FileManager.default.fileExists(atPath: url.path), !FileManager.default.fileExists(atPath: DeviceCopy.mapURL(for: url).path) {
        fail("\(url.path) exists already. Choose another name", code: 2)
    }

    let (s, device, disk) = serveDevice(names[0], writingTo: [names[1]], isImage: true)
    dropRoot()
    guard device.raidSets.isEmpty, !device.disks.contains(where: \.isRAIDSlice) else { s.close(); fail("\(disk.bsdName) is part of an AppleRAID set. An image of one of its drives can't be used by itself", code: 2) }
    installSignalHandlers()
    // A failing device can keep a read waiting for minutes. Hanging up ends that, and what was copied is kept.
    cancellation.track { DispatchQueue.global().asyncAfter(deadline: .now() + 3) { s.close() } }

    guard let vm = VolumeManager() else { s.close(); fail("could not start a Disk Arbitration session") }
    volumeManager = vm
    // Also those of disks that macOS made from its partitions, as with APFS.
    let mounted = vm.mountedVolumes(Array(mountedBSDNames()).filter { device.has(volume: $0, on: disk) }.sorted())
    let open = mounted.filter { canBeWritten($0.mountPoint) }
    if mounted.contains(where: { $0.mountPoint == "/" }) { s.close(); fail("this Mac runs from \(disk.bsdName)", code: 2) }
    if let old = try? DeviceCopy.open(url), old.map.done.total > 0, FileManager.default.fileExists(atPath: DeviceCopy.mapURL(for: url).path),
       !open.isEmpty || old.map.comesBack || old.map.isMixed {
        s.close()
        fail("""
        \(url.lastPathComponent) isn't finished, and macOS had \(disk.bsdName) mounted since. It may have written to it, so the two parts may not fit together. \
        Start a new image with another name. To look for files in the unfinished one: macsmart rescue \(shellQuoted(url.path))
        """, code: 2)
    }
    for v in open {
        exitIfCancelled()
        status("Unmounting \(v.name) (\(v.mountPoint)), so that nothing changes meanwhile...")
        switch vm.unmount(v, cancelled: { cancellation.cancelled }) {
        case .unmounted: unmountedVolumes.append(v)
        case .refused(let e):
            s.close()
            fail("could not unmount \(v.name): \(e). Close anything using it and try again. No image was made.")
        case .unfinished(let why):
            unmountedVolumes.append(v)
            s.close()
            exitIfCancelled()
            fail("could not unmount \(v.name): \(why). No image was made.")
        }
    }
    exitIfCancelled()

    let label = "\(device.name) (\(disk.bsdName), \(Fmt.bytes(disk.sizeBytes)))"
    let copy = copyDevice(s, CopyMap.Device(name: device.name, kind: device.kind.rawValue, key: device.mediumSerial), label, to: url, tryingAgain: tryingAgain,
                          image: .init(comesBack: !open.isEmpty))
    s.close()
    // Something else may have mounted it meanwhile.
    if !vm.mountedVolumes(Array(mountedBSDNames()).filter { device.has(volume: $0, on: disk) }).allSatisfy({ !canBeWritten($0.mountPoint) }) { copy.markMixed() }
    let map = copy.map, whole = copy.finishAsImage()
    copy.close()
    restoreVolumes()
    if whole {
        status("The image is ready: \(url.path)")
        exit(0)
    }
    let notes = DeviceCopy.mapURL(for: url).lastPathComponent
    if map.isMixed {
        status("Don't rely on this image: macOS mounted \(disk.bsdName) before it was finished, and may have written to it.")
        exit(5)
    }
    status("The image isn't complete: \(Fmt.bytes(map.size - min(map.size, map.done.total))) are missing, and are zeros in it. \(notes) beside it says where.")
    exit(map.isComplete ? 4 : 5)
}

private func canBeWritten(_ mountPoint: String) -> Bool {
    var st = statfs()
    return statfs(mountPoint, &st) != 0 || st.f_flags & UInt32(MNT_RDONLY) == 0
}
