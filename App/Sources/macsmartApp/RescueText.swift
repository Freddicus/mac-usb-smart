// What the gallery says about what it shows. The worst mistake would be that somebody erases a card because
// it looks empty when it just wasn't read to the end.

import AppCore
import Foundation
import MacSmartCore
import MacSmartRescue

struct RescueNotice: Identifiable, Equatable {
    enum Action: Equatable { case goOn, tryAgain, searchAll, makeCopy }
    let title, text: String
    var isWarning = true
    var action: Action?
    var id: String { title }
}

enum RescueText {
    /// Beside every way to go on after macOS mounted the device, or tried to.
    static let mayHaveChanged = "macOS mounted it, or tried to, since macsmart last read it, and may have written to it. If you go on, the old and the new part may not fit together."

    static func files(_ n: Int) -> String { "\(n.formatted()) file\(n == 1 ? "" : "s")" }

    /// What a saved Linux folder had that isn't on the Mac now.
    static func leftOut(_ c: Rescue.Collected) -> String? {
        var out: [String] = []
        func some(_ n: Int, _ one: String, _ many: String) -> String { "\(n.formatted()) \(n == 1 ? one : many)" }
        if !c.cut.isEmpty { out.append("Not all of \(some(c.cut.count, "folder", "folders")) could be read: \(c.cut.prefix(3).map { "“\($0)”" }.formatted(.list(type: .and)))\(c.cut.count > 3 ? " and others" : "").") }
        if c.encrypted > 0 { out.append("\(some(c.encrypted, "encrypted file or folder was", "encrypted files and folders were")) left out.") }
        if c.links > 0 { out.append(c.links == 1 ? "1 link was left out: it only points to another file." : "\(c.links.formatted()) links were left out: they only point to other files.") }
        return out.isEmpty ? nil : out.joined(separator: " ")
    }

    /// "957 photos, 2 videos and 276 other files"
    static func count(all items: [RescueItem]) -> String {
        func n(_ k: FileKind, _ one: String, _ many: String) -> String? {
            let n = items.lazy.filter { $0.kind == k }.count
            return n == 0 ? nil : "\(n.formatted()) \(n == 1 ? one : many)"
        }
        return [n(.photo, "photo", "photos"), n(.video, "video", "videos"), n(.other, "other file", "other files")].compactMap { $0 }.formatted(.list(type: .and))
    }

    static func tab(_ k: FileKind) -> String { k == .photo ? "Photos" : k == .video ? "Videos" : "Other Files" }

    static func shown(_ s: RescueModel.Shown) -> String {
        switch s {
        case .all: "Everything"
        case .good: "Without Damaged Ones"
        case .bad: "Only Damaged or Incomplete"
        case .deleted: "Only Deleted"
        }
    }

    static func state(_ i: RescueItem) -> (word: String, symbol: String?, isBad: Bool, meaning: String) {
        switch i.state {
        case .complete: ("Complete", "checkmark.circle.fill", false, "Read in full, and in order from start to end")
        case .damaged: ("Damaged", "exclamationmark.triangle.fill", true, "Read, but with something wrong inside")
        case .incomplete: ("Incomplete", "circle.lefthalf.filled", true, "Part of it wasn’t or couldn’t be read")
        case .notChecked: ("Not checked", nil, false, "Read in full, but macsmart can’t tell whether it’s in order")
        case .notRead: ("Not read yet", nil, false, "It’s checked when you save it")
        }
    }

    struct Situation {
        var noun: String
        var summary: Rescue.Summary
        var isEmpty = false
        var isDirect = false
        /// Straight from a device that has gone.
        var isLost = false
        /// It failed to read some place.
        var isFailing = false
        /// The copy has notes, so it can be gone on with.
        var canGoOn = false
        /// All that is missing from the copy is where the device dropped out, and it can be tried again.
        var canTryAgain = false
        /// A Linux file system with changes that were only in its journal, or not even there in full.
        var wasPulledOut = false
        var lacksNewest = false
    }

