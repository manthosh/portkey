# Touch Bar spike (2026-11-18, macOS 27.0.1, Mac without a Touch Bar)

- DFRFoundation still ships the simulator: `DFRTouchBarSimulatorCreate(3, 0, 3)` returns a simulator,
  `DFRTouchBarSimulatorGetTouchBar` a touch bar, `DFRGetStatus` = 2, `DFRGetScreenSize` = 1004–1085 × 30 pt.
- `DFRTouchBarCreateDisplayStream(tb, 0|1, queue, handler)` returns a CGDisplayStream, but `CGDisplayStreamStart`
  never delivers a single callback (versions 2/3, display ids 0/1, run as a child of the app that has Screen
  Recording). CGDisplayStream is obsoleted since macOS 15; this path looks dead.
- Untried next route: host the Touch Bar's CoreAnimation context (`DFRElementGetCAContext` / `DFRCreateCAContext`)
  in an off-screen window with `CALayerHost` and capture that window with ScreenCaptureKit; taps via
  `DFRTouchBarSimulatorPostEventWithMouseActivity`. More reverse engineering, uncertain.
