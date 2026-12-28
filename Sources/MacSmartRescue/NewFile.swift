// Writing a file that wasn't there before, and leaving nothing behind if it doesn't work out.

import Darwin
import Foundation

public enum SaveProblem: Error, Equatable, CustomStringConvertible, LocalizedError {
    case exists, diskFull, tooLarge, stopped
    /// For this one file, while there is some for others.
    case noRoom
    /// The device disappeared.
    case gone
    /// There is no whole picture to start from.
    case noPicture
    /// A camera card's index lists it, but its place is empty.
    case nothingThere
    /// The file system no longer says where its contents are.
    case nowhere
    case system(String)
    public var description: String {
        switch self {
        case .exists: return "a file with that name is already there"
        case .diskFull: return "the disk is full"
        case .tooLarge: return "that disk can't hold files this big"
        case .noRoom: return "there isn't enough room for it on that disk"
        case .stopped: return "stopped"
        case .gone: return "the device stopped responding"
        case .noPicture: return "it has no complete picture to start from"
        case .nothingThere: return "the card lists it, but there is nothing in its place"
        case .nowhere: return "where its contents are can't be read"
        case .system(let s): return s
        }
    }
    public var errorDescription: String? { description }
    static func current() -> SaveProblem {
        switch errno {
        case EEXIST: return .exists
        case ENOSPC, EDQUOT: return .diskFull
        case EFBIG: return .tooLarge
        default: return .system(String(cString: strerror(errno)))
        }
    }
}

final class NewFile {
    let url: URL
    private var fd: Int32
    private(set) var length: UInt64 = 0
    private var buffer: [UInt8] = []

    init(_ url: URL) throws {
        self.url = url
        fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw SaveProblem.current() }
    }
    deinit { discard() }

    func append<S: Sequence>(_ b: S) throws where S.Element == UInt8 {
        let before = buffer.count
        buffer += b
        length += UInt64(buffer.count - before)
        if buffer.count >= 1 << 20 { try flush() }
    }
    private func flush() throws {
        errno = 0
        guard writeAll(fd, buffer) else { throw SaveProblem.current() }
        buffer.removeAll(keepingCapacity: true)
    }
    /// Zeros at the end. On most disks they take up no room.
    func skip(_ n: UInt64) throws {
        try flush()
        length += n
        errno = 0
        guard length < UInt64(Int64.max) else { throw SaveProblem.tooLarge }
        guard ftruncate(fd, off_t(length)) == 0, lseek(fd, 0, SEEK_END) >= 0 else {
            // Where zeros do take up room, as on exFAT, one file can claim more than the disk has. The next one may well
            // fit, unless there is hardly any room left.
            let p = SaveProblem.current()
            _ = ftruncate(fd, off_t(length - n))
            var st = statfs()
            let free = fstatfs(fd, &st) == 0 ? UInt64(st.f_bavail) * UInt64(st.f_bsize) : 0
            throw p == .diskFull && free > 32_000_000 ? .noRoom : p
        }
    }
    func overwrite(at offset: UInt64, _ b: [UInt8]) throws {
        try flush()
        guard pwrite(fd, b, b.count, off_t(offset)) == b.count else { throw SaveProblem.current() }
    }
    func extend(to size: UInt64) throws {
        try flush()
        var st = stat()
        guard fstat(fd, &st) == 0, size < UInt64(Int64.max) else { throw SaveProblem.current() }
        if UInt64(st.st_size) < size, ftruncate(fd, off_t(size)) != 0 { throw SaveProblem.current() }
    }
    func finish(modified: Date?) throws {
        try flush()
        if let t = modified?.timeIntervalSince1970, t > 0, t < 8e9 {
            var times = [timespec(tv_sec: Int(t), tv_nsec: 0), timespec(tv_sec: Int(t), tv_nsec: 0)]
            futimens(fd, &times)
        }
        let ended = close(fd)
        fd = -1
        guard ended == 0 else { let p = SaveProblem.current(); unlink(url.path); throw p }
    }
    /// Removes it, unless it is finished.
    func discard() {
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
        unlink(url.path)
    }
}
