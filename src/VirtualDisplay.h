// Undocumented CoreGraphics classes, declared from their runtime signatures.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
@interface CGVirtualDisplayDescriptor : NSObject
@property(strong) dispatch_queue_t queue;
@property(copy) NSString *name;
@property uint32_t maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(copy) void (^terminationHandler)(id, id);
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)w height:(uint32_t)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(copy) NSArray *modes;
@property uint32_t hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property(readonly) uint32_t displayID;
@end

static inline CGVirtualDisplay *MakeVirtualDisplay(void) {
    Class D = NSClassFromString(@"CGVirtualDisplayDescriptor"), V = NSClassFromString(@"CGVirtualDisplay"),
          S = NSClassFromString(@"CGVirtualDisplaySettings"), M = NSClassFromString(@"CGVirtualDisplayMode");
    if (!D || !V || !S || !M) return nil;
    CGVirtualDisplayDescriptor *d = [D new];
    d.queue = dispatch_get_main_queue();
    d.name = @"iMac Display";
    d.maxPixelsWide = 2560; d.maxPixelsHigh = 1440;
    d.sizeInMillimeters = CGSizeMake(597, 336);
    d.vendorID = 0x1AC0; d.productID = 0x2013; d.serialNum = 1;
    // sRGB: the receiver converts from sRGB to the iMac panel's own profile exactly once.
    d.redPrimary = CGPointMake(0.640, 0.330); d.greenPrimary = CGPointMake(0.300, 0.600);
    d.bluePrimary = CGPointMake(0.150, 0.060); d.whitePoint = CGPointMake(0.3127, 0.3290);
    CGVirtualDisplay *v = [[V alloc] initWithDescriptor:d];
    CGVirtualDisplaySettings *s = [S new];
    s.hiDPI = 0;
    s.modes = @[[[M alloc] initWithWidth:2560 height:1440 refreshRate:60]];
    return (v && [v applySettings:s]) ? v : nil;
}
