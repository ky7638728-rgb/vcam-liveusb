#import "VCamImageRenderer.h"
#import "VCamConfig.h"

#import <CoreGraphics/CoreGraphics.h>

static CIContext *VCamSharedContext(void) {
    static CIContext *context;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ context = [CIContext context]; });
    return context;
}

static CGColorSpaceRef VCamSharedColorSpace(void) {
    static CGColorSpaceRef colorSpace;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!colorSpace) colorSpace = CGColorSpaceCreateDeviceRGB();
    });
    return colorSpace;
}

BOOL VCamRenderImageToPixelBuffer(CIImage *image, CVPixelBufferRef target) {
    if (!image || !target) return NO;
    CGSize source = image.extent.size;
    if (source.width <= 0 || source.height <= 0) return NO;
    CIContext *context = VCamSharedContext();
    if (!context) return NO;

    size_t width = CVPixelBufferGetWidth(target);
    size_t height = CVPixelBufferGetHeight(target);
    if (width < 1 || height < 1) return NO;
    CGRect bounds = CGRectMake(0, 0, width, height);

#if VCAM_LIVE_ASPECT_FILL
    CGFloat scale = MAX((CGFloat)width / source.width, (CGFloat)height / source.height);
#else
    CGFloat scale = MIN((CGFloat)width / source.width, (CGFloat)height / source.height);
#endif
    CIImage *scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect extent = scaled.extent;
    CGFloat offsetX = ((CGFloat)width - extent.size.width) / 2.0 - extent.origin.x;
    CGFloat offsetY = ((CGFloat)height - extent.size.height) / 2.0 - extent.origin.y;
    CIImage *placed = [scaled imageByApplyingTransform:
        CGAffineTransformMakeTranslation(offsetX, offsetY)];

#if VCAM_LIVE_ASPECT_FILL
    CIImage *result = [placed imageByCroppingToRect:bounds];
#else
    CIImage *black = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
        imageByCroppingToRect:bounds];
    // Fill the letterbox first so stale pixels from the real camera never leak into
    // the unused edges of the target buffer.
    CIImage *result = [placed imageByCompositingOverImage:black];
#endif

    [context render:result toCVPixelBuffer:target bounds:bounds colorSpace:VCamSharedColorSpace()];
    return YES;
}

void VCamRenderBlackToPixelBuffer(CVPixelBufferRef target) {
    if (!target) return;
    CIContext *context = VCamSharedContext();
    if (!context) return;
    size_t width = CVPixelBufferGetWidth(target);
    size_t height = CVPixelBufferGetHeight(target);
    if (width < 1 || height < 1) return;
    CGRect bounds = CGRectMake(0, 0, width, height);
    static CIImage *black;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        black = [CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]];
    });
    [context render:black toCVPixelBuffer:target bounds:bounds colorSpace:VCamSharedColorSpace()];
}
