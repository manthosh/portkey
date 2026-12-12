# Portkey

Use your Mac from an iPhone over [Tailscale](https://tailscale.com). The phone becomes a real second screen: the Mac
gets a virtual display at the phone's exact size and 2x pixel density, and a Bluetooth keyboard + touchpad drive it
the way they would drive a Mac.

Portkey was built for a foldable iPhone (iPhone Duo) with an Acer FoldTouch Pro keyboard, but it works from any
iPhone. It is a personal tool: no App Store, no accounts, no cloud. Just two apps and a tailnet.

> **Status:** works day to day for its author, but it is young software. It relies on a private macOS API
> (`CGVirtualDisplay`) that can break with any macOS update. Verified on macOS 27 and iOS 27.1.

## What it does

- **The phone is a Mac display.** A virtual display is created at the phone's size at 2x. In *mirror mode* it becomes
  the main display and your real monitors mirror it; everything is restored when you disconnect.
- **Input that feels native.** Clicks, right-click, scrolling with momentum, pinch-zoom, three-finger swipes for
  Spaces, Mission Control, key repeat, and Bluetooth touchpad quirks worked around.
- **A floating shortcut panel.** The front Mac app's own menu commands (read live through Accessibility) above a
  fixed row: Spotlight, app switcher, Mission Control, Spaces, copy/paste/undo, Lock.
- **Works on mobile data.** Adaptive bitrate and frame skipping keep it responsive on 5G.
- **Unlocks a locked Mac.** If you are logged in and the Mac is locked, you see the lock screen and can type the
  password from the phone.
- **Private by construction.** It only accepts tailnet peers, uses TLS with a pinned certificate, and pairs once with
  a 6-digit code.

## How it works

```
iPhone app (SwiftUI + UIKit)                    Mac
┌─────────────────────────────┐   Tailscale    ┌───────────────────────────────────────────┐
│ UIKit input view            │ ── TCP+TLS ──▶ │ Portkey Host (menu bar app)               │
│  touches / pointer / keys   │   input msgs   │  pairing, sessions, input injection       │
│ AVSampleBufferDisplayLayer  │ ◀── frames ─── │  ScreenCaptureKit → VideoToolbox HEVC     │
│  + jitter buffer            │                │ Display helper  (owns the virtual display)│
└─────────────────────────────┘                │ portkeyd        (root; AWDL off in-session)│
                                               └───────────────────────────────────────────┘
```

`portkeyd` is optional. It switches off the Mac's AWDL interface while a session is live, which removes a periodic
Wi-Fi stutter.

## Repository layout

| Path | What is in it |
|---|---|
| `ios/` | The iPhone app (`Portkey`), generated from `project.yml` with XcodeGen |
| `mac/` | Portkey Host (menu bar app), the display helper, and the `portkeyd` daemon |
| `Packages/PortkeyKit/` | Shared Swift package: wire protocol, jitter buffer, TLS transport |
| `docs/DESIGN.md` | Goals, decisions, and what the hardware actually sends |
| `docs/BUILD-YOUR-OWN.md` | A long guide to the approach and every gotcha met along the way |
| `design/icons/` | App icon sources |
| `spikes/` | Throwaway experiments that settled design questions (each has a `FINDINGS.md`) |

## Requirements

- A Mac on Apple silicon running macOS 15 or later, and an iPhone on iOS 18 or later.
- Xcode, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- Tailscale on both devices. Check `tailscale status`: a **direct** path to the Mac gives much lower latency than a
  relayed (DERP) one.
- An Apple ID. A free Personal Team is enough, but see [Signing](#signing).

## Build and install

### Mac host

The host is signed with a local self-signed certificate so macOS keeps its Screen Recording and Accessibility grants
across rebuilds. Create it once:

1. Keychain Access → Certificate Assistant → Create a Certificate.
2. Name it **Portkey Local Signing**, Identity Type **Self Signed Root**, Certificate Type **Code Signing**.

(Use another name by editing `CODE_SIGN_IDENTITY` in `mac/project.yml`.) Then:

```sh
cd mac
./package.sh            # builds mac/dist/Portkey.dmg
```

Open the DMG and drag **Portkey Host** to Applications. It lives in the menu bar and listens on port 7878.

On first launch, grant **Screen Recording**, **Accessibility** and **Local Network** when asked. After you change the
signing identity, reset a stale grant with `tccutil reset ScreenCapture local.portkey.host`.

**Optional: the AWDL daemon.** In Portkey Host → Settings, install `portkeyd`. macOS asks you to approve it under
System Settings → Login Items & Extensions; restart the app afterwards. If macOS refuses to register it, run
`mac/portkeyd/install.sh` by hand.

### iPhone app

```sh
export PORTKEY_TEAM_ID=<your 10-character Apple team ID>
cd ios
xcodegen generate
open PortkeyPhone.xcodeproj      # pick your iPhone, press Run
```

Or from the command line:

```sh
xcodebuild -project PortkeyPhone.xcodeproj -scheme Portkey -destination 'id=<device udid>' \
  -allowProvisioningUpdates build
xcrun devicectl device install app --device <device udid> <path to Portkey.app>
```

Developer Mode must be on (Settings → Privacy & Security → Developer Mode). `PORTKEY_TEAM_ID` is read by
`ios/project.yml`; without it the project has no signing team.

## Pairing and first use

1. On the Mac, open Portkey Host from the menu bar. It shows a 6-digit code, valid for 5 minutes and single use.
2. In the iPhone app, choose **Add Mac**, enter the Mac's Tailscale address and the code.
3. The phone stores a per-device token in its Keychain and pins the Mac's certificate. From then on, connecting needs
   no code. If the Mac's certificate ever changes, the app refuses and asks you to pair again.

## Using it

- **App switcher:** ⌥Tab on the keyboard acts as ⌘Tab on the Mac, and ⌥Space as ⌘Space, because iOS keeps the
  originals for itself.
- **Mouse and touchpad on iPhone** work only with **AssistiveTouch** turned on. iOS requires it; the app shows a hint.
- **Full Keyboard Access** (an iOS accessibility setting) swallows Space, Tab and ⌘ keys. Keep it off.
- **Foldables:** the half-folded laptop layout puts the Mac on top and a touchpad on the bottom half.
- Host log: `~/Library/Logs/Portkey/host.log`. It never records typed keys.

## Signing

With a free Personal Team, an iPhone app is valid for **7 days**. After that it will not open ("no longer available")
until you reinstall it. Options:

- Rebuild and reinstall from Xcode weekly.
- Use a re-signing tool that renews apps for you. Tools that refresh through an on-device VPN conflict with
  Tailscale, because iOS runs only one VPN at a time.
- Join the paid Apple Developer Program: builds then last a year, and TestFlight builds 90 days.

Installing over Wi-Fi needs the phone unlocked and nearby; a cable always works.

## Known limits

- **Private API.** The virtual display can break with any macOS update.
- **Not logged in.** A Mac that nobody has logged into (for example after a reboot) is not reachable.
- **Hardware touchpad drag.** Tap-and-drag lift-and-continue cannot be reproduced for hardware touchpads, because iOS
  handles that gesture itself.
- **Not built:** audio, file transfer, clipboard sync, multiple simultaneous viewers.
- Windows and Linux hosts are out of scope.

## Learn more

- [`docs/DESIGN.md`](docs/DESIGN.md): goals, decisions, and the measured behaviour of the touchpad and keyboard.
- [`docs/BUILD-YOUR-OWN.md`](docs/BUILD-YOUR-OWN.md): how to build your own, with every gotcha we hit.
- [`spikes/`](spikes/): the experiments behind the design.

## License

No license has been chosen yet, so by default all rights are reserved. Open an issue if you want to use any of it.
