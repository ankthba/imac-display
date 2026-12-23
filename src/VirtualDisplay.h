// Undocumented CoreGraphics classes, declared from their runtime signatures.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "Presets.h"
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

static inline CGVirtualDisplay *MakeVirtualDisplay(Res r) {
    Class D = NSClassFromString(@"CGVirtualDisplayDescriptor"), V = NSClassFromString(@"CGVirtualDisplay"),
          S = NSClassFromString(@"CGVirtualDisplaySettings"), M = NSClassFromString(@"CGVirtualDisplayMode");
    if (!D || !V || !S || !M) return nil;
    CGVirtualDisplayDescriptor *d = [D new];
    d.queue = dispatch_get_main_queue();
    d.name = @"iMac Display";
    d.maxPixelsWide = r.w; d.maxPixelsHigh = r.h;
    d.sizeInMillimeters = CGSizeMake(r.w * 25.4 / (r.retina ? 218 : 109), r.h * 25.4 / (r.retina ? 218 : 109));
    d.vendorID = 0x1AC0; d.productID = 0x2013; // One serial per resolution, so macOS remembers each one's arrangement separately.
    d.serialNum = (r.w == 2560 && r.h == 1440 && !r.retina) ? 1 : (uint32_t)(r.w << 16 | r.h << 1 | r.retina);
    // sRGB: the receiver converts from sRGB to the iMac panel's own profile exactly once.
    d.redPrimary = CGPointMake(0.640, 0.330); d.greenPrimary = CGPointMake(0.300, 0.600);
    d.bluePrimary = CGPointMake(0.150, 0.060); d.whitePoint = CGPointMake(0.3127, 0.3290);
    CGVirtualDisplay *v = [[V alloc] initWithDescriptor:d];
    CGVirtualDisplaySettings *s = [S new];
    s.hiDPI = r.retina;
    s.modes = @[[[M alloc] initWithWidth:r.retina ? r.w / 2 : r.w height:r.retina ? r.h / 2 : r.h refreshRate:60]];
    return (v && [v applySettings:s]) ? v : nil;
}
