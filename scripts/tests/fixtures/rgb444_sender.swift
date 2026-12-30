import Foundation
import CoreVideo
let width = 1920, height = 1080
var image: CVPixelBuffer?
precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess)
let buffer = image!
CVPixelBufferLockBaseAddress(buffer, [])
let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
let stride = CVPixelBufferGetBytesPerRow(buffer)
var expected = Data()
for y in 0..<height {
    for x in 0..<width {
        // Alternating one-pixel colored strokes; alpha stays opaque.
        let pixel: [UInt8] = [x % 2 == 0 ? 255 : 0, y % 2 == 0 ? 255 : 0, x % 2 == 1 ? 255 : 0, 255]
        for c in 0..<4 { base[y*stride+x*4+c] = pixel[c] }
        expected.append(contentsOf: pixel)
    }
}
CVPixelBufferUnlockBaseAddress(buffer, [])
let start = Date()
let packet = TBRGBFrame.encode(buffer)!
print("1080p thin colored lines: \(packet.count) bytes, \(Date().timeIntervalSince(start)*1000) ms (local CPU only)")
try packet.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
try expected.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
// Reject unsupported pixel format and dimensions before reading pixels.
var tooWide: CVPixelBuffer?
precondition(CVPixelBufferCreate(nil, 1922, 2, kCVPixelFormatType_32BGRA, nil, &tooWide) == kCVReturnSuccess)
precondition(TBRGBFrame.encode(tooWide!) == nil)
var yuv: CVPixelBuffer?
precondition(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &yuv) == kCVReturnSuccess)
precondition(TBRGBFrame.encode(yuv!) == nil)
// The sender drops a frame whose payload hash matches the previous one, so an
// unchanged desktop must compress to byte-identical output. Any nondeterminism
// here would re-send identical pixels and defeat that check.
if let repeatPacket = TBRGBFrame.encode(buffer) {
    precondition(repeatPacket == packet, "lossless RGB encoding is not deterministic")
} else {
    preconditionFailure("second encode of the same pixels failed")
}
