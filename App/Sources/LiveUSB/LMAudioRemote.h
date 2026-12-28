#pragma once
#include <stdint.h>
#include <stdio.h>
#include <string.h>

// Owned by exactly one USB or SRT attempt. Never copied to diagnostics.
typedef struct {
    char token[33];
    uint32_t revision;
    int enabled,confirmed;
    double lastACK,lastSend;
} LMAudioRemote;

static inline void LMAudioSelect(LMAudioRemote *r,int enabled) {
    if(r->revision && r->enabled==!!enabled)return;
    r->enabled=!!enabled;
    r->revision++;
    r->confirmed=0;
    r->lastSend=-1;
}

static inline int LMAudioConfirmed(const LMAudioRemote *r,double now) {
    return r->confirmed && now>=r->lastACK && now-r->lastACK<4.0;
}

static inline int LMAudioCommand(LMAudioRemote *r,double now,char out[80]) {
    if(!r->token[0] || !r->revision)return 0;
    if(r->lastSend>=0 && (now-r->lastSend<0.5 || LMAudioConfirmed(r,now)))return 0;
    r->lastSend=now;
    return snprintf(out,80,"LMA1 SET %s %u %d",r->token,(unsigned)r->revision,r->enabled);
}

// Return 1 on HELLO (send/renew the current selection), 2 on the exact
// acknowledgement. A different link or stale toggle never updates the UI.
static inline int LMAudioMessage(LMAudioRemote *r,const char *bytes,size_t n,double now) {
    if(n==43 && !memcmp(bytes,"LMA1 HELLO ",11)){
        const char *s=bytes+11;
        for(int i=0;i<32;i++)if(!((s[i]>='a' && s[i]<='f')||(s[i]>='0' && s[i]<='9')))return 0;
        if(r->token[0] && memcmp(r->token,s,32))return 0;
        memcpy(r->token,s,32);
        r->token[32]=0;
        r->lastSend=-1;
        return 1;
    }
    if(n<45 || n>=80 || !r->token[0] || r->lastSend<0)return 0;
    char expected[80];
    int count=snprintf(expected,sizeof(expected),"LMA1 ACK %s %u %d",r->token,
                       (unsigned)r->revision,r->enabled);
    if(count<=0 || n!=(size_t)count || memcmp(bytes,expected,n))return 0;
    r->lastACK=now;
    r->confirmed=1;
    return 2;
}
