#import "VCLiveSource.h"
#import "VCH264Decoder.h"
#import "VCamConfig.h"
#import "../App/Sources/LiveUSB/include/VCamUSBProtocol.h"

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <poll.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <unistd.h>

static int VCLiveConnect(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        close(fd);
        return -1;
    }
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_len = sizeof(address);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons(VCAM_USB_BRIDGE_PORT);

    int result = connect(fd, (struct sockaddr *)&address, sizeof(address));
    if (result < 0 && errno != EINPROGRESS) { close(fd); return -1; }
    if (result < 0) {
        struct pollfd descriptor = { .fd = fd, .events = POLLOUT };
        int polled;
        do { polled = poll(&descriptor, 1, 1000); } while (polled < 0 && errno == EINTR);
        if (polled <= 0) { close(fd); return -1; }
        int error = 0;
        socklen_t length = sizeof(error);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) < 0 || error) {
            close(fd);
            return -1;
        }
    }
    if (fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) < 0) { close(fd); return -1; }
    struct timeval timeout = { .tv_sec = 1, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    return fd;
}

static BOOL VCLiveReadExactly(int fd, uint8_t *bytes, size_t length, BOOL timeoutIsFailure) {
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = recv(fd, bytes + offset, length - offset, 0);
        if (count > 0) { offset += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && !timeoutIsFailure) continue;
        return NO;
    }
    return YES;
}

static BOOL VCLiveWriteAll(int fd, const uint8_t *bytes, size_t length) {
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = send(fd, bytes + offset, length - offset, 0);
        if (count > 0) { offset += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        return NO;
    }
    return YES;
}

@interface VCLiveSource : NSObject
+ (instancetype)shared;
- (void)start;
- (void)setConnected:(BOOL)connected;
- (BOOL)isConnected;
- (void)setLatestImage:(CIImage *)image;
- (void)clearLatestImage;
- (BOOL)copyLatestImage:(CIImage * _Nullable * _Nonnull)outImage maxAge:(CFTimeInterval)maxAge;
- (BOOL)performHandshake:(int)fd;
- (void)receiveFramesOnSocket:(int)fd;
- (void)networkLoop:(id)unused;
@end

@implementation VCLiveSource {
    VCH264Decoder *_decoder;
    CIImage *_latestImage;
    CFAbsoluteTime _latestAt;
    BOOL _connected;
    BOOL _started;
}

+ (instancetype)shared {
    static VCLiveSource *source;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ source = [self new]; });
    return source;
}

- (instancetype)init {
    if ((self = [super init])) {
        _decoder = [VCH264Decoder new];
        __weak VCLiveSource *weak = self;
        _decoder.frameHandler = ^(CIImage *image, CMTime presentationTime) {
            [weak setLatestImage:image];
        };
    }
    return self;
}

- (void)start {
    @synchronized(self) {
        if (_started) return;
        _started = YES;
    }
    NSThread *thread = [[NSThread alloc] initWithTarget:self selector:@selector(networkLoop:) object:nil];
    thread.name = @"VCamLiveUSB";
    [thread start];
}

- (void)setConnected:(BOOL)connected {
    @synchronized(self) { _connected = connected; }
}

- (BOOL)isConnected {
    @synchronized(self) { return _connected; }
}

- (void)setLatestImage:(CIImage *)image {
    @synchronized(self) {
        _latestImage = image;
        _latestAt = CFAbsoluteTimeGetCurrent();
    }
}

- (void)clearLatestImage {
    @synchronized(self) {
        _latestImage = nil;
        _latestAt = 0;
    }
}

- (BOOL)copyLatestImage:(CIImage * _Nullable * _Nonnull)outImage maxAge:(CFTimeInterval)maxAge {
    @synchronized(self) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (!_latestImage || _latestAt <= 0 || now - _latestAt > maxAge) return NO;
        if (outImage) *outImage = _latestImage;
        return YES;
    }
}

- (BOOL)performHandshake:(int)fd {
    if (!VCLiveWriteAll(fd, (const uint8_t *)VCAM_USB_ANNOUNCE, VCAM_USB_ANNOUNCE_LENGTH)) return NO;
    uint8_t greeting[VCAM_USB_ANNOUNCE_LENGTH];
    if (!VCLiveReadExactly(fd, greeting, sizeof(greeting), YES)) return NO;
    if (memcmp(greeting, VCAM_USB_ANNOUNCE, sizeof(greeting)) != 0) return NO;

    struct timeval noTimeout = {0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, sizeof(noTimeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &noTimeout, sizeof(noTimeout));
    return YES;
}

- (void)receiveFramesOnSocket:(int)fd {
    uint8_t lengthBytes[4];
    while (YES) {
        @autoreleasepool {
            if (!VCLiveReadExactly(fd, lengthBytes, sizeof(lengthBytes), NO)) break;
            uint32_t length = VCamUSBReadUInt32BE(lengthBytes);
            if (!VCamUSBFrameLengthIsValid(length)) break;

            uint8_t metadata[VCAM_USB_FRAME_METADATA_LENGTH];
            if (!VCLiveReadExactly(fd, metadata, sizeof(metadata), NO)) break;
            if (metadata[0] != VCAM_USB_FRAME_TYPE_H264) break;

            uint32_t payloadLength = length - VCAM_USB_FRAME_METADATA_LENGTH;
            if (payloadLength == 0) continue;
            NSMutableData *payload = [NSMutableData dataWithLength:payloadLength];
            if (!VCLiveReadExactly(fd, payload.mutableBytes, payloadLength, NO)) break;

            double hostTime = VCamUSBTimeFromBits(VCamUSBReadUInt64BE(metadata + 5));
            CMTime presentationTime = kCMTimeInvalid;
            if (isfinite(hostTime) && hostTime > 0) {
                presentationTime = CMTimeMakeWithSeconds(hostTime, 1000000);
            }
            [_decoder decodeAnnexB:payload presentationTime:presentationTime];
        }
    }
}

- (void)networkLoop:(id)unused {
    while (YES) {
        @autoreleasepool {
            int fd = VCLiveConnect();
            if (fd >= 0) {
                if ([self performHandshake:fd]) {
                    [_decoder reset];
                    [self clearLatestImage];
                    [self setConnected:YES];
                    NSLog(@"[VCamLiveUSB] bridge connected");
                    [self receiveFramesOnSocket:fd];
                    [self setConnected:NO];
                    [_decoder reset];
                    [self clearLatestImage];
                    NSLog(@"[VCamLiveUSB] bridge disconnected");
                }
                close(fd);
            }
        }
        [NSThread sleepForTimeInterval:0.5];
    }
}

@end

void VCLiveSourceStart(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ [[VCLiveSource shared] start]; });
}

BOOL VCLiveSourceCopyLatestImage(CIImage * _Nullable * _Nonnull outImage, CFTimeInterval maxAge) {
    return [[VCLiveSource shared] copyLatestImage:outImage maxAge:maxAge];
}

BOOL VCLiveSourceIsConnected(void) {
    return [[VCLiveSource shared] isConnected];
}
