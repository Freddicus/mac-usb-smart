// What a rescue came to, in words, as JSON and as an exit code.

import Foundation
import MacSmartCore

public struct RescueReport: Sendable {
    public var name: String
    public var items: [RescueItem]
    public var summary: Rescue.Summary
    /// nil: only listed.
    public var saved: Rescue.SaveResult?
    /// Low-resolution copies of camera clips that were left out of `items`.
    public var hidden = 0

    public init(name: String, items: [RescueItem], summary: Rescue.Summary, saved: Rescue.SaveResult? = nil, hidden: Int = 0) {
        self.name = name
        self.items = items
        self.summary = summary
        self.saved = saved
        self.hidden = hidden
    }

    /// What is known in the end: saving looks at files that nobody had looked at before.
    private var states: [RescueItem.State] {
        guard let saved else { return items.map(\.state) }
        let done = Set(saved.saved.map(\.item).filter { $0 != saved.ended?.item })
        return saved.saved.map(\.state) + items.filter { !done.contains($0.id) }.map(\.state)
    }
    private var lost: Int { summary.emptyRecordings.count + (saved?.failed.filter { $0.problem == .nothingThere }.count ?? 0) }
    private var cut: Int { summary.cutRecordings + (saved?.cut ?? 0) }
    public var hasDamage: Bool { summary.unread > 0 || lost > 0 || cut > 0 || states.contains { $0 == .damaged || $0 == .incomplete } || saved?.failed.contains { $0.problem == .nowhere } == true }
    /// Something may be there that wasn't looked for, or wasn't saved.
    public var isUnfinished: Bool { summary.unfinished || saved?.ended != nil || items.isEmpty && !summary.searchedByContent }

    /// 0 all of it, 1 a file could not be written, 4 something is damaged or unreadable, 5 not finished, 130 stopped.
    public var exitCode: Int32 {
        if saved?.ended?.problem == .stopped { return 130 }
        if isUnfinished { return 5 }
        if saved?.failed.contains(where: { ![.nothingThere, .nowhere].contains($0.problem) }) == true { return 1 }
        return hasDamage ? 4 : 0
    }

    public static func describe(_ s: Rescue.Summary) -> String {
        let formats = s.volumes.filter { $0.format != .unknown }
        if s.lostStart { return "The start of its file system is gone. Folders and files were found by other traces." }
        guard !formats.isEmpty else { return "No file system that macsmart knows." }
        var out = "Holds: " + formats.map(\.format.rawValue).joined(separator: ", ") + "."
        for f in formats where f.format.isEncrypted { out += "\nThe \(f.format.rawValue) volume is encrypted. macsmart can't open it: that takes its password and the program that made it." }
        let foreign = formats.filter { [.ntfs, .apfs, .hfs, .coreStorage].contains($0.format) || $0.format == .ext && s.linux == 0 }
        if !foreign.isEmpty { out += "\nmacsmart can't read the folders of \(foreign.map(\.format.rawValue).joined(separator: ", ")), so files from there have no names." }
        return out
    }

    /// Recordings that should be there and aren't.
    public var shortfall: String? {
        var out: [String] = []
        if lost > 0 {
            let from = summary.emptyRecordings.min().map { ", from \(Rescue.stamp($0).dropLast(3).replacingOccurrences(of: ".", with: ":")) on" } ?? ""
            out.append("The card's index lists \(lost) more recording\(lost == 1 ? "" : "s")\(from), but there is nothing in \(lost == 1 ? "its" : "their") place.")
        }
        if cut > 0 { out.append("\(cut) recording\(cut == 1 ? " ends" : "s end") earlier than the index says.") }
        guard !out.isEmpty else { return nil }
        return out.joined(separator: " ") + " A card that holds less than it claims looks like this. Don't use it again before testing it."
    }

    // MARK: Text

    /// A name from a card can hold anything, also codes that a terminal would obey.
    static func safe(_ i: RescueItem) -> String { (i.folder + [i.name]).map(Rescue.clean).joined(separator: "/") }

