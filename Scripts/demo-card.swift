// Makes the image of a memory card with drawn pictures, short videos and a few documents, for the demo mode:
//
//   swift Scripts/demo-card.swift .build/demo-card.img
//
// Nothing on it is from a real card. macOS formats it, so it is also a small trial of the real thing.

import AppKit
import AVFoundation

func die(_ s: String) -> Never { FileHandle.standardError.write(Data(("error: " + s + "\n").utf8)); exit(1) }
@discardableResult func run(_ args: [String], tries: Int = 1) -> String {
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    p.standardOutput = out
    do { try p.run() } catch { die("\(error)") }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        if tries > 1 { sleep(1); return run(args, tries: tries - 1) }
        die(args.joined(separator: " ") + " failed")
    }
    return String(decoding: d, as: UTF8.self)
}

guard CommandLine.arguments.count == 2 else { die("usage: swift Scripts/demo-card.swift FILE") }
let target = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
if fm.fileExists(atPath: target.path) { die("\(target.path) exists already") }

/// The same numbers each time.
struct Dice: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s ^ s >> 29 }
}

/// A landscape: sky, sun or moon, and a few rows of hills.
func landscape(_ seed: Int, _ size: CGSize, shift: Double = 0) -> CGImage {
    var dice = Dice(s: UInt64(seed + 1) &* 0x9E3779B97F4A7C15)
    func roll(_ r: ClosedRange<Double>) -> Double { Double.random(in: r, using: &dice) }
    let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let w = size.width, h = size.height
    func color(_ hue: Double, _ s: Double, _ b: Double) -> CGColor { NSColor(hue: hue.truncatingRemainder(dividingBy: 1), saturation: s, brightness: b, alpha: 1).usingColorSpace(.sRGB)!.cgColor }
    let skies: [(Double, Double, Double, Double)] = [(0.57, 0.55, 0.92, 0.12), (0.07, 0.62, 0.97, 0.92), (0.66, 0.60, 0.42, 0.95), (0.53, 0.30, 0.95, 0.10), (0.95, 0.40, 0.88, 0.08)]
    let sky = skies[Int(roll(0...4.99))]
    let sun = CGPoint(x: w * roll(0.15...0.85), y: h * roll(0.55...0.85)), base = roll(0...1)
    let g = CGGradient(colorsSpace: nil, colors: [color(sky.0, sky.1, sky.2), color(sky.3, 0.25, 0.98)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: h * 0.35), options: [.drawsAfterEndLocation])
    c.setFillColor(CGColor(red: 1, green: 0.97, blue: 0.85, alpha: 0.95))
    let r = h * roll(0.04...0.09)
    c.fillEllipse(in: CGRect(x: sun.x - r + w * shift * 0.05, y: sun.y - r, width: 2 * r, height: 2 * r))
    let hills = Int(roll(3...5.9)), hue = [0.33, 0.45, 0.08, 0.60][Int(roll(0...3.99))]
    for k in 0..<hills {
        let near = Double(k + 1) / Double(hills), top = h * (0.52 - 0.38 * near), phase = base * 40 + Double(k) * 7, amp = h * (0.05 + 0.05 * roll(0...1))
        let a = roll(1...2.5), b = roll(3...6)
        c.beginPath()
        c.move(to: .zero)
        for x in stride(from: 0.0, through: w, by: max(1, w / 240)) {
            let t = x / w * 6.28 + shift * near
            c.addLine(to: CGPoint(x: x, y: top + amp * sin(t * a + phase) + amp * 0.35 * sin(t * b + phase * 2)))
        }
        c.addLine(to: CGPoint(x: w, y: 0))
        c.closePath()
        c.setFillColor(color(hue, 0.25 + 0.4 * near, 0.72 - 0.45 * near))
        c.fillPath()
    }
    return c.makeImage()!
}

func jpeg(_ image: CGImage, _ date: String) -> Data {
    let out = NSMutableData(), d = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: 0.85,
                                          kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: date]] as CFDictionary)
    CGImageDestinationFinalize(d)
    return out as Data
}

