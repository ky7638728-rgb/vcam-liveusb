#import "LMOBSReceiver.h"
#import "LMAACInput.h"
#import <QuartzCore/QuartzCore.h>
#include <libavutil/error.h>
#include <libavutil/mem.h>
#include <string.h>
#include <math.h>
#include <errno.h>
#include <unistd.h>
#import "LMOBSClock.h"
#import "LMAudioRemote.h"
#import "LMSRTListener.h"

// Per-attempt FIFO. USB callbacks never block waiting for FFmpeg.
@interface LMTSBuffer : NSObject
@property(atomic,copy) NSString *reason;
- (BOOL)append:(NSData *)data;
- (int)read:(uint8_t *)bytes length:(int)length;
- (void)finish:(NSString *)reason;
@end

@implementation LMTSBuffer {
    NSCondition *_condition;
    NSMutableArray<NSData *> *_pending;
    NSUInteger _offset, _count;
}
- (instancetype)init {
    if ((self=[super init])) {
        _condition=[NSCondition new];
        _pending=[NSMutableArray new];
    }
    return self;
}
- (BOOL)append:(NSData *)data {
    [_condition lock];
    BOOL ok=!self.reason && data.length && _count+data.length<=2*1024*1024 && _pending.count<2048;
    if(ok){[_pending addObject:data];_count+=data.length;[_condition signal];}
    [_condition unlock];
    return ok;
}
- (void)finish:(NSString *)reason {
    [_condition lock];
    if(!self.reason)self.reason=reason;
    [_pending removeAllObjects];_count=_offset=0;
    [_condition broadcast];[_condition unlock];
}
- (int)read:(uint8_t *)bytes length:(int)length {
    [_condition lock];
    while(!self.reason && !_count)[_condition wait];
    int n=0;
    while(!self.reason && _count && n<length){
        NSData *head=_pending.firstObject;
        NSUInteger size=MIN((NSUInteger)(length-n),head.length-_offset);
        memcpy(bytes+n,((const uint8_t *)head.bytes)+_offset,size);
        n+=(int)size;_count-=size;_offset+=size;
        if(_offset==head.length){[_pending removeObjectAtIndex:0];_offset=0;}
    }
    [_condition unlock];
    return n?n:AVERROR_EXIT;
}
@end

static int LMRead(void *opaque,uint8_t *bytes,int size){
    @autoreleasepool { return [(__bridge LMTSBuffer *)opaque read:bytes length:size]; }
}
static int LMReadSRT(void *opaque,uint8_t *bytes,int size){
    @autoreleasepool { return [(__bridge LMSRTListener *)opaque read:bytes size:size]; }
}
@interface LMOBSAttempt : NSObject {
@public
    LMAudioRemote control; // accessed only under the LMOBSReceiver lock
}
@property(nonatomic) LMOBSRoute route;
@property(nonatomic) NSUInteger port;
@property(nonatomic,copy) NSString *secret,*peer;
@property(atomic) BOOL cancelled;
@property(nonatomic,strong) LMTSBuffer *fifo;
@property(nonatomic,strong) VILUSBReceiver *wire;
@property(nonatomic) double deadline;
@property(nonatomic) BOOL connected;
@property(nonatomic,copy) NSString *failedStage;
@property(nonatomic) int errorCode;
@property(nonatomic) BOOL sawMedia;
@property(nonatomic) BOOL fatal;
- (void)cancel;
@end
@implementation LMOBSAttempt
- (instancetype)init {
    if((self=[super init]))_fifo=[LMTSBuffer new];
    return self;
}
- (void)cancel {self.cancelled=YES;[_fifo finish:@"cancelled"];}
@end
static int LMInterrupt(void *opaque) {
    LMOBSAttempt *a=(__bridge LMOBSAttempt *)opaque;
    return a.cancelled || (a.deadline>0 && CACurrentMediaTime()>=a.deadline);
}

@interface LMOBSReceiver ()
@property(atomic,readwrite,copy) NSString *inputStatus;
@property(atomic) BOOL receiving;
@property(atomic) double lastVideo, lastAudio;
- (void)schedule;
- (void)runGeneration:(uint64_t)ticket;
- (void)readAttempt:(LMOBSAttempt *)attempt;
@end

