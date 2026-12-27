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
/// 批次45：玻璃胶囊外观（浮层 SELECT / START 无素材时使用），开启后不画键帽，只画玻璃胶囊 + 居中文字
@property (nonatomic, assign) BOOL glassCapsule;
/// 批次45：胶囊圆角半径，<=0 时按高度一半（胶囊形）
@property (nonatomic, assign) CGFloat capsuleCornerRadius;
/// 批次45 二次调整：纯图标无底衬（浮层七个快捷按键回退上一版外观，不画键帽、不描边）
@property (nonatomic, assign) BOOL bareIconOnly;
/// 批次57：皮肤贴图部件名（如 btn_a / btn_b_plus）。非空且取到图时按皮肤绘制，为空走原矢量键帽
@property (nonatomic, copy, nullable) NSString *skinPartName;
/// 批次57：皮肤态字符（素材图无字，字符由代码绘制；为空则不画字）
@property (nonatomic, copy, nullable) NSString *skinGlyphText;

/// 编辑模式下被按下（设为当前选中项）
@property (nonatomic, copy, nullable) void (^onSelectRequested)(void);
/// 编辑模式下拖动松手（持久化位置）
@property (nonatomic, copy, nullable) void (^onLayoutChanged)(void);
/// 批次56：编辑模式下拖动过程中逐次回调，附带当前中心点（用于连体控件实时跟手）
@property (nonatomic, copy, nullable) void (^onDragging)(CGPoint center);
/// 按下 / 抬起状态变化（VC 据此维护按键状态并驱动核心）
@property (nonatomic, copy, nullable) void (^onPressChanged)(BOOL pressed);

+ (instancetype)buttonWithShape:(PadButtonShape)shape;

/// 清空触摸并复位为抬起
- (void)releaseIfNeeded;

@end

NS_ASSUME_NONNULL_END
