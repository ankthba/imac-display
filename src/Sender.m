#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import "Common.h"
#import "VirtualDisplay.h"
#define MBIT 1000000.0

static NSUserDefaults *Pref(void) { return NSUserDefaults.standardUserDefaults; }

@interface Engine : NSObject <SCStreamOutput, SCStreamDelegate>
@property(copy) void (^onStatus)(NSString *);
@property(copy) void (^onEnded)(NSString *reason, BOOL retry); // main queue
@property BOOL pattern, sound;
@property double maxBitrate;
@property Res res; // zero width: match the other Mac
- (void)startWithEndpoint:(nw_endpoint_t)ep params:(nw_parameters_t)p;
- (void)stop;
@end

@implementation Engine {
    int W, H; BOOL _auto, _begun; NSString *_peer;
    dispatch_queue_t _q; Link *_link; CGVirtualDisplay *_display; SCStream *_stream;
    VTCompressionSessionRef _enc; dispatch_source_t _tick, _patternTimer;
    CVPixelBufferRef _latest; uint64_t _latestNs; BOOL _dirty, _forceKey, _stopped;
    uint32_t _seq, _acked, _sent; // submitted to the encoder, acknowledged by the iMac, handed to the network
    uint64_t _sentNs[256];
    double _bitrate, _goodRate, _rttAvg, _rttSum, _rttMin; int _rttN, _refines, _blocked; uint64_t _lastCap, _holdUntil, _lastAck, _started;
    // status counters, reset each second
    int _frames, _coalesced; uint64_t _bytes, _tickBytes; uint64_t _lastStatus; int _ticks;
    AudioObjectID _mutedDevice; IOPMAssertionID _awake; int _phase;
}
- (instancetype)init {
    if ((self = [super init])) {
        _q = dispatch_queue_create("engine", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    }
    return self;
}
- (void)status:(NSString *)s { dispatch_async(dispatch_get_main_queue(), ^{ if (!self->_stopped && self.onStatus) self.onStatus(s); }); }

- (void)startWithEndpoint:(nw_endpoint_t)ep params:(nw_parameters_t)p {
    _auto = !_res.w;
    _link = [[Link alloc] initWithConnection:nw_connection_create(ep, p) queue:_q];
    __weak Engine *w = self;
    _link.onReady = ^{
        Engine *s = w; if (!s) return;
        [s->_link send:MsgHello flags:0 seq:0 time:NowNs() time2:0 payload:nil];
        // Automatic waits for the receiver to describe its screen. Version 1.0 receivers never do, so give up quickly.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, s->_auto ? 2 * NSEC_PER_SEC : 0), dispatch_get_main_queue(), ^{
            if (s->_auto && !s->_begun) { s->_res = (Res){ 2560, 1440, NO }; s->_peer = @"no size reported, using the default"; }
            [s beginCapture];
        });
    };
    _link.onMessage = ^(MsgHeader h, NSData *d) { [w message:h data:d]; };
    _link.onClosed = ^(NSString *why) { [w end:why retry:YES]; };
    [_link start];
}
- (void)end:(NSString *)why retry:(BOOL)retry {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_stopped) return;
        [self stop];
        if (self.onEnded) self.onEnded(why, retry);
    });
}
- (void)stop { // main
    if (_stopped) return;
    _stopped = YES;
    [_link close];
    SCStream *st = _stream; _stream = nil;
    [st stopCaptureWithCompletionHandler:^(NSError *e) {}];
    [self unmute];
    if (_awake) { IOPMAssertionRelease(_awake); _awake = 0; }
    dispatch_async(_q, ^{
        if (self->_tick) dispatch_source_cancel(self->_tick);
        if (self->_patternTimer) dispatch_source_cancel(self->_patternTimer);
        self->_tick = nil; self->_patternTimer = nil;
        if (self->_enc) { VTCompressionSessionInvalidate(self->_enc); CFRelease(self->_enc); self->_enc = NULL; }
        if (self->_latest) { CVPixelBufferRelease(self->_latest); self->_latest = NULL; }
        dispatch_async(dispatch_get_main_queue(), ^{ self->_display = nil; }); // windows return to the MacBook
    });
}

