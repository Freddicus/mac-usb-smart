// Where the bytes come from: a device through the root process, a copy of one, or a test.

import Foundation

public enum Reading: Equatable, Sendable {
    /// Exactly as many bytes as were asked for.
    case data([UInt8])
    case unreadable
    /// The device isn't there any more.
    case gone
}

/// Everything that looks for files gets its bytes here, and nowhere else.
public protocol ByteSource: AnyObject {
    var size: UInt64 { get }
    func read(_ offset: UInt64, _ length: Int) -> Reading
    /// Are all of these bytes here (true), or is it certain that some can't be had now (false)?
    /// nil: only reading them will tell.
    func has(_ range: Range<UInt64>) -> Bool?
}
extension ByteSource {
    public func has(_ range: Range<UInt64>) -> Bool? { nil }
}

/// A stretch of a device, in bytes.
public struct Span: Codable, Hashable, Sendable {
    public var offset, length: UInt64
    public init(offset: UInt64, length: UInt64) { self.offset = offset; self.length = length }
    public init(_ range: Range<UInt64>) { self.init(offset: range.lowerBound, length: range.upperBound - range.lowerBound) }
    public var end: UInt64 { offset + length }
    public var range: Range<UInt64> { offset..<end }
}