@implementation LMOBSReceiver {
    dispatch_queue_t _demux;
    LMOBSRoute _route;
    NSString *_password;
    NSUInteger _srtPort;
    uint16_t _usbPort;
    BOOL _started;
    uint64_t _ticket;
    LMOBSAttempt *_active;
    uint32_t _videos,_audios,_epoch;
    // Diagnostic counters must not reset the media sequence numbers above.
    NSUInteger _attemptVideos,_attemptAudios,_retries;
    NSString *_phase,*_lastStage;
    int _lastError;
    BOOL _videoLive,_audioLive;
    BOOL _transmitAudio;
    int _playoutMS;
    LMOBSClock _timing;
    BOOL _needIDR;
}
- (instancetype)initWithPort:(uint16_t)port {
    if((self=[super initWithPort:port])){
        _usbPort=port;_srtPort=9000;_transmitAudio=YES;
        // A quick Stop / Start may create a second controller before the
        // previous SRT socket has returned from an interrupted read.
        static dispatch_queue_t queue;
        static dispatch_once_t once;
        dispatch_once(&once,^{queue=dispatch_queue_create("studio.liveusb.obs.demux",DISPATCH_QUEUE_SERIAL);});
        _demux=queue;
    }
    return self;
}
- (BOOL)supportsAVSync {return YES;}
- (BOOL)authenticated {return self.receiving;}
- (BOOL)transmitAudio {
    @synchronized(self){return _transmitAudio;}
}
- (NSData *)exchangeAudio:(NSData *)line attempt:(LMOBSAttempt *)a {
    @synchronized(self){
        if(!a || a!=_active || a.cancelled || !a.connected)return nil;
        double now=CACurrentMediaTime();
        if(line){
            int event=LMAudioMessage(&a->control,(const char *)line.bytes,line.length,now);
            if(!event)return nil;
            if(a.route==LMOBSLAN && !a.sawMedia)a.deadline=now+5;
            if(event==2)return nil;
        }
        char out[80];
        int n=LMAudioCommand(&a->control,now,out);
        return n>0?[NSData dataWithBytes:out length:(NSUInteger)n]:nil;
    }
}
- (void)sendUSBSelection:(LMOBSAttempt *)a message:(NSData *)line {
    NSData *reply=[self exchangeAudio:line attempt:a];
    if(reply.length)[a.wire sendAudioControl:[[NSString alloc] initWithData:reply encoding:NSASCIIStringEncoding]];
}
- (void)setTransmitAudio:(BOOL)enabled {
    LMOBSAttempt *a=nil;
    @synchronized(self){
        if(enabled==_transmitAudio)return;
        _transmitAudio=enabled;
        _audioLive=NO;self.lastAudio=0;
        a=_active;
        if(a)LMAudioSelect(&a->control,enabled);
    }
    if(a.wire)[self sendUSBSelection:a message:nil];
}
- (NSString *)pairCode {
    @synchronized(self){return _active.wire.pairCode?:@"";}
}
// State changes are serialized by the receiver lock. Invoke UI code outside
// that lock and discard events belonging to a stopped or replaced route.
- (void)emitInput:(NSString *)event code:(int)code {
    void (^handler)(NSString *,int)=self.onInputEvent;
    if(!handler)return;
    uint64_t ticket=_ticket;
    dispatch_async(dispatch_get_main_queue(),^{
        @synchronized(self){if(!self->_started || ticket!=self->_ticket)return;}
        handler(event,code);
    });
}
- (void)clearInputState {
    _attemptVideos=_attemptAudios=_retries=0;
    _phase=@"waiting";_lastStage=@"";_lastError=0;
    _videoLive=_audioLive=NO;
    self.lastVideo=self.lastAudio=0;
}
- (void)expireSignals:(double)now {
    if(_videoLive && now-self.lastVideo>2){
        _videoLive=NO;[self emitInput:@"video_lost" code:0];
    }
    if(_audioLive && now-self.lastAudio>2){
        _audioLive=NO;[self emitInput:@"audio_lost" code:0];
    }
}
- (NSDictionary *)inputSnapshot {
    @synchronized(self){
        double now=CACurrentMediaTime();
        [self expireSignals:now];
        BOOL remote=_active && _active.connected && !_active.cancelled && _active->control.token[0];
        BOOL confirmed=remote && LMAudioConfirmed(&_active->control,now);
        return @{@"phase":_phase?:@"waiting",@"video":@(_videoLive),@"audio":@(_audioLive),
                 @"audioEnabled":@(_transmitAudio),@"audioRemote":@(remote),@"audioConfirmed":@(confirmed),
                 @"videos":@(_attemptVideos),@"audios":@(_attemptAudios),@"retries":@(_retries),
                 @"error":@(_lastError),@"stage":_lastStage?:@"",
                 @"playoutMS":@(self.receiving?_playoutMS:0)};
    }
}
- (void)connectedAttempt:(LMOBSAttempt *)a {
    @synchronized(self){
        if(!a || _active!=a || a.cancelled || a.connected)return;
        a.connected=YES;_phase=@"connected";
        self.inputStatus=@"已连接 · 等待节目数据";
        [self emitInput:@"connected" code:0];
    }
}
- (void)chooseRoute:(LMOBSRoute)route port:(NSUInteger)port password:(NSString *)password {
    @synchronized(self){
        if(_route==route && _srtPort==port && [(_password?:@"") isEqual:(password?:@"")])return;
        _route=route;_srtPort=port;_password=[password copy];
        if(_started)[self schedule];
    }
}
- (BOOL)start:(NSError **)error {
    @synchronized(self){
        if(_started)return YES;
        if(_srtPort<1024 || _srtPort>65535 || (_password.length && (_password.length<10||_password.length>79))){
            if(error)*error=[NSError errorWithDomain:NSPOSIXErrorDomain code:EINVAL userInfo:nil];
            return NO;
        }
        _started=YES;
        [self schedule];
        return YES;
    }
}
// Control methods do not wait on the socket. All media callbacks complete
// inside the same short lock before the old generation is invalidated.
- (void)schedule {
    uint64_t token=++_ticket;
    [_active cancel];_active=nil;
    [self clearInputState];
    self.receiving=NO;
    self.inputStatus=_route==LMOBSUSB?@"OBS · 正在连接 USB":@"OBS · 正在启动 SRT";
    dispatch_async(_demux,^{ [self runGeneration:token]; });
}
- (void)stop {
    @synchronized(self){
        ++_ticket;_started=NO;[_active cancel];_active=nil;
        [self clearInputState];
        self.receiving=NO;_password=nil;
    }
}
- (void)runGeneration:(uint64_t)ticket {
    unsigned retry=0;
    for(;;) @autoreleasepool {
        LMOBSAttempt *a=[LMOBSAttempt new];
        @synchronized(self){
            if(!_started || ticket!=_ticket)return;
            _active=a;a.route=_route;a.port=_srtPort;
            LMAudioSelect(&a->control,_transmitAudio);
            if(a.route==LMOBSLAN){a.secret=_password;a.peer=self.callerAddress;}
            self.lastVideo=self.lastAudio=0;
            _attemptVideos=_attemptAudios=0;
            _videoLive=_audioLive=NO;
            _phase=@"waiting";
            [self emitInput:@"waiting" code:0];
            _timing=(LMOBSClock){0};_needIDR=YES;
            self.inputStatus=a.route==LMOBSLAN?[NSString stringWithFormat:@"OBS · SRT %lu 等待连接",(unsigned long)a.port]:@"OBS · 等待 USB";
        }
        [self readAttempt:a];
        [a.wire stop];
        @synchronized(self){
            if(a!=_active || a.cancelled)return;
            self.receiving=NO;
            [self expireSignals:INFINITY];
            if(a.failedStage){
                _lastStage=a.failedStage;_lastError=a.errorCode;
                [self emitInput:_lastStage code:_lastError];
            }
            if(a.connected)[self emitInput:@"disconnected" code:a.errorCode];
            a.connected=NO;
            if(a.fatal){
                _phase=@"error";
                self.inputStatus=a.wire.failedPairAttempts>=5?@"USB 配对失败次数过多，请手动重试":@"OBS 输入异常，请核对格式后重试";
                if(self.onClosed)self.onClosed(self,@"obs-input-error");
                return;
            }
            _phase=@"retry";++_retries;
            [self emitInput:@"retry" code:a.errorCode];
            self.inputStatus=a.route==LMOBSUSB?@"USB 中断，等待重新配对":@"SRT 等待 OBS 重新连接";
        }
        if(a.sawMedia)retry=0;
        int ms=LMRetryMS(retry++);
        for(int left=ms;left>0 && !a.cancelled;left-=25)usleep(25000);
    }
}
- (BOOL)openUSB:(LMOBSAttempt *)a {
    VILUSBReceiver *wire=[[VILUSBReceiver alloc] initWithPort:_usbPort];
    LMTSBuffer *buffer=a.fifo;
    __weak LMOBSReceiver *owner=self;
    __weak LMOBSAttempt *attempt=a;
    wire.onReady=^(VILUSBReceiver *u,NSDictionary *identity){[owner connectedAttempt:attempt];};
    wire.onAudioControl=^(NSString *message){
        [owner sendUSBSelection:attempt message:[message dataUsingEncoding:NSASCIIStringEncoding]];
    };
    wire.onOBSTransport=^BOOL(NSData *piece){return [buffer append:piece];};
    wire.onClosed=^(VILUSBReceiver *u,NSString *reason){[buffer finish:reason];};
    @synchronized(self){
        if(_active!=a)return NO;
        a.wire=wire;
    }
    NSError *error=nil;
    if(![wire start:&error]){
        a.failedStage=@"usb_error";a.errorCode=(int)error.code;
        return NO;
    }
    if(a.cancelled)return NO;
    return YES;
}
- (NSString *)routeSummary {
    @synchronized(self){
        LMOBSAttempt *a=_active;
        if(!a || a.cancelled || a.fatal)return self.inputStatus;
        if(a.route==LMOBSUSB && a.wire.listening && !a.wire.authenticated)
            return [NSString stringWithFormat:@"OBS · USB 配对码  %@",a.wire.pairCode];
        NSString *label=a.route==LMOBSUSB?@"OBS · USB":@"OBS · SRT";
        double now=CACurrentMediaTime();
        if(self.receiving){
            if(now-self.lastVideo>2)return [label stringByAppendingString:@" · 等待画面"];
            if(!_transmitAudio)return [label stringByAppendingString:
                LMAudioConfirmed(&a->control,now)?@" · 仅画面":@" · 手机已静音"];
            return [label stringByAppendingString:now-self.lastAudio>2?@" · 等待声音":@" · 音画接收中"];
        }
        if(a.wire.authenticated)return @"USB 已配对 · 等待 OBS 关键帧";
        return self.inputStatus;
    }
}
- (void)audio:(NSData *)pcm pts:(double)pts attempt:(LMOBSAttempt *)a {
    if(_needIDR || !pcm.length)return;
    double due=LMDue(&_timing,pts),now=CACurrentMediaTime();
    if(!LMAudioInWindow(&_timing,due,now,pcm.length))return;
    @synchronized(self){
        if(_active!=a || a.cancelled || !self.receiving || a.fifo.reason || !_transmitAudio)return;
        if(self.onTimedPCM)self.onTimedPCM(self,pcm,++_audios,due);
        self.lastAudio=now;_audioLive=YES;
        if(++_attemptAudios==1)[self emitInput:@"audio" code:0];
    }
}
- (void)video:(AVPacket *)p stream:(AVStream *)stream audio:(LMAACInput *)audio attempt:(LMOBSAttempt *)a {
    if(p->pts==AV_NOPTS_VALUE || p->size<=0 || p->size>8*1024*1024)return;
    double pts=p->pts*av_q2d(stream->time_base),now=CACurrentMediaTime();
    if(!isfinite(pts))return;
    if(LMVideoJump(&_timing,pts,now)){
        _needIDR=YES;_timing=(LMOBSClock){0};[audio reset];
        @synchronized(self){
            if(_active!=a)return;
            self.receiving=NO;self.lastAudio=0;_phase=@"stream";
            self.inputStatus=@"OBS 时间变化 · 等待关键帧";
        }
    }
    unsigned flags=LMNALFlags(p->data,(size_t)p->size);
    BOOL start=_needIDR;
    if(!(flags&12) || (start && (flags&7)!=7))return;
    NSData *bytes=[NSData dataWithBytes:p->data length:(NSUInteger)p->size];
    // Select once per decodable epoch. Retain the original margin for USB
    // and for streams whose first picture needs decode-order reordering.
    if(start)_timing=LMStartClock(a.route==LMOBSLAN,p->dts!=AV_NOPTS_VALUE && p->dts!=p->pts);
    double due=LMVideoTime(&_timing,pts,now);
    @synchronized(self){
        if(_active!=a || a.cancelled || a.fifo.reason)return;
        if(start){
            _playoutMS=LMPlayoutMS(&_timing);
            ++_epoch;
            if(self.onReconfigure)self.onReconfigure(self,@{@"encoding":@"h264"},^(BOOL ok){});
            if(self.onReady)self.onReady(self,@{@"sourceEpoch":@(_epoch)});
            _needIDR=NO;
        }
        if(!self.onH264)return;
        NSDictionary *meta=@{@"syncPresentationTime":@(due),@"mediaTime":@(pts),
                              @"playing":@YES,@"sourceEpoch":@(_epoch),@"presentedFrames":@(++_videos)};
        self.onH264(self,bytes,_videos,meta,^(BOOL ok){});
        self.lastVideo=now;self.receiving=YES;a.sawMedia=YES;
        _videoLive=YES;_phase=@"receiving";
        if(++_attemptVideos==1)[self emitInput:@"video" code:0];
    }
}
- (void)readAttempt:(LMOBSAttempt *)a {
    BOOL usb=a.route==LMOBSUSB;
    if(a.cancelled || (usb && ![self openUSB:a]))return;
    LMSRTListener *listener=!usb && !a.peer.length?[LMSRTListener new]:nil;
    __weak LMOBSReceiver *owner=self;
    __weak LMOBSAttempt *attempt=a;
    AVIOContext *io=NULL;
    AVFormatContext *f=avformat_alloc_context();
    AVPacket *p=av_packet_alloc();
    AVDictionary *opts=NULL;
    LMAACInput *audio=nil;
    int vi=-1,ai=-1;
    uint32_t audioRevision=0;
    NSString *stage=usb?@"usb_error":@"open_error";
    int result=AVERROR(ENOMEM);
    if(!f||!p){a.fatal=YES;goto cleanup;}
    f->interrupt_callback=(AVIOInterruptCB){LMInterrupt,(__bridge void *)a};
    // The LAN input is already known to be MPEG-TS. Bound header read-ahead
    // so the initial clock anchor is not set from a long backlogged burst.
    f->probesize=usb?1024*1024:64*1024;f->max_analyze_duration=1000000;f->max_streams=16;
    if(listener){
        listener.interrupted=^BOOL{
            LMOBSAttempt *current=attempt;
            return !current || LMInterrupt((__bridge void *)current);
        };
        listener.command=^NSData *(NSData *packet){
            return [owner exchangeAudio:packet attempt:attempt];
        };
        result=[listener listenOn:a.port secret:a.secret];
        if(result<0 || a.cancelled)goto cleanup;
        [self connectedAttempt:a];
        a.deadline=CACurrentMediaTime()+5;
    }
    if(usb || listener){
        result=AVERROR(ENOMEM);
        uint8_t *buf=av_malloc(32768);
        if(!buf){a.fatal=YES;goto cleanup;}
        void *opaque=usb?(__bridge void *)a.fifo:(__bridge void *)listener;
        io=avio_alloc_context(buf,32768,0,opaque,usb?LMRead:LMReadSRT,NULL,NULL);
        if(!io){av_free(buf);a.fatal=YES;goto cleanup;}
    }else{
        av_dict_set(&opts,"protocol_whitelist","srt",0);
        av_dict_set(&opts,"rw_timeout","3500000",0);
        if(a.secret.length)av_dict_set(&opts,"passphrase",a.secret.UTF8String,0);
        NSString *url=[NSString stringWithFormat:@"srt://%@:%lu?mode=caller&transtype=live&latency=%d&connect_timeout=3500",a.peer,(unsigned long)a.port,LMSRTLatencyUS];
        // This returns only after the SRT handshake. MPEG-TS probing can
        // still block if the sender connects without sending program data.
        result=avio_open2(&io,url.UTF8String,AVIO_FLAG_READ,&f->interrupt_callback,&opts);
        if(result<0 || a.cancelled)goto cleanup;
        [self connectedAttempt:a];
        a.deadline=CACurrentMediaTime()+5;
    }
    stage=@"demux_error";
    f->pb=io;f->flags|=AVFMT_FLAG_CUSTOM_IO;
    result=avformat_open_input(&f,NULL,av_find_input_format("mpegts"),NULL);
    if(result<0 || a.cancelled)goto cleanup;
    @synchronized(self){
        if(_active==a){
            _phase=@"stream";
            self.inputStatus=@"OBS 已连接 · 等待 H.264 关键帧";
            [self emitInput:@"stream" code:0];
        }
    }
    stage=@"read_error";
    while(!a.cancelled && !a.fifo.reason && (result=av_read_frame(f,p))>=0) @autoreleasepool {
        if(!usb)a.deadline=CACurrentMediaTime()+5;
        if(p->size>8*1024*1024 || p->stream_index<0 || p->stream_index>=(int)f->nb_streams){
            result=AVERROR_INVALIDDATA;break;
        }
        AVStream *s=f->streams[p->stream_index];
        enum AVCodecID codec=s->codecpar->codec_id;
        if(vi<0&&codec==AV_CODEC_ID_H264)vi=p->stream_index;
        if(ai<0&&codec==AV_CODEC_ID_AAC){
            ai=p->stream_index;
            audio=[[LMAACInput alloc] initWithStream:s];
            if(!audio){result=AVERROR_INVALIDDATA;a.fatal=YES;break;}
        }
        if(p->flags&AV_PKT_FLAG_CORRUPT){
            if(p->stream_index==vi){
                _needIDR=YES;_timing=(LMOBSClock){0};
                @synchronized(self){
                    if(_active==a){self.receiving=NO;self.lastAudio=0;_phase=@"stream";self.inputStatus=@"OBS 画面中断 · 等待关键帧";}
                }
            }
            [audio reset];
        }else if(p->stream_index==vi&&codec==AV_CODEC_ID_H264){
            [self video:p stream:s audio:audio attempt:a];
        }else if(p->stream_index==ai&&codec==AV_CODEC_ID_AAC&&!_needIDR){
            uint32_t revision;
            BOOL enabled;
            @synchronized(self){revision=a->control.revision;enabled=_transmitAudio;}
            if(audioRevision!=revision){
                if(audioRevision)[audio reset];
                audioRevision=revision;
            }
            if(enabled)[audio decodePacket:p emit:^(NSData *pcm,double pts){
                @synchronized(self){
                    if(a->control.revision==revision)[self audio:pcm pts:pts attempt:a];
                }
            }];
        }
        av_packet_unref(p);
    }
cleanup:
    if(!a.cancelled){
        if(usb && a.fifo.reason){
            a.failedStage=@"usb_error";
            a.errorCode=result<0?result:0;
        }else if(result<0){
            a.failedStage=stage;a.errorCode=result;
        }
    }
    av_dict_free(&opts);
    av_packet_free(&p);
    if(f)avformat_close_input(&f);
    if(io){
        if(usb || listener){av_freep(&io->buffer);avio_context_free(&io);}
        else avio_closep(&io);
    }
    [listener close];
    if(a.wire.failedPairAttempts>=5 || [a.fifo.reason isEqual:@"protocol-invalid"])a.fatal=YES;
}
@end
