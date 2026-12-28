// A copy of a device in a file, whole or in part, and the map of what is in it. It is also how a device is
// read directly: then the copy is only of what was needed so far, and the rest comes from the device.

import Darwin
import Foundation

public final class DeviceCopy: ByteSource, @unchecked Sendable {
    public let url: URL
    public var size: UInt64 { lock.withLock { state.size } }
    public var map: CopyMap { lock.withLock { state } }

    /// Around the state, and never held while the device is asked: a failing one can take minutes to answer.
    private let lock = NSLock()
    /// Around everything that asks the device, so that no two ask for the same thing.
    private let asking = NSLock()
    private var state: CopyMap
    private var fd: Int32
    private var hasMap: Bool
    private var live: ByteSource?
    /// How much to keep of what is read directly.
    public let limit: UInt64
    /// Stretches that turned out to be empty, and which of them are holes in the file by now.
    private var blank = SpanSet(), punched = SpanSet()

    public struct Problem: Error, CustomStringConvertible, LocalizedError {
        public let description: String
        /// What would help, for the Terminal.
        public var command: String?
        public var errorDescription: String? { description }
    }

    private init(url: URL, fd: Int32, map: CopyMap, hasMap: Bool, live: ByteSource?, limit: UInt64) {
        self.url = url
        self.fd = fd
        state = map
        self.hasMap = hasMap
        self.live = live
        self.limit = limit
    }

    public static func mapURL(for image: URL) -> URL { URL(fileURLWithPath: image.path + ".macsmart") }

