#include "../Sources/LiveUSB/LMAudioRemote.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#define TOKEN "0123456789abcdef0123456789abcdef"
#define ACCEPT(x,t) LMAudioMessage(&r,x,sizeof(x)-1,t)
int main(void){
    LMAudioRemote r={0};
    char out[80];
    LMAudioSelect(&r,0);
    assert(!LMAudioCommand(&r,2,out));
    assert(!ACCEPT("LMA1 HELLO " TOKEN "!",2));
    assert(ACCEPT("LMA1 HELLO " TOKEN,2)==1);
    assert(LMAudioCommand(&r,2,out)>0 && !strcmp(out,"LMA1 SET " TOKEN " 1 0"));
    assert(!ACCEPT("LMA1 ACK " TOKEN " 1 1",2.1));
    assert(ACCEPT("LMA1 ACK " TOKEN " 1 0",2.2)==2);
    assert(LMAudioConfirmed(&r,2.3));
    assert(!LMAudioCommand(&r,2.8,out));
    assert(ACCEPT("LMA1 HELLO " TOKEN,3)==1);
    assert(LMAudioCommand(&r,3,out)>0);
    LMAudioSelect(&r,1);
    assert(!LMAudioConfirmed(&r,3.1));
    assert(LMAudioCommand(&r,3.1,out)>0 && !strcmp(out,"LMA1 SET " TOKEN " 2 1"));
    assert(!ACCEPT("LMA1 ACK " TOKEN " 1 0",3.2));
    assert(!ACCEPT("LMA1 ACK " TOKEN " 2 1\0",3.3));
    assert(!ACCEPT("LMA1 HELLO 1123456789abcdef0123456789abcdef",3.4));
    assert(!LMAudioCommand(&r,3.5,out));
    assert(LMAudioCommand(&r,3.7,out)>0);
    assert(ACCEPT("LMA1 ACK " TOKEN " 2 1",3.8)==2);
    assert(LMAudioConfirmed(&r,4.1) && !LMAudioConfirmed(&r,8.1));
    LMAudioRemote fresh={0};
    LMAudioSelect(&fresh,0);
    r=fresh;
    assert(!ACCEPT("LMA1 ACK " TOKEN " 1 0",8.2));
    puts("phone control: initial off, renewal, stale/wrong ACK, retry, reconnect OK");
    return 0;
}
