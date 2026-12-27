#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Keeps the receiver alive while another app owns the foreground. The package must
// declare UIBackgroundModes = audio; the samples are digital silence.
@interface LMBackgroundAudioKeepAlive : NSObject
@property(nonatomic, readonly, getter=isRunning) BOOL running;
- (BOOL)start:(NSError **)error;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
