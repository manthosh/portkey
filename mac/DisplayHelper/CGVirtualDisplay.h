// Private CoreGraphics API, declared from an ObjC-runtime dump on macOS 27.0.1 (see dump.m).
// Same shape as used by DeskPad / Chromium's virtual display util.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface CGVirtualDisplayMode : NSObject
@property (readonly) unsigned int width, height;
@property (readonly) double refreshRate;
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (strong) NSArray<CGVirtualDisplayMode *> *modes;
@property unsigned int hiDPI;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (strong) NSString *name;
@property unsigned int vendorID, productID, serialNum, maxPixelsWide, maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property (strong) dispatch_queue_t queue;
@property (copy) void (^terminationHandler)(id, id);
@end

@interface CGVirtualDisplay : NSObject
@property (readonly) CGDirectDisplayID displayID;
@property (readonly) NSArray *modes;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@end
