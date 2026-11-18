# Build your own iPhone → Mac remote desktop (the "Portkey" approach)

A guide to making your iPhone a real display for your Mac, over Tailscale, with a Bluetooth keyboard and touchpad
that feel native. It was written while building a personal tool called Portkey for a foldable iPhone (iPhone Duo)
and an Acer FoldTouch Pro keyboard with touchpad.

This isn't a product; there's no source package to download. It's the design, the decisions, and every gotcha we hit,
so you can build your own in a few focused days instead of a few frustrating weeks.

Everything below was verified on **macOS 27.0.1** and **iOS 27.1**. Private APIs and system behaviour change between
releases, so re-check the parts marked *private* or *quirk* on your versions.

---

## 1. What you get

- **The phone is a real Mac display.** It has the phone's exact size at 2x (Retina) and isn't a scaled-down copy of
  your big monitor. In *mirror mode*, the phone-sized display becomes the main display and your real monitors mirror
  it; everything goes back when you disconnect.
- **The half-folded "laptop" layout** (foldables only). The top half shows the Mac and the bottom half is a touchpad
  with an optional keyboard. The Mac switches to its smallest usable desktop (800×568) for it.
- **Input that feels native.**
  - Clicks, right-clicks, tap-to-drag following the Mac's own drag settings, and smooth scrolling with momentum.
  - Pinch-zoom, three-finger swipes for Spaces, Mission Control and App Exposé, and key repeat.
  - ⌘Tab and Spotlight, which take a workaround because iOS reserves both shortcuts.
- **A floating shortcut panel.** It holds the front Mac app's own menu commands (read live through Accessibility)
  above fixed shortcuts: Spotlight, the app switcher, Mission Control, Spaces, copy/paste/undo and Lock.
- **Works on 5G.** Adaptive bitrate and frame skipping keep the picture responsive on mobile data.
- **Unlocks a locked Mac.** If you're logged in and the Mac is locked, you see the lock screen and can type the
  password from the phone.
- **Private by construction.** It listens on the tailnet only, uses TLS with a pinned certificate, and pairs with a
  6-digit code. There are no accounts and no cloud.

## 2. Architecture

```
iPhone app (SwiftUI + UIKit)                    Mac
┌─────────────────────────────┐   Tailscale    ┌───────────────────────────────────────────┐
│ UIKit input view            │ ── TCP+TLS ──▶ │ Host app (menu bar, user session)         │
│  touches / pointer / keys   │   input msgs   │  pairing, sessions, input injection       │
│ AVSampleBufferDisplayLayer  │ ◀── frames ─── │  ScreenCaptureKit → VideoToolbox HEVC     │
│  + jitter buffer            │                │                                           │
└─────────────────────────────┘                │ Display helper (child process)            │
                                               │  owns the virtual display (private API)   │
                                               │ Root daemon (optional, SMAppService)      │
                                               │  turns AWDL off during a session          │
                                               └───────────────────────────────────────────┘
```

| Piece | Runs as | Job |
|---|---|---|
| Host app | the logged-in user | Listener, pairing, capture + encode, input injection, settings UI |
| Display helper | child of the host | Creates and owns the virtual display; restores the layout when it exits |
| Root daemon (optional) | root, via `SMAppService.daemon` | Takes `awdl0` down while a session is live (see §6) |
| iPhone app | iOS | Decode and present, all gestures and keyboard handling |

**Why a separate display helper process.** A virtual display lives exactly as long as the process that created it.
Putting it in a small child process means a crash or a quit always removes it. Its job is tiny: create the display,
switch modes when asked, restore and exit.

**Why native and not a web app.** Safari consumes ⌘+/−, ⌘←/→ and other keys before the page sees them, you can't get
a raw pointer plus touches plus hardware keys reliably, and you need hardware video decode with precise presentation
timing.

## 3. Requirements

- **Mac:** Apple silicon and a recent macOS. Grant Screen Recording and Accessibility to the host app.
- **iPhone:** any iPhone works; a foldable gets the extras. Xcode with a free Personal Team is enough to install on
  your own phone (apps signed that way expire after 7 days, so you rebuild weekly).
- **Tailscale** on both devices. Check `tailscale status` shows a **direct** path, not DERP, or latency suffers.
- Tools: Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (optional but handy).

