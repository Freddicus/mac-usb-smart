// Every read is kept, so the app knows a drive again when it comes back. A saved report is a
// folder: the raw pages, as `macsmart read --dump` writes them, plus the finished report.

import Foundation
import MacSmartCore

/// A finished read: the report, with drive-specific names, and the pages it came from.
public struct CompletedRead: Equatable, Sendable {
    public let report: DriveReport
    public let pages: RawPages

    static func isPageName(_ s: String) -> Bool {
        typealias F = RawPages.File
        let fixed = [F.inquiry, F.identify, F.returnStatusSense, F.smartData, F.smartThresholds, F.selfTestLog, F.selfTestLogExtended]
        return fixed.contains(s) || F.statisticsPages.contains { F.deviceStatistics(page: $0) == s }
    }

    public init?(_ reply: HelperReply, names: DriveReport.NameSource) {
        guard let json = reply.report, let raw = try? JSONDecoder().decode(DriveReport.self, from: json) else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (name, data) in reply.pages where CompletedRead.isPageName(name) {
            try? data.write(to: folder.appendingPathComponent(name), options: .atomic)      // all of it or nothing
        }
        var p = RawPages.load(directory: folder)
        p.adapterSilent = raw.adapterSilent
        // Rebuilt here, because the helper leaves out the names in smartmontools' database.
        // What only the live read knew comes from its report.
        let ownProblems = DriveReport.build(transport: raw.transport, pages: p, names: names).problems
        var r = DriveReport.build(transport: raw.transport, pages: p,
                                  problems: raw.problems.filter { !ownProblems.contains($0) }, names: names)
        // A test that just ran but that the drive didn't log. The hours can differ for one that it did:
        // the helper doesn't know the drive's own unit for them.
        func bare(_ t: SelfTest) -> SelfTest { var t = t; t.powerOnHours = nil; return t }
        if let test = raw.selfTests?.first, r.selfTests?.contains(where: { bare($0) == bare(test) }) != true { r.include(test) }
        // Not the same report without all of its pages (the disk may be full), and a lost one can hide
        // that the drive is failing. Then the helper's own is better, generic names and all.
        let complete = (r.drive != nil || raw.drive == nil) && (r.selfAssessment != nil || raw.selfAssessment == nil)
            && (r.thresholdsRead || !raw.thresholdsRead)
        guard complete, r.attributes.count >= raw.attributes.count, r.statistics.count >= raw.statistics.count,
              (r.selfTests?.count ?? 0) >= (raw.selfTests?.count ?? 0) else {
            report = raw
            pages = p
            return
        }
        report = r
        pages = p
    }
}

public struct SavedReport: Equatable, Sendable, Identifiable {
    public var id: URL { folder }
    public let folder: URL
    public let date: Date
    /// Which drive it was, if the drive can be told apart (see `DriveInfo.key`).
    public let driveKey: String?
    public let adapter: String
    public let report: DriveReport

    public init(folder: URL, date: Date, driveKey: String?, adapter: String, report: DriveReport) {
        self.folder = folder
        self.date = date
        self.driveKey = driveKey
        self.adapter = adapter
        self.report = report
    }
}

public struct SavedCheck: Equatable, Sendable {
    public let date: Date
    public let driveKey: String?
    public let report: ReadCheckReport
    public init(date: Date, driveKey: String?, report: ReadCheckReport) {
        self.date = date
        self.driveKey = driveKey
        self.report = report
    }
}

