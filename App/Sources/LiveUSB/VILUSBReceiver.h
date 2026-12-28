#import <Foundation/Foundation.h>

@class VILUSBReceiver;
typedef void (^VILUSBReady)(VILUSBReceiver *, NSDictionary *);
typedef void (^VILUSBMedia)(VILUSBReceiver *, NSData *, uint32_t);
typedef void (^VILUSBImage)(VILUSBReceiver *, NSData *, uint32_t, NSDictionary *, void (^)(BOOL));
typedef void (^VILUSBReconfigure)(VILUSBReceiver *, NSDictionary *, void (^)(BOOL));
typedef void (^VILUSBHeartbeat)(VILUSBReceiver *);
typedef void (^VILUSBClosed)(VILUSBReceiver *, NSString *);

// In-process loopback listener. Native suspension can interrupt the socket. Port zero is for tests.
@interface VILUSBReceiver : NSObject
@property(atomic, readonly, copy) NSString *pairCode;
@property(atomic, readonly) uint16_t port;
@property(atomic, readonly) BOOL listening;
@property(atomic, readonly) BOOL authenticated;
@property(atomic, readonly) BOOL supportsVideoRecovery;
@property(atomic, readonly) BOOL supportsAVSync;
@property(atomic, readonly) NSUInteger failedPairAttempts;
// Setting this requires an OBS MPEG-TS peer. Legacy test-pattern sends are rejected.
@property(nonatomic, copy) BOOL (^onOBSTransport)(NSData *);
// Set before start to offer obs-audio-control-v1. Called on the USB queue
// only for a paired OBS peer. The caller validates its own session token.
@property(nonatomic, copy) void (^onAudioControl)(NSString *message);
@property(nonatomic, copy) VILUSBReady onReady;
@property(nonatomic, copy) VILUSBImage onPNG;
@property(nonatomic, copy) VILUSBImage onH264;
// Called only after all previous image decoding completes; completion commits the contract.
@property(nonatomic, copy) VILUSBReconfigure onReconfigure;
@property(nonatomic, copy) VILUSBHeartbeat onHeartbeat;
@property(nonatomic, copy) VILUSBMedia onPCM;
@property(nonatomic, copy) void (^onTimedPCM)(VILUSBReceiver *,NSData *,uint32_t,NSTimeInterval);
@property(nonatomic, copy) NSUInteger (^playoutCapacity)(void);
@property(nonatomic, copy) VILUSBClosed onClosed;
+ (BOOL)clearTrustedComputers:(NSError **)error;
- (instancetype)initWithPort:(uint16_t)port;
- (BOOL)start:(NSError **)error;
- (void)stop;
- (void)setPresentationSuspended:(BOOL)suspended revision:(NSUInteger)revision;
// Status contains only bounded, non-private counters, dimensions, and fixed errors.
- (void)sendStatus:(NSDictionary *)status;
// Queue one 1–128 byte ASCII control line for the current peer only.
// No persistence, logging, or replay on reconnect.
- (void)sendAudioControl:(NSString *)message;
@end