### Signing the Mac side so permissions stick

Every rebuild of an ad-hoc-signed app looks like a new app to macOS, and you lose Screen Recording and Accessibility.
Create a self-signed **code signing** certificate once and sign every build with it:

1. Open Keychain Access › Certificate Assistant › Create a Certificate. Name it, for example, "MyRemote Local
   Signing", set Identity Type to *Self Signed Root* and Certificate Type to *Code Signing*.
2. In the Xcode project, use `CODE_SIGN_STYLE = Manual` and `CODE_SIGN_IDENTITY = "MyRemote Local Signing"`.

Permissions now survive rebuilds.

## 4. The virtual display (*private API*)

`CGVirtualDisplay` is private CoreGraphics API (the same one DeskPad and Chromium use). Declare it yourself in a
bridging header:

```objc
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property (strong) NSArray<CGVirtualDisplayMode *> *modes;
@property unsigned int hiDPI;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property (strong) NSString *name;
@property unsigned int vendorID, productID, serialNum, maxPixelsWide, maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property (strong) dispatch_queue_t queue;
@property (copy) void (^terminationHandler)(id, id);
@end
@interface CGVirtualDisplay : NSObject
@property (readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@end
```

What we learned the hard way:

1. **Retina:** set `hiDPI = 1` and register modes in *points* (for example 951×669). Then pick the mode whose
   `pixelWidth == 2 × width` with `CGConfigureDisplayWithDisplayMode`. Pass
   `kCGDisplayShowDuplicateLowResolutionModes` when listing modes, or the 2x mode is hidden.
2. **Register every size at creation**, for example the phone's size plus 800×568 for half-fold. Calling
   `applySettings` with a new list after a mode is selected is silently ignored. Switching between registered modes
   is near-instant.
3. **A new display has no modes until a display-configuration transaction touches it.** Always run a placement
   transaction right after creating it (origin plus no mirroring), even if nothing looks wrong.
4. **Use one stable identity** (vendor, product and serial), so macOS remembers its placement.
5. **The first creation can make it the main display and mirror your monitor.** Restore immediately (real display
   main at 0,0, virtual display beside it, no mirroring) with `CGCompleteDisplayConfiguration(..., .forSession)`, so
   nothing is saved permanently.
6. **Never create or reconfigure while the Mac is locked.** It fails with error 1014, and a half-done takeover can't
   be undone until unlock. Check `CGSessionCopyCurrentDictionary()["CGSSessionScreenIsLocked"]` first, and if a session
   ends while locked, keep the display until unlock and restore after.
7. **Smallest usable desktop at 2x is 800×568 points.** Smaller modes (760×540, 640×480) exist but macOS marks them
   unusable.
8. **Watchdog:** if the main display or mirroring changes behind your back, restore and exit.
9. **Don't churn mirroring.** Toggling mirror on and off repeatedly once panicked our test Mac. Change it only at
   session start and end.

**Mirror mode:** make the virtual display main at (0,0) and set every real display to mirror it
(`CGConfigureDisplayMirrorOfDisplay(cfg, real, virtual)`). On teardown, unmirror and put the real display back as main.

## 5. Capture and encode

- **ScreenCaptureKit:**
  - Use `SCStream` of the virtual display at its pixel size, `minimumFrameInterval` 1/60, pixel format
    `420YpCbCr8BiPlanarFullRange`, `queueDepth` 4 and `showsCursor` true.
  - Only frames whose `SCFrameStatus` is `.complete` carry new content; ignore the rest.
- **VideoToolbox HEVC:**
  - Create the session with `EnableLowLatencyRateControl`.
  - Set `RealTime` true, `AllowFrameReordering` false (no B-frames), `ExpectedFrameRate` 60 and
    `PrioritizeEncodingSpeedOverQuality` true; that last one cut encode time from about 12 ms to about 7 ms.
  - Set an `AverageBitRate` plus `DataRateLimits` (a hard 1-second cap) so busy content can't burst past the link.
  - Force a keyframe with `kVTEncodeFrameOptionKey_ForceKeyFrame` when the phone asks for one or after skipping
    frames.
