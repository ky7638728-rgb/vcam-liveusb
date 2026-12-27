#import "LMVCamBridge.h"
#import "include/VCamUSBProtocol.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static void *LMVCamBridgeQueueKey = &LMVCamBridgeQueueKey;
static const NSUInteger LMVCamBridgeMaximumClients = 2;

@interface LMVCamBridgeClient : NSObject
@property(nonatomic) int fd;
@end
@implementation LMVCamBridgeClient
@end

@interface LMVCamBridge ()
@property(nonatomic, readwrite, getter=isRunning) BOOL running;
@property(nonatomic, readwrite) NSUInteger clientCount;
@property(atomic, readwrite, copy, nullable) NSString *failure;
@property(atomic) uint64_t generation;
- (void)onQueue:(dispatch_block_t)block;
- (void)reportFailure:(NSString *)reason;
- (void)acceptClientsFrom:(int)listener;
- (void)cacheParameterSetsFromData:(NSData *)data;
- (NSData *)packetForPayload:(NSData *)payload type:(uint8_t)type
                    sequence:(uint32_t)sequence hostTime:(double)hostTime;
- (BOOL)sendPacket:(NSData *)packet toClient:(LMVCamBridgeClient *)client;
- (void)closeClient:(LMVCamBridgeClient *)client;
- (NSData *)cachedParameterSetData;
- (void)sendCachedParameterSetsToClient:(LMVCamBridgeClient *)client;
@end

@implementation LMVCamBridge {
    dispatch_queue_t _queue;
    dispatch_group_t _closing;
    dispatch_source_t _listener;
    NSMutableArray<LMVCamBridgeClient *> *_clients;
    NSLock *_cacheLock;
    NSData *_sps;
    NSData *_pps;
}

- (instancetype)init {
    if ((self = [super init])) {
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_autorelease_frequency(
            DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
        _queue = dispatch_queue_create("studio.livemaster.vcam.bridge", attributes);
        dispatch_queue_set_specific(_queue, LMVCamBridgeQueueKey, LMVCamBridgeQueueKey, NULL);
        _closing = dispatch_group_create();
        _clients = [NSMutableArray new];
        _cacheLock = [NSLock new];
    }
    return self;
}

- (void)onQueue:(dispatch_block_t)block {
    if (dispatch_get_specific(LMVCamBridgeQueueKey)) block();
    else dispatch_sync(_queue, block);
}

- (void)reportFailure:(NSString *)reason {
    self.failure = reason ?: @"虚拟摄像头桥接失败";
}

- (BOOL)start {
    __block BOOL result = YES;
    [self onQueue:^{
        if (self->_listener) return;
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            result = NO;
            [self reportFailure:[NSString stringWithFormat:@"无法创建桥接套接字：%s", strerror(errno)]];
            return;
        }
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        struct sockaddr_in address = {0};
        address.sin_family = AF_INET;
        address.sin_len = sizeof(address);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = htons(VCAM_USB_BRIDGE_PORT);
        if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0 ||
            bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0 ||
            listen(fd, 4) < 0) {
            int code = errno;
            close(fd);
            result = NO;
            if (code == EADDRINUSE) {
                [self reportFailure:[NSString stringWithFormat:@"本机端口 %d 已被占用", VCAM_USB_BRIDGE_PORT]];
            } else {
                [self reportFailure:[NSString stringWithFormat:@"虚拟摄像头端口监听失败：%s", strerror(code)]];
            }
            return;
        }
        self.failure = nil;
        __weak LMVCamBridge *weak = self;
        dispatch_source_t listener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, self->_queue);
        self->_listener = listener;
        dispatch_source_set_event_handler(listener, ^{ [weak acceptClientsFrom:fd]; });
        dispatch_group_t closing = self->_closing;
        dispatch_group_enter(closing);
        dispatch_source_set_cancel_handler(listener, ^{
            close(fd);
            dispatch_group_leave(closing);
        });
        dispatch_resume(listener);
        self.generation = self.generation + 1;
        self.running = YES;
    }];
    return result;
}

