import Foundation
import Testing
@testable import MacSmartCore

/// A fresh folder, removed when the test ends.
func withTemporaryFolder(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
}

func names(_ dir: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }

@Test func dumpRoundTrips() throws {
    try withTemporaryFolder { dir in
        let p = pages("crucial-m4")
        try p.save(to: dir)
        #expect(RawPages.load(directory: dir) == p)
    }
}

@Test func dumpReportsOnlyWhatItCreated() throws {
    // The caller, running as root, gives these to the user. An existing folder (say /tmp) isn't ours to give.
    try withTemporaryFolder { dir in
        let intoExisting = try pages("crucial-m4").save(to: dir)
        #expect(!intoExisting.map(\.path).contains(dir.path))
        #expect(intoExisting.count == 8)

        let nested = dir.appendingPathComponent("a/b")
        let created = try pages("crucial-m4").save(to: nested).map(\.path)
        #expect(created.contains(dir.appendingPathComponent("a").path))
        #expect(created.contains(nested.path))
        #expect(!created.contains(dir.path))
    }
}

@Test func failedReadKeepsTheEarlierDump() throws {
    try withTemporaryFolder { dir in
        let good = pages("crucial-m4")
        try good.save(to: dir)
        var inquiryOnly = RawPages(); inquiryOnly.inquiry = good.inquiry
        var stalled = RawPages(); stalled.identify = []; stalled.smartData = []
        for bad in [RawPages(), inquiryOnly, stalled] {
            #expect(throws: RawPages.SaveError.nothingRead) { try bad.save(to: dir) }
            #expect(RawPages.load(directory: dir) == good)
        }
    }
}

@Test func failedWriteKeepsTheEarlierDump() throws {
    try withTemporaryFolder { dir in
        let good = pages("crucial-m4")
        try good.save(to: dir)
        let before = try names(dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        #expect(throws: (any Error).self) { try pages("transcend-ssd220s").save(to: dir) }
        #expect(RawPages.load(directory: dir) == good)
        #expect(try names(dir) == before)
    }
}

@Test func newDumpNeverMixesWithTheOldOne() throws {
    try withTemporaryFolder { dir in
        try pages("crucial-m4").save(to: dir)
        try Data("mine".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        var p = pages("transcend-ssd220s")
        p.deviceStatistics = [1: p.deviceStatistics[1]!]
        p.smartThresholds = nil
        try p.save(to: dir)
        #expect(RawPages.load(directory: dir) == p)
        #expect(try names(dir) == ["devstat-page1.bin", "identify.bin", "inquiry.bin", "notes.txt",
                                   "return-status-sense.bin", "smart-data.bin"])
    }
}

@Test func failedReplaceRestoresTheEarlierDump() throws {
    // smart-data.bin can't be replaced (locked in Finder, say) after other pages already were.
    try withTemporaryFolder { dir in
        let good = pages("crucial-m4")
        try good.save(to: dir)
        let before = try names(dir)
        let locked = dir.appendingPathComponent(RawPages.File.smartData).path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked) }
        #expect(throws: (any Error).self) { try pages("transcend-ssd220s").save(to: dir) }
        #expect(RawPages.load(directory: dir) == good)
        #expect(try names(dir) == before)
    }
}

@Test func failedDumpRemovesTheFoldersItMade() throws {
    // Otherwise they stay behind, owned by root. The last name is too long to create.
    try withTemporaryFolder { dir in
        let bad = dir.appendingPathComponent("new/" + String(repeating: "x", count: 300))
        #expect(throws: (any Error).self) { try pages("crucial-m4").save(to: bad) }
        let left = try names(dir)
        #expect(left.isEmpty)
    }
}

@Test func dumpNeverReplacesAFolder() throws {
    try withTemporaryFolder { dir in
        let folder = dir.appendingPathComponent(RawPages.File.smartData)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("keep.txt"))
        #expect(throws: (any Error).self) { try pages("crucial-m4").save(to: dir) }
        #expect(try names(dir) == [RawPages.File.smartData])
        #expect(try names(folder) == ["keep.txt"])
    }
}