#pragma mark Capture
- (void)beginCapture { // main
    if (_stopped || _begun) return;
    _begun = YES; W = _res.w; H = _res.h;
    IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("Streaming to iMac"), &_awake);
    dispatch_async(_q, ^{ [self setupEncoder]; });
    if (_pattern) { [self startPattern]; return; }
    _display = MakeVirtualDisplay(_res);
    if (!_display) { [self end:@"macOS refused to create the virtual display" retry:NO]; return; }
    [self findDisplay:20];
}
- (void)findDisplay:(int)tries {
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_stopped) return;
            if (e) { [self end:[NSString stringWithFormat:@"Screen Recording permission needed (%@)", e.localizedDescription] retry:NO]; return; }
            for (SCDisplay *d in c.displays) if (d.displayID == self->_display.displayID) { [self capture:d]; return; }
            if (!tries) { [self end:@"The virtual display never appeared" retry:YES]; return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self findDisplay:tries - 1]; });
        });
    }];
}
- (void)capture:(SCDisplay *)d {
    SCStreamConfiguration *c = [SCStreamConfiguration new];
    c.width = W; c.height = H;
    c.minimumFrameInterval = CMTimeMake(1, 120); // never throttle below the display's own 60 Hz
    c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    c.colorSpaceName = kCGColorSpaceSRGB;
    c.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
    c.queueDepth = 6; c.showsCursor = YES;
    c.capturesAudio = _sound; c.sampleRate = 48000; c.channelCount = 2; c.excludesCurrentProcessAudio = YES;
    SCContentFilter *f = [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
    _stream = [[SCStream alloc] initWithFilter:f configuration:c delegate:self];
    NSError *e = nil;
    [_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_q error:&e];
    if (_sound && !e) [_stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_q error:&e];
    if (e) { [self end:e.localizedDescription retry:NO]; return; }
    [_stream startCaptureWithCompletionHandler:^(NSError *err) {
        if (err) { [self end:err.localizedDescription retry:NO]; return; }
        dispatch_async(dispatch_get_main_queue(), ^{ if (!self->_stopped && self->_sound) [self mute]; });
    }];
}
- (void)stream:(SCStream *)s didStopWithError:(NSError *)e {
    [self end:e.localizedDescription retry:e.code != SCStreamErrorUserStopped];
}
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    if (_stopped || !CMSampleBufferIsValid(sb)) return;
    if (type == SCStreamOutputTypeAudio) { [self audio:sb]; return; }
    NSDictionary *info = [(__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sb, false) firstObject];
    if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (pb) [self frame:pb at:(uint64_t)(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) * 1e9)];
}
- (void)audio:(CMSampleBufferRef)sb {
    AudioBufferList *abl; size_t need = 0; CMBlockBufferRef bb = NULL;
    CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, &need, NULL, 0, NULL, NULL, 0, NULL);
    if (!need) return;
    abl = malloc(need);
    if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, NULL, abl, need, NULL, NULL, kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &bb) == noErr) {
        CMItemCount n = CMSampleBufferGetNumSamples(sb);
        NSMutableData *out = [NSMutableData dataWithLength:n * 2 * sizeof(float)];
        float *o = out.mutableBytes;
        if (abl->mNumberBuffers >= 2) {
            float *l = abl->mBuffers[0].mData, *r = abl->mBuffers[1].mData;
            for (CMItemCount i = 0; i < n; i++) { o[2*i] = l[i]; o[2*i+1] = r[i]; }
        } else if (abl->mBuffers[0].mDataByteSize >= out.length) memcpy(o, abl->mBuffers[0].mData, out.length);
        [_link send:MsgAudio flags:0 seq:0 time:NowNs() time2:0 payload:out];
        CFRelease(bb);
    }
    free(abl);
}