- (void)stop {
    BOOL inside = dispatch_get_specific(LMVCamBridgeQueueKey) != NULL;
    [self onQueue:^{
        self.running = NO;
        self.generation = self.generation + 1;
        if (self->_listener) {
            dispatch_source_cancel(self->_listener);
            self->_listener = nil;
        }
        for (LMVCamBridgeClient *client in self->_clients) {
            if (client.fd >= 0) close(client.fd);
            client.fd = -1;
        }
        [self->_clients removeAllObjects];
        self.clientCount = 0;
    }];
    if (!inside) dispatch_group_wait(_closing, DISPATCH_TIME_FOREVER);
}

static BOOL LMVCamBridgeReadExactly(int fd, uint8_t *bytes, size_t length) {
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = recv(fd, bytes + offset, length - offset, 0);
        if (count > 0) { offset += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        return NO;
    }
    return YES;
}

static BOOL LMVCamBridgeWriteAll(int fd, const uint8_t *bytes, size_t length) {
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = send(fd, bytes + offset, length - offset, 0);
        if (count > 0) { offset += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        return NO;
    }
    return YES;
}

static NSInteger LMVCamBridgeStartCode(const uint8_t *bytes, NSUInteger length,
                                       NSUInteger at, NSUInteger *prefixLength) {
    for (NSUInteger i = at; i + 2 < length; i++) {
        if (bytes[i] || bytes[i + 1]) continue;
        if (bytes[i + 2] == 1) { *prefixLength = 3; return (NSInteger)i; }
        if (i + 3 < length && bytes[i + 2] == 0 && bytes[i + 3] == 1) {
            *prefixLength = 4;
            return (NSInteger)i;
        }
    }
    return NSNotFound;
}

// The receiver can hand the bridge a key frame before a newly connected client has
// seen parameter sets. Remember the newest SPS/PPS and replay them at handshake.
static BOOL LMVCamBridgeExtractParameterSets(NSData *data, NSData *__strong *sps, NSData *__strong *pps) {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length < 5 || length > VCAM_USB_MAX_PAYLOAD) return NO;
    NSUInteger prefix = 0;
    NSInteger start = LMVCamBridgeStartCode(bytes, length, 0, &prefix);
    if (start != 0) return NO;
    while (start != NSNotFound) {
        NSUInteger begin = (NSUInteger)start + prefix;
        NSUInteger nextPrefix = 0;
        NSInteger next = LMVCamBridgeStartCode(bytes, length, begin, &nextPrefix);
        NSUInteger end = next == NSNotFound ? length : (NSUInteger)next;
        while (end > begin && bytes[end - 1] == 0) end--;
        if (end <= begin || (bytes[begin] & 0x80)) return NO;
        uint8_t type = bytes[begin] & 0x1f;
        if (type == 0 || type >= 24) return NO;
        if (type == 7 || type == 8) {
            NSMutableData *unit = [NSMutableData dataWithBytes:"\0\0\0\1" length:4];
            [unit appendBytes:bytes + begin length:end - begin];
            if (type == 7) *sps = unit; else *pps = unit;
        }
        start = next;
        prefix = nextPrefix;
    }
    return YES;
}

- (void)cacheParameterSetsFromData:(NSData *)data {
    NSData *newSPS = nil, *newPPS = nil;
    if (!LMVCamBridgeExtractParameterSets(data, &newSPS, &newPPS)) return;
    if (!newSPS && !newPPS) return;
    [_cacheLock lock];
    if (newSPS) _sps = newSPS;
    if (newPPS) _pps = newPPS;
    [_cacheLock unlock];
}