    /// In the order of how much they matter.
    static func notices(_ s: Situation) -> [RescueNotice] {
        var out: [RescueNotice] = []
        let sum = s.summary
        if s.isLost {
            out.append(.init(title: "The \(s.noun) stopped responding", text: "Unplug it, wait ten seconds and plug it back in. What was read so far is kept."))
        } else if sum.unfinished {
            out.append(.init(title: "The search was stopped", text: "There may be more files than you see here. Don’t erase the \(s.noun) because of this.", action: .searchAll))
        }
        if sum.unread > 0, !s.isLost {
            let size = ReportText.size(sum.unread)
            if s.isDirect {
                out.append(.init(title: "\(size) can’t be read", text: "Reading wears out a failing \(s.noun) further. With a copy, every place is read as rarely as possible.", action: .makeCopy))
            } else if s.canTryAgain {
                out.append(.init(title: "\(size) of the \(s.noun) is missing from the copy",
                                 text: "There may be more files in it. The \(s.noun) dropped out there or close by, so save these files before you try those places again.", action: s.canGoOn ? .tryAgain : nil))
            } else {
                out.append(.init(title: "\(size) of the \(s.noun) is missing from the copy", text: "There may be more files in it.", action: s.canGoOn ? .goOn : nil))
            }
        } else if s.isDirect, s.isFailing {
            out.append(.init(title: "This \(s.noun) is failing", text: "It may stop working before you’re done. With a copy, every place is read as rarely as possible.", action: .makeCopy))
        }
        let formats = sum.volumes.map(\.format)
        for f in formats where f.isEncrypted {
            out.append(.init(title: "Part of it is encrypted", text: "macsmart can’t open a \(f.rawValue) volume. That takes its password and the program that made it."))
            break
        }
        let short = RescueReport(name: "", items: [], summary: sum).shortfall
        if let short { out.append(.init(title: "Recordings are missing", text: ReportText.sentence(short))) }
        if sum.isFromSpare {
            out.append(.init(title: "The start of its Linux file system is gone", text: "Its folders come from a spare copy. If the \(s.noun) was formatted again since, they are old, and the files may hold something else."))
        }
        if sum.linux > 0, s.wasPulledOut {
            out.append(.init(title: "It wasn’t shut down properly", text: s.lacksNewest ? "Some of its last changes can’t be read, so the newest files may be missing or old. Nothing was changed on it."
                : "macsmart read its last changes from its journal, and changed nothing on it.", isWarning: s.lacksNewest))
        }
        if sum.linux > 0, !sum.searchedByContent, !sum.unfinished, !s.isLost {
            out.append(.init(title: "Is something missing?", text: "Folders shows what is on its Linux file system now. A search of all of the \(s.noun) also looks for photos, videos and documents that were deleted. It can take long.", isWarning: false, action: .searchAll))
        } else if !sum.searchedByContent, !sum.unfinished, !s.isLost {
            out.append(.init(title: s.isEmpty ? "No files so far" : "These are the files that its folders list",
                             text: "A search of all of it can find more. It reads almost the whole \(s.noun), which can take long.", isWarning: s.isEmpty, action: .searchAll))
        }
        if sum.lostStart {
            out.append(.init(title: "Its table of contents is gone", text: "macsmart found folders and files by other traces, so a few may be missing or damaged.", isWarning: false))
        } else if let foreign = formats.first(where: { !($0 == .ext && sum.linux > 0) && [.ntfs, .apfs, .hfs, .ext, .coreStorage].contains($0) }) {
            out.append(.init(title: "Its files have no names here", text: "macsmart doesn’t know the folders of \(foreign.rawValue), so it finds files by their contents.", isWarning: false))
        }
        return out
    }

    /// How an image turned out. Only one with every byte, all from one time, is called ready.
    static func imaged(isWhole: Bool, isMixed: Bool, missing: UInt64, noun: String) -> (title: String, text: String) {
        if isWhole { return ("The image is ready", "It holds every byte of the \(noun).") }
        if isMixed { return ("Don’t rely on this image", "macOS mounted the \(noun) before the image was finished, and may have written to it. Its parts may not fit together, so make a new one.") }
        return ("The image isn’t complete", "\(ReportText.size(missing)) of the \(noun) couldn’t be read, and is empty in the image. The file ending in “.macsmart” beside it says where. Files in those places are damaged in it.")
    }

    /// When it drops out in one area over and over. nil: it may be a single bad place.
    static func keepsDroppingOut(_ map: CopyMap?, noun: String, tryingAgain: Bool = false) -> (title: String, text: String, next: String)? {
        let replug = "Unplug the \(noun), wait ten seconds and plug it back in."
        if tryingAgain {
            return ("The \(noun) dropped out again", "One of those places made it stop once more. What was copied is kept, and you can save the files from it now.",
                    "\(replug) macsmart goes on with the next place. Each of them can cost another replug, so stop whenever you like.")
        }
        guard let map, let area = map.dropouts else { return nil }
        return ("The \(noun) keeps dropping out", "It stopped \(area.count) times \(area.place(of: map.size)), so that area is probably failing. Save the files from what was copied before you try for more.",
                "\(replug) macsmart skips more of that area each time.")
    }

    /// Instead of files.
    static func nothing(_ s: Situation) -> (title: String, text: String) {
        let sum = s.summary
        if sum.linux > 0, !sum.searchedByContent { return ("Its files are under Folders", "There is nothing else on this \(s.noun) that macsmart lists here.") }
        if sum.linux > 0, !sum.unfinished, sum.unread == 0, !s.isLost {
            return ("Nothing more was found", "Its files are under Folders. macsmart also searched the free space for photos, videos, music, PDFs and Office files.")
        }
        guard sum.searchedByContent, !sum.unfinished, sum.unread == 0, !s.isLost, sum.emptyRecordings.isEmpty else {
            return ("No files so far", "Not all of the \(s.noun) was searched, so don’t erase it because of this.")
        }
        return ("No files found", "macsmart searched all of it. It knows photos, videos, music, PDFs and Office files by their contents, so files of other kinds could still be there.")
    }
}
