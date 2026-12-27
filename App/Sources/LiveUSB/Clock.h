#pragma once
#include <math.h>
// Per-connection state. Called only on the receiver queue for both tracks.
typedef struct {int anchored;double offset,minimum,measuredAt;} LMClock;
static inline double LMDeadline(LMClock *c,double capture,double now) {
    if (!isfinite(capture)||capture<0||capture>1e9||!isfinite(now)) return NAN;
    double observed=now-capture;
    if (!c->anchored) *c=(LMClock){1,observed,observed,now};
    c->minimum=fmin(c->minimum,observed);
    if (now-c->measuredAt>=5) {
        c->offset+=fmax(-.005,fmin(.005,c->minimum-c->offset));
        c->minimum=observed;c->measuredAt=now;
    }
    double due=capture+c->offset+.200;
    return due<now-.5||due>now+.5?NAN:due;
}
