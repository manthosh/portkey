# Virtual display spike — findings (macOS 27.0.1, Mac + Dell U4025QW), 2026-11-14/15

Files: `dump.m` (ObjC runtime dump → `CGVirtualDisplay.h`), `spike.m` (first, unguarded), `spike2.m` (guarded), `diag.m`. Logs: `run-*.log`.

| Question | Result |
|---|---|
| Private API on macOS 27 | Present, same shape as DeskPad/Chromium. |
| Request size | Pass POINT size (e.g. 951×537) with `hiDPI = 1`; macOS offers `951×537 @ 1902×1074 px`; select it with `CGConfigureDisplayWithDisplayMode` (session scope). |
| Takeover on create | The first time an identity (vendor/product/serial) appears, macOS makes it main and/or mirrors the Dell. Guard (unmirror + Dell origin 0,0 + virtual to the right, `kCGConfigureForSession`) fixes it in ~0.3–0.8 s. macOS then remembers the identity as extended: later creates of the same identity don't take over. → use one stable identity. |
| Locked screen | Every display reconfiguration fails (error 1014), a takeover cannot be undone, and the display outlives its process until unlock. → never create the display while locked. |
| Removal | Display goes away when the owning process exits, not when the object is released. → own it in a helper process. |
| Fold/unfold | Put all sizes in the mode list at creation and switch modes; `applySettings:` with a new list is ignored once a mode was selected. Mode switch ≈ instant (unfold 2–5 ms). |
| Folded outer screen | `466×860 @2x` is offered but `CGDisplayModeIsUsableForDesktopGUI = 0`; selecting it fails with 1001. The folded phone width is below macOS's minimum desktop size. Unfolded 951×537 @2x works. |

Open: minimum usable width (probe several candidate modes in one run, read the usable flag); capture (ScreenCaptureKit) not tested yet.