#pragma mark Encoder
- (void)setupEncoder {
    if (_stopped) return;
    NSMutableDictionary *spec = [@{ (id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES } mutableCopy];
    if ([Pref() boolForKey:@"lowlat"]) spec[(id)kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = @YES;
    OSStatus st = VTCompressionSessionCreate(NULL, W, H, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec, NULL, NULL, NULL, NULL, &_enc);
    if (st) { [self end:[NSString stringWithFormat:@"Video encoder error %d", (int)st] retry:NO]; return; }
    _bitrate = MIN(40 * MBIT, _maxBitrate); _goodRate = _maxBitrate; _rttMin = 1e9; _lastAck = _started = NowNs();
    NSDictionary *props = @{
        (id)kVTCompressionPropertyKey_RealTime: @YES,
        (id)kVTCompressionPropertyKey_AllowFrameReordering: @NO,
        (id)kVTCompressionPropertyKey_ProfileLevel: (id)kVTProfileLevel_H264_High_AutoLevel,
        (id)kVTCompressionPropertyKey_ExpectedFrameRate: @60,
        (id)kVTCompressionPropertyKey_MaxKeyFrameInterval: @(1 << 20),
        (id)kVTCompressionPropertyKey_AverageBitRate: @((int)_bitrate),
        (id)kVTCompressionPropertyKey_ColorPrimaries: (id)kCVImageBufferColorPrimaries_ITU_R_709_2,
        (id)kVTCompressionPropertyKey_TransferFunction: (id)kCVImageBufferTransferFunction_sRGB,
        (id)kVTCompressionPropertyKey_YCbCrMatrix: (id)kCVImageBufferYCbCrMatrix_ITU_R_709_2 };
    for (NSString *k in props) {
        OSStatus r = VTSessionSetProperty(_enc, (__bridge CFStringRef)k, (__bridge CFTypeRef)props[k]);
        if (r) NSLog(@"encoder ignored %@ (%d)", k, (int)r);
    }
    VTCompressionSessionPrepareToEncodeFrames(_enc);
    _forceKey = YES;
    _tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
    dispatch_source_set_timer(_tick, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    __weak Engine *w = self;
    dispatch_source_set_event_handler(_tick, ^{ [w tick]; });
    dispatch_resume(_tick);
}
- (void)frame:(CVPixelBufferRef)pb at:(uint64_t)ns {
    if (_dirty) _coalesced++; // an older frame never went out; only the newest matters
    CVPixelBufferRetain(pb); if (_latest) CVPixelBufferRelease(_latest);
    _latest = pb; _latestNs = ns; _dirty = YES; _refines = 0; _lastCap = NowNs();
    [self pump];
}
// Encode only when the iMac is keeping up, so a slow moment costs frames, not growing lag.
- (void)pump {
    if (!_dirty || !_latest || !_enc) return;
    if ((int32_t)(_seq - _acked) >= (_rttAvg > 60 ? 2 : 3)) { // a shorter queue on a slow link means less lag
        if ((int32_t)(_sent - _acked) >= 2) _blocked++; // waiting on the network, not on the encoder
        return;
    }
    _dirty = NO;
    [self encode:0];
}
- (void)encode:(uint8_t)flags {
    uint32_t seq = ++_seq; uint64_t cap = _latestNs;
    _sentNs[seq & 255] = 0;
    NSDictionary *opt = _forceKey ? @{ (id)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES } : nil;
    _forceKey = NO;
    OSStatus st = VTCompressionSessionEncodeFrameWithOutputHandler(_enc, _latest, CMTimeMake(NowNs() / 1000, 1000000), kCMTimeInvalid, (__bridge CFDictionaryRef)opt, NULL,
        ^(OSStatus s, VTEncodeInfoFlags info, CMSampleBufferRef sb) {
            NSData *d = nil; BOOL key = NO;
            if (!s && sb && !(info & kVTEncodeInfo_FrameDropped)) d = [self pack:sb key:&key];
            uint64_t done = NowNs();
            dispatch_async(self->_q, ^{
                if (self->_stopped) return;
                if (!d) { self->_acked = seq; self->_dirty = YES; if (s) self->_forceKey = YES; return; }
                self->_sentNs[seq & 255] = NowNs(); self->_sent = seq; // network time starts here, not at encode
                self->_bytes += d.length; self->_tickBytes += d.length; self->_frames++;
                [self->_link send:MsgVideo flags:flags | (key ? FlagKey : 0) seq:seq time:cap time2:done payload:d];
            });
        });
    if (st) { _acked = seq; _forceKey = YES; NSLog(@"encode error %d", (int)st); }
}
- (NSData *)pack:(CMSampleBufferRef)sb key:(BOOL *)key {
    NSDictionary *a = [(__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sb, false) firstObject];
    *key = ![a[(id)kCMSampleAttachmentKey_NotSync] boolValue];
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t len = CMBlockBufferGetDataLength(bb);
    NSMutableData *d = [NSMutableData dataWithCapacity:len + 256];
    if (*key) for (size_t i = 0; i < 2; i++) { // SPS, PPS
        const uint8_t *p; size_t n;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(CMSampleBufferGetFormatDescription(sb), i, &p, &n, NULL, NULL)) return nil;
        uint32_t n32 = (uint32_t)n; [d appendBytes:&n32 length:4]; [d appendBytes:p length:n];
    }
    size_t off = d.length; d.length = off + len;
    return CMBlockBufferCopyDataBytes(bb, 0, len, (uint8_t *)d.mutableBytes + off) ? nil : d;
}

#pragma mark Flow control
- (void)hello:(NSData *)d {
    NSDictionary *i = [NSJSONSerialization JSONObjectWithData:[NSData dataWithData:d] options:0 error:nil];
    if (![i isKindOfClass:NSDictionary.class] || ![i[@"w"] isKindOfClass:NSNumber.class] || ![i[@"h"] isKindOfClass:NSNumber.class]) return;
    int w = [i[@"w"] intValue], h = [i[@"h"] intValue]; BOOL retina = [i[@"retina"] isEqual:@YES];
    if (w < 640 || h < 480 || w > 16384 || h > 16384) return;
    Res r = FitRes(w, h, retina);
    if (!ValidRes(r)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_auto || self->_begun) return;
        self->_res = r; self->_peer = [NSString stringWithFormat:@"matched to a %d × %d screen", w, h];
        [self beginCapture];
    });
}
- (void)message:(MsgHeader)h data:(NSData *)d {
    if (h.type == MsgHello && d) [self hello:d];
    else if (h.type == MsgPing) [_link send:MsgPong flags:0 seq:0 time:h.time time2:NowNs() payload:nil];
    else if (h.type == MsgKeyRequest) { _forceKey = YES; _dirty = _latest != NULL; [self pump]; }
    else if (h.type == MsgAck && (int32_t)(h.seq - _acked) > 0 && (int32_t)(_seq - h.seq) >= 0) {
        _acked = h.seq; _lastAck = NowNs();
        uint64_t sent = _sentNs[h.seq & 255];
        if (sent) { double rtt = (_lastAck - sent) / 1e6; _rttSum += rtt; _rttN++; _rttMin = MIN(_rttMin, rtt); }
        [self pump];
    }
}
- (void)setRate:(double)r {
    r = MAX(6 * MBIT, MIN(_maxBitrate, r));
    if (fabs(r - _bitrate) < 0.02 * _bitrate) return;
    _bitrate = r;
    if (_enc) VTSessionSetProperty(_enc, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@((int)r));
}
- (void)tick { // every 100 ms
    uint64_t now = NowNs();
    BOOL idle = _seq == _acked;
    if (now - _started < 1500000000ull) { _blocked = 0; _rttSum = 0; _rttN = 0; } // let both ends warm up before judging the link
    if (!idle && _blocked > 0 && now - _lastAck > 500000000ull) [self setRate:_bitrate * 0.7];
    [self pump];
    // Still image: resend it a few times so compression artifacts clean up.
    if (idle && !_dirty && _latest && _refines < 8 && now - _lastCap > 80000000ull) { _refines++; [self encode:FlagRefine]; }
    if (++_ticks % 3 == 0) {
        double rtt = _rttN ? _rttSum / _rttN : 0, used = _tickBytes * 8 / 0.3;
        _rttAvg = rtt;
        if (_rttN && (rtt > MAX(45, _rttMin * 2.5) || _blocked > 3)) {
            if (now > _holdUntil) { _goodRate = _bitrate * 0.85; [self setRate:_bitrate * (rtt > 80 ? 0.45 : 0.75)]; _holdUntil = now + 600000000ull; }
        } else if (_rttN && now > _holdUntil && used > _bitrate * 0.5) [self setRate:_bitrate * (_bitrate < _goodRate ? 1.25 : 1.04)]; // quick back to what worked, then probe gently
        _rttSum = 0; _rttN = 0; _blocked = 0; _tickBytes = 0;
        _rttMin *= 1.01; // slowly forget the best case if conditions change
    }
    if (now - _lastStatus > 1000000000ull) {
        double secs = _lastStatus ? (now - _lastStatus) / 1e9 : 1;
        NSString *s = [NSString stringWithFormat:@"Connected over %@ at %@%@: %.0f fps, %.0f Mbit/s now, limit %.0f, %d frames skipped",
                       _link.interfaceName, ResText(_res), _peer ? [NSString stringWithFormat:@" (%@)", _peer] : @"", _frames / secs, _bytes * 8 / secs / MBIT, _bitrate / MBIT, _coalesced];
        if ([Pref() boolForKey:@"autostart"]) NSLog(@"%@", s);
        [self status:s];
        _frames = _coalesced = 0; _bytes = 0; _lastStatus = now;
    }
}

