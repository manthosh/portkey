# Portkey — design

Use this Mac from the iPhone Duo and the Acer FoldTouch Pro keyboard over Tailscale. The phone behaves like a monitor (the Mac
gets a display at the phone's size) and the touchpad behaves as close to a Mac trackpad as the hardware allows.

Status: design + spikes. Nothing shipped. Decisions dated 2026-11-14/15.

## Goals

1. Phone screen as a real Mac display: exact size, 2x, live resize on fold/unfold.
2. Touchpad and keyboard feel native: smooth scroll, right click, pinch zoom, Spaces swipes, Mission Control.
3. Low latency on the tailnet; works when the Mac is locked (unlock from the phone).
4. Personal tool: no App Store, no accounts beyond Tailscale and a pairing code.

Non-goals for v1: audio, file transfer, multiple simultaneous clients, Windows/Linux hosts.

## What the hardware actually sends (probe, 2026-11-14)

Measured with `trackpad-probe` on the Duo, keyboard in iOS mode. The keyboard's firmware decodes most gestures itself.

| Touchpad action | Phone receives | Host action |
|---|---|---|
| Move | real pointer (hover) | mouse move |
| Click | synthetic touch, contact radius 44.5 | left click at cursor |
| 2-finger tap | real secondary click + stray touch radius 13.3 | right click; drop the stray touch |
| 2-finger scroll | smooth scroll deltas, no momentum | scroll with phases; host adds momentum |
| Pinch | bursts of ⌘+ / ⌘− | pass through (zooms most apps) |
| 3/4-finger swipe left/right | ⌘← / ⌘→ (same for 3 and 4) | ⌃← / ⌃→ (Spaces) when it arrives as a quick single burst; otherwise ⌘←/→ |
| Rotate | junk ⌘↑→↓← cycle | drop |
| 3-finger up/down, 4-finger | nothing | use ⌃↑ / ⌃↓ keys and bottom Hot Corners |

In a Safari tab, Safari consumes ⌘+/⌘− and ⌘←/→, which is one reason the client is native.

## Display (spike results: `spikes/vdisplay/FINDINGS.md`)

- Private `CGVirtualDisplay` API, one stable identity. Request the size in points with `hiDPI = 1`, then select the `W×H @ 2W×2H` mode.
- All phone sizes go into the mode list at creation; fold/unfold switches modes (near instant).
- First creation of an identity can make it main and mirror the Dell. The host immediately restores: real display main at (0,0),
  virtual to its right, no mirroring, session scope only. Watchdog: if main or mirroring changes unexpectedly, tear down.
- Never create or reconfigure while the session is locked (fails with 1014; a takeover can't be undone until unlock).
- The display lives as long as its owning process, so a small **display helper** process owns it and exits on disconnect.
- **Unfolded** (≈951×537 pt): exact match at 2x.
- **Folded outer screen** (466 pt wide): below macOS's minimum desktop width (mode reports not usable). Keep the unfolded-size
  display and pan/zoom it on the phone:
  - finger on glass (UITouch `.direct`): pinch = zoom the view, drag = pan, double-tap = fit ↔ 1:1;
  - touchpad (`.indirectPointer`): always goes to the Mac;
  - the viewport follows the Mac cursor near its edges.
- **Mirror mode is the only mode the user wants** (2026-11-15): during a session the phone-sized virtual display becomes main
  and every real display mirrors it; on disconnect the real display is main again and mirroring is removed. Mirroring changes
  only at session start/end (this Mac once panicked after repeated mirror/unmirror churn), never while locked.

## Processes on the Mac

Modelled on how Jump Desktop Connect installs (`/Library/LaunchDaemons/com.p5sys.jump.connect.service.plist` +
a LaunchAgent with `LimitLoadToSessionType = [Aqua, LoginWindow]`).

| Process | Runs as | Job |
|---|---|---|
| `portkeyd` (LaunchDaemon) | root, always | Listens on the Tailscale address only; pairing; session routing; starts the right agent |
| Login-window agent | LoginWindow session | Not needed while logged in (the app streams a locked Mac itself); only for before-login, not built |
| Menu bar app | user's Aqua session | UI (menu bar popover, Settings), capture, input injection, clipboard |
| Display helper | user's Aqua session | Owns the virtual display; guard + watchdog; exits on disconnect |

Build order: menu bar app + display helper first (unlocked path), daemon + login-window agent second.

Install: `mac/package.sh` builds `mac/dist/Portkey.dmg`; drag Portkey Host to Applications. `portkeyd` ships inside the app
(`Contents/MacOS/portkeyd`, `Contents/Library/LaunchDaemons/local.portkey.portkeyd.plist`) and is registered from
Settings with `SMAppService.daemon` (one admin approval under Login Items & Extensions). It serves only the console user.
`mac/portkeyd/install.sh` is a fallback if macOS refuses to register a self-signed daemon (untested yet).

Permissions: Screen Recording, Accessibility, Local Network. Sign with a local self-signed certificate so TCC grants survive rebuilds.

## Media and transport

- Capture: ScreenCaptureKit stream of the virtual display (or the real display when locked / in Mirror mode).
- Encode: VideoToolbox HEVC, real-time, no B-frames, low-latency rate control; 2x when the link allows, 1x fallback.
- Transport: one QUIC connection (Network.framework) over Tailscale. Video on unreliable datagrams with keyframe recovery,
  input and control on a reliable stream. Check `tailscale status` shows a direct path, not DERP.
- Security: listen on the tailnet address only; pair once with a 6-digit code from the menu bar; per-device key afterwards.

## iPhone app

Native SwiftUI + UIKit. VideoToolbox decode, Metal render.

- Screens (mockups: https://claude.ai/artifact/RfmByrMQKGQbUdFJjHuwRW): Macs list, Add Mac (pairing), Session, Settings.
- Input: UIKit pointer + scroll gesture recognizers, `pressesBegan` for keys (⌘Tab and Globe stay with iOS), remap table above.
- Controls during a session: **open** — long press, ⌘ Esc, or top handle (compare in the mockups' Tweaks).
- Signing: free Apple ID Personal Team (7-day installs from Xcode while developing), SideStore once stable, paid account only if
  more than 2 personal apps are needed.

## Open questions

- Controls trigger in a session (long press / ⌘ Esc / handle).
- AWDL (decided): the root daemon turns awdl0 off for the session and back on after; plus an adaptive jitter buffer on the phone.
- Whether finger-on-glass and touchpad touches are separable in UIKit on the Duo (expected via `UITouch.type`; verify on device).
- Minimum usable desktop width, in case a narrower folded mode is wanted later.
- ~~Capture behaviour at the lock screen~~ — answered 2026-11-17 (spikes/lockscreen): while the user is logged in and the
  Mac is locked, Portkey Host itself can capture the lock screen (ScreenCaptureKit) and inject input into the password field.
  No LoginWindow agent is needed for that case. The display sleeps a few seconds after locking (no shareable displays);
  declaring user activity wakes it. Before anyone logs in (after a reboot) is still unsolved and out of scope.
