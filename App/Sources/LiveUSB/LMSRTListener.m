#import "LMSRTListener.h"
#import "LMOBSClock.h"
#import <QuartzCore/QuartzCore.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <srt/srt.h>
#include <libavutil/error.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <stdbool.h>

@implementation LMSRTListener {
    SRTSOCKET _socket;
    uint8_t _message[2048];
    int _offset, _remaining;
    double _nextCheck;
    BOOL _remote;
}
- (instancetype)init {
    if((self=[super init])) _socket=SRT_INVALID_SOCK;
    return self;
}
- (void)close {
    if(_socket!=SRT_INVALID_SOCK){srt_close(_socket);_socket=SRT_INVALID_SOCK;}
}
- (void)dealloc { [self close]; }

- (int)listenOn:(NSUInteger)port secret:(NSString *)secret {
    static dispatch_once_t once;
    static int startup;
    dispatch_once(&once, ^{startup=srt_startup();});
    if(startup<0)return AVERROR(EIO);
    SRTSOCKET server=srt_create_socket();
    if(server==SRT_INVALID_SOCK)return AVERROR(EIO);
    struct sockaddr_in addr={0};
    addr.sin_len=sizeof(addr);addr.sin_family=AF_INET;addr.sin_port=htons((uint16_t)port);
    int latency=LMSRTLatencyUS/1000,wait=100,result=AVERROR(EIO);
    bool nonblocking=false,blocking=true;
    double deadline=CACurrentMediaTime()+30;
    if(srt_setsockflag(server,SRTO_LATENCY,&latency,sizeof(latency))<0)goto done;
    if(secret.length && srt_setsockflag(server,SRTO_PASSPHRASE,secret.UTF8String,
          (int)[secret lengthOfBytesUsingEncoding:NSUTF8StringEncoding])<0)goto done;
    if(srt_bind(server,(struct sockaddr *)&addr,sizeof(addr))<0){result=AVERROR(EADDRINUSE);goto done;}
    if(srt_listen(server,1)<0 ||
       srt_setsockflag(server,SRTO_RCVSYN,&nonblocking,sizeof(nonblocking))<0)goto done;
    for(;;){
        if(self.interrupted()){result=AVERROR_EXIT;break;}
        if(CACurrentMediaTime()>=deadline){result=AVERROR(ETIMEDOUT);break;}
        _socket=srt_accept(server,NULL,NULL);
        if(_socket!=SRT_INVALID_SOCK){
            if(srt_setsockflag(_socket,SRTO_RCVSYN,&blocking,sizeof(blocking))<0 ||
               srt_setsockflag(_socket,SRTO_RCVTIMEO,&wait,sizeof(wait))<0 ||
               srt_setsockflag(_socket,SRTO_SNDTIMEO,&wait,sizeof(wait))<0)break;
            result=0;
            break;
        }
        if(srt_getlasterror(NULL)!=SRT_EASYNCRCV)break;
        usleep(30000);
    }
done:
    srt_close(server);
    if(result<0)[self close];
    return result;
}

- (void)exchange:(NSData *)line {
    NSData *command=self.command(line);
    // Loss of a control message must not cut video. The current selection
    // is renewed on each HELLO and retried while the ACK is pending.
    if(command.length && command.length<=128){
        _remote=YES;
        srt_sendmsg(_socket,(const char *)command.bytes,(int)command.length,-1,1);
    }
}
- (int)read:(uint8_t *)buffer size:(int)size {
    if(size<=0)return AVERROR(EINVAL);
    while(!_remaining) @autoreleasepool {
        if(self.interrupted())return AVERROR_EXIT;
        if(_remote && CACurrentMediaTime()>=_nextCheck){
            _nextCheck=CACurrentMediaTime()+.05;
            [self exchange:nil];
        }
        // Always read a whole SRT message, including when AVIO asks for
        // fewer bytes. Never hand the control channel to the TS demuxer.
        int n=srt_recvmsg(_socket,(char *)_message,sizeof(_message));
        if(n<0){
            int err=srt_getlasterror(NULL);
            if(err==SRT_ETIMEOUT || err==SRT_EASYNCRCV)continue;
            return AVERROR(EIO);
        }
        if(!n)return AVERROR_EOF;
        if(n>=5 && n<=128 && !memcmp(_message,"LMA1 ",5)){
            [self exchange:[NSData dataWithBytes:_message length:(NSUInteger)n]];
            continue;
        }
        _remaining=n;
        _offset=0;
    }
    int count=MIN(size,_remaining);
    memcpy(buffer,_message+_offset,count);
    _remaining-=count;_offset+=count;
    return count;
}
@end