- The phone decodes by feeding `CMSampleBuffer`s straight into an `AVSampleBufferDisplayLayer`, which uses the
  hardware decoder, and needs no Metal for this.

Typical numbers on home Wi-Fi: about 58 fps, encode about 8 ms, capture → on the phone screen about 13 ms p50.

## 6. Transport and the jitter that wasn't the network

- **TCP + TLS** with a self-signed P-256 identity built in memory on the Mac (`SecIdentity`). The phone pins the
  certificate's SHA-256 the first time it pairs (trust on first use). TCP is full-duplex, so input never waits behind
  video.
- **Listener:** don't bind to the Tailscale IP. `requiredLocalEndpoint` gave EADDRINUSE for every connection. Listen
  on the port and reject peers outside `100.64.0.0/10`.
- **Framing:** a 1-byte type plus a 4-byte length, then the payload. Message types:
  - `hello` and pairing messages;
  - input: move, button, scroll, key;
  - video: video config (parameter sets) and frames (header with frame id, capture time and keyframe flag, then NAL
    units);
  - housekeeping: ping/pong, ack, keyframe request, size request, session info.
- **Heartbeat:** the Mac pings every 2 s, and the phone acks every frame. If there's 6 s of silence the session is
  over; that catches half-open TCP when the phone is backgrounded. The phone should also hang up when it goes to
  the background.

**The mystery stutter: AWDL.** Exactly 2 frames per second arrived about 80 ms late. It wasn't the encoder, the
network or the phone. It was the Mac's **AWDL** interface (AirDrop, Handoff, Universal Control) hopping Wi-Fi
channels. `sudo ifconfig awdl0 down` cut p95 latency from about 85 ms to 17 ms. Fixes, best first:

- put the Mac on Ethernet;
- run a tiny root daemon (`SMAppService.daemon`, one admin approval) that takes `awdl0` down only during a session
  and restores it afterwards;
- an adaptive **jitter buffer** on the phone: present each frame at capture time plus a delay equal to the worst
  recent lateness over about 3 s, capped at 100 ms, decaying slowly.

**Congestion control (needed for 5G and guest Wi-Fi).** Without it, a fixed 20 Mb/s stream on a slower link queues
up and the picture falls seconds behind; it looks like input is broken. What works, after a few rounds of tuning:

1. **Start low and climb.** Start at 4 Mb/s, not 12–20: a fast start on a slow link fills the socket buffer with
   seconds of video before any feedback arrives.
2. **Give the opening keyframe a grace period.** The first frame of a session (and of every resize) is a large
   keyframe that can take half a second on a slow link. For 3 s after capture starts, don't cut the bitrate, and
   only skip frames if the backlog passes 1.5 s.
3. **Skip frames when the queue backs up.** Track frames sent but not yet acked. If the oldest one is more than
   400 ms old, stop sending new frames. When it drains, force a keyframe and resume (the phone can't decode across a
   gap), but **at most one forced keyframe every 2 s**: each keyframe is big, and forcing one after every skip makes a
   cascade that pins the bitrate at the minimum.
4. **Adapt the bitrate every 2 s against the path's own normal delay.**
   - Measure capture → ack with **no RTT correction**: subtracting RTT/2 produced negative readings whenever the
     queues were full, and a negative reading broke the controller.
   - "Normal" is the **25th percentile** of the last 15 per-tick p50s, not the minimum: one lucky reading otherwise
     makes the path's usual delay look like congestion forever. 5G or guest Wi-Fi with Tailscale sits at about
     130–160 ms when healthy; home Wi-Fi at about 15 ms.
   - Slack is `max(80 ms, half of normal)`. More than 3 frames skipped, or p50 above normal + slack: bitrate × 0.6,
     floor 1.2 Mb/s. No skips and p95 within half the slack: × 1.3, up to 20 Mb/s.
5. **Sharpen after motion.** A Space switch or a full-page scroll changes every pixel for half a second; at a low
   bitrate the encoder smears it, and afterwards the still picture only sharpens slowly frame by frame. When a
   frame is over 4× the average size, then frames go quiet again for 350 ms, force one keyframe (at most one a second).
6. Expire unacked entries older than any acked frame, because frames arrive in order. Otherwise a frame the phone
   chose not to ack wedges the backlog forever.

