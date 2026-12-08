//
//  PadButton.h
//  红白机合集 - 虚拟按键
//

#import <UIKit/UIKit.h>
#import "NESCore.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, PadButtonShape) {
    PadButtonShapeCircle = 0,
    PadButtonShapeRoundedRect,
    PadButtonShapeArrowUp,
    PadButtonShapeArrowDown,
    PadButtonShapeArrowLeft,
    PadButtonShapeArrowRight,
};

/// 单个虚拟按键：自主接收触摸（通道 A），按下只回调状态，不直接持有核心
@interface PadButton : UIControl

/// 当前是否处于按下态
@property (nonatomic, assign) BOOL pressed;
/// 外观形状
@property (nonatomic, assign) PadButtonShape shape;
/// 按键文案标签（懒创建）
@property (nonatomic, strong, nullable) UILabel *titleLabel;
/// 兼容保留：核心引用（输入驱动统一由 VC 负责）
@property (nonatomic, weak, nullable) NESCore *core;
/// 兼容保留：对应 NES 按键码
@property (nonatomic, assign) NESButton nesCode;
/// 是否允许喂输入（暂停 / 布局编辑时为 NO，并会强制复位）
@property (nonatomic, assign) BOOL inputEnabled;
/// 布局编辑模式：触摸改为拖动自身位置
@property (nonatomic, assign) BOOL editingLayout;
/// 编辑模式下的选中态（仅影响外观）
@property (nonatomic, assign) BOOL selectedInEditing;
/// 连发键外观：虚线环 + 不常亮
@property (nonatomic, assign) BOOL emphasized;

/// 编辑模式下被按下（设为当前选中项）
@property (nonatomic, copy, nullable) void (^onSelectRequested)(void);
/// 编辑模式下拖动松手（持久化位置）
@property (nonatomic, copy, nullable) void (^onLayoutChanged)(void);
/// 按下 / 抬起状态变化（VC 据此维护按键状态并驱动核心）
@property (nonatomic, copy, nullable) void (^onPressChanged)(BOOL pressed);
/// 收到触摸时回调（用于按键自检统计）
@property (nonatomic, copy, nullable) void (^onTouchActivity)(void);

+ (instancetype)buttonWithShape:(PadButtonShape)shape;

/// 清空触摸并复位为抬起
- (void)releaseIfNeeded;

@end

NS_ASSUME_NONNULL_END