    public func render(list: Bool) -> String {
        var out = "\(name)\n\(RescueReport.describe(summary))\n"
        if list, !items.isEmpty {
            out += "\n"
            let named = items.map { (path: RescueReport.safe($0), item: $0) }
            for (path, i) in named.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
                let size = Fmt.bytes(i.size), date = i.date.map { String(Rescue.stamp($0).dropLast(3)).replacingOccurrences(of: ".", with: ":") } ?? ""
                out += i.state.rawValue.padding(toLength: 13, withPad: " ", startingAt: 0) + String(repeating: " ", count: max(0, 10 - size.count)) + size
                    + "  " + date.padding(toLength: 16, withPad: " ", startingAt: 0) + "  " + path + (i.deleted ? "  (deleted)" : "") + "\n"
            }
        }
        out += "\n"
        if items.isEmpty {
            out += summary.searchedByContent && !summary.unfinished && summary.unread == 0 ? "No files were found.\n" : "No files were found so far, but not all of it was searched. Don't erase it because of this.\n"
        } else {
            func count(_ k: FileKind, _ one: String, _ many: String) -> String? {
                let n = items.filter { $0.kind == k }.count
                return n == 0 ? nil : "\(Fmt.int(UInt64(n))) \(n == 1 ? one : many)"
            }
            let kinds = [count(.photo, "photo", "photos"), count(.video, "video", "videos"), count(.other, "other file", "other files")].compactMap { $0 }
            out += "Found " + kinds.joined(separator: ", ") + ", \(Fmt.bytes(items.reduce(0) { $0 + $1.size })) in all.\n"
            let known = states
            for s in RescueItem.State.allCases {
                let n = known.filter { $0 == s }.count
                guard n > 0 else { continue }
                let meaning: String
                switch s {
                case .complete: meaning = "read in full, and in order from start to end"
                case .damaged: meaning = "read, but with something wrong inside"
                case .incomplete: meaning = "partly in an area that wasn't or couldn't be read"
                case .notChecked: meaning = "read in full, but macsmart can't tell whether they are in order"
                case .notRead: meaning = "their contents haven't been looked at"
                }
                out += "  \(Fmt.int(UInt64(n))) \(s.rawValue): \(meaning)\n"
            }
        }
        if hidden > 0 { out += "\(hidden) low-resolution cop\(hidden == 1 ? "y is" : "ies are") left out. Add --low-resolution to include \(hidden == 1 ? "it" : "them").\n" }
        if let text = shortfall { out += text + "\n" }
        if summary.unread > 0 { out += "\(Fmt.bytes(summary.unread)) of the device wasn't or couldn't be read. There may be more files in it.\n" }
        if !summary.searchedByContent, !summary.unfinished { out += "Files that the folders don't mention weren't looked for. Add --by-content to search all of it.\n" }
        if let saved {
            out += "\nSaved \(Fmt.int(UInt64(saved.saved.count))) file\(saved.saved.count == 1 ? "" : "s").\n"
            if saved.saved.contains(where: { $0.state == .damaged || $0.state == .incomplete }) { out += "Damaged and incomplete ones are in the folder \"Damaged\".\n" }
            let failed = saved.failed.filter { $0.problem != .nothingThere }
            for f in failed.prefix(20) { out += "Not saved: \(Rescue.clean(f.name)): \(f.problem)\n" }
            if failed.count > 20 { out += "…and \(failed.count - 20) more.\n" }
            if let e = saved.ended { out += "Ended at \(Rescue.clean(e.name)): \(e.problem).\n" }
        }
        return out
    }

    // MARK: JSON

    private struct Output: Encodable {
        struct Volume: Encodable { var format: String; var offset, length: UInt64 }
        struct Item: Encodable {
            var name: String, folder: String, kind: FileKind, state: String, size: UInt64, date: String?, deleted: Bool, unnamed: Bool, savedAs: [String]?
        }
        struct Failure: Encodable { var name: String, problem: String }
        var schemaVersion = 1
        var name: String
        var volumes: [Volume]
        var lostStart, searchedByContent, finished: Bool
        var unreadBytes: UInt64
        var recordingsMissing, recordingsCut: Int
        var items: [Item]
        var failed: [Failure]?
        var ended: Failure?
    }

    public func renderJSON() -> String {
        let iso = ISO8601DateFormatter()
        let urls = Dictionary(grouping: saved?.saved ?? [], by: \.item)
        let list = items.map { i -> Output.Item in
            let mine = urls[i.id]
            // Of several clips from one slot, the worst counts.
            let state = i.id == saved?.ended?.item ? i.state : mine.map { m in [RescueItem.State.incomplete, .damaged, .notChecked, .complete].first { s in m.contains { $0.state == s } } ?? i.state } ?? i.state
            return Output.Item(name: i.name, folder: i.folder.joined(separator: "/"), kind: i.kind, state: state.rawValue, size: i.size, date: i.date.map(iso.string), deleted: i.deleted,
                               unnamed: i.unnamed, savedAs: mine?.map(\.url.path))
        }
        let out = Output(name: name, volumes: summary.volumes.map { .init(format: $0.format.rawValue, offset: $0.span.offset, length: $0.span.length) },
                         lostStart: summary.lostStart || summary.isFromSpare, searchedByContent: summary.searchedByContent, finished: !isUnfinished, unreadBytes: summary.unread, recordingsMissing: lost, recordingsCut: cut, items: list,
                         failed: saved?.failed.map { .init(name: $0.name, problem: "\($0.problem)") }, ended: saved?.ended.map { .init(name: $0.name, problem: "\($0.problem)") })
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(out)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
