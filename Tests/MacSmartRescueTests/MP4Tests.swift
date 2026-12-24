import AVFoundation
import VideoToolbox
import Foundation
import Testing
@testable import MacSmartRescue

// Apple's own reader is the judge of the files that we write.

/// A tiny real picture: 16 by 16, from the test itself, by way of the Mac's encoder.
private func encodedFrames(_ n: Int) throws -> (sps: [UInt8], pps: [UInt8], frames: [[UInt8]]) {
    var session: VTCompressionSession?
    try #require(VTCompressionSessionCreate(allocator: nil, width: 64, height: 48, codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session) == noErr)
    let s = try #require(session)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    var out: [[UInt8]] = [], sps: [UInt8] = [], pps: [UInt8] = []
    for i in 0..<n {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &pixels)
        CVPixelBufferLockBaseAddress(pixels!, [])
        memset(CVPixelBufferGetBaseAddress(pixels!)!, Int32(20 * i), CVPixelBufferGetDataSize(pixels!))
        CVPixelBufferUnlockBaseAddress(pixels!, [])
        VTCompressionSessionEncodeFrame(s, imageBuffer: pixels!, presentationTimeStamp: CMTime(value: Int64(i), timescale: 15), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, sample in
            guard let sample, let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes)
            out.append(bytes)
            if sps.isEmpty, let f = CMSampleBufferGetFormatDescription(sample) {
                for k in 0..<2 {
                    var p: UnsafePointer<UInt8>?, size = 0
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: k, parameterSetPointerOut: &p, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    let b = Array(UnsafeBufferPointer(start: p, count: size))
                    if k == 0 { sps = b } else { pps = b }
                }
            }
        }
    }
    VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
    return (sps, pps, out)
}
private func unit(_ b: [UInt8]) -> [UInt8] { Wire.number(UInt64(b.count), bytes: 4) + b }
/// A packet of silence: AAC-LC, 16 kHz, mono.
private func adtsPacket() -> [UInt8] {
    let body: [UInt8] = [0x01, 0x40, 0x20, 0x07], n = body.count + 7
    return [0xFF, 0xF1, 0x60, 0x40 | UInt8(n >> 11), UInt8(n >> 3 & 255), UInt8(n & 7) << 5 | 0x1F, 0xFC] + body
}
private let t0: UInt64 = 1_800_000_000_000

private func clip(sound: Bool) throws -> (CameraCard, CameraCard.Clip) {
    let v = try encodedFrames(8)
    var chunks: [[UInt8]] = []
    for (i, f) in v.frames.enumerated() {
        chunks.append(MadeCamera.chunk("h264", time: t0 + UInt64(i) * 100, (i == 0 ? unit(v.sps) + unit(v.pps) : []) + f))
        if sound { chunks.append(MadeCamera.chunk("aac ", time: t0 + UInt64(i) * 100 + 10, adtsPacket())) }
    }
    var m = MadeCamera()
    m.entry(0, kind: 1, start: t0, end: t0 + 700)
    m.fill(0, chunks)
    let card = try #require(m.card)
    return (card, try #require(card.clips(in: card.recordings[0]).first))
}

@Test(arguments: [true, false]) func aClipBecomesAVideoThatPlays(sound: Bool) async throws {
    let (card, c) = try clip(sound: sound)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try MP4.write(c, from: card, to: url)
    let asset = AVURLAsset(url: url)
    let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
    #expect(try await video.load(.naturalSize) == CGSize(width: 64, height: 48))
    let seconds = try await asset.load(.duration).seconds
    #expect(abs(seconds - 0.8) < 0.05)
    #expect(try await asset.loadTracks(withMediaType: .audio).count == (sound ? 1 : 0))
    #expect(try await asset.load(.creationDate)?.load(.dateValue) == Date(timeIntervalSince1970: 1_800_000_000))
    // Every picture can be decoded, and at its own time.
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: video, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    #expect(reader.startReading())
    var times: [Double] = []
    while let b = output.copyNextSampleBuffer() { times.append(CMSampleBufferGetPresentationTimeStamp(b).seconds) }
    #expect(reader.status == .completed)
    #expect(times.count == 8 && abs(times[7] - 0.7) < 0.001)
}

@Test func anExistingFileIsNeverReplacedAndAFailureLeavesNothing() throws {
    let (card, c) = try clip(sound: false)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("mine".utf8).write(to: url)
    #expect(throws: (any Error).self) { try MP4.write(c, from: card, to: url) }
    #expect(try Data(contentsOf: url) == Data("mine".utf8))
    let other = url.deletingPathExtension().appendingPathExtension("x.mp4")
    #expect(throws: (any Error).self) { try MP4.write(c, from: card, to: other, cancelled: { true }) }
    #expect(!FileManager.default.fileExists(atPath: other.path))
}
