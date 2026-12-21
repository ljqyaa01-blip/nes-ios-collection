//
//  NESCore.mm
//  红白机合集 - FCEUmm (libretro) 核心胶水层
//

#import "NESCore.h"
#import "AudioOut.h"

#include "libretro.h"

#include <atomic>
#include <map>
#include <string>
#include <vector>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>

// ============================================================
// 全局状态（libretro 是纯 C 接口，回调只能走全局）
// ============================================================
namespace {

std::vector<uint32_t> gFrameBuf;          // XRGB8888 输出
int gFrameW = 256;
int gFrameH = 240;
bool gHadFrame = false;

std::atomic<uint32_t> gButtons[2] = { 0, 0 };
BOOL gMuted = NO;

std::map<std::string, std::string> gOptions;   // key -> 当前值
std::string gSaveDir;
std::string gSystemDir;
std::string gRomPath;

enum retro_pixel_format gPixelFormat = RETRO_PIXEL_FORMAT_XRGB8888;

AudioOut *gAudio = nil;   // 由 NESCore 持有

// 按键位（与 retro joypad id 不同，见 mapping）
enum {
    B_UP = 1u << 0,
    B_DOWN = 1u << 1,
    B_LEFT = 1u << 2,
    B_RIGHT = 1u << 3,
    B_A = 1u << 4,
    B_B = 1u << 5,
    B_START = 1u << 6,
    B_SELECT = 1u << 7,
    B_TURBO_A = 1u << 8,
    B_TURBO_B = 1u << 9,
};

void logMessage(enum retro_log_level level, const char *fmt, ...) {
    (void)level;
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    NSLog(@"[FCEUmm] %s", buf);
}

// ---------------- 视频 ----------------
void videoRefresh(const void *data, unsigned width, unsigned height, size_t pitch) {
    if (!data) return;   // 重复上一帧

    if ((int)width != gFrameW || (int)height != gFrameH) {
        gFrameW = (int)width;
        gFrameH = (int)height;
        gFrameBuf.assign((size_t)width * height, 0xFF000000u);
    }
    if (gFrameBuf.size() != (size_t)width * height) {
        gFrameBuf.assign((size_t)width * height, 0xFF000000u);
    }

    const uint8_t *src = (const uint8_t *)data;
    uint32_t *dst = gFrameBuf.data();

    if (gPixelFormat == RETRO_PIXEL_FORMAT_XRGB8888) {
        for (unsigned y = 0; y < height; y++) {
            const uint32_t *row = (const uint32_t *)(src + y * pitch);
            memcpy(dst + (size_t)y * width, row, (size_t)width * 4);
        }
    } else {
        // 16bpp 兜底
        for (unsigned y = 0; y < height; y++) {
            const uint16_t *row = (const uint16_t *)(src + y * pitch);
            uint32_t *out = dst + (size_t)y * width;
            for (unsigned x = 0; x < width; x++) {
                uint32_t v = row[x];
                uint8_t r, g, b;
                if (gPixelFormat == RETRO_PIXEL_FORMAT_RGB565) {
                    r = (uint8_t)(((v >> 11) & 0x1F) * 255 / 31);
                    g = (uint8_t)(((v >> 5) & 0x3F) * 255 / 63);
                    b = (uint8_t)((v & 0x1F) * 255 / 31);
                } else { // 0RGB1555
                    r = (uint8_t)(((v >> 10) & 0x1F) * 255 / 31);
                    g = (uint8_t)(((v >> 5) & 0x1F) * 255 / 31);
                    b = (uint8_t)((v & 0x1F) * 255 / 31);
                }
                out[x] = 0xFF000000u | ((uint32_t)r << 16) | ((uint32_t)g << 8) | b;
            }
        }
    }
    gHadFrame = true;
}

// ---------------- 音频 ----------------
/// 音频暂存区：核心一帧内可能多次回调音频，统一缓存到本数组，
/// 由前端每 tick 结束调用一次 flushAudioStage 合并成一次 pushSamples。
static std::vector<int16_t> gAudioStage;

static void flushAudioStageInternal(void) {
    if (gAudioStage.empty()) return;
    if (gAudio) {
        [gAudio pushSamples:gAudioStage.data() frames:gAudioStage.size() / 2];
    }
    gAudioStage.clear();
}

static void stageAppend(const int16_t *data, size_t frames) {
    if (!gAudio || !data || frames == 0) return;
    // 兜底：暂存超过约 93ms（4096 帧）就先送出去，避免音频积压造成断续与延迟
    if (gAudioStage.size() + frames * 2 > (size_t)4096 * 2) {
        flushAudioStageInternal();
    }
    gAudioStage.insert(gAudioStage.end(), data, data + frames * 2);
}

void audioSample(int16_t left, int16_t right) {
    if (gMuted) { left = 0; right = 0; }
    int16_t frame[2] = { left, right };
    stageAppend(frame, 1);
}

size_t audioSampleBatch(const int16_t *data, size_t frames) {
    if (!gAudio) return frames;
    if (gMuted) {
        static std::vector<int16_t> silence;
        if (silence.size() < frames * 2) silence.assign(frames * 2, 0);
        stageAppend(silence.data(), frames);
    } else {
        stageAppend(data, frames);
    }
    return frames;
}

// ---------------- 输入 ----------------
void inputPoll(void) {
    // 轮询式输入无需处理
}

int16_t inputState(unsigned port, unsigned device, unsigned index, unsigned id) {
    if (port > 1) return 0;
    if (device != RETRO_DEVICE_JOYPAD) return 0;

    uint32_t b = gButtons[port].load(std::memory_order_relaxed);
    switch (id) {
        case RETRO_DEVICE_ID_JOYPAD_UP:     return (b & B_UP) ? 1 : 0;
        case RETRO_DEVICE_ID_JOYPAD_DOWN:   return (b & B_DOWN) ? 1 : 0;
        case RETRO_DEVICE_ID_JOYPAD_LEFT:   return (b & B_LEFT) ? 1 : 0;
        case RETRO_DEVICE_ID_JOYPAD_RIGHT:  return (b & B_RIGHT) ? 1 : 0;
        // FCEUmm 的 bindmap：RetroPad A -> NES A，RetroPad B -> NES B
        // FCEUmm 的 turbomap：RetroPad X -> 连发 A，RetroPad Y -> 连发 B
        // 每个 RetroPad 位只对应一个 NES 按键，不再让 A/B 交叉占用连发位
        case RETRO_DEVICE_ID_JOYPAD_A:      return (b & B_A) ? 1 : 0;        // NES A
        case RETRO_DEVICE_ID_JOYPAD_B:      return (b & B_B) ? 1 : 0;        // NES B
        case RETRO_DEVICE_ID_JOYPAD_X:      return (b & B_TURBO_A) ? 1 : 0;  // 连发 A（默认不按）
        case RETRO_DEVICE_ID_JOYPAD_Y:      return (b & B_TURBO_B) ? 1 : 0;  // 连发 B（默认不按）
        case RETRO_DEVICE_ID_JOYPAD_L3:     return 0;                        // 不使用 A+B 同按
        case RETRO_DEVICE_ID_JOYPAD_START:  return (b & B_START) ? 1 : 0;
        case RETRO_DEVICE_ID_JOYPAD_SELECT: return (b & B_SELECT) ? 1 : 0;
        default: return 0;
    }
}

// ---------------- 环境 ----------------
bool environment(unsigned cmd, void *data) {
    switch (cmd) {
        case RETRO_ENVIRONMENT_GET_OVERSCAN: {
            bool *out = (bool *)data;
            if (out) *out = false;
            return true;
        }
        case RETRO_ENVIRONMENT_GET_CAN_DUPE: {
            bool *out = (bool *)data;
            if (out) *out = true;
            return true;
        }
        case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: {
            if (!data) return false;
            enum retro_pixel_format fmt = *(const enum retro_pixel_format *)data;
            gPixelFormat = fmt;
            return true;
        }
        case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
        case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
        case RETRO_ENVIRONMENT_GET_CORE_ASSETS_DIRECTORY: {
            const char **out = (const char **)data;
            if (out) *out = gSaveDir.empty() ? NULL : gSaveDir.c_str();
            return true;
        }
        case RETRO_ENVIRONMENT_GET_LOG_INTERFACE: {
            struct retro_log_callback *cb = (struct retro_log_callback *)data;
            if (cb) cb->log = logMessage;
            return true;
        }
        case RETRO_ENVIRONMENT_SET_PERFORMANCE_LEVEL:
            return true;
        case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
        case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
        case RETRO_ENVIRONMENT_SET_SUBSYSTEM_INFO:
        case RETRO_ENVIRONMENT_SET_MEMORY_MAPS:
        case RETRO_ENVIRONMENT_SET_SERIALIZATION_QUIRKS:
        case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
        case RETRO_ENVIRONMENT_SET_GEOMETRY:
        case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO:
            return true;
        case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION: {
            unsigned *v = (unsigned *)data;
            if (v) *v = 0;   // 使用 legacy variables
            return true;
        }
        case RETRO_ENVIRONMENT_SET_VARIABLES: {
            const struct retro_variable *vars = (const struct retro_variable *)data;
            for (const struct retro_variable *v = vars; v && v->key; v++) {
                std::string raw = v->value ? v->value : "";
                std::string def = raw;
                size_t semi = raw.find(';');
                if (semi != std::string::npos) {
                    def = raw.substr(semi + 1);
                    while (!def.empty() && (def[0] == ' ' || def[0] == '\t')) def.erase(0, 1);
                    size_t bar = def.find('|');
                    if (bar != std::string::npos) def = def.substr(0, bar);
                }
                gOptions[v->key] = def;
            }
            return true;
        }
        case RETRO_ENVIRONMENT_GET_VARIABLE: {
            struct retro_variable *var = (struct retro_variable *)data;
            if (!var || !var->key) return false;
            auto it = gOptions.find(var->key);
            if (it == gOptions.end()) {
                var->value = NULL;
                return false;
            }
            var->value = it->second.c_str();
            return true;
        }
        case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE: {
            bool *out = (bool *)data;
            if (out) *out = false;
            return true;
        }
        case RETRO_ENVIRONMENT_GET_INPUT_BITMASKS:
            // 核心只看本回调的返回值（data 传入 NULL），并不读 *data。
            // 返回 true 会让核心走 RETRO_DEVICE_ID_JOYPAD_MASK(256) 位掩码分支，
            // 而 inputState 未实现 256 号 id，导致所有按键恒为 0。
            // 此处必须返回 false，让核心回落到 bindmap 逐键查询 inputState。
            return false;
        case RETRO_ENVIRONMENT_GET_AUDIO_VIDEO_ENABLE: {
            int *out = (int *)data;
            if (out) *out = 3;   // audio + video
            return true;
        }
        case RETRO_ENVIRONMENT_GET_FASTFORWARDING: {
            bool *out = (bool *)data;
            if (out) *out = false;
            return true;
        }
        case RETRO_ENVIRONMENT_GET_TARGET_REFRESH_RATE: {
            float *out = (float *)data;
            if (out) *out = 60.0f;
            return true;
        }
        case RETRO_ENVIRONMENT_GET_INPUT_DEVICE_CAPABILITIES: {
            uint64_t *out = (uint64_t *)data;
            if (out) *out = (1ULL << RETRO_DEVICE_JOYPAD);
            return true;
        }
        default:
            return false;
    }
}

} // namespace

