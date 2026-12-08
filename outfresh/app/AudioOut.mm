//
//  AudioOut.mm
//  红白机合集 - 音频输出（AudioQueue + 环形缓冲）
//

#import "AudioOut.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <pthread.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>

static const int kBufferCount = 3;
static const int kFramesPerBuffer = 2048;

/// 增益斜坡时长（秒）：切档时先 8ms 降到静音再 8ms 升回，避免爆音
static const double kGainRampSeconds = 0.008;
/// 3 倍速及以上启用的 4 抽头抗混叠预滤波系数（截止约 11 kHz）
static const float kPrefilterTaps[4] = {0.17f, 0.33f, 0.33f, 0.17f};

@interface AudioOut () {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[kBufferCount];
    int16_t *_ring;
    size_t _ringFrames;
    size_t _readFrame;
    size_t _writeFrame;
    pthread_mutex_t _lock;
    double _sampleRate;
    BOOL _running;
    float _volume;

    // ---- 变速重采样（pushSamples 内完成）----
    /// 播放倍速，0.5~4.0
    double _speed;
    /// 重采样相位（相对当前输入数据块起点的输入样本下标，跨块保留，不清零）
    double _rsPos;
    /// 上一输入块最后一个样本（跨块线性插值的左端点）
    double _tailL;
    double _tailR;
    /// 预滤波历史（4 抽头 FIR，L/R 各一路）
    float _fL[4];
    float _fR[4];
    /// 是否启用抗混叠预滤波（>= 3 倍速）
    BOOL _prefilter;
    /// 预滤波临时缓冲（复用，避免每 tick 分配）
    int16_t *_scratch;
    size_t _scratchFrames;

    // ---- 增益斜坡 ----
    float _gain;
    float _gainTarget;
    float _gainStep;
    /// 增益降到静音后需要清空环形缓冲（切档软静音阶段）
    BOOL _flushWhenSilent;
}
- (void)fillBuffer:(AudioQueueBufferRef)buffer;
- (void)ensureScratchFrames:(size_t)frames;
@end

static void AQOutputCallback(void *inUserData,
                             AudioQueueRef inAQ,
                             AudioQueueBufferRef inBuffer) {
    AudioOut *out = (__bridge AudioOut *)inUserData;
    if (out) [out fillBuffer:inBuffer];
    AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
}

@implementation AudioOut

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = NULL;
        _ring = NULL;
        _ringFrames = 0;
        _readFrame = 0;
        _writeFrame = 0;
        _sampleRate = 44100.0;
        _running = NO;
        _volume = 1.0f;
        _speed = 1.0;
        _rsPos = 0.0;
        _tailL = 0.0;
        _tailR = 0.0;
        for (int i = 0; i < 4; i++) { _fL[i] = 0.0f; _fR[i] = 0.0f; }
        _prefilter = NO;
        _scratch = NULL;
        _scratchFrames = 0;
        _gain = 1.0f;
        _gainTarget = 1.0f;
        _gainStep = 1.0f;
        _flushWhenSilent = NO;
        for (int i = 0; i < kBufferCount; i++) _buffers[i] = NULL;
        pthread_mutex_init(&_lock, NULL);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    if (_scratch) { free(_scratch); _scratch = NULL; }
    _scratchFrames = 0;
    pthread_mutex_destroy(&_lock);
}

#pragma mark - 生命周期

