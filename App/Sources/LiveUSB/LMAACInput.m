#import "LMAACInput.h"
#include <errno.h>
#include <math.h>
#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libswresample/swresample.h>

static const int LMPCMRate = 48000;

@implementation LMAACInput {
    AVCodecContext *_decoder;
    AVFrame *_frame;
    SwrContext *_swr;
    AVChannelLayout _layout;
    int _rate, _format;
    double _tick, _nextInputPTS, _nextOutputPTS;
}

- (instancetype)initWithStream:(AVStream *)stream {
    if (!(self = [super init])) return nil;
    if (!stream || !stream->codecpar || stream->codecpar->codec_id != AV_CODEC_ID_AAC ||
        stream->time_base.num <= 0 || stream->time_base.den <= 0) return nil;
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_AAC);
    if (!codec) return nil;
    _decoder = avcodec_alloc_context3(codec);
    _frame = av_frame_alloc();
    if (!_decoder || !_frame ||
        avcodec_parameters_to_context(_decoder, stream->codecpar) < 0) return nil;
    _decoder->pkt_timebase = stream->time_base;
    _decoder->thread_count = 1;
    if (avcodec_open2(_decoder, codec, NULL) < 0) return nil;
    _tick = av_q2d(stream->time_base);
    _nextInputPTS = _nextOutputPTS = NAN;
    return self;
}

- (void)dealloc {
    swr_free(&_swr);
    av_channel_layout_uninit(&_layout);
    av_frame_free(&_frame);
    avcodec_free_context(&_decoder);
}

- (void)reset {
    avcodec_flush_buffers(_decoder);
    av_frame_unref(_frame);
    swr_free(&_swr);
    av_channel_layout_uninit(&_layout);
    _nextInputPTS = _nextOutputPTS = NAN;
}

- (BOOL)prepareResampler {
    AVChannelLayout *layout = &_frame->ch_layout;
    int rate = _frame->sample_rate;
    if (rate < 8000 || rate > 192000 || layout->nb_channels < 1 ||
        layout->nb_channels > 8 || _frame->nb_samples <= 0 ||
        _frame->nb_samples > 16384 || !_frame->extended_data) return NO;
    if (_swr && _rate == rate && _format == _frame->format &&
        av_channel_layout_compare(&_layout, layout) == 0) return YES;
    swr_free(&_swr);
    av_channel_layout_uninit(&_layout);
    if (av_channel_layout_copy(&_layout, layout) < 0) return NO;
    _nextOutputPTS = NAN;
    _rate = rate;
    _format = _frame->format;
    AVChannelLayout mono = AV_CHANNEL_LAYOUT_MONO;
    return swr_alloc_set_opts2(&_swr, &mono, AV_SAMPLE_FMT_S16, LMPCMRate,
                               &_layout, (enum AVSampleFormat)_format, rate, 0, NULL) >= 0 &&
           swr_init(_swr) >= 0;
}

- (BOOL)convertFrameWithFallback:(int64_t)fallback
                            emit:(void (^)(NSData *, double))emit {
    int64_t timestamp = _frame->best_effort_timestamp;
    if (timestamp == AV_NOPTS_VALUE) timestamp = _frame->pts;
    if (timestamp == AV_NOPTS_VALUE) timestamp = _frame->pkt_dts;
    if (timestamp == AV_NOPTS_VALUE) timestamp = fallback;
    double pts = timestamp == AV_NOPTS_VALUE ? _nextInputPTS : timestamp * _tick;
    // Never substitute packet arrival time for an unknown first timestamp.
    if (!isfinite(pts)) return YES;
    if (isfinite(_nextInputPTS) && fabs(pts - _nextInputPTS) > fmax(0.002, 2 * _tick)) {
        // Delayed filter samples belong to the previous timeline.
        swr_free(&_swr);
    }
    if (![self prepareResampler]) return NO;
    _nextInputPTS = pts + (double)_frame->nb_samples / _rate;
    double start = pts - (double)swr_get_delay(_swr, LMPCMRate) / LMPCMRate;
    // Preserve sample continuity across timestamp quantization in MPEG-TS.
    if (isfinite(_nextOutputPTS) && fabs(start - _nextOutputPTS) <= fmax(0.002, 2 * _tick))
        start = _nextOutputPTS;
    int capacity = swr_get_out_samples(_swr, _frame->nb_samples);
    if (capacity <= 0 || capacity > 131072) return NO;
    NSMutableData *pcm = [NSMutableData dataWithLength:(NSUInteger)capacity * sizeof(int16_t)];
    uint8_t *data = pcm.mutableBytes;
    if (!data) return NO;
    int count = swr_convert(_swr, &data, capacity,
                            (const uint8_t **)_frame->extended_data, _frame->nb_samples);
    if (count < 0) return NO;
    if (count) {
        pcm.length = (NSUInteger)count * sizeof(int16_t);
        _nextOutputPTS = start + (double)count / LMPCMRate;
        emit(pcm, start);
    }
    return YES;
}

// Drain all pending frames before retrying the same packet after EAGAIN.
- (BOOL)drainWithFallback:(int64_t)fallback emit:(void (^)(NSData *, double))emit {
    for (;;) {
        int result = avcodec_receive_frame(_decoder, _frame);
        if (result == AVERROR(EAGAIN)) return YES;
        if (result < 0) return NO;
        BOOL ok = [self convertFrameWithFallback:fallback emit:emit];
        av_frame_unref(_frame);
        if (!ok) return NO;
        fallback = AV_NOPTS_VALUE;
    }
}

- (BOOL)decodePacket:(AVPacket *)packet emit:(void (^)(NSData *, double))emit {
    if (!packet || !packet->data || packet->size <= 0 || !emit || (packet->flags & AV_PKT_FLAG_CORRUPT)) {
        [self reset];
        return NO;
    }
    int64_t stamp = packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts;
    if (stamp != AV_NOPTS_VALUE && isfinite(_nextInputPTS) &&
        fabs(stamp * _tick - _nextInputPTS) > 0.25) [self reset];
    int sent = avcodec_send_packet(_decoder, packet);
    if (sent == AVERROR(EAGAIN) && [self drainWithFallback:AV_NOPTS_VALUE emit:emit])
        sent = avcodec_send_packet(_decoder, packet);
    if (sent < 0 || ![self drainWithFallback:stamp emit:emit]) {
        [self reset];
        return NO;
    }
    return YES;
}
@end
