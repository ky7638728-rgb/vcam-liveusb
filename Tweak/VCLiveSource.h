#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>

// Starts the one-shot loopback reader thread. Safe to call more than once.
void VCLiveSourceStart(void);

// Copies the newest decoded frame if it is younger than maxAge seconds.
// outImage receives a +1 retained object under ARC.
BOOL VCLiveSourceCopyLatestImage(CIImage * _Nullable * _Nonnull outImage, CFTimeInterval maxAge);

// YES from a successful handshake until the bridge socket closes. While connected,
// the virtual camera owns the camera output even if no frame is currently valid.
BOOL VCLiveSourceIsConnected(void);