- (BOOL)startWithSampleRate:(double)sampleRate {
    if (_running) return YES;

    double sr = sampleRate;
    if (sr < 8000.0 || sr > 192000.0) sr = 44100.0;
    _sampleRate = sr;

    pthread_mutex_lock(&_lock);
    // 增益斜坡步长：8ms 走完全量程
    _gainStep = (float)(1.0 / (kGainRampSeconds * sr));
    if (_gainStep <= 0.0f) _gainStep = 1.0f;
    // 首次启动不做淡入（P5），直接满增益
    _gain = 1.0f;
    _gainTarget = 1.0f;
    _flushWhenSilent = NO;
    _rsPos = 0.0;
    _tailL = 0.0;
    _tailR = 0.0;
    for (int i = 0; i < 4; i++) { _fL[i] = 0.0f; _fR[i] = 0.0f; }
    if (_ring) { free(_ring); _ring = NULL; }
    _ringFrames = (size_t)(sr * 1.2) + 4096;
    _ring = (int16_t *)calloc(_ringFrames * 2, sizeof(int16_t));
    _readFrame = 0;
    _writeFrame = 0;
    if (!_ring) {
        _ringFrames = 0;
        pthread_mutex_unlock(&_lock);
        return NO;
    }
    pthread_mutex_unlock(&_lock);

    NSError *err = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&err];
    [session setPreferredSampleRate:sr error:&err];
    [session setPreferredIOBufferDuration:(double)kFramesPerBuffer / sr error:&err];
    [session setActive:YES error:&err];

    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate = sr;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBytesPerPacket = 4;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 4;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 16;

    OSStatus st = AudioQueueNewOutput(&fmt, AQOutputCallback,
                                      (__bridge void *)self,
                                      NULL, NULL, 0, &_queue);
    if (st != noErr || _queue == NULL) {
        NSLog(@"[AudioOut] AudioQueueNewOutput 失败: %d", (int)st);
        _queue = NULL;
        return NO;
    }

    UInt32 bufferBytes = (UInt32)(kFramesPerBuffer * 4);
    for (int i = 0; i < kBufferCount; i++) {
        st = AudioQueueAllocateBuffer(_queue, bufferBytes, &_buffers[i]);
        if (st != noErr || _buffers[i] == NULL) {
            NSLog(@"[AudioOut] AudioQueueAllocateBuffer 失败: %d", (int)st);
            AudioQueueDispose(_queue, true);
            _queue = NULL;
            return NO;
        }
        memset(_buffers[i]->mAudioData, 0, bufferBytes);
        _buffers[i]->mAudioDataByteSize = bufferBytes;
        AudioQueueEnqueueBuffer(_queue, _buffers[i], 0, NULL);
    }

    _running = YES;

    st = AudioQueueStart(_queue, NULL);
    if (st != noErr) {
        NSLog(@"[AudioOut] AudioQueueStart 失败: %d", (int)st);
        [self stop];
        return NO;
    }

    NSLog(@"[AudioOut] 已启动 %.0f Hz / %d 帧缓冲", _sampleRate, kFramesPerBuffer);
    return YES;
}

- (void)stop {
    _running = NO;

    if (_queue) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
        for (int i = 0; i < kBufferCount; i++) _buffers[i] = NULL;
    }

    pthread_mutex_lock(&_lock);
    if (_ring) { free(_ring); _ring = NULL; }
    _ringFrames = 0;
    _readFrame = 0;
    _writeFrame = 0;
    pthread_mutex_unlock(&_lock);
}

#pragma mark - 数据

/// 线性插值取样（a/b 为相邻输入样本，f 为小数位置）
static inline int16_t RS_Lerp(int a, int b, double f) {
    double v = (double)a + ((double)b - (double)a) * f;
    if (v > 32767.0) v = 32767.0;
    if (v < -32768.0) v = -32768.0;
    return (int16_t)lrint(v);
}

/// 4 抽头 FIR 预滤波（按下标读取历史，抗混叠用）
static inline float RS_Fir4(float *hist, float x) {
    hist[3] = hist[2];
    hist[2] = hist[1];
    hist[1] = hist[0];
    hist[0] = x;
    return kPrefilterTaps[0] * hist[0] + kPrefilterTaps[1] * hist[1]
         + kPrefilterTaps[2] * hist[2] + kPrefilterTaps[3] * hist[3];
}

/// 确保预滤波临时缓冲容量（调用前需持锁）
- (void)ensureScratchFrames:(size_t)frames {
    if (_scratchFrames >= frames && _scratch) return;
    size_t cap = frames + 64;
    int16_t *p = (int16_t *)realloc(_scratch, cap * 2 * sizeof(int16_t));
    if (!p) return;
    _scratch = p;
    _scratchFrames = cap;
}

