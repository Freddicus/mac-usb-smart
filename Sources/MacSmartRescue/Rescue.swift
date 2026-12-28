// What can be got off a device: runs the finders, checks what they find, and gives each file a state.

import CryptoKit
import Foundation

public struct RescueItem: Identifiable, Sendable {
    public enum State: String, Codable, CaseIterable, Sendable {
        /// Every byte was read, and the file's own structure holds from start to end.
        case complete
        case damaged
        /// Part of it is where nothing was read or could be.
        case incomplete
        /// Every byte was read, but there is no test for it, or none that would notice a wrong piece in it.
        case notChecked = "not checked"
        /// Straight from the device: nobody has looked yet.
        case notRead = "not read yet"
    }
    public enum Place: Sendable {
        case file([Span])
        case clip(CameraCard.Clip)
        /// All that is in a slot. How many clips that makes shows when it is read.
        case recording(CameraCard.Recording)
    }
    public var id: Int
    public var kind: FileKind
    public var name: String
    public var folder: [String]
    public var date: Date?
    public var size: UInt64
    public var state: State
    public var deleted = false
    /// The name is macsmart's own, because the file was found by its contents.
    public var unnamed = false
    public var lowResolution = false
    /// Of a camera clip.
    public var seconds: Double?
    public var place: Place
    /// Where the file is was worked out, not read from a table.
    var guessed = false
    /// That many bytes at its end were never written.
    var zeros: UInt64 = 0

    public var isGood: Bool { state != .damaged && state != .incomplete }
}

public final class Rescue: @unchecked Sendable {
    public enum Stage: Equatable, Sendable {
        case looking
        case checking(done: Int, of: Int)
        case content(fraction: Double)
    }
    public struct Summary: Equatable, Sendable {
        public var volumes: [FoundVolume] = []
        /// How many of them are Linux file systems whose folders can be opened (`Rescue.linux`).
        public var linux = 0
        /// The start of the file system is gone, but its folders were found.
        public var lostStart = false
        /// The start of a Linux file system is gone, and its folders come from a spare copy. They may be old.
        public var isFromSpare = false
        public var searchedByContent = false
        /// The user stopped it, or the device disappeared.
        public var unfinished = false
        /// Bytes that nothing is known about: never read, or unreadable.
        public var unread: UInt64 = 0
        /// Recordings that a camera card's index lists, with nothing in their place; and how many end earlier
        /// than it says. A card that holds less than it claims looks like that.
        public var emptyRecordings: [Date] = []
        public var cutRecordings = 0
        public init(volumes: [FoundVolume] = [], linux: Int = 0, searchedByContent: Bool = false, unfinished: Bool = false) {
            self.volumes = volumes
            self.linux = linux
            self.searchedByContent = searchedByContent
            self.unfinished = unfinished
        }
    }

    public let source: ByteSource
    /// Straight from a device, so that every read counts.
    public let isDirect: Bool
    /// Straight from a device, whether it went away.
    private let lookout: Lookout?
    private let copy: DeviceCopy?
    private let lock = NSLock()
    private var nextID = 1
    private var camera: CameraCard?

    public init(_ source: ByteSource, direct: Bool = false) {
        copy = source as? DeviceCopy
        lookout = direct ? Lookout(source) : nil
        self.source = lookout ?? source
        isDirect = direct
    }

    /// Whoever reads, wherever it was: what a device that went away didn't say must not pass for nothing.
    private final class Lookout: ByteSource, @unchecked Sendable {
        private let source: ByteSource
        private let lock = NSLock()
        private var lost = false
        init(_ s: ByteSource) { source = s }
        var size: UInt64 { source.size }
        var isLost: Bool {
            get { lock.withLock { lost } }
            set { lock.withLock { lost = newValue } }
        }
        func has(_ range: Range<UInt64>) -> Bool? { source.has(range) }
        func read(_ offset: UInt64, _ length: Int) -> Reading {
            let r = source.read(offset, length)
            if r == .gone { isLost = true }
            return r
        }
    }

