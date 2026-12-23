#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <os/lock.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <net/if.h>
#import <sys/sysctl.h>
#import "Common.h"

static NSUserDefaults *Pref(void) { return NSUserDefaults.standardUserDefaults; }
typedef struct { uint64_t cap, enc, recv, dec; uint8_t flags; } Times;

#pragma mark Audio
@interface Speaker : NSObject
- (void)push:(NSData *)d; - (void)reset; - (float)takePeak; - (int)takeDry;
@end
@implementation Speaker {
    AVAudioEngine *_eng; os_unfair_lock _l; float _ring[48000 * 2]; uint64_t _r, _w; BOOL _play; float _peak; BOOL _silent; dispatch_queue_t _aq; dispatch_source_t _pull; int _dry;
}
#define RING 48000
#define TARGET 3840 // 80 ms: rides out Wi-Fi jitter and stays close to the picture
- (instancetype)init {
    if ((self = [super init])) {
        _aq = dispatch_queue_create("audio", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _l = OS_UNFAIR_LOCK_INIT; _silent = [Pref() boolForKey:@"silent"];
        [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) { dispatch_async(self->_aq, ^{ [self->_eng startAndReturnError:nil]; }); }];
    }
    return self;
}
- (void)startEngine {
    _eng = [AVAudioEngine new];
    AVAudioFormat *f = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
    __unsafe_unretained Speaker *s = self; // lives as long as the app
    AVAudioSourceNode *src = [[AVAudioSourceNode alloc] initWithFormat:f renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *ts, AVAudioFrameCount n, AudioBufferList *o) {
        float *L = o->mBuffers[0].mData, *R = o->mBuffers[1].mData;
        os_unfair_lock_lock(&s->_l);
        uint64_t have = s->_w - s->_r;
        if (!s->_play && have >= TARGET) s->_play = YES;
        if (s->_play && have < n) { s->_play = NO; s->_dry++; } // ran dry: rebuild the cushion
        if (s->_play && have > TARGET * 2 + n) s->_r = s->_w - TARGET - n; // too far behind: catch up
        for (AVAudioFrameCount i = 0; i < n; i++) {
            float a = 0, b = 0;
            if (s->_play) { uint64_t k = (s->_r++ % RING) * 2; a = s->_ring[k]; b = s->_ring[k + 1]; }
            s->_peak = MAX(s->_peak, fabsf(a));
            L[i] = a; R[i] = b;
        }
        os_unfair_lock_unlock(&s->_l);
        return noErr;
    }];
    NSError *e;
    if (_silent) [_eng enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:f maximumFrameCount:4096 error:&e]; // tests: no speakers
    [_eng attachNode:src]; [_eng connect:src to:_eng.mainMixerNode format:f];
    if (![_eng startAndReturnError:&e]) NSLog(@"audio: %@", e);
    if (_silent) { // stand in for the sound card: pull 10 ms every 10 ms
        AVAudioPCMBuffer *b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:f frameCapacity:4096]; __block uint64_t done = 0, t0 = NowNs();
        _pull = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, DISPATCH_TIMER_STRICT, 0, _aq);
        dispatch_source_set_timer(_pull, DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC, 0);
        dispatch_source_set_event_handler(_pull, ^{ while (done + 480 <= (NowNs() - t0) * 48 / 1000000) { [s->_eng renderOffline:480 toBuffer:b error:nil]; done += 480; } });
        dispatch_resume(_pull);
    }
}
- (void)push:(NSData *)d { dispatch_async(_aq, ^{ [self take:d]; }); } // starting the engine is slow; never block video
- (void)take:(NSData *)d {
    if (!_eng) [self startEngine];
    NSUInteger n = MIN(d.length / 8, (NSUInteger)RING / 4);
    NSMutableData *flat = [NSMutableData dataWithLength:n * 8]; [d getBytes:flat.mutableBytes length:n * 8];
    const float *p = flat.bytes;
    os_unfair_lock_lock(&_l);
    if (_w - _r + n > RING) _r = _w + n - RING;
    for (NSUInteger i = 0; i < n; i++) { uint64_t k = (_w++ % RING) * 2; _ring[k] = p[2*i]; _ring[k+1] = p[2*i+1]; }
    os_unfair_lock_unlock(&_l);
}
- (void)reset { os_unfair_lock_lock(&_l); _r = _w; _play = NO; os_unfair_lock_unlock(&_l); }
- (float)takePeak { os_unfair_lock_lock(&_l); float p = _peak; _peak = 0; os_unfair_lock_unlock(&_l); return p; }
- (int)takeDry { os_unfair_lock_lock(&_l); int d = _dry; _dry = 0; os_unfair_lock_unlock(&_l); return d; }
@end