- (void)pushSamples:(const int16_t *)samples frames:(size_t)frames {
    if (!samples || frames == 0 || !_running) return;

    pthread_mutex_lock(&_lock);
    if (!_ring || _ringFrames == 0) {
        pthread_mutex_unlock(&_lock);
        return;
    }

    double speed = _speed;
    if (speed < 0.5) speed = 0.5;
    if (speed > 4.0) speed = 4.0;

    BOOL straight = (fabs(speed - 1.0) < 0.0005) && !_prefilter;

    // 重采样后输出帧数约为 frames / speed，按最坏情况预留环形空间
    size_t est = (size_t)((double)frames / speed) + 4;

    size_t avail = _writeFrame - _readFrame;
    if (avail > _ringFrames) avail = _ringFrames;
    if (avail + est > _ringFrames) {
        size_t drop = avail + est - _ringFrames;
        if (drop > avail) drop = avail;
        _readFrame += drop;
    }

    if (straight) {
        // 1 倍速直通：与 1.0.3 完全一致的点对点拷贝（不插值、不滤波、不改增益）
        size_t idx = _writeFrame % _ringFrames;
        for (size_t i = 0; i < frames; i++) {
            _ring[idx * 2]     = samples[i * 2];
            _ring[idx * 2 + 1] = samples[i * 2 + 1];
            idx += 1;
            if (idx >= _ringFrames) idx = 0;
        }
        _writeFrame += frames;
        _rsPos = 0.0;
        _tailL = (double)samples[(frames - 1) * 2];
        _tailR = (double)samples[(frames - 1) * 2 + 1];
        pthread_mutex_unlock(&_lock);
        return;
    }

    // 3 倍速以上先做抗混叠预滤波，避免抽取时的金属混叠噪声
    const int16_t *src = samples;
    if (_prefilter) {
        [self ensureScratchFrames:frames];
        if (_scratch && _scratchFrames >= frames) {
            for (size_t i = 0; i < frames; i++) {
                float l = RS_Fir4(_fL, (float)samples[i * 2]);
                float r = RS_Fir4(_fR, (float)samples[i * 2 + 1]);
                _scratch[i * 2]     = (int16_t)lrintf(l);
                _scratch[i * 2 + 1] = (int16_t)lrintf(r);
            }
            src = _scratch;
        }
    }

    // 线性插值重采样：每输出一帧相位前进 speed 个输入样本（输出帧数 = 输入 / speed）
    double p = _rsPos;
    for (;;) {
        long j = (long)floor(p);
        long j1 = j + 1;
        if (j1 > (long)frames - 1) break;

        double f = p - (double)j;
        int aL, aR;
        if (j < 0) {
            aL = (int)_tailL;
            aR = (int)_tailR;
        } else {
            aL = src[j * 2];
            aR = src[j * 2 + 1];
        }
        int bL = src[j1 * 2];
        int bR = src[j1 * 2 + 1];

        // 溢出保护（P3）：环形缓冲满时丢弃最旧一帧
        avail = _writeFrame - _readFrame;
        if (avail > _ringFrames) avail = _ringFrames;
        if (avail >= _ringFrames) _readFrame += 1;

        size_t idx = _writeFrame % _ringFrames;
        _ring[idx * 2]     = RS_Lerp(aL, bL, f);
        _ring[idx * 2 + 1] = RS_Lerp(aR, bR, f);
        _writeFrame += 1;

        p += speed;
    }
    _rsPos = p - (double)frames;
    _tailL = (double)src[(frames - 1) * 2];
    _tailR = (double)src[(frames - 1) * 2 + 1];

    pthread_mutex_unlock(&_lock);
}

