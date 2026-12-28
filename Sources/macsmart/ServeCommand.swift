// macsmart serve: hand out a disk's bytes to a process without root, over standard input and output. The
// app's helper and `rescue` use it; it isn't meant for people. It opens the raw disk read-only, like
// `check`, and can be asked for nothing but bytes. It interprets none of them.

import Darwin
import Foundation
import MacSmartCore
import MacSmartDevices
import MacSmartRescue

func cmdServe(_ args: ArraySlice<String>) {
    guard args.count == 1, let name = args.first, isDiskName(name) else { fail("serve needs a disk, like disk4", code: 2) }
    var kind = stat()
    guard fstat(STDIN_FILENO, &kind) == 0, kind.st_mode & S_IFMT == S_IFSOCK else {
        fail("serve is for macsmart's own use. To get files off a disk: macsmart rescue \(name)", code: 2)
    }
    let (raw, disk) = openForRescue(name)
    signal(SIGPIPE, SIG_IGN)
    // Ctrl-C is for the process at the other end. This one ends when that closes the line; if it went first,
    // that would look like a device that disappeared.
    signal(SIGINT, SIG_IGN)
    signal(SIGHUP, SIG_IGN)
    serve(size: disk.sizeBytes, blockSize: raw.blockSize, input: STDIN_FILENO, output: STDOUT_FILENO) { offset, length in
        var out = [UInt8](repeating: 0, count: length)
        switch out.withUnsafeMutableBytes({ length == 0 ? .data : raw.read(offset, length, into: $0.baseAddress!) }) {
        case .data: return .data(out)
        case .unreadable: return .unreadable
        case .gone: return .gone
        }
    }
    exit(0)
}

/// Only whole disks that `check` would take, and no part of an AppleRAID set: that never mounts by itself,
/// and its files are spread over the set.
func openForRescue(_ name: String) -> (OpenDisk, DiskInfo) {
    let (device, disk) = findDisk(name, location: nil)
    guard device.raidSets.isEmpty, !device.disks.contains(where: \.isRAIDSlice) else {
        fail("\(disk.bsdName) is part of an AppleRAID set, so it holds no files of its own. Connect all of the set's drives instead.", code: 2)
    }
    guard disk.sizeBytes > 0 else { fail("macOS doesn't know how big \(disk.bsdName) is, so it can't be read") }
    guard let raw = OpenDisk(disk.bsdName) else {
        switch errno {
        case EPERM: denied()
        case EACCES: fail("needs root to read the whole disk: run with sudo")
        case ENXIO, ENOENT: fail("\(disk.bsdName) is gone. Unplug it, plug it back in, and try again.")
        default: fail("could not open \(disk.bsdName): \(String(cString: strerror(errno)))")
        }
    }
    return (raw, disk)
}
