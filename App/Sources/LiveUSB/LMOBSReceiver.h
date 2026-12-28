#pragma once
#import "VILUSBReceiver.h"

typedef NS_ENUM(NSInteger, LMOBSRoute) { LMOBSUSB, LMOBSLAN };

/// Same receiver callbacks for both transports. Configure before start or switch live.
@interface LMOBSReceiver : VILUSBReceiver
@property(atomic,readonly,copy) NSString *inputStatus;
- (NSString *)routeSummary;
- (void)chooseRoute:(LMOBSRoute)route port:(NSUInteger)port password:(NSString *)password;
@end
