import Foundation
import Testing
@testable import MacSmartRescue

// Images that people bring along. Only raw ones can be searched; the others must not pass for empty ones.

private func file(_ name: String, _ bytes: [UInt8]) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-image-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try Data(bytes).write(to: url)
    return url
}
private func problem(_ url: URL) -> DeviceCopy.Problem? {
    do { try DeviceCopy.open(url).close(); return nil } catch { return error as? DeviceCopy.Problem }
}
private func padded(_ head: [UInt8], _ size: Int = 8192) -> [UInt8] { head + [UInt8](repeating: 0, count: size - head.count) }

@Test func compressedDiskImagesAreRecognizedByTheirEnd() throws {
    var b = padded([0x78, 0x01, 0xED, 0xD0])
    b.replaceSubrange(b.count - 512..<b.count - 508, with: Array("koly".utf8))
    let url = try file("card copy.dmg", b), p = try #require(problem(url))
    #expect(p.description.contains("disk image that macOS packed"))
    let dir = url.deletingLastPathComponent().path
    #expect(p.command == "hdiutil convert '\(dir)/card copy.dmg' -format UDTO -o '\(dir)/card copy raw'")
    #expect(p.description.contains("card copy raw.cdr"))
}

@Test func otherKindsAreRecognizedByTheirStart() throws {
    let kinds: [(name: String, head: [UInt8], says: String, tool: String?)] = [
        ("a.dmg", Array("encrcdsa".utf8), "encrypted", "hdiutil convert "),
        ("a.sparseimage", Array("sprs".utf8), "macOS packed", "hdiutil convert "),
        ("a.E01", Array("EVF".utf8) + [9, 13, 10, 255, 0], "forensic", "ewfexport -f raw -t "),
        ("a.L01", Array("LVF".utf8) + [9, 13, 10, 255, 0], "forensic", nil),
        ("a.Ex01", Array("EVF2".utf8) + [13, 10, 129, 0], "forensic", nil),
        ("a.img.gz", [0x1F, 0x8B, 8, 0], "compressed", "gunzip -k "),
        ("a.img.xz", [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0], "compressed", nil),
        ("a.zip", [0x50, 0x4B, 3, 4], "compressed", nil),
        ("a.asif", Array("shdw".utf8), "macOS packed", "diskutil image create from --format RAW "),
        ("a.bz2", Array("BZh9".utf8) + [0x31, 0x41, 0x59, 0x26, 0x53, 0x59], "compressed", "bunzip2 -k "),
        ("a.zst", [0x28, 0xB5, 0x2F, 0xFD], "compressed", nil),
        ("a.lz4", [0x04, 0x22, 0x4D, 0x18], "compressed", nil),
        ("a.rar", Array("Rar!".utf8) + [0x1A, 0x07], "compressed", nil),
        ("a.vmdk", Array("KDMV".utf8), "virtual machine", "qemu-img convert -O raw "),
        ("b.vmdk", Array("# Disk DescriptorFile".utf8), "virtual machine", "qemu-img convert -O raw "),
        ("a.qcow2", Array("QFI".utf8) + [0xFB], "virtual machine", "qemu-img convert -O raw "),
        ("a.vhdx", Array("vhdxfile".utf8), "virtual machine", "qemu-img convert -O raw "),
        ("a.vhd", Array("conectix".utf8), "virtual machine", "qemu-img convert -O raw "),
        ("a.vdi", [UInt8](repeating: 0, count: 64) + [0x7F, 0x10, 0xDA, 0xBE], "virtual machine", "qemu-img convert -O raw "),
        ("a.7z", [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], "compressed", nil),
    ]
    for k in kinds {
        let p = try #require(problem(try file(k.name, padded(k.head))), "\(k.name)")
        #expect(p.description.contains(k.says), "\(k.name): \(p.description)")
        #expect(p.command == nil ? k.tool == nil : p.command!.hasPrefix(k.tool ?? "nothing"), "\(k.name)")
    }
}

@Test func aFolderOfAnImageIsRecognizedToo() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-\(UUID().uuidString).sparsebundle")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let p = try #require(problem(dir))
    #expect(p.command?.hasPrefix("hdiutil convert ") == true)
}

@Test func rawImagesOpenWhateverTheyAreCalled() throws {
    #expect(problem(try file("raw.dmg", padded([0xEB, 0x3C, 0x90]))) == nil)
    #expect(problem(try file("no-ending", padded([]))) == nil)
    #expect(problem(try file("tiny.img", [1, 2, 3])) == nil)
}

@Test func ourOwnCopyIsNeverMistakenForAnother() throws {
    // A stick can start with anything. A map beside the copy says that it is raw.
    let url = try file("copy.img", [])
    try FileManager.default.removeItem(at: url)
    let d = PretendDevice(padded([0x50, 0x4B, 3, 4], 1 << 20))
    let copy = try DeviceCopy.create(at: url, device: .init(name: "S", kind: "flash drive", key: nil), size: d.size)
    #expect(copy.fill(from: d) == .finished)
    copy.close()
    #expect(problem(url) == nil)
}

@Test func aQuoteInTheNameCantEndTheCommand() throws {
    let p = try #require(problem(try file("it's.gz", padded([0x1F, 0x8B, 8, 0]))))
    #expect(p.command?.hasSuffix("/it'\\''s.gz'") == true)
}

@Test func anEmptyFileSaysSo() throws {
    #expect(problem(try file("empty.img", []))?.description == "empty.img is empty")
}

@Test func whatIsSavedMayLookLikeAPackedImage() throws {
    // Straight from the card, a file is looked at only after it was saved.
    let zip = padded([0x50, 0x4B, 3, 4], 1500), packed = padded([0x1F, 0x8B, 8, 0], 700)
    var v = MadeFAT(bits: 16)
    v.store(zip, in: Array(100..<103))
    v.store(packed, in: Array(110..<112))
    v.put(v.root, MadeFAT.entry("REPORT.DOC", cluster: 100, size: zip.count) + MadeFAT.entry("LOG.GZ", cluster: 110, size: packed.count))
    let dir = try file("x", [1]).deletingLastPathComponent(), device = PretendDevice(v.b)
    let cache = try DeviceCopy.create(at: dir.appendingPathComponent("read"), device: .init(name: "a", kind: "b", key: nil), size: device.size, live: device)
    let rescue = Rescue(cache, direct: true)
    var items: [RescueItem] = []
    _ = rescue.search(byContent: false) { items += $0 }
    #expect(items.count == 2)
    let out = rescue.save(items, to: dir)
    #expect(out.saved.count == 2 && out.failed.isEmpty)
}
