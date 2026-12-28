#pragma once
#import "VILUSBReceiver.h"

typedef NS_ENUM(NSInteger, LMOBSRoute) { LMOBSUSB, LMOBSLAN };

/// Same receiver callbacks for both transports. Configure before start or switch live.
@interface LMOBSReceiver : VILUSBReceiver
@property(atomic,readonly,copy) NSString *inputStatus;
// Optional numeric address of the paired LAN workstation. Configure before start.
@property(atomic,copy) NSString *callerAddress;
/// Desired computer-side gate. The snapshot reports confirmation separately.
@property(atomic) BOOL transmitAudio;
/// Fixed event names and numeric codes only. Delivered on the main queue.
@property(atomic,copy) void (^onInputEvent)(NSString *event, int code);
/// Local to the selected route. Signal counts restart on each connection attempt.
- (NSDictionary *)inputSnapshot;
- (NSString *)routeSummary;
- (void)chooseRoute:(LMOBSRoute)route port:(NSUInteger)port password:(NSString *)password;
@end
