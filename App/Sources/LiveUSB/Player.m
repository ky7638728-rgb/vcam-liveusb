#import "Player.h"
#import "LMOBSReceiver.h"
#import "LMVCamBridge.h"
#import <QuartzCore/QuartzCore.h>
#import <AudioToolbox/AudioToolbox.h>
#import <math.h>
static NSUInteger VILAnnexBStart(const uint8_t *bytes, NSUInteger length, NSUInteger at, NSUInteger *prefix) {
    for (NSUInteger i = at; i + 2 < length; i++) {
        if (bytes[i] || bytes[i+1]) continue;
        if (bytes[i+2] == 1) { *prefix = 3; return i; }
        if (i + 3 < length && bytes[i+2] == 0 && bytes[i+3] == 1) { *prefix = 4; return i; }
    }
    return NSNotFound;
}
static NSArray<NSData *> *VILAnnexBNALs(NSData *data) {
    if (data.length < 5 || data.length > 8 * 1024 * 1024) return nil;
    const uint8_t *bytes = data.bytes; NSUInteger prefix = 0;
    NSUInteger start = VILAnnexBStart(bytes, data.length, 0, &prefix);
    if (start != 0) return nil;
    NSMutableArray<NSData *> *units = [NSMutableArray new];
    while (start != NSNotFound) {
        NSUInteger begin = start + prefix, nextPrefix = 0;
        NSUInteger next = VILAnnexBStart(bytes, data.length, begin, &nextPrefix);
        NSUInteger end = next == NSNotFound ? data.length : next;
        while (end > begin && bytes[end-1] == 0) end--;
        if (end <= begin || (bytes[begin] & 0x80) || !(bytes[begin] & 31) || (bytes[begin] & 31) >= 24 || units.count >= 4096) return nil;
        [units addObject:[data subdataWithRange:NSMakeRange(begin, end-begin)]];
        start = next; prefix = nextPrefix;
    }
    return units;
}


// All input callbacks run on VILUSBReceiver's serial queue. stop drains it
// before tearing down the renderers. No camera or microphone is involved.
static CMSampleBufferRef LMPacket(NSData *data, CMFormatDescriptionRef fmt,
                                  double due, BOOL pcm) CF_RETURNS_RETAINED;
