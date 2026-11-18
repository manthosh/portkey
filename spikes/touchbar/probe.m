#import <AppKit/AppKit.h>
#import <objc/runtime.h>
extern void *DFRTouchBarSimulatorCreate(int, int, int);
extern id DFRTouchBarSimulatorGetTouchBar(void *);
extern void DFRTouchBarSimulatorInvalidate(void *);
static void dump(Class c) {
  for (Class k = c; k && k != [NSObject class]; k = class_getSuperclass(k)) {
    printf("== %s\n", class_getName(k));
    unsigned n; Method *m = class_copyMethodList(k, &n);
    for (unsigned i = 0; i < n; i++) printf("  -%s\n", sel_getName(method_getName(m[i])));
    free(m);
    Ivar *iv = class_copyIvarList(k, &n);
    for (unsigned i = 0; i < n; i++) printf("  ivar %s %s\n", ivar_getName(iv[i]), ivar_getTypeEncoding(iv[i]));
    free(iv);
    objc_property_t *p = class_copyPropertyList(k, &n);
    for (unsigned i = 0; i < n; i++) printf("  @%s\n", property_getName(p[i]));
    free(p);
  }
}
int main() { @autoreleasepool {
  [NSApplication sharedApplication];
  void *sim = DFRTouchBarSimulatorCreate(3, 0, 3);
  printf("sim class: %s\n", object_getClassName((__bridge id)sim));
  dump(object_getClass((__bridge id)sim));
  id tb = DFRTouchBarSimulatorGetTouchBar(sim);
  printf("tb class: %s\n", object_getClassName(tb));
  dump(object_getClass(tb));
  unsigned n; Ivar *iv = class_copyIvarList(object_getClass(tb), &n);
  for (unsigned i = 0; i < n; i++) { const char *t = ivar_getTypeEncoding(iv[i]); if (t[0]=='@') printf("tb.%s = %s\n", ivar_getName(iv[i]), [[object_getIvar(tb, iv[i]) description] UTF8String]); }
  iv = class_copyIvarList(object_getClass((__bridge id)sim), &n);
  for (unsigned i = 0; i < n; i++) { const char *t = ivar_getTypeEncoding(iv[i]); if (t[0]=='@') printf("sim.%s = %s\n", ivar_getName(iv[i]), [[object_getIvar((__bridge id)sim, iv[i]) description] UTF8String]); }
  Ivar h = class_getInstanceVariable(object_getClass(tb), "_handle");
  uint32_t handle = *(uint32_t *)((uint8_t *)(__bridge void *)tb + ivar_getOffset(h));
  printf("handle = %u\n", handle);
  [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
  CGDirectDisplayID ids[16]; uint32_t cnt = 0; CGGetOnlineDisplayList(16, ids, &cnt);
  for (uint32_t i = 0; i < cnt; i++) printf("online display %u %zux%zu\n", ids[i], CGDisplayPixelsWide(ids[i]), CGDisplayPixelsHigh(ids[i]));
  cnt = 0; CGGetActiveDisplayList(16, ids, &cnt); printf("active %u\n", cnt);
  DFRTouchBarSimulatorInvalidate(sim);
}}