    /// A new, empty copy. `live`: the device, to read what isn't in the copy.
    public static func create(at url: URL, device: CopyMap.Device, size: UInt64, live: ByteSource? = nil, limit: UInt64 = .max) throws -> DeviceCopy {
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw Problem(description: errno == EEXIST ? "\(url.lastPathComponent) exists already" : "could not create \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        let copy = DeviceCopy(url: url, fd: fd, map: CopyMap(device: device, size: size), hasMap: true, live: live, limit: limit)
        guard copy.saveMap() else {
            copy.close()
            unlink(url.path)
            throw Problem(description: "could not write beside \(url.lastPathComponent)")
        }
        return copy
    }

    /// An earlier copy, or any disk image. Without a map of ours, all of it counts as read.
    /// `asIs`: any file, whatever it looks like. Otherwise it has to be a raw image.
    public static func open(_ url: URL, live: ByteSource? = nil, limit: UInt64 = .max, asIs: Bool = false) throws -> DeviceCopy {
        if !asIs, url.pathExtension == "macsmart" {
            throw Problem(description: "\(url.lastPathComponent) only says which parts of a copy are good. Open \(url.deletingPathExtension().lastPathComponent) instead")
        }
        var mapFile: Data?
        do { mapFile = try Data(contentsOf: mapURL(for: url)) } catch let e as CocoaError where e.code == .fileReadNoSuchFile {} catch {
            throw Problem(description: "could not read \(mapURL(for: url).lastPathComponent), which says which parts of the copy are good: \(error.localizedDescription)")
        }
        let fd = Darwin.open(url.path, (mapFile == nil ? O_RDONLY : O_RDWR) | O_CLOEXEC)
        guard fd >= 0 else { throw Problem(description: "could not open \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            if st.st_mode & S_IFMT == S_IFDIR, let p = PackedImage(url, isFolder: true) { throw Problem(description: p.advice, command: p.command) }
            throw Problem(description: "\(url.lastPathComponent) is not a file")
        }
        if let mapFile {
            guard let map = try? JSONDecoder().decode(CopyMap.self, from: mapFile), map.schemaVersion == 1 else {
                Darwin.close(fd)
                throw Problem(description: "the notes beside \(url.lastPathComponent) can't be read, so it isn't clear which parts of the copy are good. Remove \(mapURL(for: url).lastPathComponent) to use the copy as if all of it were")
            }
            return DeviceCopy(url: url, fd: fd, map: map, hasMap: true, live: live, limit: limit)
        }
        guard st.st_size > 0 || asIs else {
            Darwin.close(fd)
            throw Problem(description: "\(url.lastPathComponent) is empty")
        }
        func bytes(at offset: off_t) -> [UInt8] {
            var b = [UInt8](repeating: 0, count: 512)
            let n = pread(fd, &b, 512, offset)
            return Array(b.prefix(max(0, n)))
        }
        if !asIs, let p = PackedImage(url, head: bytes(at: 0), tail: bytes(at: max(0, st.st_size - 512))) {
            Darwin.close(fd)
            throw Problem(description: p.advice, command: p.command)
        }
        var map = CopyMap(device: .init(name: url.lastPathComponent, kind: "disk image", key: nil), size: UInt64(st.st_size))
        map.done.insert(0..<map.size)
        map.frontier = map.size
        return DeviceCopy(url: url, fd: fd, map: map, hasMap: false, live: nil, limit: .max)
    }

    deinit { close() }

    public func close() {
        _ = saveMap()
        lock.withLock {
            guard fd >= 0 else { return }
            // Empty areas at the end were never written, and the image has the size of the device.
            if hasMap { ftruncate(fd, off_t(state.size)) }
            Darwin.close(fd)
            fd = -1
            live = nil
        }
    }

    public func markMixed() { lock.withLock { state.isMixed = true }; _ = saveMap() }
    public func markComesBack() { lock.withLock { state.comesBack = true }; _ = saveMap() }

    /// Every byte is in it, all from one time, so it is as good as the device, for any program.
    public var isWhole: Bool { lock.withLock { state.done.contains(0..<state.size) && !state.isMixed } }

    /// Ends a whole copy as a plain image: the notes beside it have nothing more to say. false, and the notes stay,
    /// if something is missing.
    public func finishAsImage() -> Bool {
        guard isWhole else { return false }
        close()
        lock.withLock { hasMap = false }
        return unlink(DeviceCopy.mapURL(for: url).path) == 0 || errno == ENOENT
    }

    /// Another connection to the same device, after it was plugged in again; or none.
    public func reconnect(_ source: ByteSource?) { lock.withLock { live = source } }

    // MARK: Copying

    /// Copies what is missing. See `Copier` for the order.
    public func fill(from source: ByteSource, tryingAgain: Bool = false, cancelled: () -> Bool = { false }, progress: (Copier.Progress) -> Void = { _ in }) -> Copier.Ending {
        var working = map
        var saved = ProcessInfo.processInfo.systemUptime
        let ending = Copier.run(from: source, map: &working, tryingAgain: tryingAgain, write: { [self] at, bytes in lock.withLock { store(at, bytes) } }, cancelled: cancelled) { p in
            progress(p)
        } checkpoint: { [self] m in
            let now = ProcessInfo.processInfo.systemUptime
            guard now - saved > 2 else { return }
            saved = now
            lock.withLock {
                state = m
                punchHoles(all: false)
            }
            _ = saveMap()
        }
        lock.withLock {
            state = working
            if hasMap, fd >= 0 {
                ftruncate(fd, off_t(state.size))
                punchHoles(all: true)
            }
        }
        return saveMap() ? ending : ending == .finished ? .writeFailed : ending
    }

    /// Leaves out what is empty, where the disk allows files with holes. Lock held.
    private func store(_ offset: UInt64, _ bytes: [UInt8]) -> Copier.Written {
        let grain = 1 << 14
        blank.remove(offset..<offset + UInt64(bytes.count))
        return bytes.withUnsafeBytes { all in
            var at = 0
            while at < all.count {
                // Stretches that hold something, and the gaps between them.
                let blank = DeviceCopy.isZero(all, at..<min(at + grain, all.count))
                var end = min(at + grain, all.count)
                while end < all.count, DeviceCopy.isZero(all, end..<min(end + grain, all.count)) == blank { end = min(end + grain, all.count) }
                if blank {
                    self.blank.insert(offset + UInt64(at)..<offset + UInt64(end))
                } else {
                    while at < end {
                        let n = pwrite(fd, all.baseAddress! + at, end - at, off_t(offset) + off_t(at))
                        if n > 0 { at += n; continue }
                        if n < 0 && errno == EINTR { continue }
                        return errno == ENOSPC || errno == EDQUOT ? .noSpace : errno == EFBIG ? .tooLarge : .failed
                    }
                }
                at = end
            }
            return .ok
        }
    }

    /// macOS fills a hole when something is written in the middle of it, so empty stretches are taken out
    /// again afterwards. Where the disk can't do that, the copy just takes up more room. Lock held.
    private func punchHoles(all: Bool) {
        guard hasMap, fd >= 0 else { return }
        fsync(fd)
        var holes = blank
        if all { for g in state.done.gaps(in: 0..<state.size) { holes.insert(g) } }
        let block: UInt64 = 4096, end = UInt64(max(0, lseek(fd, 0, SEEK_END)))
        for s in holes.spans {
            for r in all ? [s.range] : punched.gaps(in: s.range) {
                let from = (r.lowerBound + block - 1) / block * block, to = min(r.upperBound, end) / block * block
                guard from < to else { continue }
                var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(from), fp_length: off_t(to - from))
                guard fcntl(fd, F_PUNCHHOLE, &hole) == 0 else { return }
                punched.insert(from..<to)
            }
        }
    }

    private static func isZero(_ b: UnsafeRawBufferPointer, _ r: Range<Int>) -> Bool {
        guard r.count > 0, b[r.lowerBound] == 0 else { return r.isEmpty }
        return memcmp(b.baseAddress! + r.lowerBound, b.baseAddress! + r.lowerBound + 1, r.count - 1) == 0
    }

    /// The bytes first, then the note that they are there.
    private func saveMap() -> Bool {
        lock.withLock {
            guard hasMap, fd >= 0 else { return true }
            fsync(fd)
            guard let data = try? JSONEncoder().encode(state) else { return false }
            let final = DeviceCopy.mapURL(for: url).path, draft = final + ".new"
            unlink(draft)
            let m = Darwin.open(draft, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard m >= 0 else { return false }
            let ok = writeAll(m, Array(data)) && fsync(m) == 0
            Darwin.close(m)
            guard ok, rename(draft, final) == 0 else { unlink(draft); return false }
            return true
        }
    }

    // MARK: Reading

    public func read(_ offset: UInt64, _ length: Int) -> Reading {
        guard length > 0 else { return .data([]) }
        let (end, overflow) = offset.addingReportingOverflow(UInt64(length))
        guard !overflow else { return .unreadable }
        let range = offset..<end
        if let r = lock.withLock({ known(range) }) { return r }
        return asking.withLock {
            // Somebody else may have asked for it just now.
            if let r = lock.withLock({ known(range) }) { return r }
            guard let live = lock.withLock({ self.live }) else { return .gone }
            let grain = Copier.piece, wide = offset / grain * grain..<min(size, (end + grain - 1) / grain * grain)
            var fresh: [(UInt64, [UInt8])] = []
            for gap in lock.withLock({ state.done.union(state.unreadable).union(state.failed).gaps(in: wide) }) {
                var at = gap.lowerBound
                while at < gap.upperBound {
                    let r = at..<min(gap.upperBound, at + Copier.chunk)
                    at = r.upperBound
                    switch live.read(r.lowerBound, Int(r.upperBound - r.lowerBound)) {
                    case .data(let d): keep(r, d, &fresh)
                    case .gone: return .gone
                    case .unreadable:
                        // Find the pieces that fail, once, and remember them.
                        var small = r.lowerBound
                        while small < r.upperBound {
                            let p = small..<min(r.upperBound, (small / grain + 1) * grain)
                            small = p.upperBound
                            switch r.upperBound - r.lowerBound <= grain ? .unreadable : live.read(p.lowerBound, Int(p.upperBound - p.lowerBound)) {
                            case .data(let d): keep(p, d, &fresh)
                            case .gone: return .gone
                            case .unreadable: lock.withLock { state.failed.insert(p) }
                            }
                        }
                    }
                }
            }
            return lock.withLock { state.failed.overlaps(range) ? .unreadable : content(range, fresh) }
        }
    }

    /// What can be said without the device. nil: it has to be asked. Lock held.
    private func known(_ r: Range<UInt64>) -> Reading? {
        guard r.upperBound <= state.size else { return .unreadable }
        if state.done.contains(r) { return content(r, []) }
        if state.unreadable.overlaps(r) || state.failed.overlaps(r) { return .unreadable }
        return live == nil ? .gone : nil
    }

    /// From the file, but for what didn't go into it. Lock held.
    private func content(_ r: Range<UInt64>, _ fresh: [(UInt64, [UInt8])]) -> Reading {
        let length = Int(r.upperBound - r.lowerBound)
        var out = [UInt8](repeating: 0, count: length), done = 0
        while done < length {
            let n = out.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, length - done, off_t(r.lowerBound) + off_t(done)) }
            if n > 0 { done += n } else if n == 0 { break } else if errno != EINTR { return .unreadable }
        }
        for (at, d) in fresh {
            let from = max(at, r.lowerBound), to = min(at + UInt64(d.count), r.upperBound)
            guard from < to else { continue }
            out.replaceSubrange(Int(from - r.lowerBound)..<Int(to - r.lowerBound), with: d[Int(from - at)..<Int(to - at)])
        }
        return .data(out)
    }

