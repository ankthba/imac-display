#import "Common.h"
#import <CommonCrypto/CommonKeyDerivation.h>
#import <time.h>
static const uint32_t kMagic = 0x31444D49;
static const uint32_t kMaxPayload = 32 << 20;

const char *PortString(void) {
    NSString *p = [NSUserDefaults.standardUserDefaults stringForKey:@"port"];
    return (p.length ? p : @"47800").UTF8String;
}

uint64_t NowNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

NSString *NormalizeCode(NSString *s) {
    NSCharacterSet *drop = NSCharacterSet.alphanumericCharacterSet.invertedSet;
    return [[s.uppercaseString componentsSeparatedByCharactersInSet:drop] componentsJoinedByString:@""];
}

nw_parameters_t LinkParameters(NSString *code, BOOL allowWifi) {
    NSData *pw = [NormalizeCode(code) dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t key[32];
    const char *salt = "imac-display-v1";
    CCKeyDerivationPBKDF(kCCPBKDF2, pw.bytes, pw.length, (const uint8_t *)salt, strlen(salt),
                         kCCPRFHmacAlgSHA256, 200000, key, sizeof key);
    dispatch_data_t psk = dispatch_data_create(key, sizeof key, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    dispatch_data_t ident = dispatch_data_create("imac-display", 12, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_parameters_t p = nw_parameters_create_secure_tcp(^(nw_protocol_options_t tls) {
        sec_protocol_options_t s = nw_tls_copy_sec_protocol_options(tls);
        sec_protocol_options_set_min_tls_protocol_version(s, tls_protocol_version_TLSv12);
        sec_protocol_options_set_max_tls_protocol_version(s, tls_protocol_version_TLSv12);
        sec_protocol_options_append_tls_ciphersuite(s, (tls_ciphersuite_t)0x00A8); // PSK_WITH_AES_128_GCM_SHA256
        sec_protocol_options_add_pre_shared_key(s, psk, ident);
    }, ^(nw_protocol_options_t tcp) {
        nw_tcp_options_set_no_delay(tcp, true);
        nw_tcp_options_set_connection_timeout(tcp, 5);
        nw_tcp_options_set_enable_keepalive(tcp, true);
        nw_tcp_options_set_keepalive_idle_time(tcp, 2);
        nw_tcp_options_set_keepalive_interval(tcp, 1);
        nw_tcp_options_set_keepalive_count(tcp, 4);
    });
    nw_parameters_set_service_class(p, nw_service_class_interactive_video);
    nw_parameters_set_reuse_local_address(p, true);
    if (!allowWifi) nw_parameters_prohibit_interface_type(p, nw_interface_type_wifi);
    return p;
}

@implementation Link { nw_connection_t _c; dispatch_queue_t _q; BOOL _closed; }
- (instancetype)initWithConnection:(nw_connection_t)c queue:(dispatch_queue_t)q {
    if ((self = [super init])) { _c = c; _q = q; }
    return self;
}
- (void)start {
    __weak Link *w = self;
    nw_connection_set_queue(_c, _q);
    nw_connection_set_state_changed_handler(_c, ^(nw_connection_state_t st, nw_error_t e) {
        Link *s = w; if (!s) return;
        if (st == nw_connection_state_ready && !s->_ready) {
            s->_ready = YES;
            if (s.onReady) s.onReady();
            [s readHeader];
        } else if (st == nw_connection_state_failed || st == nw_connection_state_waiting) {
            [s fail:e ? [NSString stringWithFormat:@"error %d/%d", nw_error_get_error_domain(e), nw_error_get_error_code(e)] : @"unreachable"];
        }
    });
    nw_connection_start(_c);
}
- (void)fail:(NSString *)why { // on _q
    if (_closed) return;
    _closed = YES; _ready = NO;
    nw_connection_cancel(_c);
    if (self.onClosed) self.onClosed(why);
    self.onReady = nil; self.onClosed = nil; self.onMessage = nil;
}
- (void)close {
    dispatch_async(_q, ^{ self.onClosed = nil; [self fail:@"closed"]; });
}
- (void)readHeader {
    nw_connection_receive(_c, sizeof(MsgHeader), sizeof(MsgHeader), ^(dispatch_data_t d, nw_content_context_t ctx, bool fin, nw_error_t e) {
        if (!d || dispatch_data_get_size(d) != sizeof(MsgHeader)) { [self fail:@"disconnected"]; return; }
        MsgHeader h; [(NSData *)d getBytes:&h length:sizeof h];
        if (h.magic != kMagic || h.length > kMaxPayload) { [self fail:@"bad data"]; return; }
        if (!h.length) { if (self.onMessage) self.onMessage(h, nil); [self readHeader]; return; }
        nw_connection_receive(self->_c, h.length, h.length, ^(dispatch_data_t b, nw_content_context_t c2, bool f2, nw_error_t e2) {
            if (!b || dispatch_data_get_size(b) != h.length) { [self fail:@"disconnected"]; return; }
            if (self.onMessage) self.onMessage(h, (NSData *)b);
            [self readHeader];
        });
    });
}
- (void)send:(uint8_t)type flags:(uint8_t)f seq:(uint32_t)s time:(uint64_t)t time2:(uint64_t)t2 payload:(NSData *)p {
    MsgHeader h = { kMagic, type, f, 0, (uint32_t)p.length, s, t, t2 };
    dispatch_data_t d = dispatch_data_create(&h, sizeof h, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    if (p.length) {
        dispatch_data_t b = dispatch_data_create(p.bytes, p.length, _q, ^{ (void)p; });
        d = dispatch_data_create_concat(d, b);
    }
    nw_connection_send(_c, d, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, false, ^(nw_error_t e) {
        if (e) [self fail:@"send failed"];
    });
}
- (NSString *)interfaceName {
    nw_path_t p = nw_connection_copy_current_path(_c);
    if (!p) return @"network";
    if (nw_path_uses_interface_type(p, nw_interface_type_wired)) return @"cable";
    if (nw_path_uses_interface_type(p, nw_interface_type_wifi)) return @"Wi-Fi";
    return @"network";
}
@end
