import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import MacSmartRescue

/// Made by macOS from noise, so that it's a few dozen KB.
func photo(_ seed: Int, type: String = "public.jpeg", progressive: Bool = false, width: Int = 320, height: Int = 240) -> [UInt8] {
    var x = UInt64(seed)
    let pixels = (0..<width * height * 4).map { _ in x = x &* 6364136223846793005 &+ 1442695040888963407; return UInt8(x >> 58) }
    let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let out = NSMutableData()
    let d = CGImageDestinationCreateWithData(out, type as CFString, 1, nil)!
    var properties: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2016:08:20 14:03:12"]]
    if progressive { properties[kCGImagePropertyJFIFDictionary] = [kCGImagePropertyJFIFIsProgressive: true] }
    CGImageDestinationAddImage(d, image, properties as CFDictionary)
    CGImageDestinationFinalize(d)
    return Array(out as Data)
}

/// The smallest JPEG there is, with restart markers: every block is the two bits 00.
func plainJPEG(units: Int, restart: Int) -> [UInt8] {
    func table(_ kind: UInt8) -> [UInt8] { [0xFF, 0xC4, 0, 20, kind, 1] + [UInt8](repeating: 0, count: 15) + [0] }
    var b: [UInt8] = [0xFF, 0xD8, 0xFF, 0xC0, 0, 11, 8, 0, 8] + [UInt8((units * 8) >> 8), UInt8(units * 8 & 255), 1, 1, 0x11, 0]
    b += table(0) + table(0x10) + [0xFF, 0xDD, 0, 4, 0, UInt8(restart), 0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0]
    var left = units, marker: UInt8 = 0
    while left > 0 {
        let n = restart > 0 ? min(left, restart) : left
        var bits = [Bool](repeating: false, count: n * 2)
        while bits.count % 8 != 0 { bits.append(true) }
        for i in stride(from: 0, to: bits.count, by: 8) { b.append(bits[i..<i + 8].reduce(0) { $0 << 1 | ($1 ? 1 : 0) }) }
        left -= n
        if left > 0 { b += [0xFF, 0xD0 + marker]; marker = (marker + 1) & 7 }
    }
    return b + [0xFF, 0xD9]
}

private func check(_ b: [UInt8], _ t: FileType, length: Int? = nil) -> FileCheck.Result { FileCheck.check(Bytes(b), t, length: length.map(UInt64.init)) }

@Test func jpegWhole() {
    let p = photo(1)
    #expect(p.count > 20_000)
    #expect(JPEGCheck.check(p) == .whole(end: p.count, checked: true))
    // What comes after it doesn't matter.
    let r = check(p + content(1, 9000), .jpeg)
    #expect(r.verdict == .whole && r.length == UInt64(p.count))
    #expect(r.date == Calendar(identifier: .gregorian).date(from: DateComponents(year: 2016, month: 8, day: 20, hour: 14, minute: 3, second: 12)))
    #expect(check(photo(1, progressive: true), .jpeg).verdict == .outline)
}

@Test func jpegWithRestarts() {
    for (units, restart) in [(30, 4), (32, 4), (31, 1), (17, 0), (90, 10)] {
        let p = plainJPEG(units: units, restart: restart)
        #expect(JPEGCheck.check(p) == .whole(end: p.count, checked: true), "\(units) \(restart) \(JPEGCheck.check(p)) \(p.count)")
        #expect(JPEGCheck.check(Array(p.dropLast(3))) == .unfinished, "\(units) \(restart) \(JPEGCheck.check(Array(p.dropLast(3))))")
    }
    // One marker is missing.
    let p = plainJPEG(units: 32, restart: 4), i = p.firstIndex(of: [0xFF, 0xD2])!
    var q = p
    q.removeSubrange((i - 1)..<(i + 2))
    #expect(!{ if case .whole = JPEGCheck.check(q) { return true }; return false }())
}

@Test func jpegCutShort() {
    let p = photo(1)
    #expect(JPEGCheck.check(Array(p[0..<p.count / 2])) == .unfinished)
    #expect(check(Array(p[0..<p.count / 2]), .jpeg).verdict == .broken)
    // The rest is zeros, as where a copy has a hole.
    #expect(check(Array(p[0..<p.count / 2]) + [UInt8](repeating: 0, count: p.count), .jpeg).verdict == .broken)
}