    public func has(_ range: Range<UInt64>) -> Bool? {
        lock.withLock {
            if state.done.contains(range) { return true }
            return live == nil || range.upperBound > state.size || state.unreadable.overlaps(range) || state.failed.overlaps(range) ? false : nil
        }
    }

    private func keep(_ r: Range<UInt64>, _ d: [UInt8], _ fresh: inout [(UInt64, [UInt8])]) {
        let kept = lock.withLock { () -> Bool in
            guard state.done.total + UInt64(d.count) <= limit, store(r.lowerBound, d) == .ok else { return false }
            state.done.insert(r)
            return true
        }
        if !kept { fresh.append((r.lowerBound, d)) }
    }
}

/// Bytes, with zeros where some could not be had.
public struct Window: Sendable {
    public var bytes: [UInt8]
    public var missing: Bool
    /// Part of it is missing because the device is gone, or was never read: later it may be there.
    public var gone: Bool
}

extension ByteSource {
    /// As much as there is of a stretch. Also takes one that reaches past the end.
    public func window(offset: UInt64, length: Int) -> Window {
        var w = Window(bytes: [], missing: false, gone: false)
        guard length > 0 else { return w }
        let there = offset < size ? Int(min(UInt64(length), size - offset)) : 0
        if there > 0 {
            switch read(offset, there) {
            case .data(let d): w.bytes = d
            case .gone, .unreadable:
                w.bytes = [UInt8](repeating: 0, count: there)
                let grain = Copier.piece, end = offset + UInt64(there)
                var at = offset
                while at < end {
                    let next = min(end, (at / grain + 1) * grain)
                    switch read(at, Int(next - at)) {
                    case .data(let d): w.bytes.replaceSubrange(Int(at - offset)..<Int(next - offset), with: d)
                    case .unreadable: w.missing = true
                    case .gone: w.missing = true; w.gone = true
                    }
                    at = next
                }
            }
        }
        if there < length {
            w.bytes += [UInt8](repeating: 0, count: length - there)
            w.missing = true
        }
        return w
    }
}