#pragma mark Speakers
- (void)mute {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectID dev = 0; UInt32 sz = sizeof dev, on = 0;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, &dev)) return;
    AudioObjectPropertyAddress m = { kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    sz = sizeof on;
    if (AudioObjectGetPropertyData(dev, &m, 0, NULL, &sz, &on) || on) return; // unsupported, or already muted by the user
    on = 1;
    if (!AudioObjectSetPropertyData(dev, &m, 0, NULL, sizeof on, &on)) _mutedDevice = dev;
}
- (void)unmute {
    if (!_mutedDevice) return;
    UInt32 off = 0;
    AudioObjectPropertyAddress m = { kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    AudioObjectSetPropertyData(_mutedDevice, &m, 0, NULL, sizeof off, &off);
    _mutedDevice = 0;
}

#pragma mark Test pattern (no screen permission needed)
- (void)startPattern {
    NSDictionary *attr = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)@{ (id)kCVPixelBufferWidthKey: @(W), (id)kCVPixelBufferHeightKey: @(H),
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange), (id)kCVPixelBufferIOSurfacePropertiesKey: attr[(id)kCVPixelBufferIOSurfacePropertiesKey] }, &pool);
    BOOL noise = [Pref() boolForKey:@"noise"];
    int noiseRows = [Pref() objectForKey:@"noiseRows"] ? (int)[Pref() integerForKey:@"noiseRows"] : H;
    double still = [Pref() doubleForKey:@"still"]; uint64_t t0 = NowNs();
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, DISPATCH_TIMER_STRICT, 0, _q);
    dispatch_source_set_timer(t, DISPATCH_TIME_NOW, NSEC_PER_SEC / 60, 0);
    dispatch_source_set_event_handler(t, ^{
        if (still && (NowNs() - t0) / 1e9 > still) return;
        CVPixelBufferRef pb = NULL; CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb);
        CVPixelBufferLockBaseAddress(pb, 0);
        uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), *c = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        int ph = self->_phase += 8;
        // Color bars, scrolling text-like detail, and a flat gray ramp.
        static const uint8_t Y[8] = {255,237,201,183,72,54,18,0}, U[8] = {128,0,157,29,227,99,255,128}, V[8] = {128,140,0,12,244,255,116,128};
        static uint8_t row[kMaxW + 4096]; static dispatch_once_t once;
        dispatch_once(&once, ^{ for (int x = 0; x < kMaxW + 4096; x++) row[x] = arc4random_uniform(4) ? 245 : 20; });
        for (int j = 0; j < H; j++) {
            uint8_t *r = y + j * ys;
            if (j < H / 3) for (int x = 0; x < W; x++) r[x] = Y[x * 8 / W];
            else if (j < 2 * H / 3) memcpy(r, row + (ph + (j / 3) * 37) % 4096, W);
            else if (noise && j < 2 * H / 3 + noiseRows) memcpy(r, row + arc4random_uniform(4096), W);
            else for (int x = 0; x < W; x++) r[x] = x * 255 / (W - 1);
        }
        for (int j = 0; j < H / 2; j++) {
            uint8_t *r = c + j * cs;
            if (j < H / 6) for (int x = 0; x < W / 2; x++) { r[2*x] = U[x * 16 / W]; r[2*x+1] = V[x * 16 / W]; }
            else memset(r, 128, W);
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
        [self frame:pb at:NowNs()];
        if (self->_sound) { // 440 Hz test tone
            float tone[1600]; static int k;
            for (int i = 0; i < 800; i++, k++) tone[2*i] = tone[2*i+1] = 0.25f * sinf(k * 2 * (float)M_PI * 440 / 48000);
            [self->_link send:MsgAudio flags:0 seq:0 time:NowNs() time2:0 payload:[NSData dataWithBytes:tone length:sizeof tone]];
        }
        NSString *dump = [Pref() stringForKey:@"dump"];
        if (dump && still && (NowNs() - t0) / 1e9 > still - 0.3) { // source picture, for quality comparison
            CVPixelBufferLockBaseAddress(pb, 1); NSMutableData *d = [NSMutableData data];
            for (int j = 0; j < H; j++) [d appendBytes:y + j * ys length:W];
            for (int j = 0; j < H / 2; j++) [d appendBytes:c + j * cs length:W];
            CVPixelBufferUnlockBaseAddress(pb, 1); [d writeToFile:dump atomically:YES];
        }
        CVPixelBufferRelease(pb);
    });
    dispatch_async(_q, ^{ self->_patternTimer = t; });
    dispatch_resume(t);
}
@end

