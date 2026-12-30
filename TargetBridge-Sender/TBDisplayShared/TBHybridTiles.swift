import Foundation
import CoreVideo
import zlib

/// Exact comparisons, monotonic tile revisions and one bounded compression job.
/// BGRA stays sRGB until VideoToolbox converts the motion layer to NV12.
final class TBHybridTiles {
    static let edge = 256
    static let settleSeconds = 0.35
    struct Snapshot: Sendable {
        let width: Int, height: Int
        let versions: [UInt64]
    }
    struct Patch: Sendable {
        let index: Int, version: UInt64, width: Int, height: Int
        let pixels: Data
        func encode() -> Data? {
            var length = compressBound(uLong(pixels.count))
            var bytes = Data(count: Int(length))
            let status = bytes.withUnsafeMutableBytes { output in
                pixels.withUnsafeBytes { input in
                    compress2(output.bindMemory(to: Bytef.self).baseAddress!, &length,
                              input.bindMemory(to: Bytef.self).baseAddress!, uLong(pixels.count), Z_BEST_SPEED)
                }
            }
            guard status == Z_OK else { return nil }
            var result = Data([1])
            TBHybridTiles.append16(index, to: &result)
            TBHybridTiles.append64(version, to: &result)
            TBHybridTiles.append16(width, to: &result)
            TBHybridTiles.append16(height, to: &result)
            result.append(bytes.prefix(Int(length)))
            return result
        }
    }
    private struct Tile {
        var pixels: Data
        var version: UInt64
        var changedAt: TimeInterval
        var sentVersion: UInt64 = 0
    }
    private var tiles: [Tile] = []
    private var width = 0, height = 0
    private var revision: UInt64 = 0
    private var nextTile = 0

    func reset() { tiles.removeAll(); width = 0; height = 0; nextTile = 0 }

    func capture(_ image: CVPixelBuffer, now: TimeInterval) -> Snapshot? {
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
        guard w > 0, h > 0, w <= 1920, h <= 1080,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(image)
        guard stride >= w * 4, let base = CVPixelBufferGetBaseAddress(image) else { return nil }
        if width != w || height != h { reset(); width = w; height = h }
        let columns = (w + Self.edge - 1) / Self.edge
        let rows = (h + Self.edge - 1) / Self.edge
        for i in 0..<(columns * rows) {
            let x = (i % columns) * Self.edge, y = (i / columns) * Self.edge
            let tw = min(Self.edge, w - x), th = min(Self.edge, h - y), rowBytes = tw * 4
            var equal = i < tiles.count
            if equal {
                equal = tiles[i].pixels.withUnsafeBytes { old in
                    for row in 0..<th {
                        if memcmp(old.baseAddress!.advanced(by: row * rowBytes),
                                  base.advanced(by: (y + row) * stride + x * 4), rowBytes) != 0 { return false }
                    }
                    return true
                }
            }
            if !equal {
                var pixels = Data(count: rowBytes * th)
                pixels.withUnsafeMutableBytes { target in
                    for row in 0..<th {
                        memcpy(target.baseAddress!.advanced(by: row * rowBytes),
                               base.advanced(by: (y + row) * stride + x * 4), rowBytes)
                    }
                }
                revision += 1
                let tile = Tile(pixels: pixels, version: revision, changedAt: now)
                if i < tiles.count { tiles[i] = tile } else { tiles.append(tile) }
            }
        }
        return snapshot
    }

    var snapshot: Snapshot { Snapshot(width: width, height: height, versions: tiles.map(\.version)) }

    /// Only compensate pixels present in a successfully submitted video frame.
    func nextPatch(now: TimeInterval, submitted: Snapshot?) -> Patch? {
        guard let submitted, submitted.width == width, submitted.height == height,
              submitted.versions.count == tiles.count, !tiles.isEmpty else { return nil }
        let columns = (width + Self.edge - 1) / Self.edge
        for offset in 0..<tiles.count {
            let i = (nextTile + offset) % tiles.count, tile = tiles[i]
            guard tile.version == submitted.versions[i], tile.sentVersion != tile.version,
                  now - tile.changedAt >= Self.settleSeconds else { continue }
            nextTile = (i + 1) % tiles.count
            return Patch(index: i, version: tile.version,
                         width: min(Self.edge, width - (i % columns) * Self.edge),
                         height: min(Self.edge, height - (i / columns) * Self.edge), pixels: tile.pixels)
        }
        return nil
    }

    func isCurrent(_ patch: Patch, submitted: Snapshot?) -> Bool {
        guard let submitted, submitted.width == width, submitted.height == height,
              tiles.indices.contains(patch.index), submitted.versions.indices.contains(patch.index) else { return false }
        return tiles[patch.index].version == patch.version && submitted.versions[patch.index] == patch.version
    }
    func markSent(_ patch: Patch) {
        if tiles.indices.contains(patch.index), tiles[patch.index].version == patch.version {
            tiles[patch.index].sentVersion = patch.version
        }
    }

    static func frameHeader(_ snapshot: Snapshot, sequence: UInt64) -> Data {
        var result = Data([1])
        append16(snapshot.width, to: &result); append16(snapshot.height, to: &result)
        append16(snapshot.versions.count, to: &result); append64(sequence, to: &result)
        snapshot.versions.forEach { append64($0, to: &result) }
        return result
    }
    private static func append16(_ value: Int, to data: inout Data) {
        var big = UInt16(value).bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }
    private static func append64(_ value: UInt64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }
}