    /// `found` gets the items as they turn up, in several goes. `byContent`: also looks at every sector that
    /// no complete file covers, which means reading almost everything.
    public func search(byContent: Bool, cancelled: @escaping () -> Bool = { false }, progress: (Stage) -> Void = { _ in }, found: ([RescueItem]) -> Void) -> Summary {
        lookout?.isLost = false
        var out = look(byContent: byContent, cancelled: cancelled, progress: progress, found: found)
        if lookout?.isLost == true {
            out.unfinished = true
            out.searchedByContent = false
        }
        out.unread = unread
        return out
    }

    /// Of a copy, all that isn't in it. Straight from the device, only what failed: the rest just wasn't needed.
    public var unread: UInt64 {
        guard let map = copy?.map else { return 0 }
        return isDirect ? map.unreadable.union(map.failed).total : map.size - min(map.size, map.done.total)
    }

    private let finding = NSLock()
    private var found: (volumes: [FoundVolume], linux: [LinuxVolume])?
    /// Looks at the device the first time that somebody asks.
    private func find() -> (volumes: [FoundVolume], linux: [LinuxVolume]) {
        finding.withLock {
            if let found { return found }
            let all = Partitions.find(source)
            let new = (all, all.filter { $0.format == .ext }.compactMap { LinuxVolume(source, $0.span) })
            // What a device that went away didn't say may be there the next time.
            if lookout?.isLost != true { found = new }
            return new
        }
    }
    private var volumes: [FoundVolume] { find().volumes }
    /// The Linux file systems, to open folder by folder.
    public var linux: [LinuxVolume] { find().linux }
    /// Whether to look by content too if nobody said so. With a Linux file system, that is a search for deleted files.
    public var usuallyByContent: Bool { !isDirect && linux.allSatisfy(\.isFromSpare) }
    /// Whether the first look got to its end. If the device went away meanwhile, `linux` may be half of it.
    public var hasLooked: Bool { finding.withLock { found != nil } }

