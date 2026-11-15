// Phase A, take 2: guarded. Creates a virtual display, immediately restores the real main display and
// breaks any mirror set (session-scoped, never permanent), arms a watchdog that tears down + exits if main or
// mirroring changes, selects the 2x HiDPI mode, resizes live, then removes the display and times cleanup.
// usage: ./spike2 W H W2 H2   (sizes in POINTS)
#import "CGVirtualDisplay.h"
#import <QuartzCore/QuartzCore.h>

static CGVirtualDisplay *vd;
static CGDirectDisplayID vid, mainID;
static BOOL armed = NO;
static double T0;
static double ms(void) { return (CACurrentMediaTime() - T0) * 1000; }

static void state(const char *tag) {
  CGDirectDisplayID ids[16]; uint32_t n = 0; CGGetOnlineDisplayList(16, ids, &n);
  printf("[%6.0f ms] %-18s", ms(), tag);
  for (uint32_t i = 0; i < n; i++) {
    CGDirectDisplayID d = ids[i]; CGRect b = CGDisplayBounds(d); CGDisplayModeRef m = CGDisplayCopyDisplayMode(d);
    printf(" | %u%s%s %.0fx%.0f@%.0f,%.0f px %zux%zu", d, CGDisplayIsMain(d) ? " MAIN" : "",
           CGDisplayIsInMirrorSet(d) ? " MIRROR" : "", b.size.width, b.size.height, b.origin.x, b.origin.y,
           m ? CGDisplayModeGetPixelWidth(m) : 0, m ? CGDisplayModeGetPixelHeight(m) : 0);
    if (m) CGDisplayModeRelease(m);
  }
  printf("\n"); fflush(stdout);
}

static BOOL bad(void) {
  return CGMainDisplayID() != mainID || CGDisplayIsInMirrorSet(mainID) || (vid && CGDisplayIsInMirrorSet(vid));
}

static void teardown(const char *why, int code) {
  printf("[%6.0f ms] TEARDOWN: %s\n", ms(), why);
  vd = nil;
  double t = CACurrentMediaTime();
  while (CACurrentMediaTime() - t < 20 && vid && CGDisplayIsOnline(vid)) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
  printf("[%6.0f ms] display %u %s after %.0f ms\n", ms(), vid, CGDisplayIsOnline(vid) ? "STILL ONLINE" : "gone",
         (CACurrentMediaTime() - t) * 1000);
  state("final");
  exit(code);
}

static void pump(double seconds) {
  double t = CACurrentMediaTime();
  while (CACurrentMediaTime() - t < seconds) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    if (armed && bad()) { state("watchdog tripped"); teardown("main display or mirroring changed", 2); }
  }
}

static BOOL until(BOOL (^cond)(void), double seconds) {
  double t = CACurrentMediaTime();
  while (CACurrentMediaTime() - t < seconds) {
    if (cond()) return YES;
    pump(0.02);
  }
  return cond();
}

static CGVirtualDisplaySettings *settings2(unsigned a, unsigned b, unsigned c, unsigned d) {
  CGVirtualDisplaySettings *s = [CGVirtualDisplaySettings new];
  s.hiDPI = 1;
  s.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:a height:b refreshRate:60],
              [[CGVirtualDisplayMode alloc] initWithWidth:c height:d refreshRate:60]];
  return s;
}

// Put the real display back as main at (0,0), the virtual one to its right, no mirroring. Session-scoped.
static CGError guardLayout(void) {
  CGDisplayConfigRef c; CGError e = CGBeginDisplayConfiguration(&c);
  if (e) return e;
  CGConfigureDisplayMirrorOfDisplay(c, vid, kCGNullDirectDisplay);
  CGConfigureDisplayMirrorOfDisplay(c, mainID, kCGNullDirectDisplay);
  CGConfigureDisplayOrigin(c, mainID, 0, 0);
  CGConfigureDisplayOrigin(c, vid, (int32_t)CGDisplayBounds(mainID).size.width, 0);
  return CGCompleteDisplayConfiguration(c, kCGConfigureForSession);
}

