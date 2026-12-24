// Reading numbers out of bytes that may be nonsense: everything is checked against the end.

import Foundation

extension Array where Element == UInt8 {
    @inline(__always) func has(_ at: Int, _ n: Int) -> Bool { at >= 0 && n >= 0 && at <= count - n }
    func le16(_ at: Int) -> Int { has(at, 2) ? Int(self[at]) | Int(self[at + 1]) << 8 : 0 }
    func le32(_ at: Int) -> UInt32 { has(at, 4) ? UInt32(le16(at)) | UInt32(le16(at + 2)) << 16 : 0 }
    func le64(_ at: Int) -> UInt64 { has(at, 8) ? UInt64(le32(at)) | UInt64(le32(at + 4)) << 32 : 0 }
    func be(_ at: Int, _ n: Int) -> UInt64 { has(at, n) ? self[at..<at + n].reduce(0) { $0 << 8 | UInt64($1) } : 0 }
    func be16(_ at: Int) -> Int { Int(be(at, 2)) }
    func be32(_ at: Int) -> UInt32 { UInt32(be(at, 4)) }
    func matches(_ at: Int, _ text: StaticString) -> Bool {
        guard has(at, text.utf8CodeUnitCount) else { return false }
        for i in 0..<text.utf8CodeUnitCount where self[at + i] != text.utf8Start[i] { return false }
        return true
    }
    func matches(_ at: Int, _ b: [UInt8]) -> Bool {
        guard has(at, b.count) else { return false }
        for i in 0..<b.count where self[at + i] != b[i] { return false }
        return true
    }
}
