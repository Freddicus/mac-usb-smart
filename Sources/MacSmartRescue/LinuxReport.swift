// A folder of a Linux file system, in words and as JSON.

import Foundation
import MacSmartCore

public enum LinuxReport {
    /// A name can hold anything, also codes that a terminal would obey.
    private static func safe(_ s: String) -> String { Rescue.clean(s) }
    private static func path(_ p: [String]) -> String { "/" + p.map(safe).joined(separator: "/") }

    public static func sorted(_ e: [LinuxVolume.Entry]) -> [LinuxVolume.Entry] {
        e.sorted { a, b in
            if (a.kind == .folder) != (b.kind == .folder) { return a.kind == .folder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private static func line(_ e: LinuxVolume.Entry) -> String {
        let size = e.isDamaged ? "unreadable" : e.kind == .file ? Fmt.bytes(e.size) : e.kind == .folder ? "folder" : e.kind == .link ? "link" : "device"
        let date = e.modified.map { String(Rescue.stamp($0).dropLast(3)).replacingOccurrences(of: ".", with: ":") } ?? ""
        let end = e.kind == .folder ? "/" : e.target.map { " -> " + $0.split(separator: "/", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : $0.allSatisfy { $0 == "." } ? String($0) : safe(String($0)) }.joined(separator: "/") } ?? ""
        return String(repeating: " ", count: max(0, 10 - size.count)) + size + "  " + date.padding(toLength: 16, withPad: " ", startingAt: 0) + "  " + safe(e.name) + end + (e.isEncrypted ? "  (encrypted)" : "") + "\n"
    }

    public static func render(_ l: LinuxVolume.Listing, on v: LinuxVolume, in folder: [String], name: String) -> String {
        var out = "\(name), Linux file system\(v.label.map { " \"" + safe($0) + "\"" } ?? "")\n\(path(folder))\n\n"
        for e in sorted(l.entries) { out += line(e) }
        if l.entries.isEmpty, !l.isCut { out += "This folder is empty.\n" }
        if l.isCut { out += "\nPart of this folder can't be read, so something in it may be missing.\n" }
        return out + state(v)
    }

    /// What to know about all of it. Empty if there is nothing.
    public static func state(_ v: LinuxVolume) -> String {
        (v.isFromSpare ? "\nThe start of this file system is gone, and its folders come from a spare copy. If it was formatted again since, they are old, and the files may hold something else.\n" : "")
            + (v.replayed > 0 ? "\nIt wasn't shut down properly. Its last changes were read from its journal; nothing was changed on it.\n" : "")
            + (v.hasOldState ? "\nIt wasn't shut down properly, and some of its last changes can't be read. The newest files may be missing or old.\n" : "")
    }

    /// The top, and how to go on.
    public static func top(_ v: LinuxVolume, number: Int?, saving: Bool) -> String {
        let l = v.list(LinuxVolume.root), at = number.map { "\($0):" } ?? "", home = v.home().map(\.name)
        let example = at + (home.isEmpty ? "/" : home.map(safe).joined(separator: "/"))
        var out = "Linux file system\(number.map { " \($0)" } ?? "")\(v.label.map { " \"" + safe($0) + "\"" } ?? ""), at the top:\n"
        for e in sorted(l.entries) { out += line(e) }
        out += state(v)
        out += "\n" + (saving ? "Its files were not saved. " : "") + "To see a folder of it, add --folder, like --folder \(example.contains(" ") ? PackedImage.quoted(example) : example). To save all that is in one, add --to too.\n"
        return out
    }

    /// What a saved folder lacks.
    public static func leftOut(_ c: Rescue.Collected) -> String {
        var out: [String] = []
        if c.links > 0 { out.append("\(Fmt.int(UInt64(c.links))) link\(c.links == 1 ? " was" : "s were") left out: they only point to other files.") }
        if c.others > 0 { out.append("\(Fmt.int(UInt64(c.others))) device\(c.others == 1 ? " or socket was" : "s and sockets were") left out: there is nothing in them.") }
        if c.encrypted > 0 { out.append("\(Fmt.int(UInt64(c.encrypted))) encrypted file\(c.encrypted == 1 ? " or folder was" : "s and folders were") left out.") }
        for f in c.cut.prefix(20) { out.append("Not all of it could be read: \(f.split(separator: "/").map { safe(String($0)) }.joined(separator: "/"))") }
        if c.cut.count > 20 { out.append("…and \(c.cut.count - 20) more.") }
        return out.joined(separator: "\n")
    }

    private struct Output: Encodable {
        struct Line: Encodable { var name, kind: String, size: UInt64?, date, target: String?, encrypted, unreadable: Bool }
        var schemaVersion = 1
        var name, folder: String
        var complete: Bool
        var entries: [Line]
    }
    public static func json(_ l: LinuxVolume.Listing, in folder: [String], name: String) -> String {
        let iso = ISO8601DateFormatter()
        let out = Output(name: name, folder: "/" + folder.joined(separator: "/"), complete: !l.isCut, entries: sorted(l.entries).map {
            .init(name: $0.name, kind: $0.kind.rawValue, size: $0.kind == .file ? $0.size : nil, date: $0.modified.map(iso.string), target: $0.target, encrypted: $0.isEncrypted, unreadable: $0.isDamaged)
        })
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(out)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
