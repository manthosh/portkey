# Spikes

Throwaway experiments that settled design questions. Results are in each folder's `FINDINGS.md`; `docs/DESIGN.md` has the decisions.

| Folder | Question |
|---|---|
| `vdisplay/` | Can we create a phone-sized 2x virtual display, resize it, and keep the real display main? |
| `capture/` | ScreenCaptureKit + VideoToolbox HEVC speed on that display |
| `stream/` | End to end to the iPhone over Tailscale (TCP spike; wire format in `PROTOCOL.md`) |

Building (app bundles are git-ignored; signing uses the local "Remote Mac Local Signing" identity so Screen Recording
permission survives rebuilds — bundle id `local.remotemac.capturespike` is the one that holds the grant):

```sh
# capture / stream host
mkdir -p X.app/Contents/MacOS && cp Info.plist X.app/Contents/
swiftc -O -import-objc-header CGVirtualDisplay.h main.swift -o X.app/Contents/MacOS/<CFBundleExecutable>
codesign -s "Remote Mac Local Signing" --force X.app
open -n --stdout "$PWD/run.log" --stderr "$PWD/run.log" X.app --args …     # stream host: <ip> <port> <seconds> <w> <h>

# iOS client
cd stream/ios && xcodegen generate
xcodebuild -scheme RemoteMacSpike -destination 'id=<device udid>' -derivedDataPath build -allowProvisioningUpdates build
xcrun devicectl device install app --device <udid> build/Build/Products/Debug-iphoneos/RemoteMacSpike.app
xcrun devicectl device process launch --terminate-existing --device <udid> dev.remotemac.spike.m4p -- -autoconnect <ip>:7878
```