**QUIC?** The old `NWConnectionGroup` multi-stream API fails on macOS 27. The newer Swift API (`NetworkListener` +
`NetworkConnection<QUIC>`, `openStream` / `inboundStreams`, `conn.datagrams`) works. It's only worth it if you
measure real TCP retransmits on your path: `nettop -P -L 1 -n -x -p <host pid> -J bytes_out,re-tx` gives this
process's bytes sent and retransmitted; log the difference every 30 s during sessions. If you do switch, send one unidirectional stream per video frame, so a lost
packet delays only its own frame.

## 7. Input on the phone (the long tail)

### Touch types

- **Finger on the glass:** `UITouch.type == .direct`.
- **A real pointer** (iOS trackpad or mouse support): hover events via `UIHoverGestureRecognizer`, and
  `.indirectPointer` touches for clicks. Hide the iOS pointer with a `UIPointerInteraction` returning `.hidden()`.

### Bluetooth touchpad quirks (*quirk*, measured on the Acer FoldTouch Pro)

- **On an iPhone the touchpad only works with AssistiveTouch on** (Settings › Accessibility › Touch). Turn off its
  "Always Show Menu". `UIAccessibility.isAssistiveTouchRunning` reports false even when it's on, so don't trust it
  for UI hints.
- **A primary click arrives as a *direct* touch at the pointer**, with contact radius about 44.5. Treat a direct touch
  within 6 pt of the last hover point, with radius over 30, as a left click.
- **A two-finger tap** is a real secondary click plus a stray direct touch of radius about 13. Drop the stray one.
- **The keyboard firmware decodes gestures into keys:**
  - pinch = ⌘ + keypad +/− (HID 87/86); send ⌘= / ⌘−;
  - a 3- or 4-finger swipe = a quick ⌘← / ⌘→ burst; detect a ⌘ press followed by an arrow within 60 ms and send
    ⌃→ / ⌃← for Spaces, inverted so it moves the way a Mac trackpad does;
  - rotate = junk ⌘+arrow cycles; drop them.
- **iOS runs double-tap-drag on such touchpads itself.** The first tap never reaches the app, and the drag arrives as
  one touch identical to a physical click-drag. So the Mac's "lift and continue dragging" grace can't be mirrored for
  hardware touchpads, only for the on-screen touchpad.
- **In "iOS mode" the keyboard's fn+` sends a system Home key**, which apps can't intercept. Use the keyboard's macOS
  mode if you want Esc.

### Keyboard

- Read keys with `pressesBegan` / `pressesEnded` on a view that is first responder. **Don't use GameController
  `GCKeyboard`**: it delivered nothing and silenced UIKit presses.
- **iOS Full Keyboard Access must be off.** It swallows space, Tab, arrows and ⌘ combinations. Detect it and warn.
- **iOS reserves ⌘Tab and ⌘Space**; the app never sees them. Use stand-ins:
  - ⌥Tab → ⌘Tab: hold ⌘ on the Mac until ⌥ is released, so the app switcher behaves.
  - ⌥Space → ⌘Space for the Mac's Spotlight.
- Map HID usages to Mac virtual key codes yourself; it's a static table.
- **Key repeat:** macOS only auto-repeats real keyboards. Repeat held keys on the Mac side using
  `NSEvent.keyRepeatDelay` / `keyRepeatInterval`, and set `keyboardEventAutorepeat = 1` on the repeated events.
- An on-screen keyboard is a `UIView` adopting `UIKeyInput`, with an input accessory row: Esc, Tab, sticky ⌘⌥⌃,
  arrows, Done. iOS's "double space types a period" doesn't happen in a bare `UIKeyInput`, so implement it yourself.
- Set `editingInteractionConfiguration = .none` on your responders, or iOS's three-finger undo, copy and paste
  gestures eat your three-finger touches. Worse, they make touches vanish without an ended callback, so also prune
  "fingers" that are no longer in `event.allTouches`.

### On-screen touchpad mode

When a hardware touchpad isn't around, the glass becomes the touchpad:

- **One finger:** drag moves the pointer, tap clicks, and touch-pause-drag drags.
- **Two fingers:** drag scrolls, with phases and phone-side momentum; tap right-clicks.
- **Three fingers:** swipe left or right for Spaces, up for Mission Control, down for App Exposé (⌃+arrow). A
  three-finger tap toggles pan mode.
