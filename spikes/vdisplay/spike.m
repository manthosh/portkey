// Phase A spike: create a HiDPI virtual display, check it, resize it live, remove it.
// usage: ./spike W H [W2 H2]   (sizes in points; scale fixed at 2x). Self-terminates; never touches mirroring.
#import "CGVirtualDisplay.h"
#import <QuartzCore/QuartzCore.h>

static double now(void) { return CACurrentMediaTime(); }

static void report(const char *tag, CGDirectDisplayID id) {
  CGRect b = CGDisplayBounds(id);
  CGDisplayModeRef m = CGDisplayCopyDisplayMode(id);
  printf("[%s] id=%u online=%d main=%d bounds(pt)=%.0fx%.0f @(%.0f,%.0f) mode pt=%zux%zu px=%zux%zu scale=%.1f refresh=%.0f\n",
         tag, id, CGDisplayIsOnline(id), CGDisplayIsMain(id), b.size.width, b.size.height, b.origin.x, b.origin.y,
         m ? CGDisplayModeGetWidth(m) : 0, m ? CGDisplayModeGetHeight(m) : 0,
         m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0,
         m && CGDisplayModeGetWidth(m) ? (double)CGDisplayModeGetPixelWidth(m) / CGDisplayModeGetWidth(m) : 0,
         m ? CGDisplayModeGetRefreshRate(m) : 0);
  if (m) CGDisplayModeRelease(m);
}

static void listDisplays(const char *tag) {
  CGDirectDisplayID ids[16]; uint32_t n = 0;
  CGGetOnlineDisplayList(16, ids, &n);
  printf("[%s] online displays: %u ->", tag, n);
  for (uint32_t i = 0; i < n; i++) printf(" %u%s", ids[i], CGDisplayIsMain(ids[i]) ? "(main)" : "");
  printf("\n");
}

static BOOL waitFor(BOOL (^cond)(void), double timeout) {
  double t0 = now();
  while (now() - t0 < timeout) {
    if (cond()) return YES;
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
  }
  return NO;
}

static BOOL isPortrait(CGDirectDisplayID id) { CGRect b = CGDisplayBounds(id); return b.size.width < b.size.height; }

static CGVirtualDisplaySettings *settingsFor(unsigned w, unsigned h) {
  CGVirtualDisplaySettings *s = [CGVirtualDisplaySettings new];
  s.hiDPI = 1;
  // HiDPI: give the mode in points-ish and let the system derive 2x backing.
  s.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:w height:h refreshRate:60]];
  return s;
}

int main(int argc, char **argv) {
  @autoreleasepool {
    unsigned w = argc > 2 ? atoi(argv[1]) : 951, h = argc > 2 ? atoi(argv[2]) : 537;
    unsigned w2 = argc > 4 ? atoi(argv[3]) : 466, h2 = argc > 4 ? atoi(argv[4]) : 860;
    listDisplays("before");
    CGDirectDisplayID mainBefore = CGMainDisplayID();

    CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
    d.name = @"Remote Mac (spike)";
    d.vendorID = 0xEEEE; d.productID = 0x1234; d.serialNum = 1;
    d.maxPixelsWide = 4096; d.maxPixelsHigh = 4096;
    d.sizeInMillimeters = CGSizeMake(150, 85);
    d.queue = dispatch_get_main_queue();
    d.terminationHandler = ^(id a, id b) { printf("[event] terminationHandler fired\n"); };

    double t0 = now();
    CGVirtualDisplay *vd = [[CGVirtualDisplay alloc] initWithDescriptor:d];
    if (!vd) { printf("FAIL: initWithDescriptor returned nil\n"); return 1; }
    CGDirectDisplayID id = vd.displayID;
    BOOL ok = [vd applySettings:settingsFor(w, h)];
    printf("[create] displayID=%u applySettings=%d (%.0f ms)\n", id, ok, (now() - t0) * 1000);

    BOOL online = waitFor(^BOOL{ return (BOOL)CGDisplayIsOnline(id); }, 5);
    printf("[create] online after %.0f ms: %d\n", (now() - t0) * 1000, online);
    waitFor(^BOOL{ return NO; }, 1.0);
    listDisplays("after create");
    report("mode A", id);
    printf("[check] main display unchanged: %d\n", CGMainDisplayID() == mainBefore);

    // --- live resize (fold/unfold) ---
    double t1 = now();
    ok = [vd applySettings:settingsFor(w2, h2)];
    BOOL resized = waitFor(^BOOL{ return isPortrait(id) == (w2 < h2); }, 5);
    printf("[resize] applySettings=%d changed=%d in %.0f ms, same id still online=%d\n", ok, resized, (now() - t1) * 1000, CGDisplayIsOnline(id));
    waitFor(^BOOL{ return NO; }, 1.0);
    report("mode B", id);
    listDisplays("after resize");

    // --- back again, to time a second transition ---
    double t2 = now();
    [vd applySettings:settingsFor(w, h)];
    waitFor(^BOOL{ return isPortrait(id) == (w < h); }, 5);
    printf("[resize back] %.0f ms\n", (now() - t2) * 1000);
    report("mode A again", id);

    waitFor(^BOOL{ return NO; }, 2.0);
    vd = nil;  // releasing the object removes the display
    BOOL gone = waitFor(^BOOL{ return (BOOL)!CGDisplayIsOnline(id); }, 5);
    printf("[remove] display gone: %d\n", gone);
    listDisplays("end");
    printf("[check] main display unchanged at end: %d\n", CGMainDisplayID() == mainBefore);
  }
  return 0;
}
