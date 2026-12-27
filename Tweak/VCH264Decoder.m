#import "VCH264Decoder.h"

#import <VideoToolbox/VideoToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <string.h>

static void VCH264LogRateLimited(NSString *message) {
    static CFAbsoluteTime last = 0;
    static NSLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSLock new]; });
    BOOL shouldLog = NO;
    [lock lock];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last >= 5) {
        last = now;
        shouldLog = YES;
    }
    [lock unlock];
    if (shouldLog) NSLog(@"[VCamLiveUSB] %@", message);
}

// Keep the same Annex B validation the app uses for its preview path.
static NSInteger VCH264StartCode(const uint8_t *bytes, NSUInteger length,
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

static NSArray<NSData *> *VCH264NALUnits(NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length < 5 || length > 8 * 1024 * 1024) return nil;
    NSUInteger prefix = 0;
    NSInteger start = VCH264StartCode(bytes, length, 0, &prefix);
    if (start != 0) return nil;
    NSMutableArray<NSData *> *units = [NSMutableArray new];
    while (start != NSNotFound) {
        NSUInteger begin = (NSUInteger)start + prefix;
        NSUInteger nextPrefix = 0;
        NSInteger next = VCH264StartCode(bytes, length, begin, &nextPrefix);
        NSUInteger end = next == NSNotFound ? length : (NSUInteger)next;
        while (end > begin && bytes[end - 1] == 0) end--;
        if (end <= begin || (bytes[begin] & 0x80) || !(bytes[begin] & 0x1f) ||
            (bytes[begin] & 0x1f) >= 24 || units.count >= 4096) return nil;
        [units addObject:[data subdataWithRange:NSMakeRange(begin, end - begin)]];
        start = next;
        prefix = nextPrefix;
    }
    return units;
}

@implementation VCH264Decoder {
    NSData *_sps;
    NSData *_pps;
    CMVideoFormatDescriptionRef _format;
    VTDecompressionSessionRef _session;
    BOOL _waitingForKeyframe;
    CMTime _lastPTS;
    void (^_frameHandler)(CIImage *, CMTime);
}
@synthesize frameHandler = _frameHandler;

- (instancetype)init {
    if ((self = [super init])) {
        _waitingForKeyframe = YES;
        _lastPTS = kCMTimeInvalid;
    }
    return self;
}

