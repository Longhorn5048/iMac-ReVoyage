import Foundation
import CoreVideo
import zlib

/// Independent lossless BGRA frames. Wire format 2: width, height, row bytes,
/// uncompressed length (big endian UInt32), then one complete zlib stream.
/// Limits are shared with the Catalina receiver's rgb_frame.h.
enum TBRGBFrame {
    static func encode(_ image: CVPixelBuffer) -> Data? {
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        guard width > 0, height > 0, width <= 1920, height <= 1080,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(image), rowBytes = width * 4
        guard stride >= rowBytes, let base = CVPixelBufferGetBaseAddress(image) else { return nil }
        var pixels = Data(count: rowBytes * height)
        pixels.withUnsafeMutableBytes { destination in
            for row in 0..<height {
                memcpy(destination.baseAddress!.advanced(by: row * rowBytes), base.advanced(by: row * stride), rowBytes)
            }
        }
        var compressedLength = compressBound(uLong(pixels.count))
        var compressed = Data(count: Int(compressedLength))
        let status = compressed.withUnsafeMutableBytes { output in
            pixels.withUnsafeBytes { input in
                compress2(output.bindMemory(to: Bytef.self).baseAddress!, &compressedLength,
                          input.bindMemory(to: Bytef.self).baseAddress!, uLong(pixels.count), Z_BEST_SPEED)
            }
        }
        guard status == Z_OK else { return nil }
        var result = Data([2])
        for value in [width, height, rowBytes, pixels.count] {
            var big = UInt32(value).bigEndian
            withUnsafeBytes(of: &big) { result.append(contentsOf: $0) }
        }
        result.append(compressed.prefix(Int(compressedLength)))
        return result
    }
}
