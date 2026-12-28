// Optional future native clock test, no media hardware needed.
#include "../Sources/LiveUSB/LMOBSClock.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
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
