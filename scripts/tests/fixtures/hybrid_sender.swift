import Foundation
import CoreVideo
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let width = 1920, height = 1080
var buffer: CVPixelBuffer?
precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
let image = buffer!
CVPixelBufferLockBaseAddress(image, [])
let stride = CVPixelBufferGetBytesPerRow(image), base = CVPixelBufferGetBaseAddress(image)!
var expected = Data(count: width * height * 4)
expected.withUnsafeMutableBytes { bytes in
    let p = bytes.bindMemory(to: UInt8.self)
    for y in 0..<height { for x in 0..<width {
        let i = (y * width + x)*4
        // One-pixel color stripes, thin lines, gradients, and opaque desktop.
        p[i] = UInt8((x*31+y)%256); p[i+1] = UInt8(y%256)
        p[i+2] = x%3 == 0 ? 255 : 0; p[i+3] = 255
    } }
    for y in 0..<height { memcpy(base.advanced(by:y*stride), bytes.baseAddress!.advanced(by:y*width*4), width*4) }
}
CVPixelBufferUnlockBaseAddress(image, [])
try expected.write(to: output.appendingPathComponent("expected.bgra"))
let tiles = TBHybridTiles()
let initial = tiles.capture(image, now: 0)!
precondition(initial.versions.count == 40)
precondition(tiles.nextPatch(now: 0.34, submitted: initial) == nil)
precondition(tiles.nextPatch(now: 1, submitted: nil) == nil)
var initialHeader = TBHybridTiles.frameHeader(initial, sequence: 1)
initialHeader.append(contentsOf: [0,0,0,1,0x65])
try initialHeader.write(to: output.appendingPathComponent("frame.initial"))
var savedPatch: TBHybridTiles.Patch?
for n in 0..<40 {
    let patch = tiles.nextPatch(now: 0.36, submitted: initial)!
    precondition(patch.index == n && tiles.isCurrent(patch, submitted: initial))
    try patch.encode()!.write(to: output.appendingPathComponent("patch.\(n)"))
    if n == 0 { savedPatch = patch }
    tiles.markSent(patch)
}
precondition(tiles.nextPatch(now: 1, submitted: initial) == nil)
precondition(tiles.capture(image, now: 1)!.versions == initial.versions)
// A changed pixel invalidates only its tile; moving content cannot be refined.
CVPixelBufferLockBaseAddress(image, [])
base.storeBytes(of: UInt8(99), as: UInt8.self)
CVPixelBufferUnlockBaseAddress(image, [])
let changed = tiles.capture(image, now: 2)!
precondition(changed.versions[0] != initial.versions[0])
precondition(Array(changed.versions.dropFirst()) == Array(initial.versions.dropFirst()))
precondition(!tiles.isCurrent(savedPatch!, submitted: changed))
precondition(tiles.nextPatch(now: 3, submitted: initial) == nil)
precondition(tiles.nextPatch(now: 2.34, submitted: changed) == nil)
let refreshed = tiles.nextPatch(now: 2.36, submitted: changed)!
precondition(refreshed.index == 0)
try refreshed.encode()!.write(to: output.appendingPathComponent("patch.changed"))
var changedHeader = TBHybridTiles.frameHeader(changed, sequence: 7)
changedHeader.append(contentsOf: [0,0,0,1,0x65])
try changedHeader.write(to: output.appendingPathComponent("frame.changed"))
// A suspend/reset forces a fresh snapshot and does not reuse tile IDs.
tiles.reset()
let resumed = tiles.capture(image, now: 4)!
precondition(resumed.versions[0] > changed.versions.max()!)
precondition(!tiles.isCurrent(refreshed, submitted: resumed))
print("Hybrid Sender: settling, exact comparisons, unchanged regions, dropped-frame snapshots and resume revisions passed")
