#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Loopback H.264 relay for the mediaserverd virtual-camera tweak. The receiver keeps
// playing audio/video normally; this object only mirrors the compressed H.264 packets.
@interface LMVCamBridge : NSObject
@property(nonatomic, readonly, getter=isRunning) BOOL running;
@property(nonatomic, readonly) NSUInteger clientCount;
@property(atomic, readonly, copy, nullable) NSString *failure;
- (BOOL)start;
- (void)stop;
// Optional seed from the preview player's current SPS/PPS (Annex B). A tweak that
// connects mid-stream then receives the codec parameter sets before the next IDR.
- (void)seedParameterSets:(NSData *)annexB;
- (void)publishH264:(NSData *)annexB sequence:(uint32_t)sequence hostTime:(double)hostTime;
@end

NS_ASSUME_NONNULL_END
