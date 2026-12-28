// Puts files where the user wants them. Never over one that is there, and never outside the chosen folder,
// whatever a scrambled card says the file is called.

import Darwin
import Foundation

extension Rescue {
    public struct Saved: Sendable {
        public var item: Int
        public var url: URL
        public var state: RescueItem.State
    }
    public struct SaveResult: Sendable {
        public var saved: [Saved] = []
        /// Single files that didn't work out. `item`: names aren't unique.
        public var failed: [(item: Int, name: String, problem: SaveProblem)] = []
        /// Why it ended early, and at which file. Some clips of a recording may be saved by then.
        public var ended: (item: Int, name: String, problem: SaveProblem)?
        /// Camera recordings that end earlier than the card's index says.
        public var cut = 0
        init(saved: [Saved] = [], failed: [(item: Int, name: String, problem: SaveProblem)] = [], ended: (item: Int, name: String, problem: SaveProblem)? = nil) {
            self.saved = saved
            self.failed = failed
            self.ended = ended
        }
    }

    /// Reads each item once, checks what came out, and puts damaged and incomplete ones in a folder of their own.
    public func save(_ items: [RescueItem], to folder: URL, cancelled: () -> Bool = { false }, progress: (_ done: Int, _ bytes: UInt64) -> Void = { _, _ in }) -> SaveResult {
        var out = SaveResult(), bytes: UInt64 = 0
        for (i, item) in items.enumerated() {
            progress(i, bytes)
            if cancelled() { out.ended = (item.id, item.name, .stopped); break }
            do {
                switch item.place {
                case .file(let extents):
                    let r = try saveFile(item, extents, to: folder, cancelled: cancelled) { progress(i, bytes + $0) }
                    out.saved.append(r)
                case .clip(let c):
                    out.saved.append(try saveClip(item, c, to: folder, cancelled: cancelled))
                case .recording(let r):
                    card?.vanished = false
                    let clips = card?.clips(in: r, cancelled: cancelled) ?? []
                    if isDirect, card?.vanished == true { throw SaveProblem.gone }
                    // The last clip was still being read.
                    if cancelled() { throw SaveProblem.stopped }
                    if clips.isEmpty { throw SaveProblem.nothingThere }
                    for c in clips { out.saved.append(try saveClip(item, c, to: folder, cancelled: cancelled)) }
                    // If it ended before this, the recording comes again with the rest.
                    if Rescue.isCut(r, clips) { out.cut += 1 }
                }
            } catch let p as SaveProblem {
                // These would only happen again with the next one.
                if [.diskFull, .stopped, .gone].contains(p) { out.ended = (item.id, item.name, p); break }
                out.failed.append((item.id, item.name, p))
            } catch {
                out.failed.append((item.id, item.name, .system(error.localizedDescription)))
            }
            bytes += item.size
        }
        progress(items.count, bytes)
        return out
    }

    private func saveFile(_ item: RescueItem, _ extents: [Span], to folder: URL, cancelled: () -> Bool, progress: (UInt64) -> Void) throws -> Saved {
        let draft = try NewFile(Rescue.draft(in: folder))
        defer { draft.discard() }
        var missing = false
        if extents.isEmpty, item.size > item.zeros, item.state == .incomplete { throw SaveProblem.nowhere }
        for e in extents {
            if e.isHole {
                try draft.skip(e.length)
                progress(draft.length)
                continue
            }
            var at = e.offset
            while at < e.end {
                if cancelled() { throw SaveProblem.stopped }
                let n = Int(min(1 << 20, e.end - at)), w = source.window(offset: at, length: n)
                if w.gone, isDirect { throw SaveProblem.gone }
                missing = missing || w.missing
                try draft.append(w.bytes)
                at += UInt64(n)
                progress(draft.length)
            }
        }
        var zeros = item.zeros
        while zeros > 0 {
            if cancelled() { throw SaveProblem.stopped }
            let n = min(1 << 20, zeros)
            try draft.append([UInt8](repeating: 0, count: Int(n)))
            zeros -= n
            progress(draft.length)
        }
        try draft.finish(modified: item.date)
        var state = item.state
        if missing { state = .incomplete } else if state == .notRead {
            // It was read once. What is looked at now is the file on the Mac.
            guard let written = try? DeviceCopy.open(draft.url, asIs: true) else { throw SaveProblem.system("could not read it back") }
            state = Rescue.examine(written, name: item.name, size: item.size, guessed: item.guessed, deleted: item.deleted, cut: false, there: true).state
        }
        return Saved(item: item.id, url: try Rescue.place(draft.url, item.unnamed ? ["Without a Name"] : item.folder, item.name, state, in: folder), state: state)
    }

