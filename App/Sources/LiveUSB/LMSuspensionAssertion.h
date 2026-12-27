#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Optional jailbreak-only background execution aid. It asks RunningBoard for an
// unbounded FinishTask assertion on this process. The app still falls back to the
// audio keep-alive when the entitlement or the private interface is unavailable.
@interface LMSuspensionAssertion : NSObject
@property(nonatomic, readonly, getter=isRunning) BOOL running;
- (BOOL)start:(NSError **)error;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