@Test func jpegWithForeignMiddleIsDamaged() {
    // Pieces of 4,096 bytes of one photo in the other's place, as when a file was stored in pieces.
    let a = photo(1), b = photo(2)
    var broken = 0, tries = 0
    for at in stride(from: 4096, to: min(a.count, b.count) - 8192, by: 4096) {
        var c = a
        c.replaceSubrange(at..<at + 4096, with: b[at..<at + 4096])
        tries += 1
        if check(c, .jpeg).verdict == .broken { broken += 1 }
    }
    #expect(tries > 4 && broken == tries, "\(broken) of \(tries)")
    // The first half of one and the second of the other.
    #expect(check(Array(a[0..<8192]) + b[8192...], .jpeg).verdict == .broken)
}

@Test func pngAndGIF() {
    let p = photo(3, type: "public.png", width: 64, height: 48), g = photo(3, type: "com.compuserve.gif", width: 64, height: 48)
    #expect(check(p + [1, 2, 3], .png) == .init(verdict: .whole, length: UInt64(p.count), date: nil))
    var q = p
    q[p.count / 2] ^= 1
    #expect(check(q, .png).verdict == .broken)
    #expect(check(Array(p.dropLast(20)), .png).verdict == .broken)
    #expect(check(g + [1, 2, 3], .gif) == .init(verdict: .outline, length: UInt64(g.count), date: nil))
    #expect(check(Array(g.dropLast(200)), .gif).verdict == .broken)
}

@Test func tiffReachesToItsLastStrip() {
    let t = photo(4, type: "public.tiff", width: 64, height: 48)
    let r = check(t, .tiff)
    #expect(r.verdict == .outline && r.length <= UInt64(t.count) && r.length > UInt64(t.count * 9 / 10))
    #expect(check(Array(t[0..<t.count / 2]), .tiff).verdict == .broken)
}

