#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>

// Renders a decoded USB frame into the camera's existing CVPixelBuffer. The caller
// owns the pixel-buffer lock, matching the upstream vcam hook.
BOOL VCamRenderImageToPixelBuffer(CIImage *image, CVPixelBufferRef target);

// While the bridge is connected but no fresh frame exists, the virtual camera must
// not fall back to the real camera. Fill the target with black instead.
void VCamRenderBlackToPixelBuffer(CVPixelBufferRef target);