- **Pinch:** zooms the view on the phone, and the viewport follows the cursor near the edges.
- **Tap to drag:** read the Mac's own setting, `Dragging` and `DragLock` in `com.apple.AppleMultitouchTrackpad`, and
  send it to the phone. macOS doesn't apply these to injected events, so the phone has to do it:
  1. On a tap, send mouse-down and hold the mouse-up for about 0.28 s.
  2. If a touch arrives in that window and moves, it's a drag.
  3. When you lift mid-drag, keep holding for 0.8 s, or until the next tap if drag lock is on.

### The shortcut panel

- **Fixed shortcuts** (always there): Spotlight (⌘Space), App switcher, Mission Control (⌃↑), previous/next Space
  (⌃← / ⌃→), Copy, Paste, Undo, Lock screen (⌃⌘Q) and a button that opens the on-screen keyboard. Send ⌘ shortcuts
  with a real ⌘ press around the key, like a keyboard does.
- **Where:** in the half-folded layout it's a fixed row above the touchpad. Everywhere else a small handle sits at the
  bottom edge; tap or swipe it up to open a floating panel, which hides after 5 idle seconds or a touch elsewhere.
  Scrolling inside the panel must pause that timer.
- **The app switcher must stay open until the user picks.** First tap: hold ⌘, press Tab. Show a small bar with
  ← / → (⌘⇧Tab / ⌘Tab), Switch (release ⌘) and Cancel (⌘Esc, then release ⌘); a click on an app icon picks it too.
  An earlier version released ⌘ 1.2 s after the last tap, which switched before you could choose.
- **Per-app commands from the menus.** The Mac host watches `NSWorkspace.didActivateApplicationNotification`, reads
  the front app's menu bar with Accessibility (`AXUIElementCreateApplication` → `kAXMenuBarAttribute` → each menu's
  items, keeping those with `AXMenuItemCmdChar`, building the label from `AXMenuItemCmdModifiers`: 1 = ⇧, 2 = ⌥,
  4 = ⌃, 8 = no ⌘), skips the Apple and app menus, Window and Help, and anything already on the fixed row, and sends
  up to 16 to the phone. A tap sends back an id; the host runs `AXUIElementPerformAction(item, kAXPressAction)`, so no
  keys are involved and it works in every app. Number each list with a generation so a stale tap is ignored.
- **Let people choose.** A settings screen to show or hide the bar and the panel, reorder or remove shortcuts, add
  extras (Show Desktop, screenshot area, close window, find, new tab, emoji picker) and define their own key
  combination with a name.
- **Pan mode** (zoomed in on the small folded screen): a three-finger tap toggles it; in pan mode a two-finger drag
  moves the view instead of scrolling the Mac. Two-finger double-tap won't do: two-finger tap is already right-click.

### Foldables

- `UIHingeInteraction` (iOS 27.1) reports hinge state. Portrait plus half-folded means a split layout: Mac on top,
  touchpad and keyboard at the bottom.
- When the iOS keyboard covers the bottom half, put your extra-keys row in the bottom screen yourself instead of as an
  `inputAccessoryView`, which otherwise floats over the hinge.

## 8. The Touch Bar (tried, dead end)

The idea was to show each app's own Touch Bar on the phone. On a Mac without a Touch Bar:

- The private **DFRFoundation** framework still ships a simulator (what Sidecar and Touché use):
  `DFRTouchBarSimulatorCreate(3, 0, 3)` returns a `DFRTouchBarSimulator`, `DFRTouchBarSimulatorGetTouchBar` a
  `DFRTouchBar` of about 1004–1085 × 30 pt, and `DFRTouchBarSimulatorPostEventWithMouseActivity` exists for taps.
- **Getting its pixels failed.** `DFRTouchBarCreateDisplayStream` returns a `CGDisplayStream`, but it never delivered a
  frame (CGDisplayStream has been obsolete since macOS 15). The touch bar's `_handle` is a WindowServer DFR handle,
  not a display ID, so ScreenCaptureKit can't see it.
