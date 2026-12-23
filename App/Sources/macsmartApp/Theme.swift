// The colors come from the thing itself: the drive's aluminium case, its white printed label, and
// the blue of a USB 3 port for anything you can act on.

import AppCore
import AppKit
import SwiftUI

extension Color {
    /// One color for light mode and one for dark.
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            NSColor(hex: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

enum Theme {
    static let ground = Color(light: 0xF4F6F8, dark: 0x1E2327)
    static let ink = Color(light: 0x1A2126, dark: 0xEEF2F4)
    static let secondary = Color(light: 0x525E67, dark: 0xA9B4BB)
    static let action = Color(light: 0x1257B8, dark: 0x7DB1F5)
    /// Behind white button text, so it stays dark enough in both modes.
    static let button = Color(light: 0x1257B8, dark: 0x2567C4)

    static let metal = Color(light: 0xB9C3CA, dark: 0x56626A)
    static let screw = Color(light: 0x8D989F, dark: 0x3A444B)
    static let connector = Color(light: 0x2B353C, dark: 0x12171A)
    /// The printed label stays paper in dark mode, only dimmer.
    static let paper = Color(light: 0xFFFFFF, dark: 0xDDE3E7)
    static let print = Color(light: 0x1A2126, dark: 0x1A2126)
    static let faintPrint = Color(light: 0x525E67, dark: 0x47525A)
    static let usedCell = Color(light: 0x1257B8, dark: 0x1257B8)
    static let freeCell = Color(light: 0xD3DBE0, dark: 0xB8C3CA)

    static let healthy = Color(light: 0x0B6B57, dark: 0x4FC4A8)
    static let watch = Color(light: 0x8A5200, dark: 0xF0B450)
    static let failing = Color(light: 0xB42318, dark: 0xFF8E82)
}

/// How a drive is doing, or that nobody has looked. Shape and words carry it, not only color.
enum Condition: Equatable {
    case unread, busy
    /// A flash drive or a memory card, before a check.
    case noHealthData
    /// A check read all of it, or not.
    case readable, damaged
    case known(Verdict)

    var symbol: String {
        switch self {
        case .unread: "circle.dashed"
        case .busy: "hourglass.circle.fill"
        case .noHealthData: "minus.circle"
        // An outline: less of a promise than the filled one of a healthy drive.
        case .readable: "checkmark.circle"
        case .known(.healthy): "checkmark.circle.fill"
        case .known(.watch): "exclamationmark.triangle.fill"
        case .known(.failing), .damaged: "exclamationmark.octagon.fill"
        case .known(.unknown): "questionmark.circle.fill"
        }
    }
    var color: Color {
        switch self {
        case .busy: Theme.action
        case .unread, .noHealthData, .known(.unknown): Theme.secondary
        case .known(.healthy), .readable: Theme.healthy
        case .known(.watch): Theme.watch
        case .known(.failing), .damaged: Theme.failing
        }
    }
    var word: String {
        switch self {
        case .unread: "not read yet"
        case .busy: "in use by macsmart"
        case .noHealthData: "no health data"
        case .readable: "all readable"
        case .damaged: "has unreadable areas"
        case .known(.healthy): "healthy"
        case .known(.watch): "keep an eye on it"
        case .known(.failing): "failing"
        case .known(.unknown): "no verdict"
        }
    }
}
