#import <AVFoundation/AVFoundation.h>
#import "VILUSBReceiver.h"
@interface LMPlayer : NSObject
@property(nonatomic, readonly) AVSampleBufferDisplayLayer *display;
@property(nonatomic, readonly) VILUSBReceiver *usb;
@property(atomic,readonly,copy) NSString *failure;
// The receiver can keep running without a foreground video layer. The virtual-camera
// bridge receives the same H.264 access units independently of this preview.
@property(nonatomic, assign, getter=isVirtualCameraEnabled) BOOL virtualCameraEnabled;
@property(nonatomic, readonly, getter=isPreviewActive) BOOL previewActive;
- (BOOL)start;
- (void)stop;
- (void)setPreviewActive:(BOOL)previewActive;
- (void)setTransmitAudio:(BOOL)enabled;
- (NSString *)statistics;
@end