static CMSampleBufferRef LMPacket(NSData *data, CMFormatDescriptionRef fmt,
                                  double due, BOOL pcm) {
    CMBlockBufferRef block=NULL;
    CMSampleBufferRef out=NULL;
    if (!fmt || !data.length || !isfinite(due)) return NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL,NULL,data.length,NULL,NULL,0,data.length,0,&block)) return NULL;
    size_t size=pcm?2:data.length;
    CMSampleTimingInfo ti={pcm?CMTimeMake(1,48000):kCMTimeInvalid,
        CMTimeMakeWithSeconds(due,1000000),kCMTimeInvalid};
    if (!CMBlockBufferReplaceDataBytes(data.bytes,block,0,data.length))
        CMSampleBufferCreateReady(NULL,block,fmt,pcm?data.length/2:1,1,&ti,1,&size,&out);
    CFRelease(block);
    return out;
}
@interface LMPlayer ()
@property(atomic,copy) NSString *failure;
@property(atomic,copy) NSString *dimensions;
@property(atomic) NSUInteger frames, audioBlocks;
@property(atomic) double bufferMS;
- (void)startVirtualBridge;
- (void)stopVirtualBridge;
- (void)publishVirtualFrame:(NSData *)data sequence:(uint32_t)sequence metadata:(NSDictionary *)meta;
- (void)clearVideo;
- (BOOL)video:(NSData *)data metadata:(NSDictionary *)meta;
- (void)audio:(NSData *)pcm due:(double)due;
@end
@implementation LMPlayer {
    AVSampleBufferAudioRenderer *_sound;
    AVSampleBufferRenderSynchronizer *_clock;
    CMVideoFormatDescriptionRef _videoFormat;
    CMAudioFormatDescriptionRef _audioFormat;
    NSData *_sps, *_pps;
    double _lastStat;
    NSUInteger _previous;
    double _fps;
    BOOL _stopped;
    LMVCamBridge *_virtualBridge;
    NSString *_virtualBridgeFailure;
    BOOL _virtualCameraEnabled;
    BOOL _previewActive;
    BOOL _previewNeedsKeyframe;
    BOOL _started;
}
- (instancetype)init {
    if ((self=[super init])) {
        _usb=[[LMOBSReceiver alloc] initWithPort:6193];
        _display=[AVSampleBufferDisplayLayer layer];
        _display.videoGravity=AVLayerVideoGravityResizeAspect;
        _sound=[AVSampleBufferAudioRenderer new];
        _clock=[AVSampleBufferRenderSynchronizer new];
        _clock.delaysRateChangeUntilHasSufficientMediaData=NO;
        [_clock addRenderer:_display]; [_clock addRenderer:_sound];
        _lastStat=CACurrentMediaTime();
        _previewActive=YES;
    }
    return self;
}
- (void)dealloc {
    [_virtualBridge stop];
    [_usb stop];
    if (_videoFormat) CFRelease(_videoFormat);
    if (_audioFormat) CFRelease(_audioFormat);
}
- (BOOL)isVirtualCameraEnabled {
    @synchronized(self) { return _virtualCameraEnabled; }
}
- (BOOL)isPreviewActive {
    @synchronized(self) { return _previewActive; }
}
- (void)setPreviewActive:(BOOL)previewActive {
    @synchronized(self) {
        if (_previewActive == previewActive) return;
        _previewActive = previewActive;
        _previewNeedsKeyframe = YES;
        [_display flushAndRemoveImage];
    }
}
- (void)startVirtualBridge {
    LMVCamBridge *bridge = nil;
    NSData *sps = nil, *pps = nil;
    @synchronized(self) {
        if (_virtualBridge) bridge = _virtualBridge;
        else { bridge = [LMVCamBridge new]; _virtualBridge = bridge; }
        sps = _sps;
        pps = _pps;
    }
    if (sps.length || pps.length) {
        NSMutableData *sets = [NSMutableData new];
        uint8_t startCode[4] = {0, 0, 0, 1};
        if (sps.length) { [sets appendBytes:startCode length:sizeof(startCode)]; [sets appendData:sps]; }
        if (pps.length) { [sets appendBytes:startCode length:sizeof(startCode)]; [sets appendData:pps]; }
        [bridge seedParameterSets:sets];
    }
    if (![bridge start]) {
        @synchronized(self) {
            _virtualBridgeFailure = bridge.failure ?: @"虚拟摄像头桥接启动失败";
        }
    } else {
        @synchronized(self) { _virtualBridgeFailure = nil; }
    }
}
- (void)stopVirtualBridge {
    LMVCamBridge *bridge = nil;
    @synchronized(self) {
        bridge = _virtualBridge;
        _virtualBridgeFailure = nil;
    }
    [bridge stop];
}
- (void)setVirtualCameraEnabled:(BOOL)enabled {
    BOOL changed = NO, started = NO;
    @synchronized(self) {
        changed = _virtualCameraEnabled != enabled;
        _virtualCameraEnabled = enabled;
        started = _started;
    }
    if (!changed) return;
    if (enabled) {
        if (started) [self startVirtualBridge];
    } else {
        [self stopVirtualBridge];
    }
}
- (void)publishVirtualFrame:(NSData *)data sequence:(uint32_t)sequence
                    metadata:(NSDictionary *)meta {
    LMVCamBridge *bridge = nil;
    @synchronized(self) {
        if (!_virtualCameraEnabled) return;
        bridge = _virtualBridge;
    }
    NSNumber *time = meta[@"syncPresentationTime"];
    [bridge publishH264:data sequence:sequence hostTime:[time isKindOfClass:NSNumber.class] ? time.doubleValue : 0];
}
- (void)clearVideo {
    @synchronized(self) {
        [_display flushAndRemoveImage];
        if (_videoFormat) {CFRelease(_videoFormat); _videoFormat=NULL;}
        _sps=nil;_pps=nil;
        _previewNeedsKeyframe=YES;
    }
}
- (BOOL)video:(NSData *)data metadata:(NSDictionary *)meta {
    @synchronized(self) {
        if (self.failure.length || !meta[@"syncPresentationTime"]) return NO;
        if (!_previewActive) {
            // Headless reception: the tweak decodes the raw stream. Do not let a
            // non-rendering AVSampleBufferDisplayLayer throttle or kill the receiver.
            _previewNeedsKeyframe=YES;
            return YES;
        }
        double due=[meta[@"syncPresentationTime"] doubleValue];
        double ahead=due-CACurrentMediaTime();
        if (ahead < -0.15 || ahead > 0.50) {self.failure=@"画面超出同步窗口";return NO;}
        NSArray<NSData *> *units=VILAnnexBNALs(data);
        if (!units.count) return NO;
        NSMutableData *avcc=[NSMutableData dataWithCapacity:data.length];
        BOOL changed=NO, hasFrame=NO,key=NO;
        for (NSData *n in units) {
            int type=(*(const uint8_t *)n.bytes)&31;
            if (type==7) {changed|=![_sps isEqual:n];_sps=n;continue;}
            if (type==8) {changed|=![_pps isEqual:n];_pps=n;continue;}
            hasFrame|=(type==1||type==5);key|=(type==5);
            uint32_t length=CFSwapInt32HostToBig((uint32_t)n.length);
            [avcc appendBytes:&length length:4];[avcc appendData:n];
        }
        if (changed) {
            if (_videoFormat) {CFRelease(_videoFormat);_videoFormat=NULL;}
            _previewNeedsKeyframe=YES;
        }
        if (!hasFrame) return YES;
        if (_previewNeedsKeyframe && !key) return YES;
        if (!_videoFormat) {
            if (!key||!_sps||!_pps) return YES;
            const uint8_t *params[]={_sps.bytes,_pps.bytes};
            size_t sizes[]={_sps.length,_pps.length};
            if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL,2,params,sizes,4,&_videoFormat)) return NO;
            CMVideoDimensions d=CMVideoFormatDescriptionGetDimensions(_videoFormat);
            if (d.width<1||d.height<1||d.width>8192||d.height>8192||(int64_t)d.width*d.height>33554432) return NO;
            self.dimensions=[NSString stringWithFormat:@"%d × %d",d.width,d.height];
        }
        CMSampleBufferRef sample=LMPacket(avcc,_videoFormat,due,NO);
        if (!sample) return NO;
        if (!key) {
            CFArrayRef attachments=CMSampleBufferGetSampleAttachmentsArray(sample,YES);
            if (attachments && CFArrayGetCount(attachments))
                CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments,0),kCMSampleAttachmentKey_NotSync,kCFBooleanTrue);
        }
        [_display enqueueSampleBuffer:sample];CFRelease(sample);
        if (_display.status==AVQueuedSampleBufferRenderingStatusFailed) {
            // A broken preview must not tear down the virtual-camera receiver. The
            // controller will show the preview warning; stopping the session or
            // reopening the app rebuilds the layer.
            if (self.isVirtualCameraEnabled) { _previewNeedsKeyframe=YES; return YES; }
            return NO;
        }
        self.bufferMS=ahead*1000;self.frames+=1;
        _previewNeedsKeyframe=NO;
        return YES;
    }
}
- (void)setTransmitAudio:(BOOL)enabled {
    // Stop new PCM callbacks before flushing the pending samples. The
    // shared clock and video renderer stay attached throughout.
    if(!enabled)_sound.muted=YES;
    [(LMOBSReceiver *)_usb setTransmitAudio:enabled];
    if(!enabled)[_sound flush];
    else _sound.muted=NO;
}
- (void)audio:(NSData *)pcm due:(double)due {
    if (self.failure.length) return;
    double ahead=due-CACurrentMediaTime();
    if (!_sound.readyForMoreMediaData || ahead < -0.15 || ahead>0.50) {
        // While the virtual camera is on, the video/bridge path must survive a
        // foreground app taking the audio route or a background audio interruption.
        if (self.isVirtualCameraEnabled) return;
        self.failure=@"声音缓冲不足或超出同步窗口";return;
    }
    CMSampleBufferRef sample=LMPacket(pcm,_audioFormat,due,YES);
    if (!sample) {
        if (self.isVirtualCameraEnabled) return;
        self.failure=@"PCM 格式错误";return;
    }
    [_sound enqueueSampleBuffer:sample];CFRelease(sample);
    if (_sound.status==AVQueuedSampleBufferRenderingStatusFailed) {
        if (self.isVirtualCameraEnabled) return;
        self.failure=@"音频播放失败";
    }
    else self.audioBlocks+=1;
}
- (BOOL)start {
    if (_stopped) return NO;
    AudioStreamBasicDescription asbd={48000,kAudioFormatLinearPCM,
        kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked,2,1,2,1,16,0};
    if (CMAudioFormatDescriptionCreate(NULL,&asbd,0,NULL,0,NULL,NULL,&_audioFormat)) {
        self.failure=@"无法建立音频格式";return NO;
    }
    __weak LMPlayer *weak=self;
    _usb.onReady=^(VILUSBReceiver *u,NSDictionary *identity) {
        LMPlayer *p=weak;if(!p)return;
        if (!u.supportsAVSync) {p.failure=@"请使用支持音画同步的助手及 H.264 模式";return;}
        CMTime anchor=CMClockGetTime(CMClockGetHostTimeClock());
        [p->_clock setRate:1 time:anchor atHostTime:anchor];
    };
    _usb.onH264=^(VILUSBReceiver *u,NSData *d,uint32_t seq,NSDictionary *meta,void(^done)(BOOL)){
        LMPlayer *p=weak;
        BOOL ok=[p video:d metadata:meta];
        if (!ok && !p.failure.length) p.failure=@"视频格式或解码异常";
        if (ok) [p publishVirtualFrame:d sequence:seq metadata:meta];
        done(ok);
    };
    _usb.onTimedPCM=^(VILUSBReceiver *u,NSData *d,uint32_t seq,double due){
        [weak audio:d due:due];
    };
    _usb.playoutCapacity=^NSUInteger{
        LMPlayer *p=weak;
        if (!p || p.failure.length) return 0;
        // The bridge is a separate consumer. Keeping the video window open lets
        // a backgrounded receiver continue even when the preview layer is paused.
        if (p.isVirtualCameraEnabled) return 6;
        return p.display.readyForMoreMediaData ? 6 : 0;
    };
    _usb.onReconfigure=^(VILUSBReceiver *u,NSDictionary *quality,void(^done)(BOOL)){
        LMPlayer *p=weak;
        if(!p){done(NO);return;}
        // Before the next keyframe, retire both queues from the old epoch.
        // A foreground-only preview toggle does not enter this path.
        p->_clock.rate=0;
        [p->_sound flush];
        [p clearVideo];
        done(YES);
    };
    _usb.onClosed=^(VILUSBReceiver *u,NSString *reason){
        LMPlayer *p=weak;
        if (!p.failure.length) p.failure=[(LMOBSReceiver *)u inputStatus] ?: @"输入已停止";
    };
    NSError *err=nil;
    if (![_usb start:&err]) {self.failure=err.localizedDescription?:@"USB 监听失败";return NO;}
    @synchronized(self) { _started=YES; }
    if (self.isVirtualCameraEnabled) [self startVirtualBridge];
    return YES;
}
- (void)stop {
    if (_stopped) return;
    _stopped=YES;[_usb stop];_clock.rate=0;[_sound flush];[self clearVideo];
    [self stopVirtualBridge];
    @synchronized(self) { _started=NO; }
}
- (NSString *)statistics {
    double now=CACurrentMediaTime();
    NSUInteger n=self.frames;
    if (now-_lastStat>=1) {_fps=(n-_previous)/(now-_lastStat);_previous=n;_lastStat=now;}
    NSString *virtualStatus=@"";
    @synchronized(self) {
        if (_virtualCameraEnabled) {
            if (_virtualBridgeFailure.length) {
                virtualStatus=[NSString stringWithFormat:@"\n系统虚拟摄像头 未启动：%@",_virtualBridgeFailure];
            } else {
                virtualStatus=[NSString stringWithFormat:@"\n系统虚拟摄像头 开 · 注入端 %lu",
                    (unsigned long)(_virtualBridge.clientCount)];
            }
        }
    }
    NSString *input=[(LMOBSReceiver *)_usb routeSummary] ?: @"等待 OBS";
    if (!_usb.authenticated) return [input stringByAppendingString:virtualStatus];
    return [NSString stringWithFormat:@"%@ · %@\n视频入队 %.1f FPS · %lu 帧\nPCM 已入队 %lu 包\n最近一帧入队时距计划播放 %+.0f ms\n端到端延迟未测量%@",
        input,self.dimensions?:@"等待关键帧",_fps,(unsigned long)n,(unsigned long)self.audioBlocks,self.bufferMS,virtualStatus];
}
@end