- SkyLight's `SLSDFRDisplayStreamCreate` fails the same way, even run from a process with Screen Recording while the
  displays are awake: a stream object, zero frames. Only Sidecar's `SLSDisplayStreamSidecarTouchBar` (unknown
  signature) is left untried.
- Fewer apps maintain Touch Bar layouts anyway. The menu commands above give per-app controls for every app without
  private API, so that's what we shipped.

## 9. Input on the Mac (injection)

- Post `CGEvent`s at `.cghidEventTap` from a `CGEventSource(stateID: .hidSystemState)`.
- **Arrows need extra flags** (keypad `0x200000` and fn `0x800000`) or system shortcuts like ⌃↑ and ⌃←/→ won't
  fire. F-keys and navigation keys need the fn flag.
- **Modifiers** go as `.flagsChanged` events.
- **Set the flags explicitly on mouse and scroll events**, replacing only the modifier bits (`0xFF0000`, the per-side
  bits `0x7F` and `0x2000`). Left alone, they inherit the HID system's modifier state. A ⌃-shortcut such as
  ⌃→ for Spaces can leave ⌃ set, turning every later click into a right-click. Clearing *all* flags breaks other
  things, so keep the non-modifier bits.
- **Scroll:** pixel units, `scrollWheelEventIsContinuous = 1`, explicit scroll and momentum phases.
- **Click count:** track double and triple clicks yourself (time window plus distance) and set
  `mouseEventClickState`.
- The host app must run the AppKit event loop, or its own window freezes.

## 10. A locked Mac (while you're logged in)

Surprisingly simple. The user-session host app keeps running while the Mac is locked, and **ScreenCaptureKit can
still capture the lock screen and injected input still reaches the password field.** No LoginWindow agent is needed.

1. If locked at connect, stream the **real** main display, scaled down to 1920×1200 or less (a 5K-backed monitor
   streamed at 3200 px froze the phone). Don't create the virtual display.
2. The display sleeps a few seconds after locking (ScreenCaptureKit then lists no displays). Call
   `IOPMAssertionDeclareUserActivity` before capture and every couple of seconds while locked.
3. Defer every display change (resize, teardown) until unlock.
4. On unlock, start the virtual display and switch the capture over **in the same session**; the phone just receives
   new parameter sets and a new size.

Before anyone logs in (right after a reboot) is a different problem: it needs a LoginWindow-session agent, and
Tailscale must be running before login. We didn't build that.

## 11. Pairing and security

- The host shows a 6-digit code (valid 5 minutes, single use).
- The phone sends the code in `hello`; the host returns a random per-phone token. The host stores only its SHA-256;
  the phone keeps the token in its Keychain.
- The phone pins the Mac's certificate fingerprint at pairing. If it ever changes, refuse and ask to re-pair.
- The host only accepts tailnet peers (`100.64.0.0/10`) and serves one session at a time.
- **Never log typed keys.** Log counts if you're debugging input.

## 12. Suggested build order

1. **Spike the virtual display** (one Swift file): create it at the phone's size at 2x, mirror, restore on exit. Do
   this with the Mac unlocked and while you're at it.
2. **Spike capture → encode → TCP → phone decode → layer** and measure latency end to end. Fix AWDL here.
3. **Input:** pointer and clicks, then keys, then scroll with phases, then gestures. Use a probe page or app to see
   what your keyboard and touchpad actually send before mapping anything.
4. **Pairing, TLS pinning, heartbeat.**
5. **Packaging:** a `.app` with the display helper and daemon inside, a dmg to drag into Applications, and permission
   prompts shown in a real window on launch. Prompts shown from a menu-bar-only app can appear on another Space.
6. **Polish:** congestion control, lock screen, foldable layouts, settings.

## 13. Known limits

- **Private API:** the virtual display can break with any macOS update.
- **Free signing:** with a Personal Team the iPhone app expires every 7 days. Installing over Wi-Fi needs the phone
  unlocked and, in newer Xcode, "nearby"; a cable always works.
- **Hardware touchpad drag:** lift-and-continue is impossible on hardware touchpads (iOS owns tap-drag).
- **Before login:** a Mac that nobody is logged into isn't reachable with this design.
- **Not built:** audio, file transfer, clipboard sync and multiple viewers.
