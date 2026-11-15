# Capture spike — findings (2026-11-15, macOS 27.0.1, M4 Pro, built-in display only)

`CaptureSpike.app` (signed with the local "Remote Mac Local Signing" cert, bundle id `local.remotemac.capturespike`):
guarded virtual display 951×537 pt @2x → ScreenCaptureKit (1902×1074, 420v, 60 fps cap) → VideoToolbox HEVC (real time,
no reordering, low-latency rate control, 15 Mb/s target). Animated test window on the virtual display. Log: `run-7.log`.

| Metric | Result |
|---|---|
| Capture | 57.4 fps of complete frames (60 fps cap; frames only arrive when content changes) |
| Encode | 57.4 fps; per-frame encode p50 12.0 ms, p95 13.5 ms |
| Bitrate | 0.3 Mb/s for this simple scene (real desktops will be far higher) |
| Frame | `capture-frame.png`: full 1902×1074 Retina frame, sharp text, macOS menu bar present on the virtual display |

Notes:
- Screen Recording is granted per signature. Ad-hoc builds lose it on every rebuild; the self-signed cert keeps it.
  After switching signatures, `tccutil reset ScreenCapture <bundle id>` and re-allow once.
- `SCStreamFrameInfo.displayTime` is not "time captured" (deltas came out slightly negative); measure latency end to end later.
- 12 ms encode is the biggest local cost so far; try `kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality`,
  lower `MaxFrameDelayCount`, and H.264 for comparison.
