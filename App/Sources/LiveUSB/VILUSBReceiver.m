#define VILTraceLog(...) ((void)0)
#import "VILUSBReceiver.h"
#import "Clock.h"
#import <Security/Security.h>
#import <QuartzCore/QuartzCore.h>
#import <CommonCrypto/CommonDigest.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <math.h>
#include <string.h>

enum { VILUSBHello = 1, VILUSBReadyPacket = 2, VILUSBPCM = 4, VILUSBAck = 5, VILUSBClose = 6, VILUSBError = 7, VILUSBPNG = 8, VILUSBHeartbeatPacket = 9, VILUSBH264 = 10, VILUSBStatus = 11, VILUSBReconfigurePacket = 12, VILUSBReconfigured = 13, VILUSBTransport = 14 };
static NSString * const VILUSBCameraPresentation = @"camera-latest-v1";
static NSString * const VILUSBReconfigureCapability = @"video-reconfigure-v1";
static NSString * const VILUSBVideoRecoveryCapability = @"video-keyframe-recovery-v1";
static NSString * const VILUSBVideoWindowCapability = @"video-window-v1";
static NSString * const VILUSBAVSyncCapability = @"av-sync-v1";
static NSString * const VILUSBAudioControlCapability = @"obs-audio-control-v1";
static const NSUInteger VILUSBAudioControlLimit = 128;
static const uint32_t VILUSBMaxVideoFlowRevision = 0x3fffffff;
static const NSUInteger VILMaxPNG = 128 * 1024 * 1024;
static const NSUInteger VILMaxH264 = 8 * 1024 * 1024;
static NSData *VILUSBPacket(uint8_t type, uint32_t sequence, NSData *payload) {
    uint8_t h[16] = {'D','S','H','U',1,type,0,0};
    uint32_t n = htonl((uint32_t)payload.length), s = htonl(sequence);
    memcpy(h + 8, &n, 4); memcpy(h + 12, &s, 4);
    NSMutableData *packet = [NSMutableData dataWithBytes:h length:sizeof(h)];
    if (payload.length) [packet appendData:payload]; return packet;
}
static NSData *VILUSBJSON(NSDictionary *value) { return [NSJSONSerialization dataWithJSONObject:value options:0 error:nil]; }
static BOOL VILUSBAudioControlValid(const uint8_t *bytes, NSUInteger length) {
    if (!bytes || !length || length > VILUSBAudioControlLimit) return NO;
    for (NSUInteger i = 0; i < length; ++i) {
        uint8_t c = bytes[i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == ' ' || c == '.' || c == '_' || c == '-') continue;
        return NO;
    }
    return YES;
}
static BOOL VILUSBFiniteNumber(id value) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value)!=CFBooleanGetTypeID() && isfinite([value doubleValue]);
}
static BOOL VILUSBQualityValid(id quality) {
    if (![quality isKindOfClass:NSDictionary.class] || !VILUSBFiniteNumber(quality[@"width"]) ||
        !VILUSBFiniteNumber(quality[@"height"]) || !VILUSBFiniteNumber(quality[@"protocolVersion"])) return NO;
    double width=[quality[@"width"] doubleValue],height=[quality[@"height"] doubleValue],protocol=[quality[@"protocolVersion"] doubleValue];
    BOOL png=protocol==2&&[quality[@"encoding"] isEqual:@"png"];
    BOOL h264=protocol==3&&[quality[@"encoding"] isEqual:@"h264"]&&[quality[@"codec"] isEqual:@"avc1.640033"];
    id rate=quality[@"frameRate"];
    return (png||h264)&&[quality[@"timing"] isEqual:@"source"]&&
        (!rate||rate==NSNull.null||(VILUSBFiniteNumber(rate)&&[rate doubleValue]>0&&[rate doubleValue]<=240))&&
        width>=2&&height>=2&&width<=8192&&height<=8192&&floor(width)==width&&floor(height)==height&&width*height<=32*1024*1024;
}
static BOOL VILUSBIdentifier(id value) {
    if (![value isKindOfClass:NSString.class] || ![value length] || [value length] > 200 ||
        ![[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] length]) return NO;
    for (NSUInteger i = 0; i < [value length]; i++) { unichar c = [value characterAtIndex:i]; if (c < 32 || c == 127) return NO; }
    return YES;
}
static BOOL VILUSBCode(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] != 6) return NO;
    for (NSUInteger i = 0; i < 6; i++) { unichar c = [value characterAtIndex:i]; if (c < '0' || c > '9') return NO; }
    return YES;
}

