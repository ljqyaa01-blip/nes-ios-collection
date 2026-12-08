//
//  AudioOut.h
//  红白机合集 - 音频输出（AudioQueue 环形缓冲）
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AudioOut : NSObject

/// 采样率由核心上报（FCEUmm 为 44100 或 48000）
- (BOOL)startWithSampleRate:(double)sampleRate;
- (void)stop;

/// 核心送来的 16bit 交错立体声
- (void)pushSamples:(const int16_t *)samples frames:(size_t)frames;

- (void)setVolume:(float)volume;

/// 播放倍速（0.5~4.0，默认 1.0）：内部按 1/speed 线性插值重采样，切档时清空环形缓冲并做 8ms 双向增益斜坡
- (void)setPlaybackSpeed:(double)speed;

@end

NS_ASSUME_NONNULL_END
