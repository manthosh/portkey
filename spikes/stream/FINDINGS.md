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

## The stutter = AWDL on the Mac (2026-11-15) — logs `host/run-A..F.log`

- Symptom: exactly 2 frames per second arrived ~80 ms late (phone-measured arrival gap minus capture gap).
- Ruled out: interactive-video service class (no change), the 2 Hz ping (no change at 1 per 5 s), Mac capture/encode
  (encode max ~9 ms, capture gap max ~21 ms), phone enqueue (max 0.5 ms).
- Mac is on Wi-Fi (en0). `sudo ifconfig awdl0 down` → late frames gone: jitter max 5–10 ms, latency p95 **17 ms** (was ~85),
  with one brief blip (3 frames > 16 ms, max 49 ms) in 30 s. User: box looks smoother.
- AWDL = AirDrop/AirPlay/Handoff/Universal Control/Sidecar channel hopping. Options: Mac on Ethernet; the root daemon turns
  awdl0 down only while a session is active and restores it after; adaptive jitter buffer on the phone as a fallback.

## Input (2026-11-15, mirror mode, logs `host/run-in*.log`, phone console `phone-console*.log`)

- Mirror mode works: virtual 951×669@2x display is main, real displays mirror it; restored on teardown (and on SIGTERM).
- Host must run AppKit's event loop (`NSApp.nextEvent`/`sendEvent`) or its own window looks frozen.
- Primary click from the Acer touchpad arrives as a *direct* touch at the cursor (radius ~44.5) even with
  `UIApplicationSupportsIndirectInputEvents`; secondary click is a real `.indirectPointer` + `.secondary` button.
  Treat a direct touch within 6 pt of the last hover point and radius > 30 as a left click → click / double / triple work.
- GameController `GCKeyboard.keyChangedHandler` delivered nothing on the Duo and silenced UIKit presses → don't use it.
- **iOS Full Keyboard Access swallows keys** (space activates the focused overlay; Tab/arrows/⌘ combos go to focus
  navigation). With it off, `pressesBegan` gets letters, space, Shift and ⌘ (⌘ arrives as its own press → the 60 ms
  ⌘-burst gesture detector is viable). Real app: no focusable elements on the session screen; warn if FKA is on.
- Scroll: works with phases + phone-side momentum; user wants a speed setting (added: 0.25–3× slider).
- Keys via UIKit `pressesBegan` (Full Keyboard Access off): letters, space, ⌘C/⌘V, ⌘Space (Spotlight), ⌃Tab, ⌃↑/⌃↓ all work.
  System hotkeys (Mission Control ⌃↑, Spaces ⌃←/→) only fire if arrow events carry keypad + fn flags (0x200000|0x800000).
- Pinch from the Acer touchpad = ⌘ + **keypad** +/− (HID 87/86) → send as ⌘= / ⌘−. 3-finger swipe: keyboard's ⌘← = fingers
  left → map to ⌃→ (next Space), like a Mac trackpad.
- **iOS swallows ⌘Tab entirely** (no Tab presses delivered while ⌘ is held). Workaround: ⌥Tab (the key next to ⌘) →
  ⌘Tab on the Mac, ⌘ held until ⌥ is released. The Acer's bottom row in iOS mode is Mac-ordered: ctrl fn ⌥ ⌘ space ⌘ ⌥.

## Transport + jitter buffer bench (2026-11-15, `Packages/RemoteMacKit`, `transport-bench`)

- TCP + TLS (self-signed P-256 identity built in memory, phone pins its SHA-256) works: 60 fps, < 1 ms on LAN loopback.
- QUIC: a plain single-stream `NWListener`/`NWConnection` QUIC exchange works with the same identity, but the multi-stream
  path (`newConnectionGroupHandler` + `NWMultiplexGroup`) fails on macOS 27: host's inbound control stream → ECONNREFUSED,
  group → EINVAL, client group "waiting: Network is down". **Parked**; TCP+TLS is the transport. TCP is full-duplex, so
  phone→Mac input never waits behind Mac→phone video; QUIC's remaining benefit (no HOL between frames) is unproven.
  Possible later route: the macOS/iOS 26 Swift `NetworkConnection`/`QUIC` API.
- Jitter buffer: delay = worst recent lateness over ~3 s (percentile 1.0), cap 100 ms, slow decay. With injected
  80 ms stalls twice a second: hitches 15 → 1, ~85 ms added delay while stalls continue; clean link: ~0.5 ms.

## QUIC revisited (2026-11-17)

- The macOS/iOS 26 Swift API works on macOS 27 where `NWConnectionGroup` didn't: `NetworkListener` +
  `NetworkConnection<QUIC>` with the Portkey self-signed identity (`QUIC(alpn:).tls.localIdentity(...)`), two
  bidirectional streams (`openStream` / `inboundStreams`) and unreliable datagrams (`conn.datagrams`) on one connection.
  Localhost: stream RTT p50 0.08 ms, 20/20 datagrams echoed. Spike: `Packages/PortkeyKit/Sources/quic-spike`.
- Not yet tried: Mac ↔ iPhone over the tailnet (iOS side), and anything about video framing.
- Whether it's worth switching depends on loss on the real path: TCP only hurts when segments are retransmitted
  (head-of-line stall for every frame behind the lost one). Measure TCP retransmits during a normal session first
  (`netstat -s -p tcp` before/after, or `nettop -m tcp`). If a session over Tailscale shows ~0 retransmits, QUIC buys
  nothing; if it shows bursts that line up with jitter-buffer hitches, the cheap design is one unidirectional QUIC
  stream per video frame (a lost packet then delays only its own frame; no FEC or fragmentation needed), with input
  and control on a long-lived bidirectional stream. TCP stays the transport and the fallback until that's measured.
