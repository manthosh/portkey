#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
static void dump(const char *name) {
  Class c = objc_getClass(name);
  if (!c) { printf("== %s: NOT FOUND\n", name); return; }
  printf("== %s (super %s)\n", name, class_getName(class_getSuperclass(c)));
  unsigned n; objc_property_t *ps = class_copyPropertyList(c, &n);
  for (unsigned i = 0; i < n; i++) printf("  @property %s  [%s]\n", property_getName(ps[i]), property_getAttributes(ps[i]));
  free(ps);
  Method *ms = class_copyMethodList(c, &n);
  for (unsigned i = 0; i < n; i++) printf("  - %s  %s\n", sel_getName(method_getName(ms[i])), method_getTypeEncoding(ms[i]));
  free(ms);
  ms = class_copyMethodList(object_getClass(c), &n);
  for (unsigned i = 0; i < n; i++) printf("  + %s\n", sel_getName(method_getName(ms[i])));
  free(ms);
}
int main() {
  dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW);
  dump("CGVirtualDisplay"); dump("CGVirtualDisplayDescriptor"); dump("CGVirtualDisplaySettings"); dump("CGVirtualDisplayMode");
  return 0;
}
