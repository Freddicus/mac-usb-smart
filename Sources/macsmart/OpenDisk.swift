// A whole disk, open for reading only.

import Darwin
import Foundation
import MacSmartDevices

/// macOS cuts off everybody who has a disk open when a file system that covers all of it (a stick without a
/// partition table) is mounted or unmounted. Every read fails from then on, just like one of a bad place. So
/// a failure counts only if the line to the disk still stands. If not, the same disk is opened once more.
final class OpenDisk {
    enum Answer { case data, unreadable, gone }

    private let name: String
    private var fd: Int32
    /// The same number can be another disk's later, but this one can't.
    private let id: UInt64?

    /// nil: `errno` says why.
    init?(_ name: String) {
        self.name = name
        id = diskID(name)
        fd = open("/dev/r" + name, O_RDONLY)
        if fd < 0 { return nil }
    }
    deinit { if fd >= 0 { close(fd) } }

    var blockSize: Int {
        var size: UInt32 = 0
        let DKIOCGETBLOCKSIZE: UInt = 0x4004_6418             // _IOR('d', 24, uint32_t)
        return ioctl(fd, DKIOCGETBLOCKSIZE, &size) == 0 && size > 0 ? Int(size) : 512
    }

    func read(_ offset: UInt64, _ length: Int, into buffer: UnsafeMutableRawPointer) -> Answer {
        var done = 0, reopened = 0
        while done < length {
            let n = pread(fd, buffer + done, length - done, off_t(offset) + off_t(done))
            if n > 0 { done += n; continue }
            let why = errno
            if n < 0 && why == EINTR { continue }
            var st = stat()
            if n < 0, fstat(fd, &st) != 0 {
                // Somebody mounting and unmounting it over and over doesn't keep this going for ever.
                guard reopened < 5, reopen() else { return .gone }
                reopened += 1
                continue
            }
            // A disk that was pulled out fails like a bad one, or just ends.
            return n == 0 || why == ENXIO || why == ENODEV || !diskExists(name) ? .gone : .unreadable
        }
        return .data
    }

    private func reopen() -> Bool {
        if fd >= 0 { close(fd); fd = -1 }
        // While macOS is still at it, the disk can be busy.
        for _ in 0..<20 {
            guard let id, diskID(name) == id else { return false }
            fd = open("/dev/r" + name, O_RDONLY)
            if fd >= 0 {
                // Between the look and the opening it could have become another one's.
                if diskID(name) == id { return true }
                close(fd)
                fd = -1
                return false
            }
            guard errno == EBUSY || errno == EAGAIN else { return false }
            usleep(100_000)
        }
        return false
    }
}