    private func look(byContent: Bool, cancelled: @escaping () -> Bool, progress: (Stage) -> Void, found: ([RescueItem]) -> Void) -> Summary {
        var out = Summary()
        progress(.looking)
        let linux = linux
        out.volumes = volumes
        out.linux = linux.count
        out.isFromSpare = linux.contains(where: \.isFromSpare)

        if out.volumes.contains(where: { $0.format == .camera }), let card = CameraCard(source) {
            camera = card
            // Nothing else is on such a card.
            out.searchedByContent = true
            for (i, r) in card.recordings.enumerated() {
                if cancelled() { out.unfinished = true; break }
                progress(.checking(done: i, of: card.recordings.count))
                if isDirect { found([item(r)]); continue }
                let clips = card.clips(in: r, cancelled: cancelled)
                // The last one was still being read, so nobody knows whether it's whole.
                if cancelled() { out.unfinished = true; break }
                if !clips.isEmpty { found(clips.map(item)) }
                // What wasn't copied may well be there.
                if source.has(r.area.range) == false { continue }
                if clips.isEmpty { if let start = r.start { out.emptyRecordings.append(start) } }
                else if Rescue.isCut(r, clips) { out.cutRecordings += 1 }
            }
            if card.vanished, isDirect { out.unfinished = true }
            return out
        }

        var covered = SpanSet(), prints: [Print: [[Span]]] = [:], starts: [UInt64: FoundFile] = [:]
        func add(_ files: [FoundFile]) {
            let list = Rescue.sorted(files)
            var at = 0
            while at < list.count, !cancelled() {
                progress(.checking(done: at, of: list.count))
                let batch = Array(list[at..<min(at + 32, list.count)])
                at += batch.count
                var items: [RescueItem] = []
                for (f, e) in zip(batch, Rescue.parallel(batch, isDirect ? { _ in nil } : { [self] in examine($0) })) {
                    // Of a deleted file whose place now holds something else, nothing is left.
                    if let e, f.deleted, e.state == .damaged, e.nothingLeft { continue }
                    if let first = f.extents.first { starts[first.offset] = f }
                    if let e {
                        if let p = e.print { prints[p, default: []].append(f.extents) }
                        if e.state == .complete || !f.guessed && !f.deleted { for s in f.extents { covered.insert(s) } }
                    } else if !f.guessed { for s in f.extents { covered.insert(s) } }
                    items.append(item(f, e))
                }
                if !items.isEmpty { found(items) }
            }
        }

        var intact = false
        for v in out.volumes where !cancelled() {
            let files = v.format == .fat ? FAT.files(source, v.span) : v.format == .exFAT ? ExFAT.files(source, v.span) : []
            if v.format == .fat || v.format == .exFAT { intact = true }
            add(files)
        }

        // Their files are listed folder by folder, and what isn't in a file is in the free space.
        if byContent { for v in linux where !v.isFromSpare && !cancelled() { covered = covered.union(v.used(cancelled: cancelled)) } }

        if byContent, !cancelled() {
            // One pass: starts of files, and folders if there is no file system that knows them.
            var heads: [Head] = [], markers: [FAT.Marker] = []
            let step = 4 << 20, all = covered.gaps(in: 0..<source.size), total = max(1, all.reduce(0) { $0 + $1.upperBound - $1.lowerBound })
            var seen: UInt64 = 0
            pass: for area in all {
                var at = area.lowerBound / 512 * 512
                while at < area.upperBound {
                    if cancelled() { break pass }
                    progress(.content(fraction: 0.9 * Double(seen) / Double(total)))
                    let n = Int(min(UInt64(step), area.upperBound - at))
                    let w = source.window(offset: at, length: n)
                    if w.gone, isDirect { out.unfinished = true; break pass }
                    w.bytes.withUnsafeBytes { b in
                        for i in stride(from: 0, to: b.count - 63, by: 512) where b[i] != 0 || b[i + 4] != 0 {
                            if b[i] == 0x2E { if !intact, let m = FAT.marker(b, i, offset: at + UInt64(i)) { markers.append(m) } }
                            else if let t = FileType.at(b, i), heads.count < 20_000_000 { heads.append(Head(offset: at + UInt64(i), type: t)) }
                        }
                    }
                    at += UInt64(n)
                    seen += UInt64(n)
                }
            }
            if let layout = FAT.layout(markers), !cancelled() {
                out.lostStart = true
                add(FAT.files(source, markers: markers, layout: layout))
            }
            carve(heads, covered: &covered, starts: starts, prints: &prints, cancelled: cancelled, progress: progress, found: found)
            out.searchedByContent = !cancelled() && !out.unfinished
        }
        if cancelled() { out.unfinished = true }
        return out
    }

    // MARK: Files with a name

    /// Leaves out what macOS and Windows keep for themselves, and lines that are about the same file.
    static func sorted(_ files: [FoundFile]) -> [FoundFile] {
        let own: Set<String> = [".Spotlight-V100", ".fseventsd", "System Volume Information", ".TemporaryItems"]
        var live = SpanSet(), byStart: [UInt64: Int] = [:], out: [FoundFile] = []
        let real = files.filter { f in !f.name.hasPrefix("._") && f.name != ".DS_Store" && f.name != ".metadata_never_index" && !f.folder.contains(where: own.contains) }
        for f in real where !f.deleted && !f.guessed { for s in f.extents { live.insert(s) } }
        for f in real.filter({ !$0.deleted }) + real.filter(\.deleted) {
            guard let first = f.extents.first else {
                if !f.deleted { out.append(f) }                    // empty, or its place makes no sense
                continue
            }
            if f.deleted {
                // Its first sector belongs to another file by now, or the same file was moved.
                if live.overlaps(first.offset..<first.offset + 1) { continue }
                if let i = byStart[first.offset], out[i].size == f.size { continue }
            }
            byStart[first.offset] = out.count
            out.append(f)
        }
        return out
    }

