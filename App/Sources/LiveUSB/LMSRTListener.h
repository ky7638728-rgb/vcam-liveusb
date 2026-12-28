#pragma once
#import <Foundation/Foundation.h>

// One reader per listening attempt. Media and the bounded audio-control
// messages travel over the same SRT link, with the same password policy.
@interface LMSRTListener : NSObject
@property(nonatomic, copy) BOOL (^interrupted)(void);
@property(nonatomic, copy) NSData *(^command)(NSData *incoming);
- (int)listenOn:(NSUInteger)port secret:(NSString *)secret;
- (int)read:(uint8_t *)buffer size:(int)size;
- (void)close;
@end