- (NSData *)packetForPayload:(NSData *)payload type:(uint8_t)type
                    sequence:(uint32_t)sequence hostTime:(double)hostTime {
    if (!payload.length || payload.length > VCAM_USB_MAX_PAYLOAD) return nil;
    NSMutableData *packet = [NSMutableData dataWithCapacity:VCAM_USB_HEADER_LENGTH + payload.length];
    uint8_t header[VCAM_USB_HEADER_LENGTH];
    double time = isfinite(hostTime) ? hostTime : 0;
    VCamUSBWriteFrameHeader(header, type, sequence, time, (uint32_t)payload.length);
    [packet appendBytes:header length:sizeof(header)];
    [packet appendData:payload];
    return packet;
}

- (BOOL)sendPacket:(NSData *)packet toClient:(LMVCamBridgeClient *)client {
    if (client.fd < 0) return NO;
    return LMVCamBridgeWriteAll(client.fd, packet.bytes, packet.length);
}

- (void)closeClient:(LMVCamBridgeClient *)client {
    if (client.fd >= 0) close(client.fd);
    client.fd = -1;
    [_clients removeObject:client];
    self.clientCount = _clients.count;
}

- (NSData *)cachedParameterSetData {
    [_cacheLock lock];
    NSData *sps = _sps;
    NSData *pps = _pps;
    [_cacheLock unlock];
    if (!sps.length && !pps.length) return nil;
    NSMutableData *data = [NSMutableData dataWithCapacity:sps.length + pps.length];
    if (sps.length) [data appendData:sps];
    if (pps.length) [data appendData:pps];
    return data;
}

- (void)sendCachedParameterSetsToClient:(LMVCamBridgeClient *)client {
    NSData *sets = [self cachedParameterSetData];
    if (!sets.length) return;
    NSData *packet = [self packetForPayload:sets type:VCAM_USB_FRAME_TYPE_H264
                                    sequence:0 hostTime:0];
    if (!packet || ![self sendPacket:packet toClient:client]) [self closeClient:client];
}

- (void)acceptClientsFrom:(int)listener {
    if (!self.isRunning) return;
    for (NSUInteger accepted = 0; accepted < 4; accepted++) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (_clients.count >= LMVCamBridgeMaximumClients) { close(fd); continue; }
        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        struct timeval receiveTimeout = { .tv_sec = 1, .tv_usec = 0 };
        struct timeval sendTimeout = { .tv_sec = 0, .tv_usec = 500000 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, sizeof(receiveTimeout));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, sizeof(sendTimeout));

        uint8_t greeting[VCAM_USB_ANNOUNCE_LENGTH];
        if (!LMVCamBridgeReadExactly(fd, greeting, sizeof(greeting)) ||
            memcmp(greeting, VCAM_USB_ANNOUNCE, sizeof(greeting)) != 0 ||
            !LMVCamBridgeWriteAll(fd, (const uint8_t *)VCAM_USB_ANNOUNCE, VCAM_USB_ANNOUNCE_LENGTH)) {
            close(fd);
            continue;
        }
        LMVCamBridgeClient *client = [LMVCamBridgeClient new];
        client.fd = fd;
        [_clients addObject:client];
        self.clientCount = _clients.count;
        [self sendCachedParameterSetsToClient:client];
    }
}

- (void)seedParameterSets:(NSData *)annexB {
    if (annexB.length) [self cacheParameterSetsFromData:annexB];
}

- (void)publishH264:(NSData *)annexB sequence:(uint32_t)sequence hostTime:(double)hostTime {
    if (!self.isRunning || !annexB.length || annexB.length > VCAM_USB_MAX_PAYLOAD) return;
    [self cacheParameterSetsFromData:annexB];
    if (self.clientCount == 0) return;
    NSData *packet = [self packetForPayload:annexB type:VCAM_USB_FRAME_TYPE_H264
                                   sequence:sequence hostTime:hostTime];
    if (!packet) return;
    uint64_t generation = self.generation;
    __weak LMVCamBridge *weak = self;
    dispatch_async(_queue, ^{
        LMVCamBridge *strong = weak;
        if (!strong || !strong.isRunning || strong.generation != generation) return;
        for (LMVCamBridgeClient *client in [strong->_clients copy]) {
            if (![strong sendPacket:packet toClient:client]) [strong closeClient:client];
        }
    });
}

@end
