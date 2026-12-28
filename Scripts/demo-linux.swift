// Makes the image of a small Linux card with a home folder on it, for the demo mode:
//
//   swift Scripts/demo-linux.swift .build/demo-linux.img
//
// Everything in it is made up. The big files are only sizes: what they hold is a hole.

import Foundation

func die(_ s: String) -> Never { FileHandle.standardError.write(Data(("error: " + s + "\n").utf8)); exit(1) }
guard CommandLine.arguments.count == 2 else { die("usage: swift Scripts/demo-linux.swift FILE") }
let target = URL(fileURLWithPath: CommandLine.arguments[1])
if FileManager.default.fileExists(atPath: target.path) { die("\(target.path) exists already") }

indirect enum Node { case folder([(String, Node)]), text(String), size(Int), link(String) }

let home: Node = .folder([
    ("Documents", .folder([("Invoice 2026-03.pdf", .size(184_220)), ("Seed list.ods", .size(28_912))])),
    ("Pictures", .folder([("greenhouse-1.jpg", .size(3_411_020)), ("greenhouse-2.jpg", .size(3_920_114))])),
    ("greenhouse", .folder([("main.py", .text("print(\"hello, tomatoes\")\n")), ("readings.csv", .size(812_400))])),
    ("backup.sh", .text("#!/bin/sh\nrsync -a ~/greenhouse /mnt/shelf\n")),
    ("door-sensor.py", .size(6_204)),
    ("notes.txt", .text("Water on Tuesdays.\nThe left fan sticks. Tap it.\n")),
    ("timelapse.mp4", .size(612_330_118)),
    ("webcam", .link("/var/lib/webcam")),
    ("wiring.png", .size(944_108)),
    (".bash_history", .size(9_120)), (".bashrc", .size(3_523)), (".config", .folder([("settings", .text("quiet=yes\n"))])), (".profile", .size(807)),
])
let top: Node = .folder([
    ("bin", .link("usr/bin")), ("boot", .folder([])), ("dev", .folder([])), ("etc", .folder([("hostname", .text("greenhouse\n")), ("hosts", .text("127.0.0.1 localhost\n"))])),
    ("home", .folder([("pi", home)])), ("usr", .folder([("bin", .folder([])), ("share", .folder([]))])), ("var", .folder([("lib", .folder([])), ("log", .folder([("syslog", .size(1_204_331))]))])),
])

// ext2 with blocks of 1 KB in one group: superblock 1, table 2, maps 3 and 4, 128 inodes from 5, all else from 40.
let blocks = 8192, inodes = 128
var b = [UInt8](repeating: 0, count: blocks * 1024), nextBlock = 40, nextInode = 12
func number(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } }
func put(_ at: Int, _ x: [UInt8]) { b.replaceSubrange(at..<at + x.count, with: x) }
func inode(_ n: Int, mode: Int, size: Int, block: Int) {
    guard n <= inodes, nextBlock < blocks else { die("too much for this small card") }
    let at = 5 * 1024 + (n - 1) * 256, date = 1_781_000_000 - n * 412_345
    put(at, number(mode, 2)); put(at + 4, number(size, 4)); put(at + 16, number(date, 4)); put(at + 26, number(1, 2)); put(at + 40, number(block, 4))
}
func block(_ x: [UInt8]) -> Int { defer { nextBlock += 1 }; put(nextBlock * 1024, x); return nextBlock }
func add(_ node: Node, as n: Int, under parent: Int) {
    switch node {
    case .text(let s): inode(n, mode: 0x81A4, size: s.utf8.count, block: block(Array(s.utf8)))
    case .size(let size): inode(n, mode: 0x81A4, size: size, block: 0)
    case .link(let to): inode(n, mode: 0xA1FF, size: to.utf8.count, block: 0); put(5 * 1024 + (n - 1) * 256 + 40, Array(to.utf8))
    case .folder(let list):
        let own = nextBlock
        nextBlock += 1
        var lines = [(n, "."), (parent, "..")]
        for (name, child) in list {
            let c = nextInode
            nextInode += 1
            lines.append((c, name))
            add(child, as: c, under: n)
        }
        var at = 0
        for (k, l) in lines.enumerated() {
            let length = k == lines.count - 1 ? 1024 - at : (8 + l.1.utf8.count + 3) / 4 * 4
            put(own * 1024 + at, number(l.0, 4) + number(length, 2) + [UInt8(l.1.utf8.count), 0] + Array(l.1.utf8))
            at += length
        }
        inode(n, mode: 0x41ED, size: 1024, block: own)
    }
}
add(top, as: 2, under: 2)
for (at, v, n) in [(0, inodes, 4), (4, blocks, 4), (20, 1, 4), (32, 8192, 4), (40, inodes, 4), (56, 0xEF53, 2), (76, 1, 4), (88, 256, 2), (96, 2, 4)] { put(1024 + at, number(v, n)) }
put(1024 + 120, Array("rootfs".utf8))
for (k, v) in [3, 4, 5].enumerated() { put(2048 + k * 4, number(v, 4)) }
for k in 0..<nextBlock - 1 { b[3 * 1024 + k / 8] |= 1 << UInt8(k % 8) }
for k in 0..<nextInode - 1 { b[4 * 1024 + k / 8] |= 1 << UInt8(k % 8) }
do {
    try Data(b).write(to: target)
    // As big as a real card. The rest is a hole, so it takes no room.
    let file = try FileHandle(forWritingTo: target)
    try file.truncate(atOffset: 31_400_000_000)
    try file.close()
} catch { die("\(error)") }
print(target.path)