    struct Examined {
        var state: RescueItem.State
        var date: Date? = nil
        var print: Print? = nil
        /// Not even its start is there.
        var nothingLeft = false
    }
    /// Files that differ in this are different. If it's the same, `isSame` has to look.
    struct Print: Hashable { var length: UInt64; var hash: Data }

    static func print(_ s: ByteSource, _ length: UInt64) -> Print {
        Print(length: length, hash: Data(SHA256.hash(data: s.window(offset: 0, length: Int(min(length, 1 << 16))).bytes)))
    }

    /// Are the first `length` bytes of both the same?
    private func isSame(_ a: [Span], _ b: [Span], _ length: UInt64) -> Bool {
        if a == b { return true }
        let a = ExtentSource(source, a), b = ExtentSource(source, b)
        var at: UInt64 = 0
        while at < length {
            let n = Int(min(1 << 20, length - at)), x = a.window(offset: at, length: n), y = b.window(offset: at, length: n)
            guard !x.missing, !y.missing, x.bytes == y.bytes else { return false }
            at += UInt64(n)
        }
        return true
    }

    /// Looks at all of a file.
    func examine(_ f: FoundFile) -> Examined { Rescue.examine(ExtentSource(source, f.extents, zeros: f.zeros), name: f.name, size: f.size, guessed: f.guessed, deleted: f.deleted, cut: f.cut, there: there(f.extents)) }

    private func there(_ extents: [Span]) -> Bool? {
        var all: Bool? = true
        for e in extents where !e.isHole { switch source.has(e.range) { case false: return false; case nil: all = nil; default: break } }
        return all
    }

    static func examine(_ s: ByteSource, name: String, size: UInt64, guessed: Bool, deleted: Bool, cut: Bool, there: Bool?) -> Examined {
        guard size > 0 else { return Examined(state: cut ? .incomplete : .complete) }
        let head = s.window(offset: 0, length: 64)
        let byStart = FileType(start: head.bytes), byName = FileType(name: name)
        var out = Examined(state: .notChecked)
        if cut || there == false {
            out.state = .incomplete
            if let t = byStart, t.kind == .photo { out.date = FileCheck.photoDate(s.window(offset: 0, length: 1 << 16).bytes) }
            return out
        }
        // These names always mean the same thing; ".key", ".ts" or ".pages" may be something else.
        let strict = byName.map { [.jpeg, .png, .gif, .tiff, .isoMedia, .riff].contains($0.family) } ?? false
        guard let type = byStart ?? (strict ? byName : nil) else {
            out.nothingLeft = strict || !head.bytes.contains { $0 != 0 }
            if guessed, byName != nil { out.state = .damaged }
            return out
        }
        // Something else has taken its place, and that isn't what this name was about. In a file that wasn't
        // deleted, it's only a wrong ending.
        if deleted, guessed, let byName, !byName.fits(type) { return Examined(state: .damaged, nothingLeft: true) }
        let r = FileCheck.check(s, type, length: size)
        out.date = r.date
        out.print = print(s, r.verdict == .whole || r.verdict == .outline ? r.length : size)
        switch r.verdict {
        case .whole: out.state = .complete
        // A wrong piece in the middle wouldn't show, so without a table that is no proof.
        case .outline: out.state = guessed ? .notChecked : .complete
        case .broken: out.state = .damaged
        case .unknown: out.state = .notChecked
        }
        out.nothingLeft = byStart == nil
        // One small photo at the start of a place for a large one: another file has taken it.
        if guessed, r.verdict == .whole, type == .jpeg, byName == .jpeg, Rescue.isShort(r.length, of: size) { out.state = .notChecked }
        return out
    }

    private static func isShort(_ length: UInt64, of size: UInt64) -> Bool { length + 4 << 20 < size }

    // MARK: Files without a name

    private struct Head { var offset: UInt64; var type: FileType }

