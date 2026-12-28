// The kinds of files that can be told by their first bytes.

import Foundation

public enum FileKind: String, Codable, CaseIterable, Sendable { case photo, video, other }

enum FileType: String, CaseIterable {
    case jpeg, png, gif, bmp, tiff, webp, heic
    case mp4, avi, asf, mpeg
    case mp3, wav, aac
    case pdf, zip, ole

    /// Raw photos are TIFF inside, Word files are ZIP, and so on: what the start of the file can tell.
    enum Family { case jpeg, png, gif, bmp, tiff, riff, isoMedia, asf, mpeg, mp3, aac, pdf, zip, ole }
    var family: Family {
        switch self {
        case .jpeg: return .jpeg
        case .png: return .png
        case .gif: return .gif
        case .bmp: return .bmp
        case .tiff: return .tiff
        case .webp, .avi, .wav: return .riff
        case .heic, .mp4: return .isoMedia
        case .asf: return .asf
        case .mpeg: return .mpeg
        case .mp3: return .mp3
        case .aac: return .aac
        case .pdf: return .pdf
        case .zip: return .zip
        case .ole: return .ole
        }
    }

    /// Could a file with a name of this kind start like that? Some names are used for more than one.
    func fits(_ start: FileType) -> Bool {
        if family == start.family { return true }
        let alike: [Set<Family>] = [[.zip, .ole], [.mp3, .aac]]
        return alike.contains { $0.contains(family) && $0.contains(start.family) }
    }

    private static let extensions: [String: FileType] = [
        "jpg": .jpeg, "jpeg": .jpeg, "jpe": .jpeg, "thm": .jpeg, "mpo": .jpeg, "png": .png, "gif": .gif, "bmp": .bmp, "webp": .webp,
        "tif": .tiff, "tiff": .tiff, "cr2": .tiff, "nef": .tiff, "nrw": .tiff, "arw": .tiff, "sr2": .tiff, "dng": .tiff, "pef": .tiff, "srw": .tiff,
        "heic": .heic, "heif": .heic, "hif": .heic, "avif": .heic, "cr3": .heic,
        "mp4": .mp4, "m4v": .mp4, "mov": .mp4, "3gp": .mp4, "3g2": .mp4, "insv": .mp4, "m4a": .mp4, "lrv": .mp4,
        "avi": .avi, "wmv": .asf, "asf": .asf, "wma": .asf, "mpg": .mpeg, "mpeg": .mpeg, "vob": .mpeg,
        "mp3": .mp3, "wav": .wav, "aac": .aac, "pdf": .pdf,
        "zip": .zip, "docx": .zip, "xlsx": .zip, "pptx": .zip, "odt": .zip, "ods": .zip, "odp": .zip, "epub": .zip, "pages": .zip, "numbers": .zip, "key": .zip, "jar": .zip,
        "doc": .ole, "xls": .ole, "ppt": .ole, "msi": .ole, "msg": .ole,
    ]
    /// The kinds by name that macsmart can't check.
    private static let otherPhotos: Set<String> = ["orf", "rw2", "raf", "x3f", "psd", "jp2", "insp"]
    private static let otherVideos: Set<String> = ["mkv", "webm", "mts", "m2ts", "ts", "flv", "dv", "mxf"]

    init?(name: String) {
        guard let dot = name.lastIndex(of: "."), let t = FileType.extensions[name[name.index(after: dot)...].lowercased()] else { return nil }
        self = t
    }

    /// From the first bytes: 32 are enough.
    init?(start b: [UInt8]) {
        guard let t = b.withUnsafeBytes({ FileType.at($0, 0) }) else { return nil }
        self = t
    }

    static func at(_ b: UnsafeRawBufferPointer, _ i: Int) -> FileType? {
        guard i + 32 <= b.count else { return nil }
        func has(_ at: Int, _ t: StaticString) -> Bool { memcmp(b.baseAddress! + i + at, t.utf8Start, t.utf8CodeUnitCount) == 0 }
        switch b[i] {
        case 0xFF:
            if b[i + 1] == 0xD8, b[i + 2] == 0xFF, b[i + 3] >= 0xC0, b[i + 3] != 0xFF { return .jpeg }
            if b[i + 1] & 0xF6 == 0xF0, b[i + 2] >> 2 & 15 < 13 { return .aac }
            return MP3.frameLength(b[i], b[i + 1], b[i + 2]) != nil ? .mp3 : nil
        case 0x89: return b[i + 1] == 0x50 && b[i + 2] == 0x4E && b[i + 3] == 0x47 && b[i + 4] == 0x0D && b[i + 5] == 0x0A ? .png : nil
        case 0x47: return has(0, "GIF87a") || has(0, "GIF89a") ? .gif : nil
        case 0x42:
            // "BM" alone is too common a start.
            return has(0, "BM") && b[i + 6] == 0 && b[i + 7] == 0 && b[i + 8] == 0 && b[i + 9] == 0 && b[i + 14] == 40 && b[i + 15] == 0 && b[i + 26] == 1 ? .bmp : nil
        case 0x49:
            if has(0, "ID3"), b[i + 3] < 5, b[i + 6] | b[i + 7] | b[i + 8] | b[i + 9] < 0x80 { return .mp3 }
            return b[i + 1] == 0x49 && b[i + 2] == 0x2A && b[i + 3] == 0 ? .tiff : nil
        case 0x4D: return b[i + 1] == 0x4D && b[i + 2] == 0 && b[i + 3] == 0x2A ? .tiff : nil
        case 0x52:
            guard has(0, "RIFF") else { return nil }
            return has(8, "AVI ") ? .avi : has(8, "WAVE") ? .wav : has(8, "WEBP") ? .webp : nil
        case 0x25: return has(0, "%PDF-") ? .pdf : nil
        case 0x50: return b[i + 1] == 0x4B && b[i + 2] == 3 && b[i + 3] == 4 ? .zip : nil
        case 0xD0: return b[i + 1] == 0xCF && b[i + 2] == 0x11 && b[i + 3] == 0xE0 && b[i + 4] == 0xA1 && b[i + 5] == 0xB1 ? .ole : nil
        case 0x30: return b[i + 1] == 0x26 && b[i + 2] == 0xB2 && b[i + 3] == 0x75 && b[i + 4] == 0x8E && b[i + 5] == 0x66 ? .asf : nil
        case 0:
            if b[i + 1] == 0, b[i + 2] == 1, b[i + 3] == 0xBA { return .mpeg }
            if has(4, "ftyp") {
                for t in ["heic", "heix", "hevc", "mif1", "msf1", "avif", "crx "] as [StaticString] where has(8, t) { return .heic }
                return .mp4
            }
            // Old QuickTime files have no "ftyp".
            return has(4, "moov") || has(4, "wide") ? .mp4 : nil
        default: return nil
        }
    }

