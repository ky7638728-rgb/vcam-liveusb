#pragma once
#import <Foundation/Foundation.h>
#include <libavformat/avformat.h>

NS_ASSUME_NONNULL_BEGIN

/// One AAC stream per instance. All calls run on the serial demux queue.
@interface LMAACInput : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithStream:(AVStream *)stream;
/// Synchronously emits zero or more 48 kHz mono PCM16LE buffers.
/// Time is the first output sample's position on the source timeline, in seconds.
/// The packet remains owned by the caller. NO indicates a rejected packet.
- (BOOL)decodePacket:(AVPacket *)packet
                emit:(void (^)(NSData *pcm, double ptsSeconds))emit;
/// Discards delayed samples and the time anchor on disconnect or seek.
- (void)reset;
@end

NS_ASSUME_NONNULL_END