    private func saveClip(_ item: RescueItem, _ c: CameraCard.Clip, to folder: URL, cancelled: () -> Bool) throws -> Saved {
        guard let card else { throw SaveProblem.noPicture }
        let draft = Rescue.draft(in: folder)
        card.vanished = false
        try MP4.write(c, from: card, to: draft, cancelled: cancelled)
        if isDirect, card.vanished { unlink(draft.path); throw SaveProblem.gone }
        let state = Rescue.state(c)
        return Saved(item: item.id, url: try Rescue.place(draft, c.recording.lowResolution ? ["Low Resolution"] : [], Rescue.name(c), state, in: folder), state: state)
    }

    private static func draft(in folder: URL) -> URL { folder.appendingPathComponent(".macsmart-\(UUID().uuidString).partial") }

    /// Gives a finished file its name and its folder.
    static func place(_ draft: URL, _ path: [String], _ name: String, _ state: RescueItem.State, in folder: URL) throws -> URL {
        do {
            var dir = folder
            for part in (state == .damaged || state == .incomplete ? ["Damaged"] : []) + path.prefix(LinuxVolume.deepest) { dir = try directory(clean(part), in: dir) }
            let name = clean(name), dot = name.dropFirst().lastIndex(of: ".") ?? name.endIndex
            for n in 1..<100_000 {
                let url = dir.appendingPathComponent(n == 1 ? name : "\(name[..<dot]) \(n)\(name[dot...])")
                // Takes the name first, which fails if there is such a file, and then moves over its own empty one.
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
                if fd < 0 {
                    if errno == EEXIST { continue }
                    throw SaveProblem.current()
                }
                close(fd)
                guard rename(draft.path, url.path) == 0 else { let p = SaveProblem.current(); unlink(url.path); throw p }
                return url
            }
            throw SaveProblem.exists
        } catch {
            unlink(draft.path)
            throw error
        }
    }

    private static func directory(_ name: String, in parent: URL) throws -> URL {
        for n in 1..<1000 {
            let url = parent.appendingPathComponent(n == 1 ? name : "\(name) \(n)")
            if mkdir(url.path, 0o755) == 0 { return url }
            guard errno == EEXIST else { throw SaveProblem.current() }
            // A link could lead anywhere, so it doesn't count as a folder.
            var st = stat()
            if lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR { return url }
        }
        throw SaveProblem.exists
    }

    /// One part of a path: no slashes, no "..", nothing invisible, and not too long.
    public static func clean(_ part: String) -> String {
        var s = String(String.UnicodeScalarView(part.unicodeScalars.map { u in
            u == "/" || u == ":" || u == "\\" || CharacterSet.controlCharacters.contains(u) || CharacterSet.illegalCharacters.contains(u) ? "_" : u
        }))
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s.allSatisfy({ $0 == "." }) { return "_" }
        guard s.utf8.count > 200 else { return s }
        let dot = s.dropFirst().lastIndex(of: ".").flatMap { s[$0...].utf8.count <= 20 ? $0 : nil } ?? s.endIndex
        let ext = s[dot...]
        var base = s[..<dot]
        while base.utf8.count + ext.utf8.count > 200 { base = base.dropLast() }
        return base + String(ext)
    }
}
