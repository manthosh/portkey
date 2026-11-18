#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>
int main(){ CGDirectDisplayID ids[8]; uint32_t n=0; CGGetActiveDisplayList(8, ids, &n); printf("active displays: %u\n", n); for(uint32_t i=0;i<n;i++) printf(" %u asleep=%d\n", ids[i], CGDisplayIsAsleep(ids[i])); }