    private func carve(_ heads: [Head], covered: inout SpanSet, starts: [UInt64: FoundFile], prints: inout [Print: [[Span]]], cancelled: () -> Bool, progress: (Stage) -> Void, found: ([RescueItem]) -> Void) {
        // No reliable end, or nothing to tell whether there is one.
        let left = heads.filter { $0.type != .mpeg && $0.type != .bmp }
        // Files that may not be what they seem. Whole ones in their place are worth more.
        var doubtful = SpanSet()
        var at = 0
        while at < left.count, !cancelled() {
            progress(.content(fraction: 0.9 + 0.1 * Double(at) / Double(left.count)))
            var batch: [Head] = []
            while at < left.count, batch.count < 32 {
                let h = left[at]
                at += 1
                if !covered.overlaps(h.offset..<h.offset + 1) { batch.append(h) }
            }
            let results = Rescue.parallel(batch) { [source] h -> (FileCheck.Result, Print, String)? in
                let s = ExtentSource(source, [Span(offset: h.offset, length: source.size - h.offset)])
                let r = FileCheck.check(s, h.type)
                guard r.length >= 128 else { return nil }
                let file = ExtentSource(source, [Span(offset: h.offset, length: r.length)])
                return (r, Rescue.print(file, r.length), h.type.fileExtension(file))
            }
            var items: [RescueItem] = []
            for (h, result) in zip(batch, results) {
                guard let (r, print, ext) = result, !covered.overlaps(h.offset..<h.offset + 1) else { continue }
                let span = Span(offset: h.offset, length: r.length)
                var state: RescueItem.State
                switch r.verdict {
                case .whole: state = .complete
                case .outline, .unknown: state = .notChecked
                case .broken:
                    // Only what still shows something.
                    guard h.type == .jpeg || h.type == .png, r.length >= 8192 else { continue }
                    state = .damaged
                }
                if source.has(span.range) == false { state = .incomplete }
                if state == .complete { covered.insert(span) } else {
                    if doubtful.overlaps(h.offset..<h.offset + 1) { continue }
                    if state != .damaged { doubtful.insert(span) }
                }
                // The same start as a file that has a name. Nobody has looked at that one yet if it's read directly.
                if let named = starts[h.offset] {
                    if state != .complete { continue }
                    if isDirect, r.length <= named.size, !Rescue.isShort(r.length, of: named.size), FileType(name: named.name)?.fits(h.type) != false { continue }
                }
                // The same file again.
                if prints[print, default: []].contains(where: { isSame($0, [span], r.length) }) { continue }
                prints[print, default: []].append([span])
                let number = newID()
                let word = h.type.kind == .photo ? "Photo" : h.type.kind == .video ? "Video" : "File"
                items.append(RescueItem(id: number, kind: ext == "m4a" ? .other : h.type.kind, name: "\(r.date.map(Rescue.stamp) ?? "\(word) \(number)").\(ext)", folder: [], date: r.date,
                                        size: r.length, state: state, unnamed: true, place: .file([span]), guessed: true))
            }
            if !items.isEmpty { found(items) }
        }
    }

    // MARK: Items

    private func newID() -> Int { lock.withLock { nextID += 1; return nextID - 1 } }

    /// Of a file in a Linux folder. nil if it isn't one, or is encrypted.
    public func item(_ e: LinuxVolume.Entry, on v: LinuxVolume, in folder: [String]) -> RescueItem? {
        guard e.kind == .file, !e.isEncrypted else { return nil }
        let f = v.file(e, in: folder)
        var out = item(f, nil)
        if there(f.extents) == false { out.state = .incomplete }
        return out
    }