// ============================================================
// NESCore
// ============================================================
@implementation NESCore {
    BOOL _initialized;
    BOOL _loaded;
    double _frameRate;
    double _sampleRate;
    NSData *_romData;
    AudioOut *_audio;
    int _screenW;
    int _screenH;
    unsigned _controllerPortDevice;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _initialized = NO;
        _loaded = NO;
        _frameRate = 60.0988;
        _sampleRate = 44100.0;
        _screenW = 256;
        _screenH = 240;
        _controllerPortDevice = 0;
        _audio = [[AudioOut alloc] init];
        gAudio = _audio;
    }
    return self;
}

- (void)dealloc {
    [self unload];
}

- (BOOL)loaded { return _loaded; }
- (unsigned)controllerPortDevice { return _controllerPortDevice; }
- (int)screenWidth { return gFrameW; }
- (int)screenHeight { return gFrameH; }
- (double)frameRate { return _frameRate; }
- (double)sampleRate { return _sampleRate; }

- (const uint32_t *)pixelBuffer {
    return gHadFrame ? gFrameBuf.data() : NULL;
}

- (BOOL)loadROMAtPath:(NSString *)romPath {
    if (_loaded) [self unload];

    NSData *rom = [NSData dataWithContentsOfFile:romPath];
    if (!rom || rom.length == 0) {
        NSLog(@"[NESCore] 读取 ROM 失败: %@", romPath);
        return NO;
    }
    _romData = rom;

    // 存档目录
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = paths.firstObject;
    gSaveDir = std::string([docs UTF8String] ?: "");
    gSystemDir = gSaveDir;
    gRomPath = std::string([romPath UTF8String] ?: "");

    gFrameBuf.assign(256 * 240, 0xFF000000u);
    gFrameW = 256;
    gFrameH = 240;
    gHadFrame = false;
    gButtons[0].store(0);
    gButtons[1].store(0);

    // 注册回调
    retro_set_environment(environment);
    retro_init();
    retro_set_video_refresh(videoRefresh);
    retro_set_audio_sample(audioSample);
    retro_set_audio_sample_batch(audioSampleBatch);
    retro_set_input_poll(inputPoll);
    retro_set_input_state(inputState);

    struct retro_game_info info;
    memset(&info, 0, sizeof(info));
    info.path = gRomPath.c_str();
    info.data = rom.bytes;
    info.size = (size_t)rom.length;
    info.meta = NULL;

    if (!retro_load_game(&info)) {
        NSLog(@"[NESCore] retro_load_game 失败");
        retro_deinit();
        return NO;
    }
    _initialized = YES;

    // 关键修复：不能传 RETRO_DEVICE_JOYPAD(0x1)。
    // 核心内 RETRO_DEVICE_AUTO 与 RETRO_DEVICE_JOYPAD 取值相同（均为 0x1），
    // 传 0x1 会命中 retro_set_controller_port_device 里的自动检测分支，
    // 端口设备改由 GameInfo->input[port] 决定；若落到 SI_NONE，
    // 核心侧 nes_input.type[0] 停为 RETRO_DEVICE_NONE，player_enabled 为假，
    // input_cb 一次都不会被调用，表现为画面有声但按键完全无响应。
    // RETRO_DEVICE_GAMEPAD = RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_JOYPAD, 1) = 0x101
    _controllerPortDevice = (unsigned)(RETRO_DEVICE_JOYPAD | (1 << 8));
    retro_set_controller_port_device(0, _controllerPortDevice);
    retro_set_controller_port_device(1, _controllerPortDevice);

    struct retro_system_av_info av;
    memset(&av, 0, sizeof(av));
    retro_get_system_av_info(&av);
    _frameRate = av.timing.fps > 1.0 ? av.timing.fps : 60.0988;
    _sampleRate = av.timing.sample_rate > 8000.0 ? av.timing.sample_rate : 44100.0;
    _screenW = av.geometry.base_width > 0 ? av.geometry.base_width : 256;
    _screenH = av.geometry.base_height > 0 ? av.geometry.base_height : 240;

    NSLog(@"[NESCore] ROM 加载成功 %@ | %.2f fps | %.0f Hz | %dx%d",
          romPath.lastPathComponent, _frameRate, _sampleRate, _screenW, _screenH);

    [_audio startWithSampleRate:_sampleRate];

    _loaded = YES;

    // 先跑一帧，确保有画面数据
    retro_run();
    return YES;
}