#pragma mark Video view
static NSString *const kShader = @"#include <metal_stdlib>\nusing namespace metal;\n"
"struct V { float4 p [[position]]; float2 uv; };\n"
"vertex V vs(uint i [[vertex_id]], constant float2 &s [[buffer(0)]]) { float2 q = float2((i << 1) & 2, i & 2); V v; v.uv = q; v.p = float4((q * float2(2, -2) + float2(-1, 1)), 0, 1); v.uv = (q - 0.5) / s + 0.5; return v; }\n"
"fragment float4 fs(V v [[stage_in]], texture2d<float> y [[texture(0)]], texture2d<float> c [[texture(1)]]) {\n"
" if (any(v.uv < 0) || any(v.uv > 1)) return float4(0, 0, 0, 1);\n"
" constexpr sampler l(filter::linear, address::clamp_to_edge);\n"
" float Y = y.sample(l, v.uv).r; float2 C = c.sample(l, v.uv).rg - 128.0 / 255.0;\n"
" return float4(saturate(float3(Y + 1.5748 * C.y, Y - 0.18732 * C.x - 0.46812 * C.y, Y + 1.8556 * C.x)), 1); }\n";

@interface VideoView : NSView
@property(copy) void (^onShown)(Times t, uint64_t shownNs);
@property(readonly) int replaced;
@property(atomic, copy) NSString *sizeText;
- (void)show:(CVPixelBufferRef)pb times:(Times)t;
- (void)clear;
- (void)snapshot:(NSString *)path;
@end
@implementation VideoView {
    CAMetalLayer *_ml; id<MTLDevice> _dev; id<MTLCommandQueue> _cq; id<MTLRenderPipelineState> _ps; CVMetalTextureCacheRef _cache;
    dispatch_queue_t _rq; os_unfair_lock _l; CVPixelBufferRef _next, _last; Times _nt; BOOL _sched; size_t _seenW, _seenH;
}
- (instancetype)initWithFrame:(NSRect)r {
    if ((self = [super initWithFrame:r])) {
        _l = OS_UNFAIR_LOCK_INIT;
        _rq = dispatch_queue_create("render", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _dev = MTLCreateSystemDefaultDevice(); _cq = [_dev newCommandQueue];
        _ml = [CAMetalLayer layer]; _ml.device = _dev; _ml.pixelFormat = MTLPixelFormatBGRA8Unorm; _ml.framebufferOnly = YES;
        _ml.maximumDrawableCount = 2; _ml.displaySyncEnabled = YES; _ml.opaque = YES; _ml.backgroundColor = NSColor.blackColor.CGColor;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); _ml.colorspace = cs; CGColorSpaceRelease(cs); // macOS matches sRGB to the panel once
        self.layer = _ml; self.wantsLayer = YES;
        NSError *e; id<MTLLibrary> lib = [_dev newLibraryWithSource:kShader options:nil error:&e];
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [lib newFunctionWithName:@"vs"]; d.fragmentFunction = [lib newFunctionWithName:@"fs"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        _ps = [_dev newRenderPipelineStateWithDescriptor:d error:&e];
        if (!_ps) NSLog(@"metal: %@", e);
        CVMetalTextureCacheCreate(NULL, NULL, _dev, NULL, &_cache);
    }
    return self;
}
- (void)resize { CGFloat s = self.window.backingScaleFactor ?: 1; _ml.contentsScale = s; _ml.drawableSize = CGSizeMake(MAX(1, self.bounds.size.width * s), MAX(1, self.bounds.size.height * s)); }
- (void)setFrameSize:(NSSize)n { [super setFrameSize:n]; [self resize]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self resize]; }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self resize]; }
- (void)show:(CVPixelBufferRef)pb times:(Times)t {
    if (CVPixelBufferGetWidth(pb) != _seenW || CVPixelBufferGetHeight(pb) != _seenH) { _seenW = CVPixelBufferGetWidth(pb); _seenH = CVPixelBufferGetHeight(pb); self.sizeText = [NSString stringWithFormat:@"%zu × %zu", _seenW, _seenH]; }
    CVPixelBufferRetain(pb);
    os_unfair_lock_lock(&_l);
    CVPixelBufferRef old = _next; _next = pb; _nt = t;
    if (old) _replaced++;
    BOOL go = !_sched; _sched = YES;
    os_unfair_lock_unlock(&_l);
    if (old) CVPixelBufferRelease(old);
    if (go) dispatch_async(_rq, ^{ [self draw]; });
}
- (id<MTLTexture>)plane:(int)i of:(CVPixelBufferRef)pb hold:(NSMutableArray *)hold {
    CVMetalTextureRef t = NULL;
    CVMetalTextureCacheCreateTextureFromImage(NULL, _cache, pb, NULL, i ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm,
        CVPixelBufferGetWidthOfPlane(pb, i), CVPixelBufferGetHeightOfPlane(pb, i), i, &t);
    if (!t) return nil;
    id<MTLTexture> x = CVMetalTextureGetTexture(t); [hold addObject:CFBridgingRelease(t)]; return x;
}
- (void)draw { @autoreleasepool {
    // Wait for a free drawable first, then pick up whatever frame is newest.
    id<CAMetalDrawable> dr = [_ml nextDrawable];
    os_unfair_lock_lock(&_l);
    CVPixelBufferRef pb = _next; Times t = _nt; _next = NULL; _sched = NO;
    os_unfair_lock_unlock(&_l);
    if (!pb) return;
    if (_last) CVPixelBufferRelease(_last);
    _last = pb;
    NSMutableArray *hold = [NSMutableArray arrayWithObject:(__bridge id)pb];
    id<MTLTexture> y = [self plane:0 of:pb hold:hold], c = [self plane:1 of:pb hold:hold];
    if (!dr || !y || !c || !_ps) return;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [_cq commandBuffer]; id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
    float dw = dr.texture.width, dh = dr.texture.height, pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb);
    float k = MIN(dw / pw, dh / ph); float sc[2] = { pw * k / dw, ph * k / dh };
    [en setRenderPipelineState:_ps]; [en setVertexBytes:sc length:sizeof sc atIndex:0];
    [en setFragmentTexture:y atIndex:0]; [en setFragmentTexture:c atIndex:1];
    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
    void (^cbk)(Times, uint64_t) = self.onShown;
    BOOL exact = NO;
    if (@available(macOS 10.15.4, *)) {
        exact = YES;
        // presentedTime is 0 when the display is off; fall back to "now".
        [dr addPresentedHandler:^(id<MTLDrawable> x) { if (cbk) cbk(t, x.presentedTime > 0 ? (uint64_t)(x.presentedTime * 1e9) : NowNs()); }];
    }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)hold; if (!exact && cbk) cbk(t, NowNs()); }];
    [cb presentDrawable:dr]; [cb commit];
} }
- (void)clear { dispatch_async(_rq, ^{ if (self->_last) { CVPixelBufferRelease(self->_last); self->_last = NULL; } }); }
- (void)snapshot:(NSString *)path { // raw decoded NV12, for tests
    dispatch_async(_rq, ^{
        CVPixelBufferRef pb = self->_last; if (!pb) return;
        CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        NSMutableData *d = [NSMutableData data];
        for (int p = 0; p < 2; p++) for (size_t j = 0; j < CVPixelBufferGetHeightOfPlane(pb, p); j++)
            [d appendBytes:(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, p) + j * CVPixelBufferGetBytesPerRowOfPlane(pb, p) length:CVPixelBufferGetWidth(pb)];
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        [d writeToFile:path atomically:YES];
    });
}
@end

