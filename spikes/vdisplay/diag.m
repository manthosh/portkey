// Diagnostic: why are modes NULL, and does release inside its own autorelease pool remove the display promptly?
#import "CGVirtualDisplay.h"
#import <QuartzCore/QuartzCore.h>
static double T0; static double ms(void){return (CACurrentMediaTime()-T0)*1000;}
static void spin(double s){double t=CACurrentMediaTime();while(CACurrentMediaTime()-t<s)CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.05,false);}
int main(int argc,char**argv){
  setvbuf(stdout,NULL,_IONBF,0); T0=CACurrentMediaTime(); CGDirectDisplayID mainID=CGMainDisplayID(), vid=0;
  unsigned pw=atoi(argv[1]), ph=atoi(argv[2]); unsigned hidpi=atoi(argv[3]);
  @autoreleasepool {
    CGVirtualDisplayDescriptor *d=[CGVirtualDisplayDescriptor new];
    d.name=@"Remote Mac (diag)"; d.vendorID=0xEEEE; d.productID=0x1235; d.serialNum=3;
    d.maxPixelsWide=4096; d.maxPixelsHigh=4096; d.sizeInMillimeters=CGSizeMake(150,85); d.queue=dispatch_get_main_queue();
    CGVirtualDisplay *vd=[[CGVirtualDisplay alloc] initWithDescriptor:d]; vid=vd.displayID;
    CGVirtualDisplaySettings *s=[CGVirtualDisplaySettings new]; s.hiDPI=hidpi;
    s.modes=@[[[CGVirtualDisplayMode alloc] initWithWidth:pw height:ph refreshRate:60]];
    printf("apply(%u x %u, hiDPI=%u) -> %d ; vd.modes=%lu\n",pw,ph,hidpi,[vd applySettings:s],(unsigned long)vd.modes.count);
    for(int i=0;i<6;i++){
      spin(0.5);
      if(CGMainDisplayID()!=mainID||CGDisplayIsInMirrorSet(mainID)){ CGDisplayConfigRef c;CGBeginDisplayConfiguration(&c);
        CGConfigureDisplayMirrorOfDisplay(c,vid,kCGNullDirectDisplay);CGConfigureDisplayOrigin(c,mainID,0,0);
        CGConfigureDisplayOrigin(c,vid,(int32_t)CGDisplayBounds(mainID).size.width,0);CGCompleteDisplayConfiguration(c,kCGConfigureForSession);
        printf("[%5.0f] guard applied\n",ms()); }
      CGDisplayModeRef m=CGDisplayCopyDisplayMode(vid);
      CFArrayRef a=CGDisplayCopyAllDisplayModes(vid,NULL);
      CFArrayRef b=CGDisplayCopyAllDisplayModes(vid,(__bridge CFDictionaryRef)@{(__bridge NSString*)kCGDisplayShowDuplicateLowResolutionModes:@YES});
      CGRect r=CGDisplayBounds(vid);
      printf("[%5.0f] online=%d active=%d bounds=%.0fx%.0f pixelsWide=%zu cur=%s all=%ld dup=%ld",ms(),CGDisplayIsOnline(vid),CGDisplayIsActive(vid),
             r.size.width,r.size.height,CGDisplayPixelsWide(vid),m?"yes":"NULL",a?(long)CFArrayGetCount(a):-1L,b?(long)CFArrayGetCount(b):-1L);
      if(b) for(CFIndex k=0;k<CFArrayGetCount(b);k++){CGDisplayModeRef x=(CGDisplayModeRef)CFArrayGetValueAtIndex(b,k);
        printf(" %zux%zu/%zux%zu",CGDisplayModeGetWidth(x),CGDisplayModeGetHeight(x),CGDisplayModeGetPixelWidth(x),CGDisplayModeGetPixelHeight(x));}
      printf("\n"); if(m)CGDisplayModeRelease(m); if(a)CFRelease(a); if(b)CFRelease(b);
    }
    printf("vd.modes after: "); for(CGVirtualDisplayMode *x in vd.modes) printf("%ux%u ",x.width,x.height); printf("\n");
    vd=nil;
  }
  double t=CACurrentMediaTime(); while(CACurrentMediaTime()-t<8&&CGDisplayIsOnline(vid)) spin(0.05);
  printf("[%5.0f] after pool drain: display %s (%.0f ms)\n",ms(),CGDisplayIsOnline(vid)?"STILL ONLINE":"gone",(CACurrentMediaTime()-t)*1000);
  return 0;
}