    var kind: FileKind {
        switch self {
        case .jpeg, .png, .gif, .bmp, .tiff, .webp, .heic: return .photo
        case .mp4, .avi, .asf, .mpeg: return .video
        case .mp3, .wav, .aac, .pdf, .zip, .ole: return .other
        }
    }

    static func kind(ofName name: String) -> FileKind {
        let ext = name.split(separator: ".").last.map { $0.lowercased() } ?? ""
        if ["m4a", "wma"].contains(ext) { return .other }
        return FileType(name: name)?.kind ?? (otherPhotos.contains(ext) ? .photo : otherVideos.contains(ext) ? .video : .other)
    }

    /// For a file that was found without a name. `s` is the file.
    func fileExtension(_ s: ByteSource) -> String {
        let head = s.window(offset: 0, length: 1 << 16).bytes
        switch self {
        case .mp4: return head.matches(8, "qt  ") || !head.matches(4, "ftyp") ? "mov" : head.matches(8, "M4A ") ? "m4a" : "mp4"
        case .heic: return head.matches(8, "crx ") ? "cr3" : head.matches(8, "avif") ? "avif" : "heic"
        case .tiff:
            if head.matches(8, "CR") { return "cr2" }
            return head.firstIndex(of: Array("NIKON CORPORATION".utf8)) != nil ? "nef" : head.firstIndex(of: Array("SONY".utf8)) != nil ? "arw" : "tif"
        case .zip:
            // Office files say what they are in the names of their parts, and those are also at the end.
            let tail = s.window(offset: s.size > 1 << 16 ? s.size - (1 << 16) : 0, length: Int(min(s.size, 1 << 16))).bytes
            for (part, ext) in [("word/", "docx"), ("xl/", "xlsx"), ("ppt/", "pptx"), ("mimetypeapplication/epub", "epub"), ("mimetypeapplication/vnd.oasis.opendocument.text", "odt")] {
                if head.firstIndex(of: Array(part.utf8)) != nil || tail.firstIndex(of: Array(part.utf8)) != nil { return ext }
            }
            return "zip"
        default: return fileExtension
        }
    }

    private var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .tiff: return "tif"
        case .asf: return "wmv"
        case .mpeg: return "mpg"
        case .ole: return "doc"
        default: return rawValue
        }
    }
}

/// A file's bytes in one stretch, wherever on the device they are.
final class ExtentSource: ByteSource {
    let source: ByteSource
    let extents: [Span]
    let size: UInt64
    /// Where the extents end. After that, it's zeros.
    private let filled: UInt64
    private var starts: [UInt64] = []

    init(_ source: ByteSource, _ extents: [Span], zeros: UInt64 = 0) {
        self.source = source
        self.extents = extents
        var at: UInt64 = 0
        for e in extents { starts.append(at); at += e.length }
        filled = at
        size = at + zeros
    }

    /// Where the hole ends that this place is in.
    func afterHole(_ offset: UInt64) -> UInt64? {
        guard offset < filled else { return nil }
        let i = index(offset)
        return extents[i].isHole ? starts[i] + extents[i].length : nil
    }
    private func index(_ offset: UInt64) -> Int {
        var low = 0, high = starts.count - 1
        while low < high { let mid = (low + high + 1) / 2; if starts[mid] <= offset { low = mid } else { high = mid - 1 } }
        return low
    }

    func read(_ offset: UInt64, _ length: Int) -> Reading {
        guard length > 0 else { return .data([]) }
        guard offset <= size, UInt64(length) <= size - offset else { return .unreadable }
        guard offset < filled else { return .data([UInt8](repeating: 0, count: length)) }
        var out: [UInt8] = [], at = offset, i = index(offset)
        let end = min(filled, offset + UInt64(length))
        while at < end {
            let inside = at - starts[i], n = min(extents[i].length - inside, end - at)
            switch extents[i].isHole ? .data([UInt8](repeating: 0, count: Int(n))) : source.read(extents[i].offset + inside, Int(n)) {
            case .data(let d): if out.isEmpty { out = d } else { out += d }
            case let other: return other
            }
            at += n
            i += 1
        }
        if out.count < length { out += [UInt8](repeating: 0, count: length - out.count) }
        return .data(out)
    }
}
