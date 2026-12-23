// Draws the app's icon, the same drive as in its window, into App/Resources/AppIcon.icns.
//   swift Scripts/app-icon.swift

import AppKit

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

/// Everything is laid out on a 1024-point square, y up.
func draw(in c: CGContext) {
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ hex: UInt32) {
        c.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil))
        c.setFillColor(color(hex))
        c.fillPath()
    }
    // Apple's grid: an 824-point tile with a soft shadow.
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.3))
    box(100, 100, 824, 824, 186, 0x1257B8)
    c.restoreGState()
    // The connector sticks out below the case.
    box(372, 196, 280, 60, 10, 0x12171A)
    box(232, 232, 560, 600, 44, 0xB9C3CA)
    for (x, y) in [(256, 784), (744, 784), (256, 256), (744, 256)] as [(CGFloat, CGFloat)] { box(x, y, 24, 24, 12, 0x8D989F) }
    box(284, 300, 456, 464, 12, 0xFFFFFF)
    box(324, 676, 260, 40, 6, 0x1A2126)
    box(324, 620, 170, 24, 5, 0x8D989F)
    // A few flash cells, some of them used.
    for row in 0..<4 {
        for column in 0..<6 {
            box(324 + CGFloat(column) * 64, 526 - CGFloat(row) * 62, 52, 50, 6, row * 6 + column < 8 ? 0x1257B8 : 0xD3DBE0)
        }
    }
}

let fm = FileManager.default
let set = fm.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try! fm.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: set) }
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = points * scale
        let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
        draw(in: c)
        let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        try! png.write(to: set.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", "-o", "App/Resources/AppIcon.icns", set.path]
try! p.run()
p.waitUntilExit()
exit(p.terminationStatus)
