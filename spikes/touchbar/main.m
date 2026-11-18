// Touch Bar spike (2026-11-18): can a Mac without a Touch Bar get a virtual one (the private simulator Sidecar and
// Touché use), and can we read its pixels? Saves a few frames to <outdir>/tb-N.png, then exits.
// Usage: tbspike <outdir> [version]
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>

typedef void *DFRTouchBarSimulatorRef;
typedef void *DFRTouchBarRef;
extern DFRTouchBarSimulatorRef DFRTouchBarSimulatorCreate(int version, int a, int b);
extern DFRTouchBarRef DFRTouchBarSimulatorGetTouchBar(DFRTouchBarSimulatorRef sim);
extern void DFRTouchBarSimulatorInvalidate(DFRTouchBarSimulatorRef sim);
extern CGDisplayStreamRef DFRTouchBarCreateDisplayStream(DFRTouchBarRef tb, int displayID, dispatch_queue_t q, CGDisplayStreamFrameAvailableHandler h);
extern BOOL DFRSetStatus(int status);
extern CGDisplayStreamRef SLSDFRDisplayStreamCreate(int displayID, dispatch_queue_t q, CGDisplayStreamFrameAvailableHandler h);
extern int DFRGetStatus(void);
extern CGSize DFRGetScreenSize(void);

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    NSString *out = argc > 1 ? @(argv[1]) : @"/tmp";
    int version = argc > 2 ? atoi(argv[2]) : 3;
    [NSApplication sharedApplication];
    printf("status before: %d\n", DFRGetStatus());
    DFRTouchBarSimulatorRef sim = DFRTouchBarSimulatorCreate(version, 0, 3);
    printf("simulator: %p\n", sim);
    if (!sim) return 1;
    DFRTouchBarRef tb = DFRTouchBarSimulatorGetTouchBar(sim);
    printf("touch bar: %p  status: %d\n", tb, DFRGetStatus());
    DFRSetStatus(2);
    printf("status after set: %d  screen size: %.0fx%.0f\n", DFRGetStatus(), DFRGetScreenSize().width, DFRGetScreenSize().height);
    __block int n = 0;
    int did = argc > 3 ? atoi(argv[3]) : 0;
    int useSLS = argc > 4 ? atoi(argv[4]) : 0;
    CGDisplayStreamRef st = useSLS ? SLSDFRDisplayStreamCreate(did, dispatch_get_main_queue(), ^(CGDisplayStreamFrameStatus status, uint64_t t, IOSurfaceRef surf, CGDisplayStreamUpdateRef upd) {
        printf("SLS callback status=%d surf=%p %zux%zu\n", (int)status, surf, surf ? IOSurfaceGetWidth(surf) : 0, surf ? IOSurfaceGetHeight(surf) : 0); fflush(stdout);
        if (status == kCGDisplayStreamFrameStatusFrameComplete && surf && n < 4) { CIImage *ci = [CIImage imageWithIOSurface:surf]; NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCIImage:ci]; [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[out stringByAppendingPathComponent:[NSString stringWithFormat:@"tb-%d.png", n]] atomically:YES]; n++; }
      }) : DFRTouchBarCreateDisplayStream(tb, did, dispatch_get_main_queue(),
      ^(CGDisplayStreamFrameStatus status, uint64_t t, IOSurfaceRef surf, CGDisplayStreamUpdateRef upd) {
        printf("callback status=%d surf=%p\n", (int)status, surf); fflush(stdout); if (status != kCGDisplayStreamFrameStatusFrameComplete || !surf || n >= 4) return;
        size_t w = IOSurfaceGetWidth(surf), h = IOSurfaceGetHeight(surf);
        CIImage *ci = [CIImage imageWithIOSurface:surf];
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCIImage:ci];
        NSString *p = [out stringByAppendingPathComponent:[NSString stringWithFormat:@"tb-%d.png", n]];
        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:p atomically:YES];
        printf("frame %d: %zux%zu -> %s\n", n, w, h, p.UTF8String); fflush(stdout);
        n++;
      });
    printf("stream: %p\n", st); fflush(stdout);
    if (st) CGDisplayStreamStart(st);
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:6]];
    if (st) CGDisplayStreamStop(st);
    DFRTouchBarSimulatorInvalidate(sim);
    printf("done, frames: %d\n", n);
  }
  return 0;
}
