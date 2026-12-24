// How a device's bytes get from the root process to the one that makes sense of them. The root side can
// be asked for one thing only: whole sectors from inside the device. Everything else, from file systems to
// photos, is looked at by a process without special rights.
//
//   greeting   "MSRV", size of the device (8 bytes), size of a sector (4)
//   request    offset (8), length (4)
//   answer     status (1), length (4), data
//
// Numbers are big-endian. The conversation ends when either side closes the socket.

import Darwin
import Foundation

enum Wire {
    static let greeting = Array("MSRV".utf8)
    static let most = 1 << 20
    static let data: UInt8 = 0, unreadable: UInt8 = 1, gone: UInt8 = 2, refused: UInt8 = 3

    static func number(_ v: UInt64, bytes: Int) -> [UInt8] {
        (0..<bytes).reversed().map { UInt8(truncatingIfNeeded: v >> UInt64(8 * $0)) }
    }
    static func number(_ b: ArraySlice<UInt8>) -> UInt64 { b.reduce(0) { $0 << 8 | UInt64($1) } }
}

/// Exactly `count` bytes, or nil if the other side closed or something broke.
func readAll(_ fd: Int32, _ count: Int) -> [UInt8]? {
    var out = [UInt8](repeating: 0, count: count)
    var done = 0
    while done < count {
        let n = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, count - done) }
        if n > 0 { done += n } else if n == 0 || errno != EINTR { return nil }
    }
    return out
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var done = 0
    while done < bytes.count {
        let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + done, bytes.count - done) }
        if n > 0 { done += n } else if n == 0 || errno != EINTR { return false }
    }
    return true
}

/// The root side. Returns when the other side has closed. `read` is only ever called for whole sectors that
/// lie inside the device, at most 1 MiB at a time.
public func serve(size: UInt64, blockSize: Int, input: Int32, output: Int32, read: (_ offset: UInt64, _ length: Int) -> Reading) {
    let block = UInt64(blockSize)
    guard writeAll(output, Wire.greeting + Wire.number(size, bytes: 8) + Wire.number(block, bytes: 4)) else { return }
    while let request = readAll(input, 12) {
        let offset = Wire.number(request[0..<8]), length = Wire.number(request[8..<12])
        let (end, overflow) = offset.addingReportingOverflow(length)
        var answer = [Wire.refused] + Wire.number(0, bytes: 4)
        if !overflow, end <= size, length > 0, length <= Wire.most, offset % block == 0, length % block == 0 {
            switch read(offset, Int(length)) {
            case .data(let d) where d.count == Int(length): answer = [Wire.data] + Wire.number(length, bytes: 4) + d
            case .unreadable: answer[0] = Wire.unreadable
            case .gone, .data: answer[0] = Wire.gone
            }
        }
        guard writeAll(output, answer) else { return }
    }
}

/// The other side: a device that is read by a root process at the far end of a socket.
public final class ServedSource: ByteSource, @unchecked Sendable {
    public let size: UInt64
    private let block: UInt64
    /// One question at a time.
    private let lock = NSLock()
    /// For `fd` alone, which only `close` changes, holding both.
    private let stateLock = NSLock()
    private var fd: Int32

    /// Waits for the greeting. nil, with the socket closed, if none comes: the root process says why
    /// elsewhere, on its standard error.
    public init?(fileDescriptor: Int32) {
        var on: Int32 = 1
        setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard let hello = readAll(fileDescriptor, 16), Array(hello[0..<4]) == Wire.greeting,
              case let block = Wire.number(hello[12..<16]), block > 0, block <= 1 << 16, block & (block - 1) == 0 else {
            Darwin.close(fileDescriptor)
            return nil
        }
        fd = fileDescriptor
        size = Wire.number(hello[4..<12])
        self.block = block
    }

    deinit { close() }

    /// Ends the root process too. A read that is still waiting for a hung device returns at once.
    public func close() {
        stateLock.withLock { if fd >= 0 { shutdown(fd, SHUT_RDWR) } }
        lock.withLock {
            stateLock.withLock {
                if fd >= 0 { Darwin.close(fd) }
                fd = -1
            }
        }
    }

    public func read(_ offset: UInt64, _ length: Int) -> Reading {
        guard length > 0 else { return .data([]) }
        let (end, overflow) = offset.addingReportingOverflow(UInt64(length))
        guard !overflow, end <= size else { return .unreadable }
        let first = offset / block * block
        // A device whose size isn't a whole number of sectors has no last sector to ask for.
        let last = min((end + block - 1) / block * block, size / block * block)
        guard last >= end else { return .unreadable }
        var out = [UInt8]()
        out.reserveCapacity(Int(last - first))
        var at = first
        while at < last {
            let part = min(UInt64(Wire.most), last - at)
            switch sectors(at, Int(part)) {
            case .data(let d): out += d
            case let other: return other
            }
            at += part
        }
        let skip = Int(offset - first)
        return .data(skip == 0 && out.count == length ? out : Array(out[skip..<skip + length]))
    }

    private func sectors(_ offset: UInt64, _ length: Int) -> Reading {
        lock.withLock {
            guard fd >= 0, writeAll(fd, Wire.number(offset, bytes: 8) + Wire.number(UInt64(length), bytes: 4)),
                  let head = readAll(fd, 5) else { return .gone }
            switch head[0] {
            case Wire.data:
                guard Wire.number(head[1..<5]) == UInt64(length), let d = readAll(fd, length) else { return .gone }
                return .data(d)
            case Wire.gone: return .gone
            default: return .unreadable
            }
        }
    }
}