func video(_ seed: Int, to url: URL) {
    let size = CGSize(width: 960, height: 540)
    guard let w = try? AVAssetWriter(url: url, fileType: .mp4) else { die("no video writer") }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 960, AVVideoHeightKey: 540])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 960, kCVPixelBufferHeightKey as String: 540])
    w.add(input)
    w.startWriting()
    w.startSession(atSourceTime: .zero)
    for i in 0..<48 {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        var b: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &b)
        CVPixelBufferLockBaseAddress(b!, [])
        let c = CGContext(data: CVPixelBufferGetBaseAddress(b!), width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b!), space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
        c.draw(landscape(seed, size, shift: Double(i) / 24), in: CGRect(origin: .zero, size: size))
        CVPixelBufferUnlockBaseAddress(b!, [])
        adaptor.append(b!, withPresentationTime: CMTime(value: Int64(i), timescale: 24))
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    w.finishWriting { done.signal() }
    done.wait()
    if w.status != .completed { die("the video failed") }
}

let work = fm.temporaryDirectory.appendingPathComponent("macsmart-demo-card-\(getpid())")
try fm.createDirectory(at: work, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: work) }
// Made here first: what writes a video keeps the volume busy for as long as this runs.
let drafts = work.appendingPathComponent("files")
let dates = DateFormatter()
dates.dateFormat = "yyyy:MM:dd HH:mm:ss"
let first = dates.date(from: "2025:06:14 09:12:30")!
let camera = drafts.appendingPathComponent("DCIM/100EXMPL"), papers = drafts.appendingPathComponent("Papers")
try fm.createDirectory(at: camera, withIntermediateDirectories: true)
try fm.createDirectory(at: papers, withIntermediateDirectories: true)
for i in 0..<30 {
    let date = first.addingTimeInterval(Double(i) * 5_400 + Double(i / 9) * 86_400), upright = i % 7 == 3
    var data = jpeg(landscape(i, upright ? CGSize(width: 1200, height: 1600) : CGSize(width: 1600, height: 1200)), dates.string(from: date))
    // Two of them went bad on the card.
    if i == 4 || i == 17 { data.replaceSubrange(data.count / 3..<data.count / 2, with: Data(count: data.count / 2 - data.count / 3)) }
    let url = camera.appendingPathComponent(String(format: "DSC%05d.JPG", i + 101))
    try data.write(to: url)
    try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
}
for i in 0..<4 {
    let url = camera.appendingPathComponent(String(format: "MOV%05d.MP4", i + 140))
    video(50 + i, to: url)
    try fm.setAttributes([.modificationDate: first.addingTimeInterval(Double(i) * 90_000)], ofItemAtPath: url.path)
}
try Data("Bread, apples, sun cream\n".utf8).write(to: papers.appendingPathComponent("Shopping.txt"))
var page = CGRect(x: 0, y: 0, width: 420, height: 595)
let pdf = CGContext(papers.appendingPathComponent("Map of the hills.pdf") as CFURL, mediaBox: &page, nil)!
pdf.beginPDFPage(nil)
pdf.draw(landscape(77, CGSize(width: 840, height: 1190)), in: page)
pdf.endPDFPage()
pdf.closePDF()
let dmg = work.appendingPathComponent("card.dmg"), mount = work.appendingPathComponent("card")
try fm.createDirectory(at: mount, withIntermediateDirectories: true)
run(["hdiutil", "create", "-quiet", "-size", "160m", "-fs", "MS-DOS FAT32", "-layout", "MBRSPUD", "-volname", "EXAMPLE", "-type", "UDIF", dmg.path])
let device = run(["hdiutil", "attach", "-nobrowse", "-mountpoint", mount.path, dmg.path]).split(separator: "\n").first.map { String($0.split(separator: " ")[0]) } ?? ""
fm.createFile(atPath: mount.appendingPathComponent(".metadata_never_index").path, contents: nil)
for name in ["DCIM", "Papers"] { run(["cp", "-Rp", drafts.appendingPathComponent(name).path, mount.path]) }
// Written, and then deleted, like by somebody who thought better of it.
sync()
for i in [6, 11, 23] { try fm.removeItem(at: mount.appendingPathComponent(String(format: "DCIM/100EXMPL/DSC%05d.JPG", i + 101))) }
run(["hdiutil", "detach", "-quiet", device], tries: 5)          // Spotlight may still be looking at it
try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
try fm.moveItem(at: dmg, to: target)
print(target.path)