@interface App : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end
@implementation App {
    NSWindow *_win; NSPopUpButton *_macs, *_quality, *_size; NSTextField *_host, *_code, *_status; NSButton *_sound, *_go;
    nw_browser_t _browser; NSMutableDictionary<NSString *, nw_endpoint_t> *_found; Engine *_engine; BOOL _wanted;
}
- (NSTextField *)label:(NSString *)s { NSTextField *l = [NSTextField labelWithString:s]; l.alignment = NSTextAlignmentRight; return l; }
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    _found = [NSMutableDictionary dictionary];
    [Pref() registerDefaults:@{ @"sound": @YES, @"quality": @1 }];
    NSMenu *bar = [NSMenu new], *am = [NSMenu new], *em = [[NSMenu alloc] initWithTitle:@"Edit"];
    [am addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"];
    [em addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [em addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [em addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    for (NSMenu *m in @[am, em]) { NSMenuItem *i = [NSMenuItem new]; i.submenu = m; [bar addItem:i]; }
    NSApp.mainMenu = bar;

    _macs = [NSPopUpButton new]; [_macs addItemWithTitle:@"Looking for your iMac…"];
    _host = [NSTextField textFieldWithString:[Pref() stringForKey:@"host"] ?: @""]; _host.placeholderString = @"Only if it isn't found, e.g. 192.168.1.20";
    _code = [NSTextField textFieldWithString:[Pref() stringForKey:@"code"] ?: @""]; _code.placeholderString = @"Shown on the iMac";
    _size = [NSPopUpButton new]; _size.target = self; _size.action = @selector(sizeChanged);
    [_size addItemWithTitle:@"Automatic (match the other Mac)"]; _size.lastItem.representedObject = @"auto";
    const char *group = "";
    for (size_t i = 0; i < sizeof kPresets / sizeof *kPresets; i++) {
        if (strcmp(group, kPresets[i].group)) {
            group = kPresets[i].group;
            [_size.menu addItem:[NSMenuItem sectionHeaderWithTitle:@(group)]];
        }
        // Added through the menu: NSPopUpButton removes earlier items with the same title.
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%s: %@", kPresets[i].name, ResText(kPresets[i].res)] action:nil keyEquivalent:@""];
        it.representedObject = @(kPresets[i].name); it.tag = i; [_size.menu addItem:it];
    }
    NSString *want = [Pref() stringForKey:@"preset"];
    for (NSMenuItem *it in _size.itemArray) if (want && [it.representedObject isEqual:want]) [_size selectItem:it];
    _quality = [NSPopUpButton new]; [_quality addItemsWithTitles:@[@"Weak Wi-Fi (up to 40 Mbit/s)", @"Balanced, lowest lag (up to 60 Mbit/s)", @"Sharpest, a bit more lag (up to 180 Mbit/s)"]];
    [_quality selectItemAtIndex:MAX(0, MIN(2, [Pref() integerForKey:@"quality"]))];
    _sound = [NSButton checkboxWithTitle:@"Play sound on the iMac (mutes this Mac)" target:nil action:nil];
    _sound.state = [Pref() boolForKey:@"sound"];
    _go = [NSButton buttonWithTitle:@"Start" target:self action:@selector(toggle)]; _go.keyEquivalent = @"\r";
    _status = [NSTextField wrappingLabelWithString:@"Open the receiver app on the iMac, then press Start."];
    _status.textColor = NSColor.secondaryLabelColor;
    NSGridView *g = [NSGridView gridViewWithViews:@[
        @[[self label:@"iMac:"], _macs], @[[self label:@"Address:"], _host], @[[self label:@"Pairing code:"], _code],
        @[[self label:@"Resolution:"], _size], @[[self label:@"Quality:"], _quality], @[NSGridCell.emptyContentView, _sound], @[NSGridCell.emptyContentView, _go], @[NSGridCell.emptyContentView, _status]]];
    g.rowSpacing = 10; g.translatesAutoresizingMaskIntoConstraints = NO; [g columnAtIndex:0].xPlacement = NSGridCellPlacementTrailing;
    _win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 360) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    _win.title = @"iMac Display"; _win.releasedWhenClosed = NO; _win.delegate = self;
    [_win.contentView addSubview:g];
    [NSLayoutConstraint activateConstraints:@[
        [g.leadingAnchor constraintEqualToAnchor:_win.contentView.leadingAnchor constant:24], [g.trailingAnchor constraintEqualToAnchor:_win.contentView.trailingAnchor constant:-24],
        [g.topAnchor constraintEqualToAnchor:_win.contentView.topAnchor constant:24], [_status.heightAnchor constraintGreaterThanOrEqualToConstant:52],
        [_status.widthAnchor constraintEqualToConstant:400], [_host.widthAnchor constraintEqualToConstant:400], [_code.widthAnchor constraintEqualToConstant:400], [_size.widthAnchor constraintEqualToConstant:400]]];
    [_win center]; [_win makeKeyAndOrderFront:nil]; [NSApp activate];
    [self browse];
    if ([Pref() boolForKey:@"autostart"]) {
        [self toggle];
        double secs = [Pref() doubleForKey:@"seconds"];
        if (secs) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, secs * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    }
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }
- (void)applicationWillTerminate:(NSNotification *)n { [_engine stop]; }

- (void)browse {
    nw_parameters_t p = nw_parameters_create();
    _browser = nw_browser_create(nw_browse_descriptor_create_bonjour_service(kService, NULL), p);
    nw_browser_set_queue(_browser, dispatch_get_main_queue());
    __weak App *w = self;
    nw_browser_set_browse_results_changed_handler(_browser, ^(nw_browse_result_t old, nw_browse_result_t new, bool batch) {
        App *s = w; if (!s) return;
        if (old) { nw_endpoint_t e = nw_browse_result_copy_endpoint(old); [s->_found removeObjectForKey:@(nw_endpoint_get_bonjour_service_name(e))]; }
        if (new) { nw_endpoint_t e = nw_browse_result_copy_endpoint(new); s->_found[@(nw_endpoint_get_bonjour_service_name(e))] = e; }
        NSString *sel = s->_macs.titleOfSelectedItem;
        [s->_macs removeAllItems];
        [s->_macs addItemsWithTitles:s->_found.count ? [s->_found.allKeys sortedArrayUsingSelector:@selector(compare:)] : @[@"Looking for your iMac…"]];
        if (s->_found[sel]) [s->_macs selectItemWithTitle:sel];
    });
    nw_browser_start(_browser);
}
- (Res)chosenRes {
    NSString *test = [Pref() boolForKey:@"autostart"] ? [Pref() stringForKey:@"res"] : nil; // e.g. -res 1920x1080 or 4096x2304@2x
    if (test) { Res r = ResFromKey(test); return ValidRes(r) ? r : (Res){0}; }
    NSMenuItem *it = _size.selectedItem;
    return !it || [it.representedObject isEqual:@"auto"] ? (Res){0} : kPresets[it.tag].res;
}
- (void)sizeChanged { // works while connected: reconnect with the new size
    [Pref() setObject:_size.selectedItem.representedObject forKey:@"preset"];
    if (!_wanted || !_engine) return;
    [_engine stop]; _engine = nil;
    [self ui:@"Changing resolution…"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ if (self->_wanted && !self->_engine) [self connect]; });
}
- (void)toggle {
    if (_wanted) { _wanted = NO; [_engine stop]; _engine = nil; [self ui:@"Stopped."]; return; }
    BOOL test = [Pref() boolForKey:@"autostart"];
    if (NormalizeCode(_code.stringValue).length < 8) { _status.stringValue = @"Type the pairing code shown on the iMac."; return; }
    if (!test) {
        [Pref() setObject:_code.stringValue forKey:@"code"]; [Pref() setObject:_host.stringValue forKey:@"host"];
        [Pref() setBool:_sound.state forKey:@"sound"]; [Pref() setInteger:_quality.indexOfSelectedItem forKey:@"quality"];
    }
    if (![Pref() boolForKey:@"pattern"] && !CGPreflightScreenCaptureAccess()) {
        CGRequestScreenCaptureAccess();
        _status.stringValue = @"Turn on Screen Recording for this app in System Settings > Privacy & Security, then quit and reopen it.";
        if (test) NSLog(@"NEEDS SCREEN RECORDING PERMISSION");
        return;
    }
    _wanted = YES;
    [self connect];
}
- (void)ui:(NSString *)s {
    _go.title = _wanted ? @"Stop" : @"Start";
    for (NSControl *c in @[_macs, _host, _code, _quality, _sound]) c.enabled = !_wanted;
    _status.stringValue = s;
}
- (void)connect {
    if (!_wanted || _engine) return;
    NSString *host = [_host.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    nw_endpoint_t ep = host.length ? nw_endpoint_create_host(host.UTF8String, PortString()) : _found[_macs.titleOfSelectedItem ?: @""];
    if (!ep) { [self ui:@"Looking for your iMac… Check that the receiver app is open and both Macs are on the same network."]; [self retry]; return; }
    [self ui:@"Connecting…"];
    _engine = [Engine new];
    _engine.pattern = [Pref() boolForKey:@"pattern"];
    _engine.sound = _sound.state;
    _engine.res = [self chosenRes];
    _engine.maxBitrate = (double[]){40, 60, 180}[_quality.indexOfSelectedItem] * MBIT;
    __weak App *w = self;
    _engine.onStatus = ^(NSString *s) { App *a = w; if (a) a->_status.stringValue = s; };
    _engine.onEnded = ^(NSString *why, BOOL retry) {
        App *a = w; if (!a) return;
        NSLog(@"ended: %@", why);
        a->_engine = nil;
        if (!retry) { a->_wanted = NO; [a ui:why]; return; }
        [a ui:[NSString stringWithFormat:@"Can't reach the iMac (%@). Check the pairing code. Retrying…", why]];
        [a retry];
    };
    NSString *code = _code.stringValue; Engine *e = _engine;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        nw_parameters_t p = LinkParameters(code, YES);
        dispatch_async(dispatch_get_main_queue(), ^{ App *a = w; if (a && a->_engine == e) [e startWithEndpoint:ep params:p]; });
    });
}
- (void)retry { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (self->_wanted && !self->_engine) [self connect]; }); }
@end

int main(void) { @autoreleasepool {
    NSApplication *a = NSApplication.sharedApplication; static App *d; d = [App new];
    a.delegate = d; [a setActivationPolicy:NSApplicationActivationPolicyRegular]; [a run];
} }
