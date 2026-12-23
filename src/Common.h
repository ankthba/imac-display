#import <Foundation/Foundation.h>
#import <Network/Network.h>
const char *PortString(void); // 47800 unless overridden with -port for tests
#define kService "_imacdisplay._tcp"
enum { MsgHello = 1, MsgVideo, MsgAudio, MsgAck, MsgKeyRequest, MsgPing, MsgPong };
enum { FlagKey = 1, FlagRefine = 2 };
// Both Macs are little-endian. time/time2: capture and encode-done clocks (ns) for video.
typedef struct __attribute__((packed)) {
    uint32_t magic; uint8_t type, flags; uint16_t reserved;
    uint32_t length, seq; uint64_t time, time2;
} MsgHeader;
uint64_t NowNs(void);
// TLS 1.2 with a key derived from the pairing code, so only a Mac with the code can connect.
nw_parameters_t LinkParameters(NSString *code, BOOL allowWifi);
NSString *NormalizeCode(NSString *s);

@interface Link : NSObject
@property(copy) void (^onReady)(void);
@property(copy) void (^onClosed)(NSString *reason);
@property(copy) void (^onMessage)(MsgHeader h, NSData *payload);
@property(readonly) BOOL ready;
- (instancetype)initWithConnection:(nw_connection_t)c queue:(dispatch_queue_t)q;
- (void)start;
- (void)close;
- (void)send:(uint8_t)type flags:(uint8_t)f seq:(uint32_t)s time:(uint64_t)t time2:(uint64_t)t2 payload:(NSData *)p;
- (NSString *)interfaceName;
@end
