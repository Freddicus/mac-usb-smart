import Foundation

/// What a USB storage device, or a card in the Mac's own slot, seems to be. Only a `drive` can be expected
/// to have SMART data: flash drives and memory cards have no standard way to say how they are doing.
public enum DeviceKind: String, Codable, Equatable, Sendable {
    /// A SATA drive in an adapter, or anything else that isn't clearly one of the others.
    case drive
    case flashDrive
    /// A memory card in a USB reader. The reader hides the card, so not even its maker is known.
    case card
    /// A memory card in the Mac's own slot, where macOS knows the card itself.
    case builtInCard

    /// Goes by the "removable" flag, which the device sets itself: flash drives and card readers do, and
    /// SATA adapters don't. When in doubt it's a drive, because telling the owner of a real drive that it has
    /// no health data would be the worse mistake.
    /// - removable: nil if there is no medium to say so, as in a reader without a card.
    /// - names: the product and vendor names, from USB and from SCSI.
    /// - uas: macOS drives it with UAS, which plain flash drives don't have.
    /// - slots: the logical units it has, whether or not a card is in them.
    public static func classify(names: [String], removable: Bool?, uas: Bool, slots: Int) -> DeviceKind {
        let reader = names.contains(where: soundsLikeAReader)
        guard let removable else { return reader ? .card : .drive }
        guard removable else { return .drive }
        if reader || slots > 1 { return .card }
        return uas ? .drive : .flashDrive
    }

    private static func soundsLikeAReader(_ name: String) -> Bool {
        let n = name.lowercased()
        if ["card reader", "cardreader", "memory card", "sd card", "microsd", "sdxc", "sdhc", "multi-card", "multicard"].contains(where: n.contains) { return true }
        // "CRW", "SD/MMC" and "-SD", as words of their own.
        let words = n.split { !$0.isLetter && !$0.isNumber }
        return words.contains { ["crw", "sd", "mmc", "cf", "msd"].contains($0) }
    }

    /// "flash drive", as in "64 GB flash drive".
    public var noun: String {
        switch self {
        case .drive: return "drive"
        case .flashDrive: return "flash drive"
        case .card, .builtInCard: return "memory card"
        }
    }

    /// Why there is nothing to read, in a sentence; nil for a drive.
    public var noHealthData: String? {
        switch self {
        case .drive: return nil
        case .flashDrive: return "Flash drives have no standard way to report their health."
        case .card, .builtInCard: return "Memory cards have no standard way to report their health."
        }
    }
}

/// What a memory card says about itself. Only the Mac's own slot passes it on.
public struct CardInfo: Codable, Equatable, Sendable {
    /// The maker's code, given out by the SD Association, which doesn't publish the list.
    public var makerID: Int?
    public var product: String?
    /// "SDXC", say.
    public var type: String?
    /// As the card has it: "2016-12".
    public var made: String?
    public var revision: String?
    public var serial: UInt32?
    /// 2, 4, 6 or 10.
    public var speedClass: Int?
    /// How the slot talks to it now: "UHS: SDR104".
    public var speedMode: String?
    /// The switch on its side is on "lock".
    public var locked: Bool

    public init(makerID: Int? = nil, product: String? = nil, type: String? = nil, made: String? = nil, revision: String? = nil,
                serial: UInt32? = nil, speedClass: Int? = nil, speedMode: String? = nil, locked: Bool = false) {
        self.makerID = makerID
        self.product = product
        self.type = type
        self.made = made
        self.revision = revision
        self.serial = serial
        self.speedClass = speedClass
        self.speedMode = speedMode
        self.locked = locked
    }

    /// From the "Card Characteristics" of Apple's SD driver.
    public init(characteristics c: [String: Any], speedMode: String?) {
        func text(_ key: String) -> String? {
            (c[key] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        func number(_ key: String) -> Int? { (c[key] as? NSNumber)?.intValue }
        makerID = number("Manufacturer ID")
        product = text("Product Name")
        type = text("Card Type")
        made = text("Manufacturing Date")
        revision = text("Product Revision Level")
        serial = (c["Serial Number"] as? NSNumber)?.uint32Value
        // The card's own code for it, not the class.
        speedClass = number("Speed Class").flatMap { [1: 2, 2: 4, 3: 6, 4: 10][$0] }
        self.speedMode = speedMode
        locked = c["Write Protect Enabled"] as? Bool ?? false
    }

    /// Only the codes that others have documented. An unknown one is no sign of a fake: there are many makers.
    public var maker: String? {
        guard let makerID else { return nil }
        return [0x03: "SanDisk", 0x1B: "Samsung", 0x28: "Lexar", 0x74: "Transcend"][makerID]
    }

    /// "SanDisk SDXC card", or as much of that as is known.
    public var name: String { [maker, type ?? "SD", "card"].compactMap { $0 }.joined(separator: " ") }

    /// Stays with the card, unlike its volumes. nil if the card has no serial number.
    public var key: String? {
        guard let serial, serial != 0 else { return nil }
        return "SD-\(makerID ?? 0)-\(product ?? "")-\(serial)"
    }
}