@Test func filmsAreFollowedFrameByFrame() throws {
    // Written by our own writer, from frames of the right shape.
    func unit(_ first: UInt8, _ n: Int) -> [UInt8] { [0, 0, UInt8(n >> 8), UInt8(n & 255), first] + content(n, n - 1) }
    var m = MadeCamera()
    let t0: UInt64 = 1_800_000_000_000
    m.entry(0, kind: 1, start: t0, end: t0 + 1000)
    let chunks: [[UInt8]] = (0..<12).map { i in
        let start: [UInt8] = i == 0 ? unit(0x67, 12) + unit(0x68, 5) : []
        return MadeCamera.chunk("h264", time: t0 + UInt64(i) * 66, start + unit(i == 0 ? 0x65 : 0x41, 400))
    }
    m.fill(0, chunks)
    let card = try #require(m.card), url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
    try MP4.write(try #require(card.clips(in: card.recordings[0]).first), from: card, to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let f = Array(try Data(contentsOf: url))
    let r = check(f, .mp4)
    #expect(r.verdict == .whole && r.length == UInt64(f.count) && r.date == Date(timeIntervalSince1970: 1_800_000_000))
    #expect(check(f + content(1, 500), .mp4).length == UInt64(f.count))
    var g = f
    g.replaceSubrange(1500..<2200, with: content(9, 700))
    #expect(check(g, .mp4).verdict == .broken)
    #expect(check(Array(f.dropLast(100)), .mp4).verdict == .broken)
}

private func riffChunk(_ n: String, _ b: [UInt8]) -> [UInt8] { Array(n.utf8) + little(b.count, 4) + b + (b.count % 2 == 1 ? [0] : []) }

@Test func aviAndWAV() {
    let frames = (0..<8).flatMap { riffChunk($0 % 2 == 0 ? "00dc" : "01wb", content($0, 300 + $0)) }
    let body = Array("AVI ".utf8) + riffChunk("LIST", Array("hdrl".utf8) + riffChunk("avih", content(1, 56))) + riffChunk("LIST", Array("movi".utf8) + frames) + riffChunk("idx1", content(1, 64))
    let avi = Array("RIFF".utf8) + little(body.count, 4) + body
    #expect(check(avi + [9, 9, 9], .avi) == .init(verdict: .whole, length: UInt64(avi.count), date: nil))
    var c = avi
    c.replaceSubrange(800..<1500, with: content(5, 700))
    #expect(check(c, .avi).verdict == .broken)
    #expect(check(Array(avi.dropLast(80)), .avi).verdict == .broken)
    let sound = Array("WAVE".utf8) + riffChunk("fmt ", content(1, 16)) + riffChunk("data", content(2, 1000))
    #expect(check(Array("RIFF".utf8) + little(sound.count, 4) + sound, .wav).verdict == .outline)
}

@Test func pdfEndsWhereItsTableSays() {
    let head = Array("%PDF-1.4\n1 0 obj\n<<>>\nendobj\n".utf8)
    let table = Array("xref\n0 1\ntrailer\n<<>>\nstartxref\n\(head.count)\n%%EOF".utf8), p = head + table
    #expect(check(p + content(1, 500), .pdf) == .init(verdict: .outline, length: UInt64(p.count), date: nil))
    #expect(check(Array(p.dropLast(4)), .pdf, length: p.count - 4).verdict == .broken)
    #expect(check(head + [UInt8](repeating: 7, count: 512) + table, .pdf, length: p.count + 512).verdict == .broken)
}

@Test func zipContentsAreCompared() throws {
    // By macOS's own zip.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data(content(1, 50_000)).write(to: dir.appendingPathComponent("a.bin"))
    try Data(content(2, 100)).write(to: dir.appendingPathComponent("b.txt"))
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    p.arguments = ["-q", "x.zip", "a.bin", "b.txt"]
    p.currentDirectoryURL = dir
    try p.run()
    p.waitUntilExit()
    let z = Array(try Data(contentsOf: dir.appendingPathComponent("x.zip")))
    #expect(check(z, .zip, length: z.count) == .init(verdict: .whole, length: UInt64(z.count), date: nil))
    #expect(check(z + content(1, 300), .zip) == .init(verdict: .whole, length: UInt64(z.count), date: nil))
    var c = z
    c[z.count / 3] ^= 0x10
    #expect(check(c, .zip, length: z.count).verdict == .broken)
    #expect(check(Array(z.dropLast(30)), .zip, length: z.count - 30).verdict == .broken)
}

@Test func mp3Frames() {
    // 128 kbit/s at 44.1 kHz: 417 bytes a frame.
    let frame = [0xFF, 0xFB, 0x90, 0x00] + content(1, 413), tag = Array("ID3".utf8) + [3, 0, 0, 0, 0, 0, 10] + [UInt8](repeating: 0, count: 10)
    let song = tag + (0..<40).flatMap { _ in frame }
    #expect(check(song, .mp3) == .init(verdict: .whole, length: UInt64(song.count), date: nil))
    #expect(check(song + content(3, 2000), .mp3).length == UInt64(song.count))
    #expect(check(song + content(3, 2000) + song, .mp3, length: song.count * 2 + 2000).verdict != .whole)
}

@Test func theStartTellsTheKind() {
    #expect(FileType(start: photo(1)) == .jpeg && FileType(start: photo(1, type: "public.png")) == .png)
    #expect(FileType(start: [UInt8](repeating: 0, count: 64)) == nil && FileType(start: content(5, 64)) == nil)
    #expect(FileType(start: [0xFF, 0xD8, 0xFF]) == nil)
    #expect(FileType(name: "IMG_1.JPG") == .jpeg && FileType(name: "a.b.docx") == .zip && FileType(name: "jpg") == nil)
    #expect(FileType.kind(ofName: "x.CR2") == .photo && FileType.kind(ofName: "x.m4a") == .other && FileType.kind(ofName: "x.mts") == .video && FileType.kind(ofName: "") == .other)
}

@Test func checksSurviveAnything() {
    var seed: UInt64 = 7
    func random() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }
    let samples: [(FileType, [UInt8])] = [(.jpeg, photo(1, width: 64, height: 48)), (.jpeg, photo(1, progressive: true, width: 64, height: 48)), (.jpeg, plainJPEG(units: 90, restart: 10)),
                                          (.png, photo(1, type: "public.png", width: 16, height: 16)), (.gif, photo(1, type: "com.compuserve.gif", width: 16, height: 16)),
                                          (.tiff, photo(1, type: "public.tiff", width: 16, height: 16)), (.heic, photo(1, type: "public.heic", width: 64, height: 64))]
    for (type, b) in samples where !b.isEmpty {
        for _ in 0..<150 {
            var c = b
            for _ in 0..<(1 + random() % 6) { c[random() % (random() % 2 == 0 ? c.count : min(c.count, 200))] = UInt8(random() & 255) }
            if random() % 3 == 0 { c = Array(c[0..<random() % c.count]) }
            let r = check(c, type)
            #expect(r.length <= UInt64(c.count))
        }
        // The wrong kind, too.
        for t in FileType.allCases { _ = check(b, t); _ = check(b, t, length: b.count) }
    }
    for t in FileType.allCases { for n in [0, 1, 7, 40, 5000] { _ = check(content(3, n), t); _ = check([UInt8](repeating: 0xFF, count: n), t, length: n) } }
}
