// Images of disks that aren't raw. Searched as they are, they would look like a card with nothing on it.

import Foundation

public struct PackedImage {
    /// What it is, and what to do about it.
    let advice: String
    /// For the Terminal, if one command does it.
    var command: String?

    /// nil: nothing speaks against its being raw. `tail`: its last 512 bytes.
    init?(_ url: URL, isFolder: Bool = false, head: [UInt8] = [], tail: [UInt8] = []) {
        let name = url.lastPathComponent, path = PackedImage.quoted(url.path)
        func starts(_ b: [UInt8]) -> Bool { head.starts(with: b) }
        func starts(_ s: String, _ b: [UInt8] = []) -> Bool { starts(Array(s.utf8) + b) }

        let isEncrypted = starts("encrcdsa")
        if isEncrypted || starts("sprs") || tail.starts(with: Array("koly".utf8)) || isFolder && url.pathExtension.lowercased() == "sparsebundle" {
            let raw = url.deletingPathExtension().path + " raw"
            advice = "\(name) is \(isEncrypted ? "an encrypted disk image" : "a disk image that macOS packed"), and macsmart needs a raw one. "
                + "This makes one, named \(URL(fileURLWithPath: raw).lastPathComponent).cdr\(isEncrypted ? ", and asks for the password" : "")"
            command = "hdiutil convert \(path) -format UDTO -o \(PackedImage.quoted(raw))"
        } else if starts("shdw") {
            let raw = url.deletingPathExtension().path + " raw.dmg"
            advice = "\(name) is a disk image that macOS packed (ASIF), and macsmart needs a raw one. This makes one, named \(URL(fileURLWithPath: raw).lastPathComponent)"
            command = "diskutil image create from --format RAW \(path) \(PackedImage.quoted(raw))"
        } else if starts("EVF", [9, 13, 10, 255, 0]) {
            let raw = url.deletingPathExtension().path + " raw"
            advice = "\(name) is a forensic image (EnCase), and macsmart needs a raw one. ewfexport makes one; it comes with libewf, which Homebrew has"
            command = "ewfexport -f raw -t \(PackedImage.quoted(raw)) \(path)"
        } else if starts("LVF", [9, 13, 10, 255, 0]) || starts("EVF2", [13, 10, 129, 0]) || starts("LEF2", [13, 10, 129, 0]) {
            advice = "\(name) is a forensic image (EnCase), and macsmart needs a raw one. Export it as raw, or \"dd\", with the program that made it"
        } else if starts([0x1F, 0x8B, 8]) {
            advice = "\(name) is compressed. Unpack it, then open the image that comes out"
            command = "gunzip -k \(path)"
        } else if starts("BZh"), head.dropFirst(4).starts(with: [0x31, 0x41, 0x59, 0x26, 0x53, 0x59]) {
            advice = "\(name) is compressed. Unpack it, then open the image that comes out"
            command = "bunzip2 -k \(path)"
        } else if starts("KDMV") || starts("# Disk DescriptorFile") || starts("QFI", [0xFB]) || starts("vhdxfile") || starts("conectix")
                    || head.dropFirst(64).starts(with: [0x7F, 0x10, 0xDA, 0xBE]) {
            let raw = url.deletingPathExtension().path + " raw.img"
            advice = "\(name) is the disk of a virtual machine, and macsmart needs a raw image. qemu-img makes one; it comes with QEMU, which Homebrew has"
            command = "qemu-img convert -O raw \(path) \(PackedImage.quoted(raw))"
        } else if PackedImage.archives.contains(where: { starts($0) }) {
            advice = "\(name) is compressed. Unpack it, then open the image that comes out"
        } else {
            return nil
        }
    }

    /// xz, zip, 7z, zstd, lz4 and RAR.
    private static let archives: [[UInt8]] = [
        [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0], [0x50, 0x4B, 3, 4], [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], [0x28, 0xB5, 0x2F, 0xFD], [0x04, 0x22, 0x4D, 0x18],
        [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07],
    ]

    /// For a shell, whatever is in it.
    public static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
