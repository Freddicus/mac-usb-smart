import Foundation
import MacSmartCore
import Testing
@testable import AppCore

// Moving and clearing the saved reports. The user picks the folder, so nothing else in it may be touched.

/// Leaves no file in the user's Preferences folder.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

private final class Place {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-history-\(UUID().uuidString)")
    lazy var store = ReportStore(directory: folder.appendingPathComponent("A"))
    lazy var other = ReportStore(directory: folder.appendingPathComponent("B"))
    deinit { try? FileManager.default.removeItem(at: folder) }

    func fill() throws {
        let r = DriveReport.build(transport: nil, pages: RawPages(), names: .generic(note: nil))
        try store.save(r, pages: RawPages(), date: Date(timeIntervalSince1970: 1), driveKey: "K", adapter: "Example")
        let c = ReadCheckReport(device: .init(kind: .flashDrive, name: "Example", disk: "disk4", capacityBytes: 9), result: ReadCheck.Result())
        try store.save(c, date: Date(timeIntervalSince1970: 2), driveKey: "K")
        // Not ours.
        try FileManager.default.createDirectory(at: store.directory.appendingPathComponent("Holiday"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: store.directory.appendingPathComponent("letter.txt"))
        try Data("{}".utf8).write(to: store.directory.appendingPathComponent("Checks/theirs.json"))
    }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path) }
    var strangersAreThere: Bool { exists("A/Holiday") && exists("A/letter.txt") && exists("A/Checks/theirs.json") }
}

@Test func clearingTakesOnlyOurOwnReports() throws {
    let p = Place()
    try p.fill()
    var trashed: [URL] = []
    try p.store.clear { trashed.append($0); try FileManager.default.removeItem(at: $0) }
    #expect(trashed.count == 2)
    #expect(p.store.all().isEmpty && p.store.checks().isEmpty)
    #expect(p.strangersAreThere)
}

@Test func movingBringsReportsAndChecksAndNothingElse() throws {
    let p = Place()
    try p.fill()
    try p.store.move(to: p.other)
    #expect(p.other.all().count == 1 && p.other.checks().count == 1)
    #expect(p.store.all().isEmpty && p.store.checks().isEmpty)
    #expect(p.strangersAreThere && !p.exists("B/letter.txt") && !p.exists("B/Holiday"))
    let mode = try FileManager.default.attributesOfItem(atPath: p.other.directory.path)[.posixPermissions] as? Int
    #expect(mode == 0o700)
}

@Test func aMoveThatFailsLeavesEverythingWhereItWas() throws {
    let p = Place()
    try p.fill()
    // A file where the folder should be.
    try Data().write(to: p.other.directory)
    #expect(throws: (any Error).self) { try p.store.move(to: p.other) }
    #expect(p.store.all().count == 1 && p.store.checks().count == 1)
}

@Test func preferencesStartWithTheUsualFolderAndTheDatabaseThatIsThere() {
    let defaults = MemoryDefaults()
    let p = Preferences(defaults: defaults)
    #expect(p.store.directory == ReportStore.standard.directory && p.names == .automatic)
    p.reportsFolder = URL(fileURLWithPath: "/Volumes/Archive/macsmart Reports")
    p.names = .file("/tmp/drivedb.h")
    let later = Preferences(defaults: defaults)
    #expect(later.store.directory.path == "/Volumes/Archive/macsmart Reports" && later.names == .file("/tmp/drivedb.h"))
    p.names = .off
    p.reportsFolder = nil
    #expect(later.names == .off && later.store.directory == ReportStore.standard.directory)
}

@Test func aChosenFolderGetsAFolderOfOurOwnInIt() {
    let documents = URL(fileURLWithPath: "/Users/x/Documents")
    let ours = Preferences.folder(in: documents)
    #expect(ours.path == "/Users/x/Documents/macsmart Reports")
    #expect(Preferences.folder(in: ours) == ours)
}

@Test func aMoveThatWasCutOffDoesNotCostAReport() throws {
    let p = Place()
    try p.fill()
    // What a copy looks like when macsmart was killed during it: the folder, without what belongs in it.
    let name = p.store.all()[0].folder.lastPathComponent
    try FileManager.default.createDirectory(at: p.other.directory.appendingPathComponent(name), withIntermediateDirectories: true)
    _ = try? p.store.move(to: p.other)
    #expect(p.store.all().count + p.other.all().count == 1)
}

@Test func anInterruptedCopyIsNeverUnderItsRealName() throws {
    let p = Place()
    try p.fill()
    try p.store.move(to: p.other)
    let names = try FileManager.default.contentsOfDirectory(atPath: p.other.directory.path)
    #expect(!names.contains { $0.hasPrefix(".") })
}

@Test func aMoveCanBeTriedAgainAfterItWasInterrupted() throws {
    let p = Place()
    try p.fill()
    // Killed after the first copy.
    let first = p.store.all()[0].folder
    try FileManager.default.createDirectory(at: p.other.directory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: first, to: p.other.directory.appendingPathComponent(first.lastPathComponent))
    #expect(try p.store.move(to: p.other).isEmpty)
    #expect(p.other.all().count == 1 && p.other.checks().count == 1 && p.store.all().isEmpty)
}

@Test func theNewFolderIsWrittenDownBeforeTheOldOneIsEmptied() throws {
    let p = Place()
    try p.fill()
    var then = (old: 0, new: 0)
    try p.store.move(to: p.other) { then = (p.store.all().count, p.other.all().count) }
    #expect(then == (1, 1))
}

@Test func announcementsAreOnUntilTurnedOff() {
    let d = MemoryDefaults()
    #expect(Preferences(defaults: d).announces)
    Preferences(defaults: d).announces = false
    #expect(!Preferences(defaults: d).announces)
}
