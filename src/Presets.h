// Resolutions the virtual display can take. Pixels are what is streamed; retina halves the point size.
#import <Foundation/Foundation.h>
typedef struct { int w, h; BOOL retina; } Res;
// Hardware H.264 stops at 4096 x 2304, so larger panels get the largest picture of the same shape.
enum { kMaxW = 4096, kMaxH = 2304 };

static inline Res FitRes(int w, int h, BOOL retina) {
    double k = MIN(1.0, MIN((double)kMaxW / w, (double)kMaxH / h));
    Res r = { (int)(w * k + 0.5) & ~3, (int)(h * k + 0.5) & ~1, retina };
    return r;
}
static inline BOOL ValidRes(Res r) { return r.w >= 640 && r.h >= 480 && r.w <= kMaxW && r.h <= kMaxH; }
static inline NSString *ResKey(Res r) { return [NSString stringWithFormat:@"%dx%d%@", r.w, r.h, r.retina ? @"@2x" : @""]; }
static inline Res ResFromKey(NSString *s) {
    Res r = {0}; sscanf(s.UTF8String ?: "", "%dx%d", &r.w, &r.h); r.retina = [s hasSuffix:@"@2x"]; return r;
}
static inline NSString *ResText(Res r) {
    return r.retina ? [NSString stringWithFormat:@"%d × %d Retina", r.w, r.h] : [NSString stringWithFormat:@"%d × %d", r.w, r.h];
}
typedef struct { const char *group, *name; Res res; } Preset;
static const Preset kPresets[] = {
    { "iMac", "iMac 20-inch", {1680, 1050, NO} },
    { "iMac", "iMac 21.5-inch", {1920, 1080, NO} },
    { "iMac", "iMac 21.5-inch Retina 4K", {4096, 2304, YES} },
    { "iMac", "iMac 24-inch (2007–2009)", {1920, 1200, NO} },
    { "iMac", "iMac 24-inch (Apple silicon)", {4096, 2304, YES} },
    { "iMac", "iMac 27-inch (2009–2014)", {2560, 1440, NO} },
    { "iMac", "iMac 27-inch Retina 5K", {4096, 2304, YES} },
    { "Apple displays", "Cinema HD Display 23-inch", {1920, 1200, NO} },
    { "Apple displays", "Cinema and Thunderbolt Display 27-inch", {2560, 1440, NO} },
    { "Apple displays", "Studio Display", {4096, 2304, YES} },
    { "MacBook", "MacBook Air 11-inch", {1366, 768, NO} },
    { "MacBook", "MacBook Air 13-inch (before Retina)", {1440, 900, NO} },
    { "MacBook", "MacBook Air and Pro 13-inch Retina", {2560, 1600, YES} },
    { "MacBook", "MacBook Air 13-inch (M2 and later)", {2560, 1664, YES} },
    { "MacBook", "MacBook Air 15-inch", {2880, 1864, YES} },
    { "MacBook", "MacBook Pro 14-inch", {3024, 1964, YES} },
    { "MacBook", "MacBook Pro 15-inch Retina", {2880, 1800, YES} },
    { "MacBook", "MacBook Pro 16-inch (2019)", {3072, 1920, YES} },
    { "MacBook", "MacBook Pro 16-inch (Apple silicon)", {3456, 2234, YES} },
};