// Select the HiDPI mode whose point size is w x h (pixels 2w x 2h). Session-scoped.
static BOOL selectHiDPI(unsigned w, unsigned h) {
  NSDictionary *opt = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
  __block CFArrayRef modes = NULL;
  double t = CACurrentMediaTime();
  until(^BOOL{ if (modes) CFRelease(modes); modes = CGDisplayCopyAllDisplayModes(vid, (__bridge CFDictionaryRef)opt);
               return modes && CFArrayGetCount(modes) > 0; }, 3);
  printf("[%6.0f ms] modes available after %.0f ms: %ld\n", ms(), (CACurrentMediaTime() - t) * 1000, modes ? (long)CFArrayGetCount(modes) : -1L);
  if (!modes) return NO;
  CGDisplayModeRef pick = NULL;
  printf("            modes offered:");
  for (CFIndex i = 0; i < CFArrayGetCount(modes); i++) {
    CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
    printf(" %zux%zu(px %zux%zu)", CGDisplayModeGetWidth(m), CGDisplayModeGetHeight(m), CGDisplayModeGetPixelWidth(m), CGDisplayModeGetPixelHeight(m));
    if (CGDisplayModeGetWidth(m) == w && CGDisplayModeGetHeight(m) == h && CGDisplayModeGetPixelWidth(m) == 2 * w) pick = m;
  }
  printf("\n");
  if (pick) printf("            picked %zux%zu px %zux%zu usableForDesktopGUI=%d\n", CGDisplayModeGetWidth(pick), CGDisplayModeGetHeight(pick),
                   CGDisplayModeGetPixelWidth(pick), CGDisplayModeGetPixelHeight(pick), CGDisplayModeIsUsableForDesktopGUI(pick));
  else printf("            no mode %ux%u @2x\n", w, h);
  BOOL ok = NO;
  if (pick) {
    CGDisplayConfigRef c; CGBeginDisplayConfiguration(&c);
    CGError e1 = CGConfigureDisplayWithDisplayMode(c, vid, pick, NULL);
    CGError e2 = CGCompleteDisplayConfiguration(c, kCGConfigureForSession);
    printf("            configure=%d complete=%d\n", e1, e2);
    ok = e2 == kCGErrorSuccess;
  }
  CFRelease(modes);
  return ok;
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc < 5) { fprintf(stderr, "usage: %s W H W2 H2 (points)\n", argv[0]); return 64; }
    unsigned w = atoi(argv[1]), h = atoi(argv[2]), w2 = atoi(argv[3]), h2 = atoi(argv[4]);
    setvbuf(stdout, NULL, _IONBF, 0); T0 = CACurrentMediaTime();
    mainID = CGMainDisplayID();
    signal(SIGTERM, SIG_DFL);
    { CFDictionaryRef sd = CGSessionCopyCurrentDictionary(); id lk = sd ? ((__bridge NSDictionary *)sd)[@"CGSSessionScreenIsLocked"] : nil;
      printf("[%6.0f ms] session locked=%s onConsole=%s\n", ms(), lk ? [[lk description] UTF8String] : "no-key", sd ? [[((__bridge NSDictionary *)sd)[@"kCGSSessionOnConsoleKey"] description] UTF8String] : "?"); BOOL locked = lk && [lk boolValue]; if (sd) CFRelease(sd); if (locked) { printf("refusing: screen is locked\n"); return 5; } }

    CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
    d.name = @"Remote Mac (spike)"; d.vendorID = 0xEEEE; d.productID = 0x1236; d.serialNum = 4;
    d.maxPixelsWide = 4096; d.maxPixelsHigh = 4096; d.sizeInMillimeters = CGSizeMake(150, 85);
    d.queue = dispatch_get_main_queue();
    d.terminationHandler = ^(id a, id b) { printf("[%6.0f ms] terminationHandler fired\n", ms()); };

    vd = [[CGVirtualDisplay alloc] initWithDescriptor:d];
    if (!vd) { printf("FAIL: init returned nil\n"); return 1; }
    vid = vd.displayID;
    [vd applySettings:settings2(w, h, w2, h2)];  // both sizes up front
    pump(1.2);  // no CG queries about the new display until it has settled
    if (!CGDisplayIsOnline(vid)) teardown("never came online", 3);
    state("created");
    printf("            observer: "); fflush(stdout); system("/tmp/dl2 | tr '\\n' ' '; echo");
    BOOL ready = until(^BOOL{ CGDisplayModeRef m = CGDisplayCopyDisplayMode(vid); if (m) CGDisplayModeRelease(m); return m != NULL; }, 4);
    printf("[%6.0f ms] display mode ready=%d\n", ms(), ready);
    state("ready");

    CGError e = bad() ? guardLayout() : 0;
    printf("[%6.0f ms] guardLayout -> %d\n", ms(), e);
    if (!until(^BOOL{ return !bad(); }, 2)) { state("guard failed"); teardown("could not restore main / break mirror", 4); }
    armed = YES;
    state("guarded");

    BOOL hi = selectHiDPI(w, h);
    pump(0.6);
    state(hi ? "2x selected" : "2x NOT found");
    printf("            observer: "); fflush(stdout); system("/tmp/dl2 | tr '\\n' ' '; echo");

    double t = CACurrentMediaTime();
    BOOL hi2 = selectHiDPI(w2, h2);   // fold = switch mode, no applySettings
    until(^BOOL{ CGRect b = CGDisplayBounds(vid); return (b.size.width < b.size.height) == (w2 < h2); }, 5);
    printf("[%6.0f ms] fold switch took %.0f ms (same id online=%d)\n", ms(), (CACurrentMediaTime() - t) * 1000, CGDisplayIsOnline(vid));
    double t3 = CACurrentMediaTime(); BOOL hi3 = selectHiDPI(w, h);
    until(^BOOL{ CGRect b = CGDisplayBounds(vid); return (b.size.width < b.size.height) == (w < h); }, 5);
    printf("[%6.0f ms] unfold switch took %.0f ms ok=%d\n", ms(), (CACurrentMediaTime() - t3) * 1000, hi3);
    state("unfolded again");
    hi3 = selectHiDPI(w2, h2); pump(0.5);
    pump(0.6);
    printf("[%6.0f ms] resize + 2x total %.0f ms\n", ms(), (CACurrentMediaTime() - t) * 1000);
    state(hi2 ? "resized, 2x" : "resized, 2x NOT found");

    pump(2.0);
    teardown("done", 0);
  }
}