#pragma mark App
@interface KeyWindow : NSWindow @end
@implementation KeyWindow - (BOOL)canBecomeKeyWindow { return YES; } - (BOOL)canBecomeMainWindow { return YES; } @end

@interface App : NSObject <NSApplicationDelegate>
@end
@implementation App {
    NSWindow *_win; VideoView *_video; NSTextField *_info, *_hud; Speaker *_spk; NSString *_code;
    dispatch_queue_t _q; nw_listener_t _listener; Link *_link; VTDecompressionSessionRef _dec; CMVideoFormatDescriptionRef _fmt;
    BOOL _needKey, _hw, _hideHud, _streaming; IOPMAssertionID _awake;
    double _bestRtt; int64_t _offset; int _pings; // sender clock minus ours
    os_unfair_lock _sl; NSMutableArray<NSNumber *> *_total; double _parts[4]; int _shown, _errors, _lastReplaced; uint64_t _bytes, _lastHud;
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    _q = dispatch_queue_create("net", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    _sl = OS_UNFAIR_LOCK_INIT; _total = [NSMutableArray array]; _spk = [Speaker new];
    _code = [Pref() stringForKey:@"code"];
    if (!_code) {
        const char *abc = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"; NSMutableString *s = [NSMutableString string];
        for (int i = 0; i < 12; i++) { if (i && i % 4 == 0) [s appendString:@"-"]; [s appendFormat:@"%c", abc[arc4random_uniform(32)]]; }
        _code = s; [Pref() setObject:s forKey:@"code"];
    }
    NSMenu *bar = [NSMenu new], *am = [NSMenu new]; NSMenuItem *it = [NSMenuItem new]; it.submenu = am; [bar addItem:it];
    [am addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"]; NSApp.mainMenu = bar;

    BOOL windowed = [Pref() boolForKey:@"windowed"];
    NSRect r = windowed ? NSMakeRect(80, 80, 1280, 720) : NSScreen.screens.firstObject.frame;
    _win = [[KeyWindow alloc] initWithContentRect:r styleMask:windowed ? NSWindowStyleMaskTitled | NSWindowStyleMaskClosable : NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    _win.backgroundColor = NSColor.blackColor; _win.title = @"iMac Display Receiver"; _win.releasedWhenClosed = NO;
    if (!windowed) { NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar; }
    NSView *root = [[NSView alloc] initWithFrame:_win.contentView.bounds]; root.wantsLayer = YES; _win.contentView = root;
    _video = [[VideoView alloc] initWithFrame:root.bounds]; _video.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; _video.hidden = YES; [root addSubview:_video];
    _info = [NSTextField wrappingLabelWithString:@""]; _info.alignment = NSTextAlignmentCenter; _info.textColor = NSColor.whiteColor; _info.font = [NSFont systemFontOfSize:22];
    _hud = [NSTextField labelWithString:@""]; _hud.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular]; _hud.textColor = NSColor.whiteColor;
    _hud.drawsBackground = YES; _hud.backgroundColor = [NSColor colorWithWhite:0 alpha:.7]; _hud.hidden = YES; _hud.maximumNumberOfLines = 0;
    for (NSView *v in @[_info, _hud]) { v.translatesAutoresizingMaskIntoConstraints = NO; [root addSubview:v]; }
    [NSLayoutConstraint activateConstraints:@[[_info.centerXAnchor constraintEqualToAnchor:root.centerXAnchor], [_info.centerYAnchor constraintEqualToAnchor:root.centerYAnchor], [_info.widthAnchor constraintLessThanOrEqualToConstant:900],
        [_hud.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12], [_hud.topAnchor constraintEqualToAnchor:root.topAnchor constant:12]]];
    [_win makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    _hideHud = ![Pref() boolForKey:@"stats"];

    __weak App *w = self;
    _video.onShown = ^(Times t, uint64_t ns) { [w shown:t at:ns]; };
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        if (e.keyCode == 53) { [NSApp terminate:nil]; return nil; }
        if ([e.charactersIgnoringModifiers.lowercaseString isEqual:@"s"] && !(e.modifierFlags & NSEventModifierFlagCommand)) { App *a = w; a->_hideHud = !a->_hideHud; a->_hud.hidden = a->_hideHud || !a->_streaming; [Pref() setBool:!a->_hideHud forKey:@"stats"]; return nil; }
        return e;
    }];
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("Acting as a display"), &_awake);
    [self waiting:@"Starting…"];
    [self listen];
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { [w second]; }];
    double secs = [Pref() doubleForKey:@"seconds"]; NSString *snap = [Pref() stringForKey:@"snapshot"];
    if (secs) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, secs * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (snap) [self->_video snapshot:snap];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; }); });
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }
- (NSString *)addresses {
    NSMutableArray *out = [NSMutableArray array]; struct ifaddrs *list, *i;
    if (getifaddrs(&list)) return @"";
    for (i = list; i; i = i->ifa_next) if (i->ifa_addr && i->ifa_addr->sa_family == AF_INET && !(i->ifa_flags & IFF_LOOPBACK)) {
        char b[INET_ADDRSTRLEN]; inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, b, sizeof b); [out addObject:@(b)];
    }
    freeifaddrs(list); return [out componentsJoinedByString:@"  or  "];
}
// The panel's real pixels, whatever scaling is chosen in System Preferences.
- (NSData *)screenInfo { // main
    NSScreen *s = _win.screen ?: NSScreen.screens.firstObject;
    CGDirectDisplayID d = [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    size_t w = 0, h = 0;
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(d, (__bridge CFDictionaryRef)@{ (id)kCGDisplayShowDuplicateLowResolutionModes: @YES });
    for (CFIndex i = 0; modes && i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if ((CGDisplayModeGetIOFlags(m) & 0x02000000) && CGDisplayModeGetPixelWidth(m) > w) { // kDisplayModeNativeFlag
            w = CGDisplayModeGetPixelWidth(m); h = CGDisplayModeGetPixelHeight(m);
        }
    }
    if (modes) CFRelease(modes);
    if (!w) { NSRect r = [s convertRectToBacking:s.frame]; w = r.size.width; h = r.size.height; }
    NSString *fake = [Pref() stringForKey:@"fakeScreen"]; // tests: "2560x1440" or "5120x2880@2x"
    BOOL retina = s.backingScaleFactor > 1;
    if (fake) { int a = 0, b = 0; sscanf(fake.UTF8String, "%dx%d", &a, &b); w = a; h = b; retina = [fake hasSuffix:@"@2x"]; }
    return [NSJSONSerialization dataWithJSONObject:@{ @"w": @(w), @"h": @(h), @"retina": @(retina) } options:0 error:nil];
}
- (void)waiting:(NSString *)s { // main
    _streaming = NO; _video.hidden = YES; _hud.hidden = YES; _info.hidden = NO; [NSCursor setHiddenUntilMouseMoves:NO];
    _info.stringValue = [NSString stringWithFormat:@"%@\n\nPairing code:  %@\n\nAddress:  %@\n\nEsc quits.  S shows speed and lag once connected.", s, _code, self.addresses];
}
- (void)listen {
    dispatch_async(_q, ^{
        nw_parameters_t p = LinkParameters(self->_code, YES);
        nw_listener_t l = self->_listener = nw_listener_create_with_port(PortString(), p);
        if (!l) { [self relisten]; return; }
        nw_listener_set_queue(l, self->_q);
        nw_listener_set_advertise_descriptor(l, nw_advertise_descriptor_create_bonjour_service(NULL, kService, NULL));
        nw_listener_set_state_changed_handler(l, ^(nw_listener_state_t st, nw_error_t e) {
            if (st == nw_listener_state_ready) dispatch_async(dispatch_get_main_queue(), ^{ if (!self->_streaming) [self waiting:@"Ready. Press Start on the MacBook."]; });
            if (st == nw_listener_state_failed) [self relisten];
        });
        nw_listener_set_new_connection_handler(l, ^(nw_connection_t c) { [self accept:c]; });
        nw_listener_start(l);
    });
}
- (void)relisten { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self listen]; }); }
- (void)accept:(nw_connection_t)c { // _q
    Link *k = [[Link alloc] initWithConnection:c queue:_q]; __weak App *w = self; __block Link *hold = k;
    k.onReady = ^{ // only reached with the right pairing code
        App *s = w; Link *me = hold; hold = nil; if (!s || !me) return;
        Link *old = s->_link; s->_link = me; [old close];
        [s resetDecoder]; s->_bestRtt = 1e9; s->_pings = 0; s->_needKey = YES; [s->_spk reset];
        [s ping:me];
        dispatch_async(dispatch_get_main_queue(), ^{ [me send:MsgHello flags:0 seq:0 time:NowNs() time2:0 payload:[s screenInfo]]; s->_info.stringValue = @"Connected. Waiting for the picture…"; });
    };
    __weak Link *wk = k;
    k.onMessage = ^(MsgHeader h, NSData *d) { App *s = w; if (s && s->_link == wk) [s message:h data:d]; };
    k.onClosed = ^(NSString *why) {
        App *s = w; hold = nil; if (!s || s->_link != wk) return;
        s->_link = nil; [s resetDecoder]; [s->_spk reset]; [s->_video clear];
        dispatch_async(dispatch_get_main_queue(), ^{ [s waiting:@"Disconnected. Waiting for the MacBook…"]; });
    };
    [k start];
}
- (void)ping:(Link *)k {
    if (_link != k) return;
    [k send:MsgPing flags:0 seq:0 time:NowNs() time2:0 payload:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (_pings++ < 20 ? 50 : 1000) * NSEC_PER_MSEC), _q, ^{ [self ping:k]; });
}
- (void)message:(MsgHeader)h data:(NSData *)d { // _q
    if (h.type == MsgAudio && d) [_spk push:d];
    else if (h.type == MsgVideo && d) { os_unfair_lock_lock(&_sl); _bytes += d.length; os_unfair_lock_unlock(&_sl); [self video:h data:d]; }
    else if (h.type == MsgPong) {
        uint64_t now = NowNs(); double rtt = now - h.time;
        _bestRtt *= 1.02; // let the estimate follow clock drift
        if (rtt <= _bestRtt) { _bestRtt = rtt; os_unfair_lock_lock(&_sl); _offset = (int64_t)h.time2 - (int64_t)(h.time + (now - h.time) / 2); os_unfair_lock_unlock(&_sl); }
    }
}
- (void)resetDecoder {
    if (_dec) { VTDecompressionSessionWaitForAsynchronousFrames(_dec); VTDecompressionSessionInvalidate(_dec); CFRelease(_dec); _dec = NULL; }
    if (_fmt) { CFRelease(_fmt); _fmt = NULL; }
}
- (void)video:(MsgHeader)h data:(NSData *)data {
    Link *k = _link; uint64_t recv = NowNs();
    void (^ack)(void) = ^{ [k send:MsgAck flags:0 seq:h.seq time:0 time2:0 payload:nil]; };
    const uint8_t *p = data.bytes; size_t n = data.length, off = 0;
    if (h.flags & FlagKey) {
        const uint8_t *ps[2]; size_t pn[2];
        for (int i = 0; i < 2; i++) {
            uint32_t len; if (off + 4 > n) { ack(); return; } memcpy(&len, p + off, 4); off += 4;
            if (len > n - off) { ack(); return; } ps[i] = p + off; pn[i] = len; off += len;
        }
        CMVideoFormatDescriptionRef f = NULL;
        if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, ps, pn, 4, &f)) { ack(); return; }
        if (!_dec || !VTDecompressionSessionCanAcceptFormatDescription(_dec, f)) {
            [self resetDecoder];
            NSDictionary *spec = @{ @"EnableHardwareAcceleratedVideoDecoder": @YES };
            NSDictionary *attr = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange), (id)kCVPixelBufferMetalCompatibilityKey: @YES, (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
            OSStatus st = VTDecompressionSessionCreate(NULL, f, (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)attr, NULL, &_dec);
            if (st) { NSLog(@"decoder error %d", (int)st); CFRelease(f); ack(); return; }
            VTSessionSetProperty(_dec, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
            CFTypeRef hw = NULL; VTSessionCopyProperty(_dec, CFSTR("UsingHardwareAcceleratedVideoDecoder"), NULL, &hw);
            _hw = hw && CFBooleanGetValue(hw); if (hw) CFRelease(hw);
        }
        if (_fmt) CFRelease(_fmt);
        _fmt = f; _needKey = NO;
    }
    if (_needKey || !_dec) { ack(); [k send:MsgKeyRequest flags:0 seq:0 time:0 time2:0 payload:nil]; return; }
    CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL; size_t sz = n - off;
    CMBlockBufferCreateWithMemoryBlock(NULL, NULL, sz, NULL, NULL, 0, sz, kCMBlockBufferAssureMemoryNowFlag, &bb);
    CMBlockBufferReplaceDataBytes(p + off, bb, 0, sz);
    CMSampleBufferCreateReady(NULL, bb, _fmt, 1, 0, NULL, 1, &sz, &sb);
    OSStatus st = VTDecompressionSessionDecodeFrameWithOutputHandler(_dec, sb, kVTDecodeFrame_EnableAsynchronousDecompression, NULL,
        ^(OSStatus s, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime a, CMTime b) {
            ack();
            if (s || !img) { [self decodeFailed:s link:k]; return; }
            Times t = { h.time, h.time2, recv, NowNs(), h.flags };
            [self->_video show:img times:t];
            if (!self->_streaming) dispatch_async(dispatch_get_main_queue(), ^{ [self live:k]; });
        });
    if (st) { ack(); [self decodeFailed:st link:k]; }
    if (sb) CFRelease(sb);
    if (bb) CFRelease(bb);
}
- (void)decodeFailed:(OSStatus)s link:(Link *)k {
    dispatch_async(_q, ^{
        if (self->_link != k || self->_needKey) return;
        NSLog(@"decode failed %d", (int)s); self->_errors++; self->_needKey = YES; [self resetDecoder];
        [k send:MsgKeyRequest flags:0 seq:0 time:0 time2:0 payload:nil];
    });
}
- (void)live:(Link *)k { // main
    if (_streaming || !k.ready) return;
    _streaming = YES; _info.hidden = YES; _video.hidden = NO; _hud.hidden = _hideHud; [NSCursor setHiddenUntilMouseMoves:YES];
}
- (void)shown:(Times)t at:(uint64_t)ns {
    os_unfair_lock_lock(&_sl);
    if (!(t.flags & FlagRefine)) {
        double send = ((int64_t)t.recv + _offset - (int64_t)t.enc) / 1e6;
        _parts[0] += ((int64_t)t.enc - (int64_t)t.cap) / 1e6; _parts[1] += send;
        _parts[2] += (t.dec - t.recv) / 1e6; _parts[3] += ((int64_t)ns - (int64_t)t.dec) / 1e6;
        [_total addObject:@(((int64_t)ns + _offset - (int64_t)t.cap) / 1e6)]; _shown++;
    }
    os_unfair_lock_unlock(&_sl);
}
- (void)second {
    if (!_streaming) return;
    os_unfair_lock_lock(&_sl);
    NSArray *tot = [_total sortedArrayUsingSelector:@selector(compare:)]; int n = _shown; double p[4]; memcpy(p, _parts, sizeof p); uint64_t bytes = _bytes;
    [_total removeAllObjects]; memset(_parts, 0, sizeof _parts); _shown = 0; _bytes = 0;
    os_unfair_lock_unlock(&_sl);
    uint64_t now = NowNs(); double secs = _lastHud ? (now - _lastHud) / 1e9 : 1; _lastHud = now;
    int rep = _video.replaced, d = rep - _lastReplaced; _lastReplaced = rep;
    NSString *s = tot.count ? [NSString stringWithFormat:@" %@   %.0f fps   %.0f Mbit/s   lag %.0f ms (worst %.0f) \n encode %.1f   network %.1f   decode %.1f   display %.1f ms \n dropped here %d   errors %d   %@ decoding ",
        _video.sizeText, n / secs, bytes * 8 / secs / 1e6, [tot[tot.count / 2] doubleValue], [tot.lastObject doubleValue], p[0] / n, p[1] / n, p[2] / n, p[3] / n, d, _errors, _hw ? @"hardware" : @"SOFTWARE"]
        : [NSString stringWithFormat:@" %@   Picture is still   %@ decoding ", _video.sizeText, _hw ? @"hardware" : @"SOFTWARE"];
    _hud.stringValue = s;
    if ([Pref() boolForKey:@"log"]) NSLog(@"%@ audio %.3f gaps %d", [s stringByReplacingOccurrencesOfString:@"\n" withString:@"|"], _spk.takePeak, _spk.takeDry);
}
@end

int main(void) { @autoreleasepool {
    NSApplication *a = NSApplication.sharedApplication; static App *d; d = [App new];
    a.delegate = d; [a setActivationPolicy:NSApplicationActivationPolicyRegular]; [a run];
} }
