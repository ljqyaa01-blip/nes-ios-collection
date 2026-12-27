//
//  PadSkin.h
//  红白机合集 - 手柄皮肤（按键皮肤）
//
//  批次57：四套无字版皮肤接入。素材按 768 画布（按键 512 画布）出图，
//  主体四周留透明内边距，这里统一提供「整幅图 / 主体」的比例常量，
//  绘制时让主体直径等于控件可见直径，从而完整保留素材真实比例。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 皮肤切换完成（US 持久化已写入）。游戏内手柄据此重绘。
extern NSString * const PadSkinDidChangeNotification;

/// 按键字符绘制风格（字由代码绘制，素材图本身无字）
typedef NS_ENUM(NSInteger, PadSkinGlyphStyle) {
    PadSkinGlyphStyleLight = 0,   // 浅色字（旧无字版保留枚举值）
    PadSkinGlyphStyleDark,        // 深色刻字（旧无字版保留枚举值）
    PadSkinGlyphStyleStroke,      // 描边字（旧无字版保留枚举值）
    PadSkinGlyphStyleNone,        // v1.6.16：八套新皮肤字母已烘进图，代码不再画字
};

@interface PadSkin : NSObject

/// 八套皮肤的 key，顺序即设置页展示顺序
+ (NSArray<NSString *> *)allKeys;
+ (NSArray<NSString *> *)allDisplayNames;

/// 当前皮肤 key（缺省 famicom；旧四套 key 自动迁移回退 famicom）
+ (NSString *)currentKey;
/// 写入并广播 PadSkinDidChangeNotification（key 非法时忽略）
+ (void)setCurrentKey:(NSString *)key;

+ (NSString *)displayNameForKey:(NSString *)key;
+ (NSString *)currentDisplayName;

/// 按部件取图：part 取 btn_a / btn_a_plus / btn_ab / btn_b / btn_b_plus /
/// dpad_up / dpad_down / dpad_left / dpad_right / dpad_center / joy_cap / joy_base
+ (nullable UIImage *)imageForPart:(NSString *)part;

/// 当前皮肤下的字符绘制风格
+ (PadSkinGlyphStyle)glyphStyleForCurrentSkin;

/// 图框边长 / 主体直径（按钮：512 / 402）
+ (CGFloat)buttonImageRatio;
/// 图框边长 / 主体直径（十字键：768 / 602）
+ (CGFloat)dpadImageRatio;
/// 图框边长 / 主体直径（摇杆底盘：768 / 642）
+ (CGFloat)stickImageRatio;

@end

NS_ASSUME_NONNULL_END
