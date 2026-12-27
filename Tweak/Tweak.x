#import "VCLiveSource.h"
#import "VCamImageRenderer.h"
#import "VCamConfig.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/message.h>

// The tweak is injected into mediaserverd. Starting the bridge reader at load time
// means the first camera client already has a decoded frame waiting instead of
// seeing the real camera until the next IDR.
__attribute__((constructor)) static void VCamLiveUSBInitialize(void) {
    @autoreleasepool {
        VCLiveSourceStart();
    }
}

static void VCamReplacePixelBuffer(CVPixelBufferRef target, CIImage *image) {
    if (CVPixelBufferLockBaseAddress(target, 0) != kCVReturnSuccess) return;
    @try {
        if (image) VCamRenderImageToPixelBuffer(image, target);
        else VCamRenderBlackToPixelBuffer(target);
    } @catch (NSException *exception) {
        NSLog(@"[VCamLiveUSB] injection error: %@", exception.name);
    } @finally {
        CVPixelBufferUnlockBaseAddress(target, 0);
    }
}

%hook BWNodeOutput

- (void)emitSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    unsigned int mediaType = ((unsigned int (*)(id, SEL))objc_msgSend)(self, sel_registerName("mediaType"));
    if (mediaType == 'vide') {
        CVPixelBufferRef target = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (target && VCLiveSourceIsConnected()) {
            CIImage *image = nil;
            BOOL fresh = VCLiveSourceCopyLatestImage(&image, VCAM_LIVE_MAX_FRAME_AGE);
            @autoreleasepool {
#if VCAM_LIVE_REAL_CAMERA_WHEN_CONNECTED
                if (fresh) VCamReplacePixelBuffer(target, image);
#else
                VCamReplacePixelBuffer(target, fresh ? image : nil);
#endif
            }
        }
    }
    %orig(sampleBuffer);
}

%end
