#pragma once
#include <math.h>
#include <stdint.h>
#include <stddef.h>

// Map a common MPEG-TS time base to the monotonic phone clock. Initial
// anchor always comes from a decodable video access unit.
typedef struct {int active;double offset,minimum,since,lastPTS,lastAt;} LMOBSClock;
static inline int LMRetryMS(unsigned retry){return retry>=4?4000:250*(1<<retry);}
static inline double LMDue(const LMOBSClock *clock,double pts){
    return clock->active && isfinite(pts)?pts+clock->offset+0.200:NAN;
}
static inline int LMVideoJump(const LMOBSClock *clock,double pts,double now){
    if(!clock->active)return 0;
    double ahead=LMDue(clock,pts)-now;
    return now-clock->lastAt>1.0 || pts<clock->lastPTS-0.35 || ahead<-.10 || ahead>.46;
}
static inline double LMVideoTime(LMOBSClock *clock,double pts,double now){
    double observed=now-pts;
    if(!clock->active)*clock=(LMOBSClock){1,observed,observed,now,pts,now};
    clock->minimum=fmin(clock->minimum,observed);
    if(now-clock->since>=5.0){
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