- (void)fillBuffer:(AudioQueueBufferRef)buffer {
    if (!buffer) return;

    UInt32 capBytes = buffer->mAudioDataBytesCapacity;
    size_t capFrames = (size_t)capBytes / 4;
    int16_t *dst = (int16_t *)buffer->mAudioData;

    memset(dst, 0, capFrames * 4);
    buffer->mAudioDataByteSize = (UInt32)(capFrames * 4);

    pthread_mutex_lock(&_lock);
    if (!_ring || _ringFrames == 0) {
        pthread_mutex_unlock(&_lock);
        return;
    }

    float vol = _volume;
    float gain = _gain;
    float gTarget = _gainTarget;
    float gStep = (_gainStep > 0.0f) ? _gainStep : 1.0f;

    // 增益已稳定（无切档斜坡）且音量满格时走整块拷贝：
    // 输出与 1.0.3 位级一致，同时避免实时音频线程上的逐帧浮点运算
    BOOL plain = (!_flushWhenSilent
                  && fabsf(gain - gTarget) < 1e-6f
                  && fabsf(vol - 1.0f) < 1e-6f);
    if (plain) {
        size_t avail = _writeFrame - _readFrame;
        if (avail > _ringFrames) avail = _ringFrames;
        size_t n = (avail < capFrames) ? avail : capFrames;
        if (n > 0) {
            size_t start = _readFrame % _ringFrames;
            size_t first = _ringFrames - start;
            if (first > n) first = n;
            memcpy(dst, _ring + start * 2, first * 2 * sizeof(int16_t));
            if (n > first) {
                memcpy(dst + first * 2, _ring, (n - first) * 2 * sizeof(int16_t));
            }
            _readFrame += n;
        }
        _gain = gain;
        if (_readFrame == _writeFrame) {
            _readFrame = 0;
            _writeFrame = 0;
        }
        pthread_mutex_unlock(&_lock);
        return;
    }

    for (size_t i = 0; i < capFrames; i++) {
        // 增益斜坡推进（P1/P4：切档与暂停恢复都靠它消除台阶）
        if (gain < gTarget) {
            gain += gStep;
            if (gain > gTarget) gain = gTarget;
        } else if (gain > gTarget) {
            gain -= gStep;
            if (gain < gTarget) gain = gTarget;
        }

        // 已软静音且等待切档：清空环形缓冲、复位相位与滤波历史，随后斜坡升回
        if (_flushWhenSilent && gain <= 0.0015f) {
            _readFrame = 0;
            _writeFrame = 0;
            _rsPos = 0.0;
            _tailL = 0.0;
            _tailR = 0.0;
            for (int k = 0; k < 4; k++) { _fL[k] = 0.0f; _fR[k] = 0.0f; }
            _flushWhenSilent = NO;
            _gainTarget = 1.0f;
            gTarget = 1.0f;
            continue;
        }

        size_t avail = _writeFrame - _readFrame;
        if (avail > _ringFrames) avail = _ringFrames;
        if (avail == 0) continue;   // 欠载：该帧输出静音

        size_t idx = _readFrame % _ringFrames;
        float l = (float)_ring[idx * 2];
        float r = (float)_ring[idx * 2 + 1];
        _readFrame += 1;

        float g = gain * vol;
        dst[i * 2]     = (int16_t)lrintf(l * g);
        dst[i * 2 + 1] = (int16_t)lrintf(r * g);
    }

    _gain = gain;
    if (_readFrame == _writeFrame) {
        _readFrame = 0;
        _writeFrame = 0;
    }
    pthread_mutex_unlock(&_lock);
}

- (void)setPlaybackSpeed:(double)speed {
    if (speed < 0.5) speed = 0.5;
    if (speed > 4.0) speed = 4.0;

    pthread_mutex_lock(&_lock);
    if (fabs(_speed - speed) < 0.0005) {
        pthread_mutex_unlock(&_lock);
        return;
    }
    _speed = speed;
    // 3 倍速及以上启用抗混叠预滤波
    _prefilter = (speed >= 2.999);
    // 切档：8ms 降到静音 → 清空环形缓冲并复位相位 → 8ms 升回（约 70ms 软静音）
    _gainTarget = 0.0f;
    _flushWhenSilent = YES;
    pthread_mutex_unlock(&_lock);
}

- (void)setVolume:(float)volume {
    if (volume < 0.0f) volume = 0.0f;
    if (volume > 1.0f) volume = 1.0f;
    pthread_mutex_lock(&_lock);
    _volume = volume;
    pthread_mutex_unlock(&_lock);
}

@end
