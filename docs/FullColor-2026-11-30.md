# Full-color (4:4:4) presets and receiver color management

## Why

The stream is 8-bit 4:2:0, so chroma has half the resolution of luma. On a
1920 × 1080 stream to a 1920 × 1080 panel, saturated thin strokes such as red
text lose their color at the edges.

## Full Color presets

`fullChroma1080p60` and `fullChroma1080p30` capture the desktop as
1920 × 1080 BGRA and build a 3840 × 2160 NV12 frame in which every desktop
pixel is a 2 × 2 luma block and one CbCr sample
(`TargetBridge-Shared/ChromaDoubling.h`). The 4:2:0 chroma plane of that frame
is 1920 × 1080, one sample per desktop pixel. The Receiver scales the frame
back to the panel, which reproduces the desktop at 4:4:4 apart from codec
loss. The stream stays ordinary H.264 High, so hardware encode and decode are
unchanged.

When the Receiver reports `supportsFullRangeVideo`, these presets use
full-range BT.601; otherwise limited-range BT.709. The Receiver reads the
range from each decoded frame and picks the matching SDL conversion
(`SDL_YUV_CONVERSION_JPEG` or `SDL_YUV_CONVERSION_BT709`). All other presets
are unchanged (limited-range BT.709).

Cost: the Receiver decodes and uploads 3840 × 2160. Use the 30 fps variant if
the iMac cannot keep 60 fps.

## Receiver color management

The Receiver window is tagged sRGB, so macOS converts the picture with the
panel's own ColorSync profile. Set `TB_RECEIVER_COLOR_MATCH=0` to restore the
previous unmanaged output.

## Verification

- `make -C TargetBridge-Receiver/TBReceiverC test` runs `test_chroma_doubling`,
  which round-trips colors through the SDL shader constants.
- Not verified on hardware: 4K60 decode speed on a 2015 iMac, the visual
  result of the sRGB tag, and that VideoToolbox marks the stream full-range.
  The Receiver log line `[dec] stream color range=` shows what was detected.