- (void)runFrame {
    if (!_loaded) return;
    retro_run();
}

/// 把本 tick 暂存的音频合并成一次 pushSamples（变速时一 tick 只推一次）
- (void)flushAudioStage {
    flushAudioStageInternal();
}

/// 转发倍速到音频输出（重采样 + 切档软静音都在 AudioOut 内完成）
- (void)setPlaybackSpeed:(double)speed {
    [_audio setPlaybackSpeed:speed];
}

- (void)reset {
    if (!_loaded) return;
    retro_reset();
}

- (void)setButton:(NESButton)button pressed:(BOOL)pressed {
    [self setButton:button player:0 pressed:pressed];
}

- (void)setButton:(NESButton)button player:(NSUInteger)player pressed:(BOOL)pressed {
    if (player > 1) return;
    uint32_t bit = 0;
    switch (button) {
        case NESButtonUp:     bit = B_UP; break;
        case NESButtonDown:   bit = B_DOWN; break;
        case NESButtonLeft:   bit = B_LEFT; break;
        case NESButtonRight:  bit = B_RIGHT; break;
        case NESButtonA:      bit = B_A; break;
        case NESButtonB:      bit = B_B; break;
        case NESButtonStart:  bit = B_START; break;
        case NESButtonSelect: bit = B_SELECT; break;
        case NESButtonTurboA: bit = B_TURBO_A; break;
        case NESButtonTurboB: bit = B_TURBO_B; break;
    }
    if (!bit) return;
    uint32_t cur = gButtons[player].load(std::memory_order_relaxed);
    uint32_t next = pressed ? (cur | bit) : (cur & ~bit);
    gButtons[player].store(next, std::memory_order_relaxed);
}