public struct ReportStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public static var standard: ReportStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ReportStore(directory: base.appendingPathComponent("macsmart/Reports", isDirectory: true))
    }

    private struct Info: Codable {
        var version = 1
        var date: Date
        var driveKey: String?
        var adapter: String
    }

    @discardableResult
    public func save(_ report: DriveReport, pages: RawPages, date: Date, driveKey: String?, adapter: String) throws -> SavedReport {
        let fm = FileManager.default
        let mode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]     // reports hold serial numbers
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: mode)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = f.string(from: date) + " " + UUID().uuidString.prefix(4)
        // Built under a hidden name and then renamed, so a half-written report never shows up.
        let draft = directory.appendingPathComponent("." + name, isDirectory: true)
        try fm.createDirectory(at: draft, withIntermediateDirectories: true, attributes: mode)
        do {
            if pages.identify != nil || pages.smartData != nil { _ = try pages.save(to: draft) }
            try Data(report.renderJSON().utf8).write(to: draft.appendingPathComponent("report.json"))
            let info = Info(date: date, driveKey: driveKey, adapter: adapter)
            try JSONEncoder().encode(info).write(to: draft.appendingPathComponent("info.json"))
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            try fm.moveItem(at: draft, to: folder)
            return SavedReport(folder: folder, date: date, driveKey: driveKey, adapter: adapter, report: report)
        } catch {
            try? fm.removeItem(at: draft)
            throw error
        }
    }

    /// Newest first. Anything unreadable is skipped.
    public func all() -> [SavedReport] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.compactMap { name in
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            guard let i = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
                  let info = try? JSONDecoder().decode(Info.self, from: i),
                  let j = try? Data(contentsOf: folder.appendingPathComponent("report.json")),
                  let report = try? JSONDecoder().decode(DriveReport.self, from: j) else { return nil }
            return SavedReport(folder: folder, date: info.date, driveKey: info.driveKey, adapter: info.adapter, report: report)
        }.sorted { $0.date > $1.date }
    }

    // Read checks are small, and have no pages: one file each, in a folder of their own.

    private struct CheckFile: Codable {
        var version = 1
        var date: Date
        var driveKey: String?
        var report: ReadCheckReport
    }
    private var checkFolder: URL { directory.appendingPathComponent("Checks", isDirectory: true) }

    public func save(_ report: ReadCheckReport, date: Date, driveKey: String?) throws {
        let mode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(at: checkFolder, withIntermediateDirectories: true, attributes: mode)
        let data = try JSONEncoder().encode(CheckFile(date: date, driveKey: driveKey, report: report))
        try data.write(to: checkFolder.appendingPathComponent(UUID().uuidString + ".json"), options: .atomic)
    }

    /// Newest first. Anything unreadable is skipped.
    public func checks() -> [SavedCheck] {
        checkFiles().map { SavedCheck(date: $0.check.date, driveKey: $0.check.driveKey, report: $0.check.report) }.sorted { $0.date > $1.date }
    }

    private func checkFiles() -> [(file: URL, check: CheckFile)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: checkFolder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard let d = try? Data(contentsOf: file), let c = try? JSONDecoder().decode(CheckFile.self, from: d) else { return nil }
            return (file, c)
        }
    }

    // MARK: All of them at once. The user picks the folder, so only what is surely ours may be touched.

    /// `dispose` gets each report's folder and each check's file, and puts it in the Trash, say.
    public func clear(_ dispose: (URL) throws -> Void) throws {
        for r in all() { try dispose(r.folder) }
        for c in checkFiles() { try dispose(c.file) }
    }

    /// Copies everything, lets the caller write down the new place, and only then deletes it here. So whenever
    /// this is cut off, one of the two folders has everything, and it is the one that the caller goes by.
    /// Returns what couldn't be deleted here.
    @discardableResult
    public func move(to other: ReportStore, committing commit: () -> Void = {}) throws -> [URL] {
        let fm = FileManager.default
        guard other.directory.standardizedFileURL != directory.standardizedFileURL else { return [] }
        let mode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        let items = all().map { ($0.folder, other.directory) } + checkFiles().map { ($0.file, other.checkFolder) }
        try fm.createDirectory(at: other.directory, withIntermediateDirectories: true, attributes: mode)
        try fm.createDirectory(at: other.checkFolder, withIntermediateDirectories: true, attributes: mode)
        var made: [URL] = []
        do {
            for (item, folder) in items {
                // Under a hidden name until it's complete: a half-made copy must not pass for the report. If
                // its name is taken all the same, this fails, and the original stays.
                let draft = folder.appendingPathComponent("." + UUID().uuidString), copy = folder.appendingPathComponent(item.lastPathComponent)
                if fm.contentsEqual(atPath: item.path, andPath: copy.path) { continue }     // from a move that was cut off
                defer { try? fm.removeItem(at: draft) }
                try fm.copyItem(at: item, to: draft)
                try fm.moveItem(at: draft, to: copy)
                made.append(copy)
            }
        } catch {
            for copy in made { try? fm.removeItem(at: copy) }
            throw error
        }
        commit()
        return items.map(\.0).filter { item in
            do { try fm.removeItem(at: item); return false } catch { return true }
        }
    }

    public func latest(driveKey: String) -> SavedReport? { all().first { $0.driveKey == driveKey } }
}
