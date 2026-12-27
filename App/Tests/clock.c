#include "../Sources/LiveUSB/Clock.h"
#include <assert.h>
#include <stdio.h>
int main(void){
    LMClock clock={0};
    double video=LMDeadline(&clock,100,27);
    double audio=LMDeadline(&clock,100,27.050);
    assert(fabs(video-27.2)<1e-8 && video==audio);
    assert(fabs(LMDeadline(&clock,100.02,27.085)-video-.02)<1e-8);
    assert(isnan(LMDeadline(&clock,NAN,29)));
    assert(isnan(LMDeadline(&clock,-1,29)));
    LMDeadline(&clock,105.1,32.02);
    assert(fabs(clock.offset+73.005)<1e-8);
    assert(isnan(LMDeadline(&clock,109,33)));
    clock=(LMClock){0};
    assert(fabs(LMDeadline(&clock,0,91)-91.2)<1e-8);
    puts("PASS: shared origin, jitter, interval, invalid input, drift cap, deadline, reset");
}