    /// All files in some folders, with those below them, and single files.
    public struct Collected: Sendable {
        public var items: [RescueItem] = []
        public var links = 0, others = 0, encrypted = 0
        /// Folders that couldn't be read in full.
        public var cut: [String] = []
        public var bytes: UInt64 = 0
        public var isStopped = false
    }
    /// `under`: the folders above, which become folders in the place where it's all saved.
    public func collect(_ entries: [LinuxVolume.Entry], on v: LinuxVolume, under: [String] = [], cancelled: () -> Bool = { false }, progress: (Int) -> Void = { _ in }) -> Collected {
        var out = Collected(), waiting = entries.reversed().map { (entry: $0, path: under) }, seen = Set<UInt32>()
        while let (e, path) = waiting.popLast() {
            if cancelled() { out.isStopped = true; break }
            switch e.kind {
            case .file:
                if let i = item(e, on: v, in: path) { out.items.append(i); out.bytes = min(out.bytes, 1 << 62) + i.size } else { out.encrypted += 1 }
                if out.items.count % 1000 == 0 { progress(out.items.count) }
            case .link: out.links += 1
            case .other: if e.isDamaged { out.cut.append((path + [e.name]).joined(separator: "/")) } else { out.others += 1 }
            case .folder:
                let own = e.inode == LinuxVolume.root.inode ? path : path + [e.name]
                // A folder is in only one other, unless the card is scrambled.
                guard seen.insert(e.inode).inserted, own.count - under.count <= LinuxVolume.deepest else { out.cut.append(own.joined(separator: "/")); continue }
                if e.isEncrypted { out.encrypted += 1; continue }
                let l = v.list(e, cancelled: cancelled)
                if l.isCut { out.cut.append(own.joined(separator: "/")) }
                waiting += l.entries.reversed().map { ($0, own) }
            }
        }
        return out
    }

    private func item(_ f: FoundFile, _ e: Examined?) -> RescueItem {
        RescueItem(id: newID(), kind: FileType.kind(ofName: f.name), name: f.name, folder: f.folder, date: e?.date ?? f.modified, size: f.size,
                   state: e?.state ?? (f.cut ? .incomplete : .notRead), deleted: f.deleted, place: .file(f.extents), guessed: f.guessed, zeros: f.zeros)
    }

    /// "2026-12-11 05.01.31", in local time, as Finder allows it in a name.
    public static func stamp(_ d: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        return String(format: "%04d-%02d-%02d %02d.%02d.%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    private func item(_ c: CameraCard.Clip) -> RescueItem {
        RescueItem(id: newID(), kind: .video, name: Rescue.name(c), folder: [], date: c.startDate, size: c.area.length, state: Rescue.state(c),
                   lowResolution: c.recording.lowResolution, seconds: c.seconds, place: .clip(c))
    }
    static func name(_ c: CameraCard.Clip) -> String { stamp(c.startDate) + (c.recording.lowResolution ? " low" : "") + ".mp4" }
    static func state(_ c: CameraCard.Clip) -> RescueItem.State { c.missing ? .incomplete : c.damaged ? .damaged : .complete }

    private func item(_ r: CameraCard.Recording) -> RescueItem {
        let seconds = r.start.flatMap { a in r.end.map { max(0, $0.timeIntervalSince(a)) } }
        return RescueItem(id: newID(), kind: .video, name: (r.start.map(Rescue.stamp) ?? "Recording \(r.slot)") + (r.lowResolution ? " low" : "") + ".mp4", folder: [], date: r.start,
                          size: r.area.length, state: .notRead, lowResolution: r.lowResolution, seconds: seconds, place: .recording(r))
    }

    var card: CameraCard? { camera }

    static func isCut(_ r: CameraCard.Recording, _ clips: [CameraCard.Clip]) -> Bool {
        guard let end = r.end, let last = clips.map(\.end).max() else { return false }
        return end.timeIntervalSince1970 - Double(last) / 1000 > 5
    }

    /// Keeps the order.
    static func parallel<A, B>(_ a: [A], _ body: (A) -> B) -> [B] {
        var out = [B?](repeating: nil, count: a.count)
        out.withUnsafeMutableBufferPointer { p in
            // Each round has its own place.
            nonisolated(unsafe) let p = p
            DispatchQueue.concurrentPerform(iterations: a.count) { p[$0] = body(a[$0]) }
        }
        return out.map { $0! }
    }
}
