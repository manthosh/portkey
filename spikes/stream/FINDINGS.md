# Stream spike — findings (2026-11-15)

Host `host/HostSpike.app` (virtual display 951×537@2x → SCK → HEVC → TCP :7878) and iOS client `ios/` (NWConnection →
CMSampleBuffer → AVSampleBufferDisplayLayer, ack after enqueue). Wire format: `PROTOCOL.md`.

Duo simulator on the same Mac, over loopback (log `host/run-sim.log`):

| Metric | Result |
|---|---|
| Frames sent | ~57.5 fps (60 cap) |
| Encode | p50 ~7.4 ms with `PrioritizeEncodingSpeedOverQuality` (was 12 ms without) |
| Capture → enqueued on the client, minus RTT/2 | p50 ~8 ms, p95 ~10 ms |
| Bitrate | ~0.9 Mb/s (simple test scene) |

Gotchas found:
- A new virtual display reports no modes in-process until a display-configuration transaction touches it. Always run the
  placement transaction (origin + no mirroring) after creating it, even when nothing looks wrong.
- `NWListener` with `requiredLocalEndpoint` = the Tailscale IP made every accepted connection fail with EADDRINUSE. Listen on
  the port and filter peers to 100.64.0.0/10 instead (spike); the real host should pin the interface properly.
- A simulator on the same Mac connecting to the Mac's own Tailscale IP never gets past `preparing`; use 127.0.0.1 there.
  Real phone over Tailscale: not measured yet.

## Real phone (iPhone Duo, Tailscale direct, 2026-11-15) — logs `host/run-phone*.log`

- The phone reports: unfolded app window **951×669 pt** (inner screen draws at ~2.1x; screenshot 2000×1407 px), bottom safe
  inset 34; folded outer screen **457×678 pt @3x**. The earlier 951×537 came from Safari's viewport, not the screen.
- Virtual display 951×669 @2x (1902×1338 px) → phone shows it ~1:1, no letterboxing.
- ~58 fps; RTT ~9 ms (spikes 30–70 ms); encode p50 ~8.5 ms; capture → enqueued on phone minus RTT/2: **p50 ~13 ms,
  p95 ~80–90 ms**. The p95 tail is the next thing to fix (suspects: phone Wi-Fi power save, TCP head-of-line blocking).