// Device-local trust belongs to the receiving app, never to a project or iCloud.
// Only a digest is retained; the six-digit code remains a temporary first-pair proof.
static NSString * const VILUSBTrustService = @"studio.livemaster.standalone.usb-trust.v1";
static BOOL VILUSBTrustValid(id value) {
    if (![value isKindOfClass:NSDictionary.class] || [value count] != 2) return NO;
    id client = value[@"clientId"], token = value[@"token"];
    if (![client isKindOfClass:NSString.class] || [client length] != 36 || ![[NSUUID alloc] initWithUUIDString:client] ||
        ![token isKindOfClass:NSString.class] || [token length] != 64) return NO;
    for (NSUInteger i = 0; i < 64; i++) {
        unichar c = [token characterAtIndex:i]; if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return NO;
    }
    return YES;
}
static NSData *VILUSBTrustDigest(NSDictionary *trust) {
    NSData *bytes = [trust[@"token"] dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}
static NSMutableDictionary *VILUSBTrustQuery(NSString *clientId) {
    NSMutableDictionary *query = [@{(__bridge id)kSecClass:(__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService:VILUSBTrustService, (__bridge id)kSecAttrSynchronizable:@NO} mutableCopy];
    if (clientId) query[(__bridge id)kSecAttrAccount] = clientId.lowercaseString;
    return query;
}
static BOOL VILUSBTrustMatches(NSDictionary *trust) {
    @synchronized(VILUSBReceiver.class) {
        NSMutableDictionary *query = VILUSBTrustQuery(trust[@"clientId"]);
        query[(__bridge id)kSecReturnData] = @YES; query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
        CFTypeRef found = NULL; OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &found);
        NSData *saved = CFBridgingRelease(found), *digest = VILUSBTrustDigest(trust);
        if (status != errSecSuccess || ![saved isKindOfClass:NSData.class] || saved.length != digest.length) return NO;
        const unsigned char *a = saved.bytes, *b = digest.bytes; unsigned different = 0;
        for (NSUInteger i = 0; i < digest.length; i++) different |= a[i] ^ b[i];
        return different == 0;
    }
}
static BOOL VILUSBRememberTrust(NSDictionary *trust) {
    @synchronized(VILUSBReceiver.class) {
        NSMutableDictionary *query = VILUSBTrustQuery(trust[@"clientId"]);
        NSDictionary *attributes = @{(__bridge id)kSecValueData:VILUSBTrustDigest(trust),
            (__bridge id)kSecAttrAccessible:(__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly};
        OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attributes);
        if (status == errSecItemNotFound) {
            [query addEntriesFromDictionary:attributes]; status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
        }
        return status == errSecSuccess && VILUSBTrustMatches(trust);
    }
}

@interface VILUSBPeer : NSObject
@property(nonatomic) int fd;
@property(nonatomic, strong) dispatch_source_t reader;
@property(nonatomic, strong) NSMutableData *input;
@property(nonatomic, strong) NSMutableData *output;
@property(nonatomic) BOOL ready;
@property(nonatomic) uint32_t pngSequence;
@property(nonatomic) BOOL decodingPNG;
@property(nonatomic) uint32_t reconfigureSequence;
@property(nonatomic) BOOL reconfiguring;
@property(nonatomic) BOOL reconfigureStarted;
@property(nonatomic, copy) NSDictionary *pendingQuality;
@property(nonatomic, copy) NSString *videoError;
@property(nonatomic, copy) NSDictionary *quality;
@property(nonatomic) uint32_t pcmSequence;
@property(nonatomic) BOOL videoWindow;
@property(nonatomic) BOOL avSync;
@property(nonatomic) LMClock timing;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *windowFrames;
@property(nonatomic) uint32_t windowConsumed;
@property(nonatomic) NSUInteger windowLimit, windowHealthy, windowBytes;
@property(nonatomic) NSTimeInterval windowFeedbackAt;
@property(nonatomic) uint32_t videoFlowRevision;
@property(nonatomic) BOOL waitingForKeyframe;
@property(nonatomic) uint32_t obsSequence;
@property(nonatomic) NSTimeInterval openedAt;
@property(nonatomic) NSTimeInterval lastPacketAt;
@end
@implementation VILUSBPeer
@end

@interface VILUSBReceiver ()
@property(atomic, readwrite, copy) NSString *pairCode;
@property(atomic, readwrite) uint16_t port;
@property(atomic, readwrite) BOOL listening;
@property(atomic, readwrite) BOOL authenticated;
@property(atomic, readwrite) BOOL supportsVideoRecovery;
@property(atomic, readwrite) BOOL supportsAVSync;
@property(atomic) BOOL presentationSuspensionRequested;
@property(atomic, readwrite) NSUInteger failedPairAttempts;
@property(atomic, weak) VILUSBPeer *audioControlPeer;
- (void)beginReconfigure:(VILUSBPeer *)peer;
- (void)drainWindow:(VILUSBPeer *)peer;
@end
@implementation VILUSBReceiver {
    uint16_t _requestedPort;
    dispatch_queue_t _queue;
    dispatch_group_t _closing;
    dispatch_source_t _listener, _timer;
    VILUSBPeer *_peer;
    BOOL _presentationSuspended;
    uint32_t _presentationRevision;
}
+ (BOOL)clearTrustedComputers:(NSError **)error {
    @synchronized(VILUSBReceiver.class) {
        OSStatus status = SecItemDelete((__bridge CFDictionaryRef)VILUSBTrustQuery(nil));
        if (status == errSecSuccess || status == errSecItemNotFound) return YES;
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status
            userInfo:@{NSLocalizedDescriptionKey:@"无法清除已配对电脑，请解锁手机后重试"}];
        return NO;
    }
}
- (instancetype)initWithPort:(uint16_t)port {
    if ((self = [super init])) {
        _requestedPort = port; _pairCode = @"";
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_autorelease_frequency(
            DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
        _queue = dispatch_queue_create("studio.dsh.mobile-camera.usb", attributes);
        _closing = dispatch_group_create();
        dispatch_queue_set_specific(_queue, (__bridge const void *)self, (__bridge void *)self, NULL);
    } return self;
}
- (void)onQueue:(dispatch_block_t)block {
    if (dispatch_get_specific((__bridge const void *)self)) block(); else dispatch_sync(_queue, block);
}
- (BOOL)start:(NSError **)error {
    __block int failure = 0;
    [self onQueue:^{
        if (self.listening) return;
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) { failure = errno; return; }
        int one = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        struct sockaddr_in address = {0}; address.sin_family = AF_INET; address.sin_len = sizeof(address);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK); address.sin_port = htons(self->_requestedPort);
        socklen_t size = sizeof(address);
        if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0 || bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0 ||
            listen(fd, 4) < 0 || getsockname(fd, (struct sockaddr *)&address, &size) < 0) {
            failure = errno; close(fd); return;
        }
        self.port = ntohs(address.sin_port); self.failedPairAttempts = 0;
        self.pairCode = [NSString stringWithFormat:@"%06u", arc4random_uniform(1000000)]; self.listening = YES;
        __weak VILUSBReceiver *weak = self;
        self->_listener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, self->_queue);
        dispatch_source_set_event_handler(self->_listener, ^{ [weak acceptFrom:fd]; });
        dispatch_group_t closing = self->_closing;
        dispatch_group_enter(closing);
        dispatch_source_set_cancel_handler(self->_listener, ^{ close(fd); dispatch_group_leave(closing); }); dispatch_resume(self->_listener);
        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_timer, dispatch_time(DISPATCH_TIME_NOW, 20*NSEC_PER_MSEC), 20*NSEC_PER_MSEC, 5*NSEC_PER_MSEC);
        dispatch_source_set_event_handler(self->_timer, ^{ [weak tick]; }); dispatch_resume(self->_timer);
    }];
    if (failure && error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:failure userInfo:nil];
    return failure == 0;
}
- (void)closePeer {
    VILTraceLog(@"USB peer close auth=%d",self.authenticated?1:0);
    self.audioControlPeer = nil;
    VILUSBPeer *peer = _peer; _peer = nil; self.authenticated = NO;
    self.supportsVideoRecovery = NO; self.supportsAVSync=NO;
    if (peer.reader) { dispatch_source_cancel(peer.reader); peer.reader = nil; }
    peer.input = nil; peer.output = nil;
}
- (void)stopOnQueue {
    self.listening = NO; self.authenticated = NO; self.pairCode = @"";
    self.presentationSuspensionRequested = NO;
    _presentationSuspended = NO; _presentationRevision = 0;
    [self closePeer];
    if (_listener) { dispatch_source_cancel(_listener); _listener = nil; }
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
}
- (void)stop {
    BOOL inside = dispatch_get_specific((__bridge const void *)self) != NULL;
    [self onQueue:^{ [self stopOnQueue]; }];
    // Cancel handlers own descriptors. Outside the serial queue, wait until they
    // actually close so an explicit immediate restart can bind the same port.
    if (!inside) dispatch_group_wait(_closing, DISPATCH_TIME_FOREVER);
}
- (void)end:(NSString *)reason {
    VILTraceLog(@"USB end reason=%@",reason?:@"-");
    [self stopOnQueue]; if (self.onClosed) self.onClosed(self, reason);
}
- (void)error:(NSString *)reason peer:(VILUSBPeer *)peer {
    NSData *packet = VILUSBPacket(VILUSBError, 0, VILUSBJSON(@{@"error":reason}));
    // Error replies are best effort; never retain media or wait for a closing peer.
    send(peer.fd, packet.bytes, packet.length, 0);
}
- (void)sendStatus:(NSDictionary *)status {
    NSDictionary *snapshot = [status copy];
    dispatch_async(_queue, ^{
        VILUSBPeer *peer = self->_peer;
        if (!peer.ready || [peer.quality[@"protocolVersion"] integerValue] != 3) return;
        NSData *data = VILUSBJSON(snapshot);
        if (!data.length || data.length > 4096) return;
        NSString *error = [snapshot[@"error"] isKindOfClass:NSString.class] ? snapshot[@"error"] : @"";
        if (error.length) peer.videoError = error;
        [self sendType:VILUSBStatus sequence:0 data:data peer:peer];
    });
}
- (void)sendAudioControl:(NSString *)message {
    // Capture the paired peer before enqueueing. A new connection on the
    // same receiver must never inherit a command queued by an old one.
    VILUSBPeer *peer = self.audioControlPeer;
    if (!peer || ![message isKindOfClass:NSString.class] || message.length > VILUSBAudioControlLimit) return;
    NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding];
    if (!VILUSBAudioControlValid(data.bytes, data.length)) return;
    dispatch_async(_queue, ^{
        if (peer != self->_peer || peer != self.audioControlPeer || !peer.ready) return;
        [self sendType:VILUSBStatus sequence:0 data:data peer:peer];
    });
}
- (void)publishVideoFlow:(VILUSBPeer *)peer {
    if (!peer.ready || !self.supportsVideoRecovery || _presentationRevision <= peer.videoFlowRevision) return;
    peer.videoFlowRevision = _presentationRevision;
    peer.decodingPNG = NO; peer.timing=(LMClock){0};
    [peer.windowFrames removeAllObjects]; peer.windowBytes=0; peer.windowConsumed=peer.pngSequence; peer.windowFeedbackAt=0;
    peer.waitingForKeyframe = !_presentationSuspended;
    peer.lastPacketAt = NSProcessInfo.processInfo.systemUptime;
    [self sendType:VILUSBStatus sequence:0 data:VILUSBJSON(@{
        @"videoFlow":_presentationSuspended?@"paused":@"needs-keyframe", @"videoFlowRevision":@(peer.videoFlowRevision),
    }) peer:peer];
    [self beginReconfigure:peer];
}
- (void)setPresentationSuspended:(BOOL)suspended revision:(NSUInteger)revision {
    if (!revision || revision > VILUSBMaxVideoFlowRevision) return;
    self.presentationSuspensionRequested = suspended;
    dispatch_async(_queue, ^{
        if (revision <= self->_presentationRevision) return;
        self->_presentationSuspended = suspended;
        self->_presentationRevision = (uint32_t)revision;
        [self publishVideoFlow:self->_peer];
    });
}
- (void)invalid:(VILUSBPeer *)peer {
    [self error:@"protocol-invalid" peer:peer];
    if (peer.ready) [self end:@"protocol-invalid"]; else [self closePeer];
}
- (void)acceptFrom:(int)listener {
    if (!self.listening) return;
    for (NSUInteger count = 0; count < 8; count++) {
        int fd = accept(listener, NULL, NULL); if (fd < 0) return;
        int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0) { close(fd); continue; }
        if (_peer) {
            NSData *busy = VILUSBPacket(VILUSBError, 0, VILUSBJSON(@{@"error":@"busy"})); send(fd, busy.bytes, busy.length, 0); close(fd); continue;
        }
        VILUSBPeer *peer = [VILUSBPeer new]; peer.fd = fd; peer.input = [NSMutableData new]; peer.output = [NSMutableData new];
        peer.openedAt = peer.lastPacketAt = NSProcessInfo.processInfo.systemUptime; _peer = peer;
        peer.reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, _queue);
        __weak VILUSBReceiver *weak = self; __weak VILUSBPeer *weakPeer = peer;
        dispatch_source_set_event_handler(peer.reader, ^{ [weak readPeer:weakPeer]; });
        dispatch_group_t closing = _closing; dispatch_group_enter(closing);
        dispatch_source_set_cancel_handler(peer.reader, ^{ close(fd); dispatch_group_leave(closing); }); dispatch_resume(peer.reader);
    }
}
- (void)flush:(VILUSBPeer *)peer {
    if (peer != _peer) return;
    while (peer.output.length) {
        ssize_t n = send(peer.fd, peer.output.bytes, peer.output.length, 0);
        if (n > 0) [peer.output replaceBytesInRange:NSMakeRange(0, (NSUInteger)n) withBytes:NULL length:0];
        else if (n < 0 && errno == EINTR) continue;
        else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        else { if (peer.ready) [self end:@"disconnected"]; else [self closePeer]; return; }
    }
}
- (void)sendType:(uint8_t)type sequence:(uint32_t)sequence data:(NSData *)data peer:(VILUSBPeer *)peer {
    if (peer != _peer) return;
    NSData *packet = VILUSBPacket(type, sequence, data);
    if (peer.output.length + packet.length > 8192) { [self invalid:peer]; return; }
    [peer.output appendData:packet]; [self flush:peer];
}
- (void)tick {
    VILUSBPeer *peer = _peer; if (!peer) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    // Keep a wide margin over the host's 1 s USB heartbeat: a Windows stall,
    // GC pause or usbmux hiccup must not be mistaken for a dead cable.
    if ((!peer.ready && now - peer.openedAt > 8) ||
        (peer.ready && !(self.supportsVideoRecovery && (_presentationSuspended || self.presentationSuspensionRequested)) && now - peer.lastPacketAt > 12)) {
        VILTraceLog(@"USB timeout ready=%d gap=%.2f recovery=%d",peer.ready?1:0,now-(peer.ready?peer.lastPacketAt:peer.openedAt),self.supportsVideoRecovery?1:0);
        if (peer.ready) [self end:@"timeout"]; else [self closePeer]; return;
    }
    if(peer.videoWindow && peer.ready && now-peer.windowFeedbackAt>=0.06) {
        peer.windowFeedbackAt=now;
        // Periodic cumulative progress includes unused/empty windows, so a quiet
        // source or a temporarily full receiver cannot deadlock credit renewal.
        NSUInteger limit=(_presentationSuspended||self.presentationSuspensionRequested||peer.reconfiguring)?0:peer.windowLimit;
        if(peer.avSync&&self.playoutCapacity)limit=MIN(limit,self.playoutCapacity());
        [self sendType:VILUSBStatus sequence:0 data:VILUSBJSON(@{
            @"videoWindow":@(limit), @"videoConsumedSequence":@(peer.windowConsumed)
        }) peer:peer];
    }
    [self flush:peer];
}
- (BOOL)hello:(NSData *)data peer:(VILUSBPeer *)peer {
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    id version = value[@"sourceVersion"], code = value[@"pairCode"], trust = value[@"trust"];
    BOOL hasCode = VILUSBCode(code);
    if (!VILUSBIdentifier(value[@"projectId"]) || !VILUSBIdentifier(value[@"sessionId"]) ||
        (trust && !VILUSBTrustValid(trust)) || (code && !hasCode && ![code isEqual:@""]) ||
        !VILUSBFiniteNumber(version)) return NO;
    double number = [version doubleValue];
    if (floor(number) != number || number < 1 || number > 9007199254740991.0) return NO;
    BOOL accepted = NO;
    if (hasCode) {
        unsigned different = 0; for (NSUInteger i = 0; i < 6; i++) different |= [code characterAtIndex:i] ^ [self.pairCode characterAtIndex:i];
        accepted = different == 0;
    } else if (trust) accepted = VILUSBTrustMatches(trust);
    if (!accepted) {
        NSString *reason = hasCode ? @"pairing-failed" : @"trust-required";
        self.failedPairAttempts++;
        VILTraceLog(@"USB hello reject %@ attempts=%d",reason,(int)self.failedPairAttempts);
        [self error:reason peer:peer];
        if (self.failedPairAttempts >= 5) [self end:reason]; else [self closePeer]; return YES;
    }
    NSDictionary *quality = value[@"quality"];
    if (self.onOBSTransport) {
        NSArray *offers=value[@"capabilities"];
        if (![quality isKindOfClass:NSDictionary.class] || ![quality[@"protocolVersion"] isEqual:@4] ||
            ![quality[@"encoding"] isEqual:@"mpegts"] || ![quality[@"timing"] isEqual:@"source"] ||
            ![offers isKindOfClass:NSArray.class] || ![offers containsObject:@"obs-mpegts-v1"] ||
            ![value[@"projectId"] isEqual:@"obs-relay"]) {
            [self error:@"obs-source-required" peer:peer]; [self closePeer]; return YES;
        }
        BOOL audioControl = self.onAudioControl && [offers containsObject:VILUSBAudioControlCapability];
        NSArray *capabilities = audioControl ? @[@"obs-mpegts-v1", VILUSBAudioControlCapability] : @[@"obs-mpegts-v1"];
        NSDictionary *ready=@{@"projectId":@"obs-relay", @"sessionId":value[@"sessionId"],
            @"sourceVersion":version, @"quality":quality, @"capabilities":capabilities};
        peer.quality=quality; peer.ready=YES; self.authenticated=YES;
        if (audioControl) self.audioControlPeer = peer;
        peer.lastPacketAt=NSProcessInfo.processInfo.systemUptime;
        [self sendType:VILUSBReadyPacket sequence:0 data:VILUSBJSON(ready) peer:peer];
        if (self.onReady) self.onReady(self,ready);
        return YES;
    }
    // Malformed JSON never receives numeric selectors or changes the active contract.
    if (!VILUSBQualityValid(quality)) {
        [self error:@"receiver-outdated" peer:peer]; [self closePeer]; return YES;
    }
    BOOL h264=[quality[@"protocolVersion"] integerValue]==3;
    id presentation=value[@"videoPresentation"];
    if((h264&&(![presentation isKindOfClass:NSString.class]||![presentation isEqual:VILUSBCameraPresentation]))||(!h264&&presentation)){
        [self error:@"receiver-outdated" peer:peer];[self closePeer];return YES;
    }
    if (hasCode && trust && !VILUSBRememberTrust(trust)) {
        [self error:@"trust-save-failed" peer:peer]; [self closePeer]; return YES;
    }
    peer.quality = quality;
    NSMutableDictionary *identity = [@{@"projectId":value[@"projectId"], @"sessionId":value[@"sessionId"],
        @"sourceVersion":version, @"quality":quality} mutableCopy];
    identity[@"standalonePlayer"] = @YES; if (trust) identity[@"remembered"] = @YES;
    if(presentation)identity[@"videoPresentation"]=VILUSBCameraPresentation;
    id offered=value[@"capabilities"];
    self.supportsVideoRecovery=h264&&[offered isKindOfClass:NSArray.class]&&[offered containsObject:VILUSBVideoRecoveryCapability];
    peer.videoWindow=h264&&[offered isKindOfClass:NSArray.class]&&[offered containsObject:VILUSBVideoWindowCapability];
    if(peer.videoWindow){peer.windowFrames=[NSMutableArray array];peer.windowLimit=6;}
    peer.avSync=peer.videoWindow&&self.onTimedPCM&&[offered containsObject:VILUSBAVSyncCapability];
    self.supportsAVSync=peer.avSync;
    NSMutableArray *capabilities=[NSMutableArray array];
    if(peer.videoWindow)[capabilities addObject:VILUSBVideoWindowCapability];
    if(peer.avSync)[capabilities addObject:VILUSBAVSyncCapability];
    if(h264&&self.onReconfigure)[capabilities addObject:VILUSBReconfigureCapability];
    if(self.supportsVideoRecovery)[capabilities addObject:VILUSBVideoRecoveryCapability];
    if(capabilities.count)identity[@"capabilities"]=capabilities;
    peer.ready = YES; self.authenticated = YES; peer.lastPacketAt = NSProcessInfo.processInfo.systemUptime;
    VILTraceLog(@"USB hello ok h264=%d",h264?1:0);
    if (self.onReady) self.onReady(self, identity);
    [self sendType:VILUSBReadyPacket sequence:0 data:VILUSBJSON(identity) peer:peer];
    if (_presentationSuspended) [self publishVideoFlow:peer];
    return YES;
}
// The command queue never waits synchronously on decoder work. Audio/heartbeat
// continue while a pending contract waits for the previous image completion.
- (void)reconfigureReply:(VILUSBPeer *)peer sequence:(uint32_t)sequence error:(NSString *)error quality:(NSDictionary *)quality {
    NSDictionary *reply=error?@{@"ok":@NO,@"error":error}:@{@"ok":@YES,@"quality":quality};
    [self sendType:VILUSBReconfigured sequence:sequence data:VILUSBJSON(reply) peer:peer];
}
- (void)beginReconfigure:(VILUSBPeer *)peer {
    if(peer!=_peer||!peer.reconfiguring||peer.reconfigureStarted||peer.decodingPNG||peer.windowFrames.count)return;
    peer.reconfigureStarted=YES;NSDictionary *quality=peer.pendingQuality;uint32_t sequence=peer.reconfigureSequence;
    __weak VILUSBReceiver *weak=self;__weak VILUSBPeer *weakPeer=peer;
    VILUSBReconfigure handler=self.onReconfigure;
    if(!handler){peer.pendingQuality=nil;peer.reconfiguring=NO;peer.reconfigureStarted=NO;
        [self reconfigureReply:peer sequence:sequence error:@"reconfigure-unavailable" quality:nil];return;}
    handler(self,quality,^(BOOL accepted){
        VILUSBReceiver *current=weak;if(!current)return;
        dispatch_async(current->_queue,^{
            VILUSBPeer *saved=weakPeer;
            if(!saved||saved!=current->_peer||!saved.reconfiguring||saved.reconfigureSequence!=sequence||saved.pendingQuality!=quality)return;
            if(accepted)saved.quality=quality;
            saved.pendingQuality=nil;saved.reconfiguring=NO;saved.reconfigureStarted=NO;
            [current reconfigureReply:saved sequence:sequence error:accepted?nil:@"reconfigure-unavailable" quality:quality];
        });
    });
}
- (void)reconfigure:(NSData *)data sequence:(uint32_t)sequence peer:(VILUSBPeer *)peer {
    id value=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    id quality=[value isKindOfClass:NSDictionary.class]?value[@"quality"]:nil;
    if(!VILUSBQualityValid(quality)||[quality[@"protocolVersion"] integerValue]!=3){
        [self reconfigureReply:peer sequence:sequence error:@"quality-invalid" quality:nil];return;}
    if([peer.quality[@"protocolVersion"] integerValue]!=3||!self.onReconfigure){
        [self reconfigureReply:peer sequence:sequence error:@"reconfigure-unavailable" quality:nil];return;}
    if(peer.reconfiguring||sequence<=peer.reconfigureSequence){
        [self reconfigureReply:peer sequence:sequence error:@"reconfigure-busy" quality:nil];return;}
    // Store/echo only the bounded public contract, never arbitrary JSON fields.
    NSDictionary *contract=@{@"protocolVersion":@3,@"encoding":@"h264",@"timing":@"source",@"codec":@"avc1.640033",
        @"width":quality[@"width"],@"height":quality[@"height"],@"frameRate":quality[@"frameRate"]?:NSNull.null};
    peer.reconfigureSequence=sequence;peer.pendingQuality=contract;peer.reconfiguring=YES;
    [self beginReconfigure:peer];
}
- (void)drainWindow:(VILUSBPeer *)peer {
    if(peer!=_peer||peer.decodingPNG||!peer.windowFrames.count||_presentationSuspended)return;
    NSDictionary *item=peer.windowFrames.firstObject;[peer.windowFrames removeObjectAtIndex:0];
    peer.decodingPNG=YES;
    uint32_t sequence=[item[@"sequence"] unsignedIntValue], revision=peer.videoFlowRevision;
    NSTimeInterval started=NSProcessInfo.processInfo.systemUptime;
    __weak VILUSBReceiver *weak=self;__weak VILUSBPeer *weakPeer=peer;
    self.onH264(self,item[@"image"],sequence,item[@"metadata"],^(BOOL accepted){
        VILUSBReceiver *current=weak;if(!current)return;
        dispatch_async(current->_queue,^{
            VILUSBPeer *saved=weakPeer;
            if(!saved||saved!=current->_peer||saved.videoFlowRevision!=revision)return;
            saved.decodingPNG=NO;
            if(!accepted){NSString *reason=saved.videoError?:@"h264-decode-failed";[current error:reason peer:saved];[current end:reason];return;}
            saved.windowConsumed=sequence; saved.windowBytes-=[item[@"image"] length];
            if([item[@"resume"] boolValue])saved.waitingForKeyframe=NO;
            NSTimeInterval elapsed=NSProcessInfo.processInfo.systemUptime-started;
            NSTimeInterval oldest=saved.windowFrames.count?NSProcessInfo.processInfo.systemUptime-[saved.windowFrames.firstObject[@"at"] doubleValue]:0;
            // High/low thresholds and slow reopening avoid oscillating the window.
            if(elapsed>0.08||oldest>0.12){saved.windowLimit=MAX((NSUInteger)4,saved.windowLimit>0?saved.windowLimit-1:4);saved.windowHealthy=0;}
            else if(elapsed<0.025&&oldest<0.06){if(++saved.windowHealthy>=8){saved.windowLimit=MIN((NSUInteger)8,saved.windowLimit+1);saved.windowHealthy=0;}}
            else saved.windowHealthy=0;
            [current drainWindow:saved];[current beginReconfigure:saved];
        });
    });
}
- (NSTimeInterval)syncPresentation:(NSTimeInterval)capture peer:(VILUSBPeer *)peer {
    LMClock c=peer.timing;
    double due=LMDeadline(&c,capture,CACurrentMediaTime());
    peer.timing=c;
    return due;
}
- (void)parse:(VILUSBPeer *)peer {
    // One read may include several packets. Release packet temporaries before the next one.
    while (_peer == peer && peer.input.length >= 16) @autoreleasepool {
        const uint8_t *bytes = peer.input.bytes; uint32_t netLength, netSequence;
        memcpy(&netLength, bytes+8, 4); memcpy(&netSequence, bytes+12, 4);
        uint32_t length = ntohl(netLength), sequence = ntohl(netSequence); uint8_t type = bytes[5];
        BOOL timed=peer.avSync&&(type==VILUSBH264||type==VILUSBPCM);
        uint32_t mediaLength=timed?(length>=8?length-8:0):length;
        BOOL valid = memcmp(bytes, "DSHU", 4) == 0 && bytes[4] == 1 && bytes[6] == 0 && bytes[7] == 0;
        if (!peer.ready) valid = valid && type == VILUSBHello && sequence == 0 && length > 0 && length <= 4096;
        else if (self.onOBSTransport) {
            BOOL media = type==VILUSBTransport && sequence && sequence==peer.obsSequence+1 &&
                         length>=188 && length<=65424 && length%188==0;
            BOOL control = (type==VILUSBHeartbeatPacket || type==VILUSBClose) && !length && !sequence;
            BOOL audioControl = type==VILUSBStatus && !sequence && length>0 && length<=VILUSBAudioControlLimit &&
                                peer==self.audioControlPeer;
            valid = valid && (media || control || audioControl);
        }
        else if (type == VILUSBPNG) valid = valid && [peer.quality[@"protocolVersion"] integerValue] == 2 && sequence > 0 && length >= 65 && length <= VILMaxPNG + 32;
        else if (type == VILUSBH264) valid = valid && [peer.quality[@"protocolVersion"] integerValue] == 3 && sequence > 0 && mediaLength >= 37 && mediaLength <= VILMaxH264 + 32;
        else if (type == VILUSBReconfigurePacket) valid = valid && sequence > 0 && length > 0 && length <= 4096;
        else if (type == VILUSBHeartbeatPacket) valid = valid && sequence == 0 && length == 0;
        else if (type == VILUSBPCM) valid = valid && sequence > 0 && mediaLength >= 1920 && mediaLength <= 9600 && mediaLength % 2 == 0;
        else valid = valid && type == VILUSBClose && sequence == 0 && length == 0;
        if (!valid) { [self invalid:peer]; return; }
        if (peer.input.length < 16 + (NSUInteger)length) return;
        NSData *payload = [peer.input subdataWithRange:NSMakeRange(16, length)];
        [peer.input replaceBytesInRange:NSMakeRange(0, 16 + (NSUInteger)length) withBytes:NULL length:0];
        if (type == VILUSBHello) { if (![self hello:payload peer:peer]) [self invalid:peer]; continue; }
        if (type == VILUSBClose) { [self end:@"disconnected"]; return; }
        peer.lastPacketAt = NSProcessInfo.processInfo.systemUptime;
        if (type == VILUSBStatus) {
            if (!VILUSBAudioControlValid(payload.bytes, payload.length)) { [self invalid:peer]; return; }
            NSString *message = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
            if (self.onAudioControl) self.onAudioControl(message);
            continue;
        }
        if (type == VILUSBTransport) {
            const uint8_t *ts=payload.bytes;
            for (NSUInteger i=0;i<length;i+=188) if (ts[i]!=0x47) { [self invalid:peer]; return; }
            peer.obsSequence=sequence;
            if (!self.onOBSTransport || !self.onOBSTransport(payload)) { [self end:@"obs-overrun"]; return; }
            continue;
        }
        if (type == VILUSBHeartbeatPacket) { if (self.onHeartbeat) self.onHeartbeat(self); continue; }
        if (type == VILUSBReconfigurePacket) { [self reconfigure:payload sequence:sequence peer:peer]; continue; }
        NSTimeInterval presentation=NAN;
        if(timed){uint64_t bits;memcpy(&bits,payload.bytes,8);bits=CFSwapInt64BigToHost(bits);double capture;memcpy(&capture,&bits,8);
            presentation=[self syncPresentation:capture peer:peer];
            if(!isfinite(presentation)){[self error:@"host-timing-invalid" peer:peer];[self end:@"host-timing-invalid"];return;}
            payload=[payload subdataWithRange:NSMakeRange(8,payload.length-8)];}
        if (type == VILUSBPNG || type == VILUSBH264) {
            const uint8_t *raw = payload.bytes; const uint8_t signature[] = {137,80,78,71,13,10,26,10};
            uint64_t timeBits, rateBits, frameBits; memcpy(&timeBits,raw,8); memcpy(&rateBits,raw+8,8); memcpy(&frameBits,raw+16,8);
            timeBits=CFSwapInt64BigToHost(timeBits);rateBits=CFSwapInt64BigToHost(rateBits);frameBits=CFSwapInt64BigToHost(frameBits);
            double time,rate;memcpy(&time,&timeBits,8);memcpy(&rate,&rateBits,8);
            uint32_t flags,epoch;memcpy(&flags,raw+24,4);memcpy(&epoch,raw+28,4);flags=ntohl(flags);epoch=ntohl(epoch);
            BOOL validImage = YES;
            if (type == VILUSBPNG) {
                uint32_t imageWidth,imageHeight;memcpy(&imageWidth,raw+48,4);memcpy(&imageHeight,raw+52,4);
                validImage = !memcmp(raw+32,signature,8) && !memcmp(raw+44,"IHDR",4) && ntohl(imageWidth)==[peer.quality[@"width"] unsignedIntValue] && ntohl(imageHeight)==[peer.quality[@"height"] unsignedIntValue];
            }
            VILUSBImage handler = type == VILUSBH264 ? self.onH264 : self.onPNG;
            const BOOL markedResume = (flags & 2) != 0;
            const uint32_t flowRevision = flags >> 2;
            const BOOL canResume = type == VILUSBH264 && self.supportsVideoRecovery;
            const BOOL validFlags = markedResume ? canResume && flowRevision > 0 : flags <= 1;
            if (!validImage || !isfinite(time) || time < 0 || !isfinite(rate) || rate < 0 || rate > 240 || frameBits > 9007199254740991ULL || !validFlags || !epoch || sequence <= peer.pngSequence || !handler) { [self invalid:peer]; return; }
            if (canResume && (_presentationSuspended || (markedResume && flowRevision != peer.videoFlowRevision) ||
                (peer.waitingForKeyframe && !markedResume))) {
                peer.pngSequence = sequence;
                continue;
            }
            if(peer.videoWindow && type==VILUSBH264){
                // Up to eight encoded frames including the decoder, with a separate
                // 24 MiB byte ceiling. Reserve several frames per feedback batch.
                if(peer.reconfiguring||peer.windowFrames.count+(peer.decodingPNG?1:0)>=8||peer.windowBytes+payload.length-32>24*1024*1024){[self error:@"quality-backpressure" peer:peer];[self end:@"quality-backpressure"];return;}
                peer.pngSequence=sequence; peer.windowBytes+=payload.length-32;
                NSMutableDictionary *metadata=[@{@"mediaTime":@(time),@"frameRate":@(rate),@"presentedFrames":@(frameBits),@"playing":@((flags&1)!=0),@"sourceEpoch":@(epoch)} mutableCopy];
                if(markedResume)metadata[@"foregroundResumeRevision"]=@(flowRevision);
                if(timed)metadata[@"syncPresentationTime"]=@(presentation);
                [peer.windowFrames addObject:@{@"image":[payload subdataWithRange:NSMakeRange(32,payload.length-32)],
                    @"metadata":metadata,@"sequence":@(sequence),@"resume":@(markedResume),@"at":@(NSProcessInfo.processInfo.systemUptime)}];
                [self drainWindow:peer];continue;
            }
            if (peer.decodingPNG || peer.reconfiguring) { [self invalid:peer]; return; }
            peer.pngSequence=sequence;peer.decodingPNG=YES;
            const uint32_t decodeRevision=peer.videoFlowRevision;
            NSData *image=[payload subdataWithRange:NSMakeRange(32,payload.length-32)];
            __weak VILUSBReceiver *weak=self;__weak VILUSBPeer *weakPeer=peer;
            NSMutableDictionary *metadata=[@{@"mediaTime":@(time),@"frameRate":@(rate),@"presentedFrames":@(frameBits),@"playing":@((flags&1)!=0),@"sourceEpoch":@(epoch)} mutableCopy];
            if (markedResume) metadata[@"foregroundResumeRevision"]=@(flowRevision);
            handler(self,image,sequence,metadata,^(BOOL accepted){
                VILUSBReceiver *current=weak;if(!current)return;
                dispatch_async(current->_queue,^{VILUSBPeer *saved=weakPeer;if(!saved||saved!=current->_peer||saved.pngSequence!=sequence||saved.videoFlowRevision!=decodeRevision)return;
                    saved.decodingPNG=NO;if(!accepted){NSString *reason=type==VILUSBH264?(saved.videoError?:@"h264-decode-failed"):@"quality-backpressure";[current error:reason peer:saved];[current end:reason];return;}
                    if (markedResume) saved.waitingForKeyframe=NO;
                    uint8_t acknowledged=type;[current sendType:VILUSBAck sequence:sequence data:[NSData dataWithBytes:&acknowledged length:1] peer:saved];
                    [current beginReconfigure:saved];
                });
            });
        } else {
            if(sequence<=peer.pcmSequence){[self invalid:peer];return;}peer.pcmSequence=sequence;
            // Acknowledge valid transport before the best-effort audio handoff.
            [self sendType:VILUSBAck sequence:sequence data:[NSData dataWithBytes:&type length:1] peer:peer];
            VILUSBMedia handler = self.onPCM;
            if (_peer == peer && !_presentationSuspended && !peer.waitingForKeyframe) {
                if(timed&&self.onTimedPCM)self.onTimedPCM(self,payload,sequence,presentation);
                else if(handler)handler(self,payload,sequence);
            }
        }
    }
}
- (void)readPeer:(VILUSBPeer *)peer {
    if (!peer || peer != _peer) return;
    uint8_t bytes[8192];
    // Bound work per dispatch event so timers and rejection of extra peers remain responsive.
    for (NSUInteger reads = 0; reads < 128 && _peer == peer; reads++) @autoreleasepool {
        ssize_t n = recv(peer.fd, bytes, sizeof(bytes), 0);
        if (n > 0) {
            NSUInteger maxMedia = [peer.quality[@"protocolVersion"] integerValue] == 3 ? VILMaxH264 : VILMaxPNG;
            if (peer.input.length + (NSUInteger)n > maxMedia + 56 + sizeof(bytes)) { [self invalid:peer]; return; }
            [peer.input appendBytes:bytes length:(NSUInteger)n]; [self parse:peer];
        } else if (n < 0 && errno == EINTR) continue;
        else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        else { if (peer.ready) [self end:@"disconnected"]; else [self closePeer]; return; }
    }
}
- (void)dealloc { [self stopOnQueue]; }
@end



