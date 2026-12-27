#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

// Decodes the app's Annex B stream off the tweak's camera path. Only one thread
// (the bridge reader) calls decode/reset; VideoToolbox invokes frameHandler for
// decoded frames. reset waits for pending decodes before tearing the session down.
@interface VCH264Decoder : NSObject
@property(copy, nullable) void (^frameHandler)(CIImage *image, CMTime presentationTime);
- (void)reset;
- (void)decodeAnnexB:(NSData *)packet presentationTime:(CMTime)presentationTime;
@end

NS_ASSUME_NONNULL_END