- (void)dealloc {
    if (_session) {
        VTDecompressionSessionWaitForAsynchronousFrames(_session);
        VTDecompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    if (_format) {
        CFRelease(_format);
        _format = NULL;
    }
}

- (void)invalidateSession {
    if (_session) {
        VTDecompressionSessionWaitForAsynchronousFrames(_session);
        VTDecompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    if (_format) {
        CFRelease(_format);
        _format = NULL;
    }
}

- (void)reset {
    [self invalidateSession];
    _sps = nil;
    _pps = nil;
    _waitingForKeyframe = YES;
    _lastPTS = kCMTimeInvalid;
}

static void VCH264DecoderOutput(void *decompressionOutputRefCon, void *sourceFrameRefCon,
                                OSStatus status, VTDecodeInfoFlags infoFlags,
                                CVImageBufferRef imageBuffer, CMTime presentationTimeStamp,
                                CMTime presentationDuration) {
    if (status != noErr) {
        VCH264LogRateLimited([NSString stringWithFormat:@"H.264 解码失败：%d", (int)status]);
        return;
    }
    if (!imageBuffer || (infoFlags & kVTDecodeInfo_FrameDropped)) return;
    VCH264Decoder *decoder = (__bridge VCH264Decoder *)decompressionOutputRefCon;
    @autoreleasepool {
        CIImage *image = [CIImage imageWithCVPixelBuffer:(CVPixelBufferRef)imageBuffer];
        if (!image) return;
        void (^handler)(CIImage *, CMTime) = decoder.frameHandler;
        if (handler) handler(image, presentationTimeStamp);
    }
}

- (BOOL)createSessionIfNeeded {
    if (!_sps || !_pps) return NO;
    if (!_format) {
        const uint8_t *parameters[] = {_sps.bytes, _pps.bytes};
        size_t sizes[] = {_sps.length, _pps.length};
        CMVideoFormatDescriptionRef format = NULL;
        OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            kCFAllocatorDefault, 2, parameters, sizes, 4, &format);
        if (status != noErr || !format) {
            VCH264LogRateLimited([NSString stringWithFormat:@"无法建立 H.264 格式：%d", (int)status]);
            return NO;
        }
        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
        if (dimensions.width < 1 || dimensions.height < 1 ||
            dimensions.width > 8192 || dimensions.height > 8192 ||
            (int64_t)dimensions.width * dimensions.height > 33554432) {
            CFRelease(format);
            return NO;
        }
        _format = format;
    }
    if (_session) return YES;

    NSDictionary *attributes = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    VTDecompressionOutputCallbackRecord callback = { VCH264DecoderOutput, (__bridge void *)self };
    VTDecompressionSessionRef session = NULL;
    OSStatus status = VTDecompressionSessionCreate(kCFAllocatorDefault, _format, NULL,
        (__bridge CFDictionaryRef)attributes, NULL, &callback, &session);
    if (status != noErr || !session) {
        if (session) {
            VTDecompressionSessionInvalidate(session);
            CFRelease(session);
        }
        VCH264LogRateLimited([NSString stringWithFormat:@"无法建立 H.264 解码会话：%d", (int)status]);
        if (_format) { CFRelease(_format); _format = NULL; }
        _session = NULL;
        return NO;
    }
    _session = session;
    VTSessionSetProperty(_session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    return YES;
}

- (void)decodeAnnexB:(NSData *)packet presentationTime:(CMTime)presentationTime {
    NSArray<NSData *> *units = VCH264NALUnits(packet);
    if (!units.count) return;

    NSData *newSPS = nil, *newPPS = nil;
    NSMutableData *avcc = [NSMutableData dataWithCapacity:packet.length];
    BOOL hasFrame = NO, isKeyframe = NO;
    for (NSData *unit in units) {
        int type = (*(const uint8_t *)unit.bytes) & 0x1f;
        if (type == 7) {
            if (![_sps isEqual:unit]) newSPS = unit;
            continue;
        }
        if (type == 8) {
            if (![_pps isEqual:unit]) newPPS = unit;
            continue;
        }
        hasFrame |= (type == 1 || type == 5);
        isKeyframe |= (type == 5);
        uint32_t length = CFSwapInt32HostToBig((uint32_t)unit.length);
        [avcc appendBytes:&length length:4];
        [avcc appendData:unit];
    }

    BOOL parametersChanged = NO;
    if (newSPS) { _sps = newSPS; parametersChanged = YES; }
    if (newPPS) { _pps = newPPS; parametersChanged = YES; }
    if (parametersChanged) {
        [self invalidateSession];
        _waitingForKeyframe = YES;
    }
    if (!hasFrame) return;

    // A new connection, a format change, or a decoder reset always waits for the
    // next IDR. Parameter sets may arrive in an earlier cached packet.
    if (_waitingForKeyframe && !isKeyframe) return;
    if (!isKeyframe && !_session) return;
    if (![self createSessionIfNeeded]) return;

    if (!CMTIME_IS_VALID(presentationTime) || !CMTIME_IS_NUMERIC(presentationTime) ||
        presentationTime.value < 0) {
        presentationTime = CMTimeMakeWithSeconds(CACurrentMediaTime(), 1000000);
    }
    if (CMTIME_IS_VALID(_lastPTS) && CMTimeCompare(presentationTime, _lastPTS) <= 0) {
        presentationTime = CMTimeAdd(_lastPTS, CMTimeMake(1, 30));
    }

    CMBlockBufferRef block = NULL;
    OSStatus blockStatus = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL,
        avcc.length, kCFAllocatorDefault, NULL, 0, avcc.length, 0, &block);
    if (blockStatus != noErr || !block ||
        CMBlockBufferReplaceDataBytes(avcc.bytes, block, 0, avcc.length) != noErr) {
        if (block) CFRelease(block);
        VCH264LogRateLimited(@"H.264 样本缓冲创建失败");
        return;
    }
    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = presentationTime,
        .decodeTimeStamp = kCMTimeInvalid,
    };
    size_t sampleSize = avcc.length;
    CMSampleBufferRef sample = NULL;
    OSStatus sampleStatus = CMSampleBufferCreateReady(kCFAllocatorDefault, block, _format, 1, 1,
        &timing, 1, &sampleSize, &sample);
    CFRelease(block);
    if (sampleStatus != noErr || !sample) {
        VCH264LogRateLimited(@"H.264 样本缓冲创建失败");
        return;
    }
    if (!isKeyframe) {
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
        if (attachments && CFArrayGetCount(attachments)) {
            CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0),
                                 kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        }
    }
    OSStatus decodeStatus = VTDecompressionSessionDecodeFrame(_session, sample,
        kVTDecodeFrame_EnableAsynchronousDecompression, NULL, NULL);
    CFRelease(sample);
    if (decodeStatus != noErr) {
        VCH264LogRateLimited([NSString stringWithFormat:@"H.264 送解码失败：%d", (int)decodeStatus]);
        [self invalidateSession];
        _waitingForKeyframe = YES;
        return;
    }
    _lastPTS = presentationTime;
    if (isKeyframe) _waitingForKeyframe = NO;
}

@end
