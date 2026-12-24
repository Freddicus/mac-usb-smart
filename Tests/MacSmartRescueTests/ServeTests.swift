import Darwin
import Foundation
import Testing
@testable import MacSmartRescue

// The root side only hands out bytes. These tests run both ends over a real socket.

/// A pretend device. Counts its reads, and can fail in the ways that real ones do.
final class PretendDevice: ByteSource, @unchecked Sendable {
    var bytes: [UInt8]
    var bad: [Range<UInt64>] = []
    /// Reads that touch these make it disappear, until `replug`.
    var fatal: [Range<UInt64>] = []
    private(set) var isGone = false
    private(set) var reads: [(offset: UInt64, length: Int)] = []
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    /// Every sector is different, and none is empty.
    convenience init(size: Int) {
        var b = [UInt8](repeating: 0xA5, count: size)
        for s in stride(from: 0, to: size - 7, by: 512) { for i in 0..<8 { b[s + i] = UInt8(truncatingIfNeeded: (s / 512) >> (i * 8)) } }
        self.init(b)
    }
    var size: UInt64 { UInt64(bytes.count) }
    func replug() { isGone = false }
    func forgetReads() { reads = [] }
    func read(_ offset: UInt64, _ length: Int) -> Reading {
        if isGone { return .gone }
        reads.append((offset, length))
        let span = offset..<(offset + UInt64(length))
        if fatal.contains(where: { $0.overlaps(span) }) { isGone = true; return .gone }
        if bad.contains(where: { $0.overlaps(span) }) { return .unreadable }
        guard span.upperBound <= size else { return .gone }
        return .data(Array(bytes[Int(offset)..<Int(offset) + length]))
    }
}

/// Runs `serve` on a thread, and gives back the client's end.
private func pair(_ device: PretendDevice, block: Int = 512) throws -> (client: Int32, ended: DispatchSemaphore) {
    var ends: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
    let server = ends[1], ended = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        serve(size: device.size, blockSize: block, input: server, output: server) { device.read($0, $1) }
        close(server)
        ended.signal()
    }
    return (ends[0], ended)
}

@Test func roundTrip() throws {
    let device = PretendDevice(size: 3 << 20)
    let (fd, ended) = try pair(device)
    let source = try #require(ServedSource(fileDescriptor: fd))
    #expect(source.size == 3 << 20)
    #expect(source.read(1024, 512) == .data(Array(device.bytes[1024..<1536])))
    // Any offset and length will do for the caller: whole sectors are asked for, and the rest is cut off.
    #expect(source.read(1000, 100) == .data(Array(device.bytes[1000..<1100])))
    #expect(device.reads.last?.offset == 512 && device.reads.last?.length == 1024)
    #expect(source.read(0, 3 << 20) == .data(device.bytes))
    #expect(device.reads.allSatisfy { $0.length <= 1 << 20 })
    source.close()
    #expect(ended.wait(timeout: .now() + 5) == .success)
}

@Test func whatFailsIsPassedOn() throws {
    let device = PretendDevice(size: 1 << 20)
    device.bad = [4096..<4097]
    device.fatal = [65536..<65537]
    let (fd, _) = try pair(device)
    let source = try #require(ServedSource(fileDescriptor: fd))
    #expect(source.read(4096, 512) == .unreadable)
    #expect(source.read(0, 512) == .data(Array(device.bytes[0..<512])))
    #expect(source.read(65536, 512) == .gone)
    source.close()
}

private func ask(_ fd: Int32, offset: UInt64, length: UInt32) -> UInt8? {
    var request = [UInt8]()
    for i in (0..<8).reversed() { request.append(UInt8(truncatingIfNeeded: offset >> (8 * UInt64(i)))) }
    for i in (0..<4).reversed() { request.append(UInt8(truncatingIfNeeded: length >> (8 * UInt32(i)))) }
    guard writeAll(fd, request), let head = readAll(fd, 5) else { return nil }
    let n = head[1...].reduce(0) { $0 << 8 | Int($1) }
    if n > 0 { _ = readAll(fd, n) }
    return head[0]
}

@Test func refusesWhatIsNotAWholeSectorInsideTheDevice() throws {
    let device = PretendDevice(size: 2 << 20)
    let (fd, _) = try pair(device)
    _ = readAll(fd, 16)                                               // the greeting
    #expect(ask(fd, offset: 0, length: 512) == 0)
    let before = device.reads.count
    #expect(ask(fd, offset: 2 << 20, length: 512) == 3)               // past the end
    #expect(ask(fd, offset: (2 << 20) - 512, length: 1024) == 3)      // across the end
    #expect(ask(fd, offset: .max - 511, length: 1024) == 3)           // overflows
    #expect(ask(fd, offset: 100, length: 512) == 3)                   // not on a sector
    #expect(ask(fd, offset: 0, length: 100) == 3)
    #expect(ask(fd, offset: 0, length: 0) == 3)
    #expect(ask(fd, offset: 0, length: (1 << 20) + 512) == 3)         // too much at once
    #expect(device.reads.count == before)
    #expect(ask(fd, offset: 512, length: 512) == 0)                   // and it still works
    close(fd)
}

@Test func aServerThatDiesIsADeviceThatIsGone() throws {
    var ends: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
    // A greeting for 1 MiB in sectors of 512, then half an answer.
    _ = writeAll(ends[1], Array("MSRV".utf8) + [0, 0, 0, 0, 0, 0x10, 0, 0] + [0, 0, 2, 0])
    let source = try #require(ServedSource(fileDescriptor: ends[0]))
    _ = writeAll(ends[1], [0, 0, 0, 2, 0, 1, 2, 3])
    close(ends[1])
    #expect(source.read(0, 512) == .gone)
    #expect(source.read(0, 512) == .gone)
}

@Test func nothingButTheGreetingCounts() throws {
    for greeting in [[], Array("MSRV".utf8), Array("HTTP".utf8) + [UInt8](repeating: 0, count: 12),
                     Array("MSRV".utf8) + [0, 0, 0, 0, 0, 0x10, 0, 0] + [0, 0, 0, 0]] {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        _ = writeAll(ends[1], greeting)
        close(ends[1])
        #expect(ServedSource(fileDescriptor: ends[0]) == nil)
    }
}