- (void)setButtonMask:(uint32_t)mask player:(NSUInteger)player {
    if (player > 1) return;
    gButtons[player].store(mask, std::memory_order_relaxed);
}

- (uint32_t)buttonMaskForPlayer:(NSUInteger)player {
    if (player > 1) return 0;
    return gButtons[player].load(std::memory_order_relaxed);
}

- (void)releaseAllButtons {
    gButtons[0].store(0);
    gButtons[1].store(0);
}

- (BOOL)saveBatteryToPath:(NSString *)savePath {
    if (!_loaded) return NO;
    void *data = retro_get_memory_data(RETRO_MEMORY_SAVE_RAM);
    size_t size = retro_get_memory_size(RETRO_MEMORY_SAVE_RAM);
    if (!data || size == 0) return NO;
    NSData *d = [NSData dataWithBytes:data length:size];
    return [d writeToFile:savePath atomically:YES];
}

- (BOOL)loadBatteryFromPath:(NSString *)savePath {
    if (!_loaded) return NO;
    NSData *d = [NSData dataWithContentsOfFile:savePath];
    if (!d || d.length == 0) return NO;
    void *data = retro_get_memory_data(RETRO_MEMORY_SAVE_RAM);
    size_t size = retro_get_memory_size(RETRO_MEMORY_SAVE_RAM);
    if (!data || size == 0) return NO;
    size_t n = MIN((size_t)d.length, size);
    memcpy(data, d.bytes, n);
    return YES;
}

