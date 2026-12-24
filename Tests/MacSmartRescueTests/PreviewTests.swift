import Foundation
import Testing
@testable import MacSmartRescue

private func folder() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}
private func item(_ s: Span, _ name: String) -> RescueItem {
    RescueItem(id: 1, kind: .video, name: name, folder: [], date: nil, size: s.length, state: .complete, place: .file([s]))
}

@Test func aSmallFileIsPreviewedWhole() throws {
    let d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    let bytes = content(3, 9000), r = Rescue(Bytes([UInt8](repeating: 0, count: 512) + bytes))
    // A name from a card must not lead out of the folder.
    let url = try r.preview(item(Span(offset: 512, length: 9000), "../a/b.jpg"), in: d, sketch: true)
    #expect(url.deletingLastPathComponent().path == d.path)
    #expect(try Data(contentsOf: url) == Data(bytes))
    // Never over what is there.
    #expect(throws: SaveProblem.exists) { try r.preview(item(Span(offset: 512, length: 9000), "../a/b.jpg"), in: d, sketch: true) }
}

/// Counts what is asked for, and answers with the offset.
private final class Huge: ByteSource {
    let size: UInt64 = 1 << 40
    var asked: UInt64 = 0
    func read(_ offset: UInt64, _ length: Int) -> Reading { asked += UInt64(length); return .data([UInt8](repeating: UInt8(offset >> 20 & 0xFF), count: length)) }
}

@Test func ofABigFileOnlyItsEndsAreRead() throws {
    let d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    let s = Huge(), url = try Rescue(s, direct: true).preview(item(Span(offset: 0, length: 3 << 30), "long.mov"), in: d, sketch: true)
    #expect(s.asked == 16 << 20)
    var st = stat()
    #expect(stat(url.path, &st) == 0 && st.st_size == 3 << 30 && st.st_blocks * 512 < 64 << 20)
    let f = try FileHandle(forReadingFrom: url)
    try f.seek(toOffset: 3 << 20)
    #expect(try f.read(upToCount: 1) == Data([3]))
    try f.seek(toOffset: (3 << 30) - 1)
    #expect(try f.read(upToCount: 1) == Data([0xFF]))
}

@Test func aPreviewThatIsStoppedLeavesNothing() throws {
    let d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    #expect(throws: SaveProblem.stopped) { try Rescue(Huge()).preview(item(Span(offset: 0, length: 3 << 30), "long.mov"), in: d, sketch: false, cancelled: { true }) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: d.path).isEmpty)
}
