# Touch Bar spike (2026-11-18, macOS 27.0.1, Mac without a Touch Bar)

- DFRFoundation still ships the simulator: `DFRTouchBarSimulatorCreate(3, 0, 3)` returns a simulator,
  `DFRTouchBarSimulatorGetTouchBar` a touch bar, `DFRGetStatus` = 2, `DFRGetScreenSize` = 1004–1085 × 30 pt.
- `DFRTouchBarCreateDisplayStream(tb, 0|1, queue, handler)` returns a CGDisplayStream, but `CGDisplayStreamStart`
  never delivers a single callback (versions 2/3, display ids 0/1, run as a child of the app that has Screen
  Recording). CGDisplayStream is obsoleted since macOS 15; this path looks dead.
- Untried next route: host the Touch Bar's CoreAnimation context (`DFRElementGetCAContext` / `DFRCreateCAContext`)
  in an off-screen window with `CALayerHost` and capture that window with ScreenCaptureKit; taps via
  `DFRTouchBarSimulatorPostEventWithMouseActivity`. More reverse engineering, uncertain.

## Follow-up (same day)

- `DFRTouchBarSimulator` (ObjC) holds a `DFRTouchBar` whose `_handle` is a WindowServer DFR handle (14 here), not a
  CGDirectDisplayID: the virtual Touch Bar never appears in `CGGetOnlineDisplayList`, so ScreenCaptureKit can't see it.
- SkyLight exports `SLSDFRDisplayStreamCreate(int, queue, handler)` and Sidecar's `SLSDisplayStreamSidecarTouchBar`.
  `SLSDFRDisplayStreamCreate(0|14, …)` from Terminal (no Screen Recording): stream object, zero callbacks.
- Not yet tried: `SLSDFRDisplayStreamCreate` from a process that has Screen Recording, with the Mac's displays awake
  (during the run `CGGetActiveDisplayList` returned 0 — displays asleep — which alone can stop all frames), and
  Sidecar's `SLSDisplayStreamSidecarTouchBar` (signature unknown).
- Timebox spent; parked. Menu commands from Accessibility cover the "per-app controls" need without private API.

## Final try (2026-11-18, evening)

- Run as a child of Portkey Host (Screen Recording granted), Dell awake (`CGGetActiveDisplayList` = 1, not asleep):
  `SLSDFRDisplayStreamCreate(0|14, …)` and `DFRTouchBarCreateDisplayStream(tb, 0, …)` still deliver **zero**
  callbacks after `CGDisplayStreamStart`. Closed: on macOS 27 the virtual Touch Bar's pixels aren't reachable through
  any display-stream API. Only Sidecar's `SLSDisplayStreamSidecarTouchBar` (unknown signature) remains, not worth
  guessing at. The menu-command panel stays the per-app solution.