#pragma mark - 即时存档（retro_serialize / retro_unserialize）

- (BOOL)supportsSaveState {
    if (!_loaded) return NO;
    return retro_serialize_size() > 0;
}

- (NSUInteger)saveStateSize {
    if (!_loaded) return 0;
    return (NSUInteger)retro_serialize_size();
}

- (NSData *)serializeState {
    if (!_loaded) return nil;
    size_t size = retro_serialize_size();
    if (size == 0) return nil;

    void *buffer = malloc(size);
    if (!buffer) return nil;

    bool ok = retro_serialize(buffer, size);
    NSData *data = ok ? [NSData dataWithBytes:buffer length:(NSUInteger)size] : nil;
    free(buffer);
    return data;
}

- (BOOL)unserializeStateFromData:(NSData *)data {
    if (!_loaded || data.length == 0) return NO;

    // 核心解序列化可能会就地改写缓冲区，这里传入可写副本
    void *buffer = malloc(data.length);
    if (!buffer) return NO;
    memcpy(buffer, data.bytes, data.length);

    bool ok = retro_unserialize(buffer, (size_t)data.length);
    free(buffer);
    return ok ? YES : NO;
}

- (BOOL)saveStateToPath:(NSString *)statePath {
    if (statePath.length == 0) return NO;
    NSData *data = [self serializeState];
    if (!data || data.length == 0) return NO;
    return [data writeToFile:statePath atomically:YES];
}

- (BOOL)loadStateFromPath:(NSString *)statePath {
    if (statePath.length == 0) return NO;
    NSData *data = [NSData dataWithContentsOfFile:statePath];
    if (!data || data.length == 0) return NO;
    return [self unserializeStateFromData:data];
}

- (void)setMuted:(BOOL)muted {
    gMuted = muted ? YES : NO;
}

- (void)unload {
    if (_initialized) {
        if (_loaded) retro_unload_game();
        retro_deinit();
        _initialized = NO;
    }
    _loaded = NO;
    _controllerPortDevice = 0;
    [_audio stop];
    gAudio = _audio;          // 保留实例，允许再次 loadROMAtPath
    _romData = nil;
    gHadFrame = false;
}

@end
