//
//  NESCore.h
//  红白机合集 - FCEUmm (libretro) 核心胶水层
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NESButton) {
    NESButtonUp = 0,
    NESButtonDown,
    NESButtonLeft,
    NESButtonRight,
    NESButtonA,
    NESButtonB,
    NESButtonStart,
    NESButtonSelect,
    NESButtonTurboA,
    NESButtonTurboB,
};

@interface NESCore : NSObject

/// 已加载 ROM 时才可用
@property (nonatomic, readonly) BOOL loaded;
/// 加载 ROM 时向核心注册的控制器端口设备类型（正常应为 0x101 = RETRO_DEVICE_GAMEPAD）
@property (nonatomic, readonly) unsigned controllerPortDevice;
@property (nonatomic, readonly) int screenWidth;
@property (nonatomic, readonly) int screenHeight;
@property (nonatomic, readonly) double frameRate;
@property (nonatomic, readonly) double sampleRate;

/// 每帧画面（XRGB8888，可直接按 kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little 绘制）
@property (nonatomic, readonly, nullable) const uint32_t *pixelBuffer;

- (BOOL)loadROMAtPath:(NSString *)romPath;
- (void)unload;
- (void)reset;

/// 跑一帧
- (void)runFrame;

/// 把本 tick 内核心回调的音频合并成一次推送（一 tick 只调一次，变速多帧合并的前提）
- (void)flushAudioStage;

/// 播放倍速（0.5~4.0）：音频侧据此做线性插值重采样，切档自动软静音削爆音
- (void)setPlaybackSpeed:(double)speed;

- (void)setButton:(NESButton)button pressed:(BOOL)pressed;
/// 按指定玩家写入按键状态。player 为 0 或 1；旧接口等价于 player 0。
- (void)setButton:(NESButton)button player:(NSUInteger)player pressed:(BOOL)pressed;
- (void)setButtonMask:(uint32_t)mask player:(NSUInteger)player;
- (uint32_t)buttonMaskForPlayer:(NSUInteger)player;
- (void)releaseAllButtons;

/// 电池存档（.sav）
- (BOOL)saveBatteryToPath:(NSString *)savePath;
- (BOOL)loadBatteryFromPath:(NSString *)savePath;

/// 是否支持即时存档（retro_serialize）
@property (nonatomic, readonly) BOOL supportsSaveState;
/// 即时存档数据长度（字节），0 表示当前不可用
@property (nonatomic, readonly) NSUInteger saveStateSize;

/// 即时存档：序列化当前完整运行状态
- (nullable NSData *)serializeState;
/// 即时存档：由序列化数据恢复运行状态
- (BOOL)unserializeStateFromData:(NSData *)data;
/// 即时存档：写入独立文件
- (BOOL)saveStateToPath:(NSString *)statePath;
/// 即时存档：从文件读取并恢复
- (BOOL)loadStateFromPath:(NSString *)statePath;

- (void)setMuted:(BOOL)muted;

@end

NS_ASSUME_NONNULL_END
