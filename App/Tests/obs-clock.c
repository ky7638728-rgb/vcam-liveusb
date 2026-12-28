// Shared media timeline checks, no media hardware needed.
#include "../Sources/LiveUSB/LMOBSClock.h"
#include <assert.h>
#include <stdio.h>

static void checkLAN(void) {
    LMOBSClock clock=LMStartClock(1,0);
    assert(isnan(LMDue(&clock,42)));
    double first=LMVideoTime(&clock,42,1000);
    assert(fabs(first-1000.120)<1e-7);
    assert(fabs(LMDue(&clock,41.982)-first+.018)<1e-7);
    assert(LMAudioInWindow(&clock,first-.018,1000.055,2048));
    assert(LMAudioInWindow(&clock,first,first+.010,2048));
    assert(!LMAudioInWindow(&clock,first,first+.025,2048));
    assert(!LMAudioInWindow(&clock,NAN,1000,2048));
    // A slow frame should not re-anchor both tracks or wait for a new IDR.
    assert(!LMVideoJump(&clock,42+1./30,1000+1./30+.210));
    double previous=first, initial=clock.offset;
    for(int i=1;i<=360;i++){
        double pts=42+i/30.;
        double now=1000+i/30.-i*.00001+(i%13==0?.014:0);
        double before=clock.offset;
        assert(!LMVideoJump(&clock,pts,now));
        double video=LMVideoTime(&clock,pts,now);
        assert(video>previous && fabs(clock.offset-before)<=.0001001);
        assert(fabs(LMDue(&clock,pts+.037)-video-.037)<1e-7);
        previous=video;
    }
    assert(clock.offset<initial-.002);
    assert(LMVideoJump(&clock,0,1012.1));
    clock=LMStartClock(1,0);
    assert(fabs(LMVideoTime(&clock,0,1013)-1013.120)<1e-7);
    clock=LMStartClock(1,1);
    assert(fabs(LMVideoTime(&clock,6,1020)-1020.200)<1e-7);
    clock=LMStartClock(0,0);
    assert(fabs(LMVideoTime(&clock,0,1030)-1030.200)<1e-7);
}

int main(void) {
    checkLAN();
    LMOBSClock clock={0};
    assert(isnan(LMDue(&clock,42)));
    double v=LMVideoTime(&clock,42,1000);
    assert(fabs(v-1000.2)<1e-7);
    assert(fabs(LMDue(&clock,42.038)-v-.038)<1e-7);
    assert(!LMVideoJump(&clock,42.033,1000.060));
    assert(LMVideoJump(&clock,42.033,1002));
    assert(LMVideoJump(&clock,0,1000.1));
    assert(LMVideoJump(&clock,60,1000.1));
    for (int i=1;i<=300;i++) {
        double pts=42+i/30., now=1000+i/30.-i*.00005;
        assert(!LMVideoJump(&clock,pts,now));
        double before=clock.offset;
        v=LMVideoTime(&clock,pts,now);
        assert(fabs(clock.offset-before)<.005001);
        assert(fabs(LMDue(&clock,pts+.02)-v-.02)<1e-7);
    }
    const uint8_t key[]={0,0,0,1,0x67,3,0,0,1,0x68,2,0,0,1,0x65,8};
    assert(LMNALFlags(key,sizeof key)==7);
    assert(LMNALFlags(key,4)==0);
    assert(LMRetryMS(0)==250 && LMRetryMS(1)==500 && LMRetryMS(20)==4000);
    puts("OBS input clock and Annex B checks passed");
}
