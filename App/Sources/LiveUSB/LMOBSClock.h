#pragma once
#include <math.h>
#include <stdint.h>
#include <stddef.h>

// Map a common MPEG-TS time base to the monotonic phone clock. Initial
// anchor always comes from a decodable video access unit.
typedef struct {
    int active, lowDelay;
    double offset, minimum, since, lastPTS, lastAt, target;
} LMOBSClock;
enum { LMSRTLatencyUS=120000, LMLANPlayoutMS=120, LMDefaultPlayoutMS=200 };
static inline LMOBSClock LMStartClock(int lan, int reordered){
    return (LMOBSClock){.lowDelay=lan && !reordered};
}
static inline int LMPlayoutMS(const LMOBSClock *clock){
    return clock->lowDelay ? LMLANPlayoutMS : LMDefaultPlayoutMS;
}
static inline int LMAudioInWindow(const LMOBSClock *clock, double due, double now, size_t pcmBytes){
    if(!isfinite(due) || !pcmBytes || due<now-.09 || due>now+.45)return 0;
    // Mono s16 at 48 kHz. Do not play an expired packet over a later picture.
    return !clock->lowDelay || due+(double)(pcmBytes/2)/48000.0>now;
}
static inline int LMRetryMS(unsigned retry){return retry>=4?4000:250*(1<<retry);}
static inline double LMDue(const LMOBSClock *clock,double pts){
    return clock->active && isfinite(pts)?pts+clock->offset+LMPlayoutMS(clock)/1000.0:NAN;
}
static inline int LMVideoJump(const LMOBSClock *clock,double pts,double now){
    if(!clock->active)return 0;
    double ahead=LMDue(clock,pts)-now;
    return now-clock->lastAt>1.0 || pts<clock->lastPTS-0.35 || ahead<-.10 || ahead>.46;
}
static inline double LMVideoTime(LMOBSClock *clock,double pts,double now){
    double observed=now-pts;
    if(!clock->active){
        clock->active=1;
        clock->offset=clock->target=clock->minimum=observed;
        clock->since=clock->lastAt=now;
    }
    clock->minimum=fmin(clock->minimum,observed);
    if(clock->lowDelay){
        // A slow packet must not pull the whole timeline back. Sample the
        // least-delayed arrival each second, then slew both tracks together.
        if(now-clock->since>=1.0){
            clock->target=clock->minimum;
            clock->since=now;clock->minimum=observed;
        }
        double step=fmin(.100,fmax(0.,now-clock->lastAt))*.001;
        clock->offset+=fmax(-step,fmin(step,clock->target-clock->offset));
    }else if(now-clock->since>=5.0){
        clock->offset+=fmax(-.005,fmin(.005,clock->minimum-clock->offset));
        clock->since=now;clock->minimum=observed;
    }
    clock->lastPTS=pts;clock->lastAt=now;
    return LMDue(clock,pts);
}
// The unchanged input contract takes Annex B access units with in-band SPS and PPS.
static inline unsigned LMNALFlags(const uint8_t *b,size_t len){
    if(len<5||b[0]||b[1]||!(b[2]==1||(!b[2]&&b[3]==1)))return 0;
    unsigned flags=0;
    for(size_t i=0;i+3<len;i++){
        if(b[i]||b[i+1]||b[i+2]!=1)continue;
        unsigned type=b[i+3]&31;
        if(type==7)flags|=1;
        if(type==8)flags|=2;
        if(type==5)flags|=4;
        if(type==1)flags|=8;
        i+=2;
    }
    return flags;
}
