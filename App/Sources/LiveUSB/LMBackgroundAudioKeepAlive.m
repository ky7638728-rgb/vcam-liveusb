#import "LMBackgroundAudioKeepAlive.h"
#import <AVFoundation/AVFoundation.h>

#include <string.h>

static void LMWriteLE16(uint8_t *bytes, uint16_t value) {
    bytes[0] = (uint8_t)value;
    bytes[1] = (uint8_t)(value >> 8);
}

static void LMWriteLE32(uint8_t *bytes, uint32_t value) {
    bytes[0] = (uint8_t)value;
    bytes[1] = (uint8_t)(value >> 8);
    bytes[2] = (uint8_t)(value >> 16);
    bytes[3] = (uint8_t)(value >> 24);
}

// One second of 48 kHz stereo 16-bit PCM. The data bytes stay zero, so this is
// inaudible while still giving AVAudioPlayer a real file to render and loop.
static NSData *LMSilentWAVData(void) {
    const uint32_t sampleRate = 48000;
    const uint16_t channels = 2;
    const uint16_t bitsPerSample = 16;
    const uint32_t dataLength = sampleRate * channels * (bitsPerSample / 8);
    NSMutableData *data = [NSMutableData dataWithLength:44 + dataLength];
    uint8_t *bytes = data.mutableBytes;
    memcpy(bytes, "RIFF", 4);
    LMWriteLE32(bytes + 4, 36 + dataLength);
    memcpy(bytes + 8, "WAVEfmt ", 8);
    LMWriteLE32(bytes + 16, 16);
    LMWriteLE16(bytes + 20, 1);
    LMWriteLE16(bytes + 22, channels);
    LMWriteLE32(bytes + 24, sampleRate);
    LMWriteLE32(bytes + 28, sampleRate * channels * (bitsPerSample / 8));
    LMWriteLE16(bytes + 32, channels * (bitsPerSample / 8));
    LMWriteLE16(bytes + 34, bitsPerSample);
    memcpy(bytes + 36, "data", 4);
    LMWriteLE32(bytes + 40, dataLength);
    return data;
}

@implementation LMBackgroundAudioKeepAlive {
    AVAudioPlayer *_player;
    BOOL _running;
}

- (BOOL)isRunning {
    @synchronized(self) { return _running && _player.isPlaying; }
}

- (BOOL)start:(NSError **)error {
    @synchronized(self) {
        if (_running && _player.isPlaying) return YES;
        [_player stop];
        _player = nil;
        _running = NO;
        NSError *playerError = nil;
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:LMSilentWAVData() error:&playerError];
        if (!player) {
            if (error) *error = playerError ?: [NSError errorWithDomain:@"LMBackgroundAudioKeepAlive"
                code:1 userInfo:@{NSLocalizedDescriptionKey:@"无法创建后台保持音轨"}];
            return NO;
        }
        player.numberOfLoops = -1;
        // The WAV samples are all zero; keep the route at normal volume so the
        // audio system still treats this as an actively playing renderer.
        player.volume = 1.0f;
        [player prepareToPlay];
        if (![player play]) {
            if (error) *error = [NSError errorWithDomain:@"LMBackgroundAudioKeepAlive"
                code:2 userInfo:@{NSLocalizedDescriptionKey:@"后台保持音轨无法播放"}];
            return NO;
        }
        _player = player;
        _running = YES;
        return YES;
    }
}

- (void)stop {
    @synchronized(self) {
        [_player stop];
        _player = nil;
        _running = NO;
    }
}

@end
