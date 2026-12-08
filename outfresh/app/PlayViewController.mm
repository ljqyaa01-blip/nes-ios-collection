//
//  PlayViewController.mm
//  红白机合集 - 主界面（横屏 + 360°摇杆 + A/B 连发 + 双通道冗余输入 + 自定义布局 + 即时存档）
//

#import "PlayViewController.h"

#import "NESCore.h"
#import "GameScreenView.h"
#import "PadButton.h"

#import <math.h>
#import <QuartzCore/QuartzCore.h>

static NSString *const kROMFileName = @"game.nes";
static NSString *const kSaveFileName = @"tunshi2.sav";

/// 手柄缩放档位持久化键
static NSString *const kPrefPadScale = @"nespad.padscale";
/// 自动存档开关持久化键
static NSString *const kPrefAutoSave = @"nespad.autosave";
/// 自定义布局（归一化中心点 "x,y"，摇杆为 "x,y,r"）持久化键
static NSString *const kPrefPadLayout = @"nespad.layout";
/// 单个控件尺寸倍率持久化键
static NSString *const kPrefPadKeySize = @"nespad.keysize";
/// 模拟按键透明度持久化键（0.15 ~ 1.0）
static NSString *const kPrefPadOpacity = @"nespad.padopacity";
/// 排布预设持久化键（classic / compact）
static NSString *const kPrefPadPreset = @"nespad.preset";
/// 变速档位下标持久化键（0 ~ 7）
static NSString *const kPrefSpeedIndex = @"nespad.speedindex";
/// 快捷按钮显示开关（字典：快捷键 -> @YES/@NO）
static NSString *const kPrefQuickShow = @"nespad.quickshow";
/// 快捷按钮自定义位置（字典：快捷键 -> 归一化中心点 "x,y"）
static NSString *const kPrefQuickLayout = @"nespad.quicklayout";
/// 全部模拟按键（摇杆方向键 + AB 等功能键）整体隐藏状态持久化键
static NSString *const kPrefPadHiddenAll = @"nespad.hiddenall";
/// 左半屏摇杆响应区顶部留白：屏幕最上方约一指高度让给快捷操作区，避免与摇杆起手区冲突
static const CGFloat kStickZoneTopGuard = 64.0;

/// 排布预设取值
static NSString *const kPadPresetClassic = @"classic";
static NSString *const kPadPresetCompact = @"compact";

/// 快捷按钮数量（v1.0.8 起撤销第 6 颗「隐藏按键」浮动按钮，恢复 5 颗；
/// 批次44：删除 speeddown「减速」整条，收敛为 4 颗纯图标键）
#define kQuickButtonCount 4

/// 快捷按钮标识（顺序与 _quickButtons 一致）
static NSString *const kQuickButtonKeys[kQuickButtonCount] = {@"qsave", @"qload", @"speedup", @"reset"};
/// 快捷按钮标题（仅用于无障碍标签，浮层上不再显示文字）
static NSString *const kQuickButtonTitles[kQuickButtonCount] = {@"快存", @"快读", @"加速", @"复位"};
/// 快捷按钮图标（沿用底排 pad_save / pad_load / pad_speed 素材，复位复用面板 panel_restart）
static NSString *const kQuickButtonIcons[kQuickButtonCount] = {@"pad_save", @"pad_load", @"pad_speed", @"panel_restart"};

/// 面板内「一键隐藏全部按键」格子标识
/// 按键显隐表（name -> @(hidden)）
static NSString *const kPrefPadHideMap = @"nespad.hidemap";
/// 一键全隐前的显隐快照
static NSString *const kPrefPadHideSnapshot = @"nespad.hidesnapshot";

/// 存档面板「快速档位」行专用 tag（与 0=自动、1~5=槽位区分）
static const NSInteger kSaveQuickTag = 90;

/// 变速档位表：0.5 ~ 4.0 共 8 档，默认下标 1（1.0 倍速）
static const double kSpeedSteps[8] = {0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0};
static const NSInteger kSpeedDefaultIndex = 1;
/// 高清排布下的透明度下限
static const CGFloat kPadOpacityMin = 0.15;
/// 按键大小连续取值区间与步进
static const CGFloat kPadScaleMin = 0.45;
static const CGFloat kPadScaleMax = 1.60;
static const CGFloat kPadScaleStep = 0.05;

/// 游戏内底排七项（SELECT / 快进 / 声音 / 快速存档 / 快速读档 / START / 菜单）
/// 批次十九：旧五图标（速加 / 声音 / 存档 / 读档 / 菜单）替换式重排，
/// 存档与读档由"打开存档面板"改为直连快速存读，存档面板入口移入玻璃菜单面板。
static const NSInteger kPadToolCount = 7;
static const NSInteger kPadToolSelectIndex = 0;     // SELECT 胶囊（无素材，文字绘制）
static const NSInteger kPadToolSpeedIndex = 1;      // 快进：循环切换变速档位
static const NSInteger kPadToolSoundIndex = 2;      // 声音：静音开关
static const NSInteger kPadToolQuickSaveIndex = 3;  // 快速存档：直连写 .quick.sta
static const NSInteger kPadToolQuickLoadIndex = 4;  // 快速读档：直连读，无二次确认
static const NSInteger kPadToolStartIndex = 5;      // START 胶囊（无素材，文字绘制）
static const NSInteger kPadToolMenuIndex = 6;       // 菜单：玻璃面板
static const CGFloat kPadToolIconBaseSide = 28.0;   // 图标视觉基准尺寸
static const CGFloat kPadToolHitMinSide = 44.0;     // 命中区基准尺寸
static NSString *const kPrefMuted = @"nespad.muted";
/// 主界面主题（与 MenuViewController 共用同一持久化键，用于日夜双配色）
static NSString *const kPrefMenuThemeNight = @"nesmenu.theme.night";
static NSString *const kPadToolTitles[7] = {@"SELECT", @"快进", @"声音", @"快速存档", @"快速读档", @"START", @"菜单"};
/// 空串表示该位置无图标素材，按胶囊文字绘制；快速存读沿用 pad_save / pad_load，不新增资源
static NSString *const kPadToolIconBase[7] = {@"", @"pad_speed", @"pad_sound", @"pad_save", @"pad_load", @"", @"pad_menu"};

/// 摇杆标识
static NSString *const kPadStickName = @"stick";
/// 全部可编辑控件标识（顺序与 padControls 一致）
static NSString *const kPadControlNames[8] = {@"stick", @"a", @"b", @"aturbo", @"bturbo", @"start", @"select", @"ab"};
/// 批次44：手柄区旧「开始 / 选择」只隐藏不再显示，也不能再被选进「按键位置 / 按键大小」，
/// 因此面板里改用它这张白名单：下标是本面板顺序，值是该控件在 padControls 里的真实下标。
/// 不能直接把 start / select 从 kPadControlNames 删掉——padControls 是 8 项，删名字会让索引错位。
static const NSInteger kPadEditableControlIndex[6] = {0, 1, 2, 3, 4, 7};
static const NSInteger kPadEditableControlCount = 6;
/// 面板顺序 -> 控件真实下标（越界回落到 0，调用方仍会再校验）
static NSInteger PadControlIndexForEditable(NSInteger editableIndex) {
    if (editableIndex < 0 || editableIndex >= kPadEditableControlCount) return NSNotFound;
    return kPadEditableControlIndex[editableIndex];
}
/// 按键标识（顺序与 padButtons 一致）
static NSString *const kPadButtonNames[7] = {@"a", @"b", @"aturbo", @"bturbo", @"start", @"select", @"ab"};
/// 批次44：手柄区旧「开始 / 选择」永久隐藏（入口只在底排胶囊），显隐逻辑每次都要尊重这个结论，
/// 否则「按键显隐」读取旧持久化表时会把它们重新显示出来。
static BOOL PadNameIsRetiredCoreKey(NSString *name) {
    return [name isEqualToString:@"start"] || [name isEqualToString:@"select"];
}
/// 单控件尺寸档位：小 / 中 / 大 / 超大
static const CGFloat kPadKeySizeOptions[4] = {0.75, 1.0, 1.25, 1.5};

/// 摇杆方向位（按位置位，可组合出斜向）
static const NSInteger kNESDirUp = 1 << 0;
static const NSInteger kNESDirDown = 1 << 1;
static const NSInteger kNESDirLeft = 1 << 2;
static const NSInteger kNESDirRight = 1 << 3;

static const NSInteger kSaveSlotCount = 5;
static const double kAutoSaveIntervalSeconds = 5.0;
static const double kPadScaleOptions[4] = {0.75, 1.0, 1.25, 1.5};

@class PlayViewController;

NS_ASSUME_NONNULL_BEGIN

#pragma mark - 360° 摇杆

/// 左下角半透明圆形摇杆：底圈内任意位置按下都可作为起点，摇杆头跟随手指，输出八向方向位
@interface NESStickView : UIView

/// 是否允许把触摸翻译为游戏输入（暂停 / 编辑布局时置 NO）
@property (nonatomic, assign) BOOL inputEnabled;
/// 布局编辑模式：触摸改为拖动自身位置
@property (nonatomic, assign) BOOL editingLayout;
/// 编辑模式下的选中态（仅影响外观）
@property (nonatomic, assign) BOOL selectedInEditing;
/// 底圈半径
@property (nonatomic, assign) CGFloat radius;
/// 摇杆头相对中心的偏移（仅用于绘制）
@property (nonatomic, assign) CGPoint knobOffset;

/// 方向位变化回调（0 表示回到中心）
@property (nonatomic, copy, nullable) void (^onDirectionMask)(NSInteger mask);
/// 编辑模式下被按下（设为当前选中项）
@property (nonatomic, copy, nullable) void (^onSelectRequested)(void);
/// 编辑模式下拖动松手（持久化位置）
@property (nonatomic, copy, nullable) void (^onLayoutChanged)(void);

/// 由用户手指（相对按下点的偏移）计算八向方向位，死区 0.25R
+ (NSInteger)directionMaskForOffset:(CGPoint)offset radius:(CGFloat)radius;

/// 清空触摸并释放全部方向键
- (void)releaseIfNeeded;

/// 全局坐标（父视图坐标系）是否落在底圈内
- (BOOL)containsGlobalPoint:(CGPoint)point;

/// 摇杆头最大偏移（R - 头半径）
- (CGFloat)maxKnobRadius;

/// 由外部输入通道驱动外观：摇杆头跟随偏移、按下高亮（内部会按最大偏移限幅）
- (void)applyExternalOffset:(CGPoint)offset pressed:(BOOL)pressed;

@end

#pragma mark - 底排工具图标按钮

@interface PadToolButton : UIButton
/// 静音斜线（仅声音图标使用）
@property (nonatomic, strong, nullable) CAShapeLayer *muteSlash;
/// 图标视觉尺寸占按钮边长的比例
@property (nonatomic, assign) CGFloat iconRatio;
/// 图标下方文字；SELECT / START 胶囊仅显示文字，不显示图标
@property (nonatomic, copy, nullable) NSString *captionText;
/// YES：无素材的胶囊按键，整块按钮即胶囊底 + 居中文字
@property (nonatomic, assign) BOOL pillStyle;
@property (nonatomic, strong, nullable) CAShapeLayer *pillLayer;
@property (nonatomic, strong, nullable) UILabel *captionLabel;
@property (nonatomic, strong, nullable) UIColor *pillFillColor;
@property (nonatomic, strong, nullable) UIColor *pillStrokeColor;
@property (nonatomic, strong, nullable) UIColor *captionColor;
@end

@implementation PadToolButton

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.adjustsImageWhenHighlighted = NO;
        self.imageView.contentMode = UIViewContentModeScaleAspectFit;
        self.iconRatio = 0.62;
        _pillFillColor = [UIColor colorWithWhite:1.0 alpha:0.10];
        _pillStrokeColor = [UIColor colorWithWhite:1.0 alpha:0.55];
        _captionColor = [UIColor colorWithWhite:1.0 alpha:0.92];
        _captionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _captionLabel.textAlignment = NSTextAlignmentCenter;
        _captionLabel.backgroundColor = [UIColor clearColor];
        _captionLabel.numberOfLines = 1;
        _captionLabel.adjustsFontSizeToFitWidth = YES;
        _captionLabel.minimumScaleFactor = 0.6;
        _captionLabel.userInteractionEnabled = NO;
        [self addSubview:_captionLabel];
    }
    return self;
}

- (void)setCaptionText:(nullable NSString *)captionText {
    _captionText = [captionText copy];
    _captionLabel.text = _captionText;
    [self setNeedsLayout];
}

- (void)setPillStyle:(BOOL)pillStyle {
    _pillStyle = pillStyle;
    if (pillStyle) {
        if (!_pillLayer) {
            CAShapeLayer *layer = [CAShapeLayer layer];
            layer.fillColor = _pillFillColor.CGColor;
            layer.strokeColor = _pillStrokeColor.CGColor;
            layer.lineWidth = 1.0;
            [self.layer insertSublayer:layer atIndex:0];
            _pillLayer = layer;
        }
        self.imageView.hidden = YES;
    } else if (_pillLayer) {
        [_pillLayer removeFromSuperlayer];
        _pillLayer = nil;
        self.imageView.hidden = NO;
    }
    [self setNeedsLayout];
}

- (void)setPillFillColor:(nullable UIColor *)pillFillColor {
    _pillFillColor = pillFillColor;
    if (_pillLayer) _pillLayer.fillColor = pillFillColor.CGColor;
}

- (void)setPillStrokeColor:(nullable UIColor *)pillStrokeColor {
    _pillStrokeColor = pillStrokeColor;
    if (_pillLayer) _pillLayer.strokeColor = pillStrokeColor.CGColor;
}

- (void)setCaptionColor:(nullable UIColor *)captionColor {
    _captionColor = captionColor;
    _captionLabel.textColor = captionColor;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.55 : 1.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 2.0 || h < 2.0) return;

    BOOL hasIcon = (self.currentImage != nil) && !self.pillStyle;
    BOOL hasCaption = (self.captionText.length > 0);

    if (self.pillStyle) {
        // 胶囊键：整块按钮就是胶囊底，文字水平垂直居中
        self.imageEdgeInsets = UIEdgeInsetsZero;
        CGFloat fontSize = MAX(11.0, MIN(15.0, h * 0.34));
        self.captionLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];
        self.captionLabel.textColor = self.captionColor;
        self.captionLabel.frame = CGRectMake(6.0, floor((h - fontSize * 1.5) * 0.5), MAX(1.0, w - 12.0), ceil(fontSize * 1.5));
        if (self.pillLayer) {
            self.pillLayer.frame = self.bounds;
            UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, 0.5, 0.5)
                                                           cornerRadius:(h - 1.0) * 0.5];
            self.pillLayer.path = path.CGPath;
            self.pillLayer.fillColor = self.pillFillColor.CGColor;
            self.pillLayer.strokeColor = self.pillStrokeColor.CGColor;
        }
    } else if (hasIcon) {
        // 图标在上、文字在下：文字占按钮底部 24%，图标在剩余空间内居中
        CGFloat captionH = hasCaption ? MAX(11.0, h * 0.24) : 0.0;
        CGFloat visual = MIN(w, h - captionH) * self.iconRatio;
        if (visual < 8.0) visual = 8.0;
        CGFloat dx = floor(MAX(0.0, (w - visual) * 0.5));
        CGFloat dy = floor(MAX(0.0, (h - captionH - visual) * 0.5));
        self.imageEdgeInsets = UIEdgeInsetsMake(dy, dx, MAX(0.0, h - dy - visual), dx);
        if (hasCaption) {
            CGFloat fontSize = MAX(9.0, MIN(12.0, h * 0.20));
            self.captionLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightMedium];
            self.captionLabel.textColor = self.captionColor;
            self.captionLabel.frame = CGRectMake(0.0, h - captionH, w, captionH);
        } else {
            self.captionLabel.frame = CGRectZero;
        }
    } else if (hasCaption) {
        // 无图标但有文字（玻璃面板下部选项）：文字水平垂直居中
        self.imageEdgeInsets = UIEdgeInsetsZero;
        CGFloat fontSize = MAX(11.0, MIN(14.0, h * 0.32));
        self.captionLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightMedium];
        self.captionLabel.textColor = self.captionColor;
        CGFloat lineH = ceil(fontSize * 1.5);
        self.captionLabel.frame = CGRectMake(2.0, floor((h - lineH) * 0.5), MAX(1.0, w - 4.0), lineH);
    } else {
        self.imageEdgeInsets = UIEdgeInsetsZero;
        self.captionLabel.frame = CGRectZero;
    }

    if (self.muteSlash) {
        CGFloat captionH = hasCaption ? MAX(11.0, h * 0.24) : 0.0;
        CGFloat visual = MIN(w, h - captionH) * self.iconRatio;
        if (visual < 8.0) visual = 8.0;
        CGFloat dx = floor(MAX(0.0, (w - visual) * 0.5));
        CGFloat dy = floor(MAX(0.0, (h - captionH - visual) * 0.5));
        UIBezierPath *slash = [UIBezierPath bezierPath];
        [slash moveToPoint:CGPointMake(dx + visual * 0.10, dy + visual * 0.90)];
        [slash addLineToPoint:CGPointMake(dx + visual * 0.90, dy + visual * 0.10)];
        self.muteSlash.frame = self.bounds;
        self.muteSlash.path = slash.CGPath;
    }
}

@end

#pragma mark - 全屏权威输入层（通道 B）

/// 置顶的全屏透明视图：不依赖任何子视图命中链，直接用 self.view 绝对坐标命中按键矩形与摇杆圆域，
/// 从根本上消除"按键可见但触摸到不了"的隐患。菜单按钮 / 编辑工具条 / 底排五图标所在区域自动放行。
@interface PadInputLayer : UIView

@property (nonatomic, weak, nullable) PlayViewController *controller;
/// 返回 YES 表示该点放行给下层控件（self.view 坐标系）
@property (nonatomic, copy, nullable) BOOL (^passthroughFilter)(CGPoint point);

@end

#pragma mark - 备用触摸通道（通道 B）

/// 挂载在 self.view 上的自定义手势识别器：自行命中按键矩形与摇杆圆域，独立驱动核心输入
@interface PadFallbackRecognizer : UIGestureRecognizer

@property (nonatomic, weak, nullable) PlayViewController *controller;

@end

#pragma mark - PlayViewController

#pragma mark - 批次十九：玻璃面板材质（可移植组件）

/// 暂停来源位：任一位存在即表示"暂停由面板造成"，此时不显示"暂停"角标
typedef NS_OPTIONS(NSUInteger, NESPauseSource) {
    NESPauseSourceNone       = 0,
    NESPauseSourceGlassPanel = 1 << 0,   // 底排菜单玻璃面板
    NESPauseSourceSlotPanel  = 1 << 1,   // 存档槽面板
    NESPauseSourceLayoutEdit = 1 << 2,   // 按键位置编辑
    NESPauseSourceExternal   = 1 << 3,   // 切后台等外部原因
};

static const CGFloat kNESGlassCornerRadius = 20.0;
/// 批次44：面板本体要有可见的深色层次——夜 0.58 / 日 0.52，背景透出但不透色
static const CGFloat kNESGlassFillAlphaNight = 0.58;
static const CGFloat kNESGlassFillAlphaDay = 0.52;
/// 面板外遮罩：0.26 黑，把背景压暗一档，面板才立得起来
static const CGFloat kNESGlassDimAlpha = 0.26;
/// 面板内容底部内边距
static const CGFloat kNESGlassBottomPadding = 14.0;

/// 可移植玻璃面板：纯代码绘制（半透明渐变填充 + 1pt 亮上暗下描边），
/// 底部升起 / 收起，点面板外收起。
/// 只依赖宿主 view 与回调 block，不读取 PlayViewController 任何私有变量，
/// 可直接复制进设置页复用。
@interface NESGlassPanelView : UIView
/// YES 浅色玻璃（日间），NO 深色玻璃（夜间）
@property (nonatomic, assign) BOOL dayTheme;
/// 点面板外（遮罩）回调
@property (nonatomic, copy, nullable) void (^onOutsideTap)(void);
/// 内容容器：调用方把控件加到这里
@property (nonatomic, strong, readonly) UIView *contentView;
/// 呈现：size 为面板尺寸，bottomInset 为面板底边距宿主底边的距离
- (void)presentInView:(UIView *)host size:(CGSize)size bottomInset:(CGFloat)bottomInset widthInset:(CGFloat)widthInset;
/// 收起；completion 在移除动画结束后回调
- (void)dismissAnimated:(BOOL)animated completion:(nullable void (^)(void))completion;
@end

@interface NESGlassPanelView ()
- (void)refreshGlassColors;
- (void)handleOutsideTap:(UITapGestureRecognizer *)recognizer;
@end

@implementation NESGlassPanelView {
    UIView *_dimView;
    CAGradientLayer *_fillLayer;
    CAGradientLayer *_strokeLayer;
    CAShapeLayer *_strokeMask;
    BOOL _dismissing;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        _contentView = [[UIView alloc] initWithFrame:CGRectZero];
        _contentView.backgroundColor = [UIColor clearColor];

        _fillLayer = [CAGradientLayer layer];
        _fillLayer.startPoint = CGPointMake(0.5, 0.0);
        _fillLayer.endPoint = CGPointMake(0.5, 1.0);
        _fillLayer.masksToBounds = YES;
        [self.layer addSublayer:_fillLayer];

        _strokeMask = [CAShapeLayer layer];
        _strokeMask.fillRule = kCAFillRuleEvenOdd;
        _strokeMask.fillColor = [UIColor blackColor].CGColor;

        _strokeLayer = [CAGradientLayer layer];
        _strokeLayer.startPoint = CGPointMake(0.5, 0.0);
        _strokeLayer.endPoint = CGPointMake(0.5, 1.0);
        _strokeLayer.mask = _strokeMask;
        [self.layer addSublayer:_strokeLayer];

        [self addSubview:_contentView];
        _dayTheme = NO;
        [self refreshGlassColors];
    }
    return self;
}

- (void)setDayTheme:(BOOL)dayTheme {
    _dayTheme = dayTheme;
    [self refreshGlassColors];
}

- (void)refreshGlassColors {
    BOOL day = _dayTheme;
    // 批次44：夜 白0.14 → 黑0.10 的深灰玻璃；日 白0.98 → 0.86 的浅灰玻璃。
    // 上下两色都带 0.5+ 的 alpha，得到"背景透出但不透色"的实体感，而不是一层描边加透明洞。
    UIColor *fillTop = day ? [UIColor colorWithWhite:0.98 alpha:kNESGlassFillAlphaDay]
                           : [UIColor colorWithWhite:0.14 alpha:kNESGlassFillAlphaNight];
    UIColor *fillBottom = day ? [UIColor colorWithWhite:0.86 alpha:kNESGlassFillAlphaDay]
                              : [UIColor colorWithWhite:0.10 alpha:kNESGlassFillAlphaNight];
    _fillLayer.colors = @[(id)fillTop.CGColor, (id)fillBottom.CGColor];

    // 描边保留 1pt：夜 白0.46 → 0.24，日 白0.66 → 0.10
    UIColor *strokeTop = day ? [UIColor colorWithWhite:1.0 alpha:0.66]
                             : [UIColor colorWithWhite:1.0 alpha:0.46];
    UIColor *strokeBottom = day ? [UIColor colorWithWhite:0.0 alpha:0.10]
                                : [UIColor colorWithWhite:0.0 alpha:0.24];
    _strokeLayer.colors = @[(id)strokeTop.CGColor, (id)strokeBottom.CGColor];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (b.size.width < 1.0 || b.size.height < 1.0) return;
    CGFloat r = MIN(kNESGlassCornerRadius, MIN(b.size.width, b.size.height) * 0.5);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fillLayer.frame = b;
    _fillLayer.cornerRadius = r;
    _strokeLayer.frame = b;
    _strokeMask.frame = b;
    UIBezierPath *outer = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:r];
    UIBezierPath *inner = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, 1.0, 1.0)
                                                    cornerRadius:MAX(0.0, r - 1.0)];
    [outer appendPath:inner];
    _strokeMask.path = outer.CGPath;
    _contentView.frame = b;
    if (_dimView.superview) _dimView.frame = _dimView.superview.bounds;
    [CATransaction commit];
}

- (void)presentInView:(UIView *)host size:(CGSize)size bottomInset:(CGFloat)bottomInset widthInset:(CGFloat)widthInset {
    if (!host) return;
    [self removeFromSuperview];
    if (_dimView) {
        [_dimView removeFromSuperview];
        _dimView = nil;
    }

    _dimView = [[UIView alloc] initWithFrame:host.bounds];
    // 批次44：面板外的遮罩由全透明改为 0.26 黑，面板升起时背景压暗一档
    _dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:kNESGlassDimAlpha];
    _dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleOutsideTap:)];
    [_dimView addGestureRecognizer:tap];
    [host addSubview:_dimView];

    CGFloat w = MAX(1.0, MIN(size.width, host.bounds.size.width - widthInset * 2.0));
    CGFloat h = MAX(1.0, size.height);
    CGFloat x = floor((host.bounds.size.width - w) * 0.5);
    CGFloat endY = host.bounds.size.height - bottomInset - h;

    self.alpha = 1.0;
    self.frame = CGRectMake(x, host.bounds.size.height + 8.0, w, h);
    [host addSubview:self];
    [self setNeedsLayout];
    [self layoutIfNeeded];

    [UIView animateWithDuration:0.26 delay:0.0 usingSpringWithDamping:0.9 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.frame = CGRectMake(x, endY, w, h);
    } completion:nil];
}

- (void)handleOutsideTap:(UITapGestureRecognizer *)recognizer {
    if (self.onOutsideTap) self.onOutsideTap();
}

- (void)dismissAnimated:(BOOL)animated completion:(nullable void (^)(void))completion {
    if (_dismissing) return;
    _dismissing = YES;
    __weak typeof(self) weakSelf = self;
    void (^finish)(void) = ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            if (completion) completion();
            return;
        }
        strongSelf->_dismissing = NO;
        [strongSelf removeFromSuperview];
        [strongSelf->_dimView removeFromSuperview];
        strongSelf->_dimView = nil;
        if (completion) completion();
    };

    if (!animated) {
        finish();
        return;
    }
    CGRect f = self.frame;
    [UIView animateWithDuration:0.2 delay:0.0 options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
        self.frame = CGRectMake(f.origin.x, f.origin.y + f.size.height + 16.0, f.size.width, f.size.height);
    } completion:^(BOOL finished) {
        if (finished) finish();
    }];
}

@end

@interface PlayViewController () <UIGestureRecognizerDelegate> {
    NESCore *_core;
    GameScreenView *_screenView;
    CADisplayLink *_link;

    /// 摇杆（直接挂在 self.view 上）
    NESStickView *_stick;

    /// 按键（直接挂在 self.view 上）
    PadButton *_btnA;
    PadButton *_btnB;
    PadButton *_btnTurboA;
    PadButton *_btnTurboB;
    PadButton *_btnStart;
    PadButton *_btnSelect;

    /// 通道 B：置顶全屏权威输入层（自绘命中，优先级高于所有子视图）
    PadInputLayer *_inputLayer;
    /// 上一次布局尺寸（仅尺寸真正变化时才清空按下态）
    CGSize _lastLayoutSize;
    /// 通道 B：自定义手势识别器
    PadFallbackRecognizer *_fallbackRecognizer;
    /// 通道 B：触摸引用 -> 目标标识（支持多点）
    NSMutableDictionary<NSValue *, NSString *> *_fallbackTargets;
    /// 通道 B：摇杆按下起点（self.view 坐标系）
    CGPoint _fallbackStickOrigin;
    BOOL _fallbackStickActive;

    /// 当前被按住的功能键标识集合（a / b / aturbo / bturbo / start / select）
    NSMutableSet<NSString *> *_heldKeys;
    /// 摇杆当前方向位
    NSInteger _stickMask;
    /// 连发相位与帧计数
    BOOL _turboAPhase;
    BOOL _turboBPhase;
    NSUInteger _turboAFrames;
    NSUInteger _turboBFrames;



    UIView *_padToolBar;
    NSMutableArray<PadToolButton *> *_padToolButtons;
    UIButton *_menuButton;
    UILabel *_hintLabel;
    UILabel *_pauseLabel;

    /// 自定义布局：控件名 -> 归一化中心点（NSValue 包装 CGPoint，范围 0~1）
    NSMutableDictionary<NSString *, NSValue *> *_customCenters;
    /// 单控件尺寸倍率：控件名 -> NSNumber
    NSMutableDictionary<NSString *, NSNumber *> *_keyScales;
    /// 摇杆半径的归一化保存值（相对 MIN(宽,高)，0 表示未保存）
    CGFloat _stickRadiusNormalized;

    /// 布局编辑模式
    BOOL _layoutEditing;
    /// 编辑模式下选中的控件下标（NSNotFound 表示未选中）
    NSInteger _selectedPadIndex;
    /// 编辑模式工具条
    UIView *_layoutBar;
    UISegmentedControl *_sizeSegmented;

    BOOL _paused;
    BOOL _smooth;
    BOOL _muted;
    BOOL _romReady;

    NSString *_savePath;          // 电池存档
    NSString *_saveKey;           // 即时存档文件名前缀

    double _padScale;             // 手柄缩放（0.75 / 1.0 / 1.25 / 1.5）
    BOOL _autoSaveEnabled;        // 自动存档开关
    NSUInteger _frameCount;       // 自动存档计时（帧）
    NSUInteger _autoSaveFrameInterval;
    BOOL _autoSaveWarned;

    NSUInteger _tipToken;

    /// AB 组合键（一次按下同时置位 A 与 B）
    PadButton *_btnAB;
    /// 摇杆起点：按手指 ref 分别记录，避免多指共用单一起点导致方向乱跳
    NSMutableDictionary<NSValue *, NSValue *> *_stickOrigins;
    /// 自绘存档面板（每槽「读」「存」直连）
    UIView *_savePanel;

    // ---- 变速（0.5 ~ 4.0 共 8 档）----
    /// 当前档位下标（0 ~ 7）
    NSInteger _speedIndex;
    /// 表驱动累加器：每 tick 累加当前倍速，跨帧保留余量
    double _speedAcc;
    /// 3 倍速以上上屏节流时间戳
    CFTimeInterval _lastPresentTime;
    /// 高倍速 tick 超时计数（连续超时自动降档）
    NSUInteger _slowTickCount;
    /// 自动存档真实时间基准
    CFTimeInterval _lastAutoSaveTime;

    // ---- 透明度 / 大小 / 排布预设 ----
    /// 模拟按键透明度（0.15 ~ 1.0）
    CGFloat _padOpacity;
    /// 是否已隐藏全部模拟按键（摇杆 + AB 等功能键）
    BOOL _padAllHidden;
    /// 按键显隐表（摇杆 + 手柄键 + 快捷按键，name -> @(hidden)）
    NSMutableDictionary<NSString *, NSNumber *> *_padHiddenMap;
    /// 当前排布预设（classic / compact）
    NSString *_padPreset;

    // ---- 快捷按键面板 ----
    /// 快捷按钮（独立数组，不并入 padButtons，避免破坏手柄键下标映射）
    NSMutableArray<PadButton *> *_quickButtons;
    /// 快捷按钮显示开关
    NSMutableDictionary<NSString *, NSNumber *> *_quickVisible;
    /// 快捷按钮自定义位置（归一化中心点）
    NSMutableDictionary<NSString *, NSValue *> *_quickCenters;
    /// 快捷按钮自定义尺寸倍率
    NSMutableDictionary<NSString *, NSNumber *> *_quickScales;
    /// 快捷按键开关面板
    UIView *_quickPanel;
    /// 通用自绘调节面板（透明度 / 按键大小）
    UIView *_tunePanel;
    UISlider *_padScaleSlider;
    UISlider *_keyScaleSlider;
    UILabel *_padScaleValueLabel;
    UILabel *_keyScaleValueLabel;
    /// 批次十九：暂停来源位（玻璃面板 / 存档槽 / 布局编辑 / 外部）
    NSUInteger _pauseSources;
    /// 批次十九：底排菜单玻璃面板
    NESGlassPanelView *_glassPanel;
    UILabel *_glassOpacityValueLabel;
    UILabel *_glassSpeedValueLabel;
    /// 批次44：面板高度受限时的行距压缩系数（1.0 表示不压缩）
    CGFloat _glassRowScale;
    UILabel *_glassAutoSaveValueLabel;
}

// 通道 B 回调（由 PadFallbackRecognizer 调用）
- (void)fallbackTouchBeganAtPoint:(CGPoint)point ref:(NSValue *)ref;
- (void)fallbackTouchMovedAtPoint:(CGPoint)point ref:(NSValue *)ref;
- (void)fallbackTouchEndedWithRef:(NSValue *)ref;
- (void)fallbackTouchCancelledWithRef:(NSValue *)ref;
- (void)fallbackReset;


// 摇杆半屏响应区与多指起点（本次改造新增）
- (BOOL)isPointInStickZone:(CGPoint)point;
- (BOOL)hasActiveStickRefExcluding:(nullable NSValue *)ref;
- (CGPoint)normalizedStickOffset:(CGPoint)delta;
- (CGPoint)stickFixedCenterPoint;

// 自绘存档面板
- (void)showSaveSlotsPanel;
- (void)showSaveSlotsPanelPreferRead:(BOOL)preferRead;
- (void)closeSaveSlotsPanel;
- (NSString *)savePanelPathForTag:(NSInteger)tag;
- (void)savePanelReadTapped:(UIButton *)sender;
- (void)savePanelWriteTapped:(UIButton *)sender;
- (void)savePanelCloseTapped:(UIButton *)sender;
- (NSString *)quickStatePath;

// 变速（0.5 ~ 4.0 共 8 档）
- (double)currentSpeed;
- (void)loadSpeedPreference;
- (void)setSpeedIndex:(NSInteger)index announce:(BOOL)announce;
- (void)presentSpeedMenu;

// 透明度与大小无级调节
- (void)loadPadOpacityPreference;
- (void)applyPadOpacity:(CGFloat)opacity;
- (void)applyPadAllHidden:(BOOL)hidden;
- (NSArray<NSString *> *)hidePadControlNames;
- (NSArray<NSString *> *)hidePadToggleNames;
- (NSString *)hidePadToggleTitle:(NSString *)name;
- (BOOL)defaultHiddenForControl:(NSString *)name;
- (BOOL)isPadControlHidden:(NSString *)name;
- (void)setPadControlHidden:(BOOL)hidden forName:(NSString *)name;
- (void)loadPadHidePreferences;
- (void)persistPadHideMap;
- (void)applyPadVisibility;
- (void)padToggleTapped:(UIButton *)sender;
- (void)applyPadScaleContinuous:(double)scale persist:(BOOL)persist;
- (void)showPadOpacityPanel;
- (void)showPadLayoutPanel;
- (void)showKeySizePanel;
- (void)showSpeedPanel;
- (void)keySizeTargetTapped:(UIButton *)sender;
- (void)speedSliderChanged:(UISlider *)slider;
- (void)padSizeResetTapped:(UIButton *)sender;
- (void)padPresetClassicButtonTapped:(UIButton *)sender;
- (void)padPresetCompactButtonTapped:(UIButton *)sender;
- (void)enterLayoutFromTunePanel:(UIButton *)sender;
- (void)closeTunePanel;
- (void)padOpacitySliderChanged:(UISlider *)slider;
- (void)padOpacitySliderCommitted:(UISlider *)slider;
- (void)padScaleSliderChanged:(UISlider *)slider;
- (void)padScaleSliderCommitted:(UISlider *)slider;
- (void)keyScaleSliderChanged:(UISlider *)slider;
- (void)keyScaleSliderCommitted:(UISlider *)slider;
- (void)refreshTunePanelLabels;

// 排布预设
- (void)applyPadPreset:(NSString *)preset;
- (CGFloat)clampedOpacity:(CGFloat)opacity;
- (void)handlePresetTapped;
- (void)handlePresetClassicTapped;
- (void)handlePresetCompactTapped;

// 快捷按键面板
- (void)buildQuickButtons;
- (void)loadQuickPreferences;
- (void)refreshQuickButtonsVisibility;
- (void)layoutQuickButtons;
- (nullable PadButton *)quickButtonAtPoint:(CGPoint)point;
- (nullable NSString *)quickKeyForButton:(nullable PadButton *)button;
/// 批次44：判断某个持久化键是否仍是受支持的快捷按键（speeddown 已删除）
- (BOOL)isQuickKeySupported:(NSString *)key;
- (void)triggerQuickActionForKey:(NSString *)key;
- (void)quickSaveDirect;
- (void)quickLoadDirect;
- (void)persistQuickCenterForButton:(PadButton *)button;
- (void)showQuickButtonsPanel;
- (void)closeQuickPanel;
- (void)quickPanelCloseTapped:(UIButton *)sender;

// 私有实现（统一在此声明，确保调用点拿到真实返回类型）
- (void)viewDidLoad;
- (void)viewDidAppear:(BOOL)animated;
- (void)viewDidLayoutSubviews;
- (void)dealloc;
- (BOOL)prefersStatusBarHidden;
- (BOOL)prefersHomeIndicatorAutoHidden;
- (UIInterfaceOrientationMask)supportedInterfaceOrientations;
- (BOOL)shouldAutorotate;
- (void)loadPreferences;
- (void)loadPadLayoutPreferences;
- (double)normalizedScale:(double)value;
- (void)applyPadScale:(double)scale;
- (void)setAutoSaveEnabled:(BOOL)enabled;
- (void)buildPadControls;
- (void)buildMenuButton;
- (void)buildLabels;
- (void)layoutPadControls;
- (void)buildPadTools;
- (void)layoutPadTools;
- (void)refreshPadToolIcons;
- (CGFloat)padToolIconSide;
- (CGFloat)padToolHitSide;
- (NSString *)padToolIconNameForIndex:(NSInteger)index;
- (BOOL)isDayTheme;
- (void)loadMutedPreference;
- (void)setMuted:(BOOL)muted announce:(BOOL)announce;
- (void)padToolTapped:(PadToolButton *)sender;
- (void)padHideAllTapped:(UIButton *)sender;
- (UIFont *)titleFontForControlNamed:(NSString *)name side:(CGFloat)side;
- (void)enforceViewOrder;
- (NSString *)resolveROMPath;
- (void)loadGame;
- (NSString *)documentsDirectory;
- (NSString *)statePathForSlot:(NSInteger)slot;
- (NSString *)autoStatePath;
- (NSString *)describeTimeForPath:(nullable NSString *)path;
- (BOOL)saveStateToPath:(nullable NSString *)path;
- (BOOL)loadStateFromPath:(nullable NSString *)path;
- (void)startLoop;
- (void)stopLoop;
- (void)tick;
- (void)advanceTurboIfNeeded;
- (void)performAutoSave;
- (void)handleResignActive;
- (void)handleBecomeActive;
- (void)setPaused:(BOOL)paused;
- (void)saveBattery;
- (NSArray<PadButton *> *)padButtons;
- (NSArray<UIView *> *)padControls;
- (nullable NSString *)nameForPadButton:(nullable PadButton *)button;
- (void)setHeld:(BOOL)held forKey:(nullable NSString *)key;
- (void)updateOutputForKey:(NSString *)key;
- (void)applyStickMask:(NSInteger)mask;
- (BOOL)isPointInInteractiveChrome:(CGPoint)point;
- (void)syncTouchesFromEvent:(UIEvent *)event;
- (void)authoritativeTouchBeganAtPoint:(CGPoint)point ref:(nullable NSValue *)ref;
- (void)authoritativeTouchMovedAtPoint:(CGPoint)point ref:(nullable NSValue *)ref;
- (void)authoritativeTouchEndedWithRef:(nullable NSValue *)ref;
- (void)releaseAllPadButtons;
- (nullable PadButton *)padButtonAtPoint:(CGPoint)point;
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer;
- (void)showMenu;
- (void)presentGlassPanel;
- (void)dismissGlassPanelAndResume:(BOOL)resume;
- (CGFloat)buildGlassPanelContentWithWidth:(CGFloat)width;
- (void)applyGlassChromeToPanel:(UIView *)panel;
- (UIButton *)glassTextButtonTitle:(NSString *)title color:(UIColor *)color;
- (UILabel *)glassLabelWithText:(NSString *)text color:(UIColor *)color size:(CGFloat)size weight:(UIFontWeight)weight;
- (void)glassOptionTapped:(UIButton *)sender;
- (void)glassOpacityChanged:(UISlider *)slider;
- (void)glassOpacityCommitted:(UISlider *)slider;
- (void)glassSpeedChanged:(UISlider *)slider;
- (void)glassRestartTapped:(UIButton *)sender;
- (void)glassExitTapped:(UIButton *)sender;
- (void)acquirePauseSource:(NESPauseSource)source;
- (void)releasePauseSource:(NESPauseSource)source;
- (void)refreshPauseLabelState;
- (void)refreshGlassPanelDynamicLabels;
- (void)presentSheet:(UIAlertController *)sheet attempt:(NSInteger)attempt;
- (void)presentMainMenu;
- (void)presentSlotListMenu;
- (void)presentSlotActionMenuForSlot:(NSInteger)slot;
- (CGFloat)keyScaleForName:(NSString *)name;
- (NSInteger)sizeOptionIndexForName:(NSString *)name;
- (void)persistControlCenterAtIndex:(NSInteger)index;
- (void)persistKeyScale:(CGFloat)scale forName:(NSString *)name;
- (void)enterLayoutEditMode;
- (void)exitLayoutEditMode;
- (void)buildLayoutBar;
- (void)selectPadControlAtIndex:(NSInteger)index;
- (void)handleSizeSegmentChanged:(UISegmentedControl *)seg;
- (void)handleResetLayoutTapped;
- (void)handleLayoutDoneTapped;
- (void)showHint:(NSString *)text;
- (void)flashTip:(NSString *)text resumeAfter:(BOOL)resume;

@end

NS_ASSUME_NONNULL_END

#pragma mark - 全屏权威输入层实现

@implementation PadInputLayer

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.clearsContextBeforeDrawing = NO;
        self.userInteractionEnabled = YES;
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    return self;
}

/// 自己承接命中：只要点在自身上，就由本层统一分发；
/// 落在交互控件（菜单 / 工具条 / 底排五图标）区域时返回 nil，让父视图继续命中下层控件。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha <= 0.01) {
        return nil;
    }
    if (!CGRectContainsPoint(self.bounds, point)) {
        return nil;
    }
    if (self.passthroughFilter && self.passthroughFilter(point)) {
        return nil;
    }
    return self;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha <= 0.01) {
        return NO;
    }
    return CGRectContainsPoint(self.bounds, point);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    PlayViewController *controller = self.controller;
    if (!controller) return;
    [controller syncTouchesFromEvent:event];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    PlayViewController *controller = self.controller;
    if (!controller) return;
    [controller syncTouchesFromEvent:event];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    PlayViewController *controller = self.controller;
    if (!controller) return;
    [controller syncTouchesFromEvent:event];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    PlayViewController *controller = self.controller;
    if (!controller) return;
    [controller syncTouchesFromEvent:event];
}

@end

@implementation NESStickView {
    /// 当前跟踪的手指（松手时立即置 nil，不长期持有）
    UITouch *_activeTouch;
    /// 按下点（自身坐标系）——摇杆头偏移的起点
    CGPoint _origin;
    /// 手指相对按下点的原始偏移（死区与方向判定用它）
    CGPoint _rawOffset;
    BOOL _pressed;

    BOOL _dragging;
    BOOL _didMove;
    CGPoint _dragStartPoint;
    CGPoint _dragStartCenter;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.contentMode = UIViewContentModeRedraw;
        self.userInteractionEnabled = YES;
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        _radius = 60.0;
        _knobOffset = CGPointZero;
        _rawOffset = CGPointZero;
        _inputEnabled = YES;
        _editingLayout = NO;
        _selectedInEditing = NO;
    }
    return self;
}

- (void)setRadius:(CGFloat)radius {
    if (fabs(radius - _radius) < 0.01) {
        _radius = radius;
        return;
    }
    _radius = radius;
    [self setNeedsDisplay];
}

- (void)setSelectedInEditing:(BOOL)selectedInEditing {
    if (_selectedInEditing == selectedInEditing) return;
    _selectedInEditing = selectedInEditing;
    [self setNeedsDisplay];
}

- (void)setEditingLayout:(BOOL)editingLayout {
    if (_editingLayout == editingLayout) return;
    _editingLayout = editingLayout;
    _dragging = NO;
    if (editingLayout) {
        [self releaseIfNeeded];
    } else {
        self.selectedInEditing = NO;
    }
    [self setNeedsDisplay];
}

- (void)setInputEnabled:(BOOL)inputEnabled {
    _inputEnabled = inputEnabled;
    if (!inputEnabled) {
        [self releaseIfNeeded];
    }
}

- (CGFloat)maxKnobRadius {
    CGFloat r = _radius * 0.58;   // R - 头半径(0.42R)
    return MAX(10.0, r);
}

#pragma mark 方向判定

+ (NSInteger)directionMaskForOffset:(CGPoint)offset radius:(CGFloat)radius {
    CGFloat R = radius > 1.0 ? radius : 1.0;
    CGFloat dead = R * 0.25;
    CGFloat d = (CGFloat)sqrt((double)(offset.x * offset.x + offset.y * offset.y));
    if (d < dead) return 0;

    double ang = atan2((double)(-offset.y), (double)offset.x) * 180.0 / M_PI;   // 0°=右，90°=上
    if (ang < 0.0) ang += 360.0;

    NSInteger sector = (NSInteger)floor((ang + 22.5) / 45.0) % 8;
    switch (sector) {
        case 0: return kNESDirRight;
        case 1: return kNESDirUp | kNESDirRight;
        case 2: return kNESDirUp;
        case 3: return kNESDirUp | kNESDirLeft;
        case 4: return kNESDirLeft;
        case 5: return kNESDirDown | kNESDirLeft;
        case 6: return kNESDirDown;
        case 7: return kNESDirDown | kNESDirRight;
        default: return 0;
    }
}

- (void)emitMask {
    NSInteger mask = [NESStickView directionMaskForOffset:_rawOffset radius:_radius];
    if (self.onDirectionMask) {
        self.onDirectionMask(mask);
    }
}

#pragma mark 触摸

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {

    UITouch *touch = touches.anyObject;
    if (_editingLayout) {
        [self beginDragWithTouch:touch];
        return;
    }
    if (!_inputEnabled || !touch) return;
    if (_activeTouch && ![_activeTouch isEqual:touch]) return;   // 只跟第一根手指

    CGPoint press = [touch locationInView:self];
    CGPoint mid = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    CGFloat dx = press.x - mid.x;
    CGFloat dy = press.y - mid.y;
    CGFloat dist = (CGFloat)sqrt((double)(dx * dx + dy * dy));
    if (dist > _radius + 6.0) return;   // 只接受底圈范围内的按下，避免方形四角误触

    _activeTouch = touch;
    _origin = press;
    _rawOffset = CGPointZero;
    _knobOffset = CGPointZero;
    _pressed = YES;
    [self setNeedsDisplay];
    [self emitMask];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_editingLayout) {
        UITouch *touch = touches.anyObject;
        if (_dragging && touch) [self moveDragWithTouch:touch];
        return;
    }
    if (!_inputEnabled) return;

    for (UITouch *touch in touches) {
        if (_activeTouch && [touch isEqual:_activeTouch]) {
            [self updateWithTouch:touch];
            break;
        }
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_editingLayout) {
        [self endDrag];
        return;
    }
    for (UITouch *touch in touches) {
        if (_activeTouch && [touch isEqual:_activeTouch]) {
            [self releaseIfNeeded];
            break;
        }
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_editingLayout) {
        [self endDrag];
        return;
    }
    [self releaseIfNeeded];
}

- (void)updateWithTouch:(UITouch *)touch {
    CGPoint p = [touch locationInView:self];
    CGPoint delta = CGPointMake(p.x - _origin.x, p.y - _origin.y);
    _rawOffset = delta;

    CGFloat maxR = [self maxKnobRadius];
    CGFloat d = (CGFloat)sqrt((double)(delta.x * delta.x + delta.y * delta.y));
    CGPoint off = delta;
    if (d > maxR && d > 0.0001) {
        off.x = delta.x * maxR / d;
        off.y = delta.y * maxR / d;
    }
    _knobOffset = off;
    [self setNeedsDisplay];
    [self emitMask];
}

- (void)applyExternalOffset:(CGPoint)offset pressed:(BOOL)pressed {
    CGFloat maxOffset = [self maxKnobRadius];
    if (maxOffset <= 0.0) {
        maxOffset = 1.0;
    }

    CGPoint clamped = offset;
    CGFloat length = sqrt(offset.x * offset.x + offset.y * offset.y);
    if (length > maxOffset) {
        CGFloat k = maxOffset / length;
        clamped = CGPointMake(offset.x * k, offset.y * k);
    }

    _knobOffset = clamped;
    _pressed = pressed;
    [self setNeedsDisplay];
}

- (void)releaseIfNeeded {
    BOOL had = (_activeTouch != nil) || _pressed ||
               fabs(_knobOffset.x) > 0.01 || fabs(_knobOffset.y) > 0.01;
    _activeTouch = nil;
    _pressed = NO;
    _dragging = NO;
    _rawOffset = CGPointZero;
    _knobOffset = CGPointZero;
    [self setNeedsDisplay];
    if (had && self.onDirectionMask) {
        self.onDirectionMask(0);   // 松手必定释放全部方向键
    }
}

- (BOOL)containsGlobalPoint:(CGPoint)point {
    if (!self.superview) return NO;
    CGPoint local = [self convertPoint:point fromView:self.superview];
    CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    CGFloat dx = local.x - c.x;
    CGFloat dy = local.y - c.y;
    CGFloat d = (CGFloat)sqrt((double)(dx * dx + dy * dy));
    return d <= _radius + 6.0;
}

#pragma mark 绘制

- (void)drawRect:(CGRect)rect {
    CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    CGFloat R = _radius > 1.0 ? _radius : MIN(CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds)) * 0.5;
    if (R < 1.0) return;

    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    UIColor *fcGold = [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:1.0];
    UIColor *fcRed = [UIColor colorWithRed:0.760 green:0.118 blue:0.157 alpha:1.0];
    UIColor *fcRedDeep = [UIColor colorWithRed:0.541 green:0.071 blue:0.094 alpha:1.0];
    UIColor *fcCharcoal = [UIColor colorWithRed:0.102 green:0.102 blue:0.118 alpha:1.0];

    CGRect ring = CGRectMake(c.x - R, c.y - R, R * 2.0, R * 2.0);
    UIBezierPath *base = [UIBezierPath bezierPathWithOvalInRect:ring];

    // 底盘：深炭黑径向渐变 + 金色外环，红白机卡带质感
    CGContextSaveGState(ctx);
    [base addClip];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGFloat baseColors[8] = {0.145f, 0.145f, 0.169f, 0.62f, 0.055f, 0.055f, 0.067f, 0.78f};
    CGGradientRef baseGradient = CGGradientCreateWithColorComponents(space, baseColors, NULL, 2);
    CGContextDrawRadialGradient(ctx, baseGradient, c, R * 0.15, c, R, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(baseGradient);
    CGColorSpaceRelease(space);
    CGContextRestoreGState(ctx);

    [fcCharcoal setFill];
    [fcGold setStroke];
    base.lineWidth = 2.0;
    [base stroke];

    // 内侧细环：金线刻度感
    UIBezierPath *inner = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(ring, R * 0.14, R * 0.14)];
    [[fcGold colorWithAlphaComponent:0.32] setStroke];
    inner.lineWidth = 1.0;
    [inner stroke];

    // 四向金色刻度（↑↓←→）
    CGFloat tickLong = R * 0.16;
    CGFloat tickShort = R * 0.055;
    for (NSInteger dir = 0; dir < 4; dir++) {
        CGFloat angle = (CGFloat)dir * (CGFloat)M_PI_2;
        CGPoint outerPoint = CGPointMake(c.x + cos(angle) * (R * 0.86), c.y + sin(angle) * (R * 0.86));
        UIBezierPath *tick = [UIBezierPath bezierPath];
        CGPoint a = CGPointMake(outerPoint.x - sin(angle) * tickShort, outerPoint.y + cos(angle) * tickShort);
        CGPoint b = CGPointMake(outerPoint.x + sin(angle) * tickShort, outerPoint.y - cos(angle) * tickShort);
        [tick moveToPoint:a];
        [tick addLineToPoint:b];
        [tick moveToPoint:outerPoint];
        [tick addLineToPoint:CGPointMake(outerPoint.x - cos(angle) * tickLong, outerPoint.y - sin(angle) * tickLong)];
        tick.lineWidth = 1.6;
        [[fcGold colorWithAlphaComponent:0.45] setStroke];
        [tick stroke];
    }

    // 摇杆头：红金立体球
    CGFloat headR = R * 0.42;
    CGPoint kc = CGPointMake(c.x + _knobOffset.x, c.y + _knobOffset.y);
    CGRect headRect = CGRectMake(kc.x - headR, kc.y - headR, headR * 2.0, headR * 2.0);
    UIBezierPath *knob = [UIBezierPath bezierPathWithOvalInRect:headRect];

    CGContextSaveGState(ctx);
    [knob addClip];
    CGColorSpaceRef space2 = CGColorSpaceCreateDeviceRGB();
    CGFloat headColors[8] = {0.949f, 0.294f, 0.271f, 1.0f, 0.541f, 0.071f, 0.094f, 1.0f};
    CGGradientRef headGradient = CGGradientCreateWithColorComponents(space2, headColors, NULL, 2);
    CGPoint headStart = CGPointMake(kc.x - headR * 0.35, kc.y - headR * 0.45);
    CGPoint headEnd = CGPointMake(kc.x + headR * 0.25, kc.y + headR * 0.75);
    CGContextDrawLinearGradient(ctx, headGradient, headStart, headEnd, 0);
    CGGradientRelease(headGradient);
    CGColorSpaceRelease(space2);
    CGContextRestoreGState(ctx);

    // 杆头高光与按下反馈
    UIBezierPath *gloss = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(kc.x - headR * 0.52,
                                                                            kc.y - headR * 0.62,
                                                                            headR * 0.86,
                                                                            headR * 0.62)];
    [[UIColor colorWithWhite:1.0 alpha:(_pressed ? 0.42 : 0.30)] setFill];
    [gloss fill];

    [( _pressed ? fcRed : fcGold) setStroke];
    knob.lineWidth = _pressed ? 2.4 : 1.6;
    [knob stroke];

    if (_pressed) {
        UIBezierPath *halo = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(headRect, -headR * 0.16, -headR * 0.16)];
        [[fcGold colorWithAlphaComponent:0.35] setStroke];
        halo.lineWidth = 1.2;
        [halo stroke];
    }

    // 编辑模式：虚线边框提示可拖动，选中时金色高亮
    if (_editingLayout) {
        CGFloat inset = R * 0.42;
        CGRect borderRect = CGRectInset(self.bounds, inset, inset);
        UIBezierPath *border = [UIBezierPath bezierPathWithOvalInRect:borderRect];
        CGFloat dashes[2] = {4.0, 3.0};
        [border setLineDash:dashes count:2 phase:0.0];
        border.lineWidth = _selectedInEditing ? 2.0 : 1.0;
        UIColor *borderColor = _selectedInEditing ? fcGold : [UIColor colorWithWhite:1.0 alpha:0.30];
        [borderColor setStroke];
        [border stroke];
    }
}

#pragma mark 编辑模式拖放

- (void)beginDragWithTouch:(nullable UITouch *)touch {
    if (_dragging || !touch || !self.superview) return;
    _dragging = YES;
    _didMove = NO;
    _dragStartPoint = [touch locationInView:self.superview];
    _dragStartCenter = self.center;
    self.selectedInEditing = YES;
    [self.superview bringSubviewToFront:self];
    if (self.onSelectRequested) self.onSelectRequested();
    [self setNeedsDisplay];
}

- (void)moveDragWithTouch:(UITouch *)touch {
    UIView *container = self.superview;
    if (!container) return;

    CGPoint point = [touch locationInView:container];
    CGPoint center = CGPointMake(_dragStartCenter.x + (point.x - _dragStartPoint.x),
                                 _dragStartCenter.y + (point.y - _dragStartPoint.y));

    CGFloat r = _radius + 2.0;
    CGFloat minX = r;
    CGFloat maxX = CGRectGetWidth(container.bounds) - r;
    CGFloat minY = r;
    CGFloat maxY = CGRectGetHeight(container.bounds) - r;

    center.x = (maxX < minX) ? CGRectGetMidX(container.bounds) : MAX(minX, MIN(maxX, center.x));
    center.y = (maxY < minY) ? CGRectGetMidY(container.bounds) : MAX(minY, MIN(maxY, center.y));

    if (!CGPointEqualToPoint(self.center, center)) {
        self.center = center;
        _didMove = YES;
    }
}

- (void)endDrag {
    if (!_dragging) return;
    _dragging = NO;
    if (!_didMove) return;
    if (self.onLayoutChanged) self.onLayoutChanged();
}

@end

@implementation PadFallbackRecognizer

- (instancetype)initWithTarget:(nullable id)target action:(nullable SEL)action {
    self = [super initWithTarget:target action:action];
    if (self) {
        // 不吞触摸、不延迟：通道 A 仍可正常收到同一批触摸
        self.cancelsTouchesInView = NO;
        self.delaysTouchesBegan = NO;
        self.delaysTouchesEnded = NO;
    }
    return self;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        [self.controller fallbackTouchBeganAtPoint:[touch locationInView:self.view]
                                               ref:[NSValue valueWithNonretainedObject:touch]];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        [self.controller fallbackTouchMovedAtPoint:[touch locationInView:self.view]
                                               ref:[NSValue valueWithNonretainedObject:touch]];
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        [self.controller fallbackTouchEndedWithRef:[NSValue valueWithNonretainedObject:touch]];
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        [self.controller fallbackTouchCancelledWithRef:[NSValue valueWithNonretainedObject:touch]];
    }
}

- (void)reset {
    [super reset];
    [self.controller fallbackReset];
}

@end

@implementation PlayViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor blackColor];
    // 根视图必须能同时接收多根手指，否则子视图也无法多点按压
    self.view.userInteractionEnabled = YES;
    self.view.multipleTouchEnabled = YES;
    self.view.exclusiveTouch = NO;

    _paused = NO;
    _smooth = NO;
    _muted = NO;
    _romReady = NO;
    _frameCount = 0;
    _autoSaveWarned = NO;
    _autoSaveFrameInterval = (NSUInteger)(60.0 * kAutoSaveIntervalSeconds);
    _tipToken = 0;

    _stickMask = 0;
    _turboAPhase = NO;
    _turboBPhase = NO;
    _turboAFrames = 0;
    _turboBFrames = 0;
    _stickRadiusNormalized = 0.0;
    _fallbackStickOrigin = CGPointZero;
    _fallbackStickActive = NO;
    _heldKeys = [NSMutableSet set];
    _fallbackTargets = [NSMutableDictionary dictionary];

    _core = [[NESCore alloc] init];

    _screenView = [[GameScreenView alloc] initWithFrame:self.view.bounds];
    _screenView.smoothScaling = NO;
    // 画面视图只负责绘制，不参与触摸命中（避免任何形式的命中拦截）
    _screenView.userInteractionEnabled = NO;
    _screenView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_screenView];

    _customCenters = [NSMutableDictionary dictionary];
    _keyScales = [NSMutableDictionary dictionary];
    _selectedPadIndex = NSNotFound;
    _layoutEditing = NO;

    // 变速 / 透明度 / 排布预设 / 快捷按键：先给安全默认值，再由 loadPreferences 覆盖
    _speedIndex = kSpeedDefaultIndex;
    _speedAcc = 0.0;
    _lastPresentTime = 0.0;
    _slowTickCount = 0;
    _lastAutoSaveTime = CACurrentMediaTime();
    _padOpacity = 1.0;
    _padPreset = kPadPresetClassic;
    _quickButtons = [NSMutableArray array];
    _quickVisible = [NSMutableDictionary dictionary];
    _quickCenters = [NSMutableDictionary dictionary];
    _quickScales = [NSMutableDictionary dictionary];

    // 所有控件直接挂在 self.view 上：不再有任何中间容器参与命中链
    [self buildPadControls];
    [self buildPadTools];
    [self buildQuickButtons];
    [self buildMenuButton];
    [self buildLabels];

    // 通道 B：置顶全屏权威输入层。
    // 它自己按 self.view 绝对坐标做命中（摇杆圆域 / 按键矩形），不经过任何子视图的命中链，
    // 因此不存在"某个视图吞掉触摸"的可能；只有菜单按钮 / 工具条 / 底排五图标区域会放行给下层。
    _inputLayer = [[PadInputLayer alloc] initWithFrame:self.view.bounds];
    _inputLayer.controller = self;
    __weak PlayViewController *weakSelfForInputLayer = self;
    _inputLayer.passthroughFilter = ^BOOL(CGPoint point) {
        __strong PlayViewController *s = weakSelfForInputLayer;
        if (!s) return NO;
        return [s isPointInInteractiveChrome:point];
    };
    [self.view addSubview:_inputLayer];

    [self loadPreferences];
    [self loadMutedPreference];

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *saveName = kSaveFileName;
    if (self.romIdentifier.length > 0) {
        saveName = [self.romIdentifier stringByAppendingPathExtension:@"sav"];
        _saveKey = [self.romIdentifier copy];
    } else {
        _saveKey = @"game";
    }
    _savePath = docs ? [docs stringByAppendingPathComponent:saveName] : nil;

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(handleResignActive) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(handleBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];

    [self loadGame];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];

    // 第二次强制重排：等视图真正上屏后按最终尺寸再算一遍，避免首帧 bounds 未定
    _screenView.frame = self.view.bounds;
    [self layoutPadControls];
    [self layoutPadTools];
    [self refreshPadToolIcons];
    [self enforceViewOrder];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGRect bounds = self.view.bounds;
    _screenView.frame = bounds;
    _inputLayer.frame = bounds;

    UIEdgeInsets inset = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        inset = self.view.safeAreaInsets;
    }

    CGFloat W = bounds.size.width;
    CGFloat margin = 22.0;

    // 摇杆 + 按键：默认布局 + 自定义归一化位置 + 单控件尺寸倍率
    [self layoutPadControls];

    // 底排五图标：随按键大小缩放并居中
    [self layoutPadTools];

    // 菜单按钮（右上）
    _menuButton.frame = CGRectMake(W - inset.right - margin - 64.0, inset.top + 14.0, 64.0, 34.0);

    // 布局编辑工具条（编辑模式下保持屏幕居中）
    if (_layoutBar) {
        CGRect barFrame = _layoutBar.frame;
        barFrame.origin.x = (W - barFrame.size.width) * 0.5;
        barFrame.origin.y = inset.top + 12.0;
        _layoutBar.frame = barFrame;
    }

    _hintLabel.frame = CGRectInset(bounds, 60.0, 60.0);
    _pauseLabel.frame = bounds;

    [self enforceViewOrder];

    // 仅在屏幕尺寸真正变化时清空按下态：避免常规布局回调把正按住的键误复位
    if (!CGSizeEqualToSize(_lastLayoutSize, bounds.size)) {
        _lastLayoutSize = bounds.size;
        [self releaseAllPadButtons];
        [_core releaseAllButtons];
    }

    [self layoutQuickButtons];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_link) {
        [_link invalidate];
        _link = nil;
    }
    [self saveBattery];
    if (_autoSaveEnabled) {
        [self performAutoSave];
    }
    [_core unload];
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}

- (BOOL)shouldAutorotate {
    return NO;
}

#pragma mark - 偏好设置

- (void)loadPreferences {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    double savedScale = [defaults doubleForKey:kPrefPadScale];
    _padScale = [self normalizedScale:savedScale];

    if ([defaults objectForKey:kPrefAutoSave] == nil) {
        _autoSaveEnabled = YES;   // 默认开启
    } else {
        _autoSaveEnabled = [defaults boolForKey:kPrefAutoSave];
    }

    // 排布预设（classic / compact），缺省经典家用机
    NSString *preset = [defaults stringForKey:kPrefPadPreset];
    _padPreset = [preset isEqualToString:kPadPresetCompact] ? kPadPresetCompact : kPadPresetClassic;

    // 自定义布局与单控件尺寸
    [self loadPadLayoutPreferences];
    // 透明度、变速档位、快捷按键
    [self loadPadOpacityPreference];
    [self loadSpeedPreference];
    [self loadQuickPreferences];

    // 透明度立即作用到所有模拟按键
    [self applyPadOpacity:_padOpacity];

    // 全部按键的隐藏状态
    if (!_quickVisible) _quickVisible = [NSMutableDictionary dictionary];
    [self applyPadAllHidden:[[NSUserDefaults standardUserDefaults] boolForKey:kPrefPadHiddenAll]];
}

/// 读取自定义位置（含摇杆半径）与单控件尺寸
- (void)loadPadLayoutPreferences {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    NSDictionary *layout = [defaults dictionaryForKey:kPrefPadLayout];
    if ([layout isKindOfClass:[NSDictionary class]]) {
        [layout enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            if (![key isKindOfClass:[NSString class]]) return;
            if (![value isKindOfClass:[NSString class]]) return;

            NSArray<NSString *> *parts = [(NSString *)value componentsSeparatedByString:@","];
            if (parts.count < 2) return;

            double nx = [parts[0] doubleValue];
            double ny = [parts[1] doubleValue];
            if (nx <= 0.0 || nx >= 1.0 || ny <= 0.0 || ny >= 1.0) return;

            self->_customCenters[(NSString *)key] = [NSValue valueWithCGPoint:CGPointMake(nx, ny)];

            if (parts.count >= 3 && [(NSString *)key isEqualToString:kPadStickName]) {
                double r = [parts[2] doubleValue];
                if (r > 0.02 && r < 0.90) {
                    self->_stickRadiusNormalized = (CGFloat)r;
                }
            }
        }];
    }

    NSDictionary *sizes = [defaults dictionaryForKey:kPrefPadKeySize];
    if ([sizes isKindOfClass:[NSDictionary class]]) {
        [sizes enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            if (![key isKindOfClass:[NSString class]]) return;

            double v = [value doubleValue];
            if (v <= 0.1) return;

            self->_keyScales[(NSString *)key] = [NSNumber numberWithDouble:v];
        }];
    }
}

/// 连续倍率：clamp 到 [0.45, 1.60] 并量化到 0.05 步进（无级调节，不再吸附四挡）
- (double)normalizedScale:(double)value {
    if (!isfinite(value) || value <= 0.1) return 1.0;

    double v = value;
    if (v < (double)kPadScaleMin) v = (double)kPadScaleMin;
    if (v > (double)kPadScaleMax) v = (double)kPadScaleMax;

    double snapped = floor(v / (double)kPadScaleStep + 0.5) * (double)kPadScaleStep;
    if (snapped < (double)kPadScaleMin) snapped = (double)kPadScaleMin;
    if (snapped > (double)kPadScaleMax) snapped = (double)kPadScaleMax;
    return snapped;
}

- (void)applyPadScale:(double)scale {
    [self applyPadScaleContinuous:scale persist:YES];
}

- (void)setAutoSaveEnabled:(BOOL)enabled {
    _autoSaveEnabled = enabled;
    _frameCount = 0;
    _autoSaveWarned = NO;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:enabled forKey:kPrefAutoSave];
    [defaults synchronize];
}


#pragma mark - 界面构建

/// 建立摇杆与 A / B / A＋ / B＋ / 开始 / 选择，全部直接挂在 self.view 上
- (void)buildPadControls {
    _stick = [[NESStickView alloc] initWithFrame:CGRectMake(0.0, 0.0, 120.0, 120.0)];

    _btnA = [PadButton buttonWithShape:PadButtonShapeCircle];
    _btnB = [PadButton buttonWithShape:PadButtonShapeCircle];
    _btnTurboA = [PadButton buttonWithShape:PadButtonShapeCircle];
    _btnTurboB = [PadButton buttonWithShape:PadButtonShapeCircle];
    _btnStart = [PadButton buttonWithShape:PadButtonShapeRoundedRect];
    _btnSelect = [PadButton buttonWithShape:PadButtonShapeRoundedRect];

    _btnA.titleLabel.text = @"A";
    _btnB.titleLabel.text = @"B";
    _btnTurboA.titleLabel.text = @"A＋";
    _btnTurboB.titleLabel.text = @"B＋";
    _btnStart.titleLabel.text = @"开始";
    _btnSelect.titleLabel.text = @"选择";

    // 批次44：手柄区旧「开始 / 选择」不再显示，SELECT / START 只保留底排玻璃胶囊这一条入口。
    // 不能删除这两个对象——_padButtons 与 kPadButtonNames[7] 按序对应，删对象会让 start/select/ab 全部错位，
    // 这里只做"隐藏 + 不接收输入"，对象仍在，索引关系不变。
    _btnStart.hidden = YES;
    _btnStart.inputEnabled = NO;
    _btnSelect.hidden = YES;
    _btnSelect.inputEnabled = NO;

    // 连发键外观与普通键区分：虚线描边 + 角标
    _btnTurboA.emphasized = YES;
    _btnTurboB.emphasized = YES;

    _btnStart.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    _btnSelect.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];

    __weak PlayViewController *weakSelf = self;

    // 摇杆：方向位直接映射到 Up/Down/Left/Right 四个核心按键
    _stick.inputEnabled = !_paused;
    _stick.onDirectionMask = ^(NSInteger mask) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s applyStickMask:mask];
    };
    _stick.onSelectRequested = ^{
        __strong PlayViewController *s = weakSelf;
        if (s) [s selectPadControlAtIndex:0];
    };
    _stick.onLayoutChanged = ^{
        __strong PlayViewController *s = weakSelf;
        if (s) [s persistControlCenterAtIndex:0];
    };
    [self.view addSubview:_stick];

    NSArray<PadButton *> *all = [self padButtons];
    for (NSUInteger i = 0; i < all.count; i++) {
        PadButton *button = all[i];
        NSString *name = kPadButtonNames[i];

        button.inputEnabled = !_paused;
        // 按下 / 抬起只回调状态，核心由 VC 实时读取，按键不持有核心快照
        button.onPressChanged = ^(BOOL pressed) {
            __strong PlayViewController *s = weakSelf;
            if (s) [s setHeld:pressed forKey:name];
        };
        button.onSelectRequested = ^{
            __strong PlayViewController *s = weakSelf;
            if (s) [s selectPadControlAtIndex:(NSInteger)(i + 1)];
        };
        button.onLayoutChanged = ^{
            __strong PlayViewController *s = weakSelf;
            if (s) [s persistControlCenterAtIndex:(NSInteger)(i + 1)];
        };

        [self.view addSubview:button];
    }


    // AB 组合键：一次按下同时置位 A 与 B，支持与摇杆及其他按键多指同按
    if (!_btnAB) {
        _btnAB = [PadButton buttonWithShape:PadButtonShapeCircle];
        _btnAB.tag = 6;
        _btnAB.inputEnabled = YES;
        _btnAB.titleLabel.text = @"AB";
        _btnAB.titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.97];
        __weak PlayViewController *weakAB = self;
        _btnAB.onPressChanged = ^(BOOL pressed) {
            __strong PlayViewController *strongSelf = weakAB;
            if (!strongSelf) return;
            [strongSelf setHeld:pressed forKey:@"ab"];
        };
        _btnAB.onSelectRequested = ^{
            __strong PlayViewController *strongSelf = weakAB;
            if (!strongSelf) return;
            [strongSelf selectPadControlAtIndex:7];
        };
        _btnAB.onLayoutChanged = ^{
            __strong PlayViewController *strongSelf = weakAB;
            if (!strongSelf) return;
            [strongSelf persistControlCenterAtIndex:7];
        };
        [self.view addSubview:_btnAB];
    }

    // 统一按键配色角色（供 PadButton 自绘取色）与文字颜色
    NSArray<PadButton *> *tintButtons = [self padButtons];
    for (NSUInteger ti = 0; ti < tintButtons.count; ti++) {
        PadButton *tb = tintButtons[ti];
        tb.tag = (NSInteger)ti;
        tb.titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.97];
    }
}

- (void)buildMenuButton {
    _menuButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_menuButton setTitle:@"菜单" forState:UIControlStateNormal];
    [_menuButton setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.85] forState:UIControlStateNormal];
    _menuButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    _menuButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    _menuButton.layer.cornerRadius = 16.0;
    _menuButton.layer.borderWidth = 1.0;
    _menuButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    [_menuButton addTarget:self action:@selector(showMenu) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_menuButton];
}

- (void)buildLabels {
    _hintLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    _hintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    _hintLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    _hintLabel.numberOfLines = 0;
    _hintLabel.hidden = YES;
    [self.view addSubview:_hintLabel];

    _pauseLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _pauseLabel.text = @"已暂停";
    _pauseLabel.textAlignment = NSTextAlignmentCenter;
    _pauseLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    _pauseLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
    _pauseLabel.hidden = YES;
    [self.view addSubview:_pauseLabel];
}

#pragma mark - 布局

/// 所有控件按 self.view.bounds 绝对坐标重排（无中间容器）
- (void)layoutPadControls {
    CGRect bounds = self.view.bounds;
    CGFloat W = bounds.size.width;
    CGFloat H = bounds.size.height;
    if (W <= 1.0 || H <= 1.0) return;

    UIEdgeInsets inset = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        inset = self.view.safeAreaInsets;
    }

    CGFloat margin = 22.0;
    // 批次十九：底排改七项并真正贴底，摇杆与 A/B 需完整让出底排高度（命中区 + 底部间距），
    // 旧值 0.55 倍只让出一半，贴底后会被底排压住
    CGFloat toolLift = [self padToolHitSide] + 12.0;
    BOOL compactPreset = [_padPreset isEqualToString:kPadPresetCompact];

    CGFloat baseSide = MIN(H * 0.30, 104.0);
    // 硬下限：允许无级缩到 28pt（原 56pt），配合 0.45 倍率仍 >= 24pt 可视面积
    if (baseSide < 28.0) baseSide = 28.0;

    CGFloat side = baseSide * (CGFloat)_padScale;
    CGFloat maxSide = MIN(W * 0.19, H * 0.26);
    if (maxSide > 44.0 && side > maxSide) side = maxSide;
    if (side < 24.0) side = 24.0;

    CGFloat minEdge = MIN(W, H);

    // ---- 摇杆 ----
    CGFloat stickFactor = [self keyScaleForName:kPadStickName];
    // 经典家用机 0.98 -> 0.82；掌机紧凑再收到 0.17 屏短边
    CGFloat radius = baseSide * (compactPreset ? 0.62 : 0.82) * (CGFloat)_padScale * stickFactor;
    if (compactPreset) {
        radius = minEdge * 0.17 * (CGFloat)_padScale * stickFactor;
    }
    if (_stickRadiusNormalized > 0.0) {
        radius = _stickRadiusNormalized * minEdge;
    }
    CGFloat maxRadius = MIN(W * 0.24, H * 0.44);
    if (radius > maxRadius) radius = maxRadius;
    // 摇杆半径硬下限 30pt（原 46pt）
    if (radius < 30.0) radius = 30.0;

    CGPoint stickCenter = CGPointMake(inset.left + margin + radius, H - inset.bottom - margin - radius - toolLift);
    NSValue *stickCustom = _customCenters[kPadStickName];
    if (stickCustom) {
        CGPoint n = stickCustom.CGPointValue;
        stickCenter = CGPointMake(n.x * W, n.y * H);
    }
    stickCenter.x = MAX(radius, MIN(W - radius, stickCenter.x));
    stickCenter.y = MAX(radius, MIN(H - radius, stickCenter.y));

    _stick.radius = radius;
    _stick.bounds = CGRectMake(0.0, 0.0, radius * 2.0, radius * 2.0);
    _stick.center = stickCenter;

    // ---- 按键默认位置（AB 居右下，开始/选择居中偏下）----
    CGFloat by = H - inset.bottom - margin - side * 0.62 - toolLift;
    CGFloat bx = W - inset.right - margin - side * 0.62;

    // 预设差异：经典家用机 A 斜向 1.02s / 0.55s；掌机紧凑更贴近、开始选择更低
    CGFloat abDx = compactPreset ? 1.00 : 1.02;
    CGFloat abDy = compactPreset ? 0.72 : 0.55;
    CGPoint aCenter = CGPointMake(bx - side * abDx, by - side * abDy);

    CGPoint defaultCenters[6];
    CGSize baseSizes[6];

    defaultCenters[0] = aCenter;                                           // A
    baseSizes[0] = CGSizeMake(side, side);
    defaultCenters[1] = CGPointMake(bx, by);                               // B
    baseSizes[1] = CGSizeMake(side, side);
    defaultCenters[2] = CGPointMake(aCenter.x + side * 0.12, aCenter.y - side * 1.08);  // A＋
    baseSizes[2] = CGSizeMake(side * 0.70, side * 0.70);
    defaultCenters[3] = CGPointMake(bx + side * 0.12, by - side * 1.08);                              // B＋
    baseSizes[3] = CGSizeMake(side * 0.70, side * 0.70);

    // 批次十九：底排交给七项工具条，select / start 上移到工具条之上居中
    CGFloat midY = H - inset.bottom - 8.0 - [self padToolHitSide] - 6.0 - side * (compactPreset ? 0.28 : 0.32);
    CGFloat midDx = side * (compactPreset ? 0.54 : 0.68);
    defaultCenters[4] = CGPointMake(W * 0.5 + midDx, midY);          // 开始
    baseSizes[4] = CGSizeMake(side * 1.16, side * 0.62);
    defaultCenters[5] = CGPointMake(W * 0.5 - midDx, midY);          // 选择
    baseSizes[5] = CGSizeMake(side * 1.16, side * 0.62);

    NSArray<PadButton *> *buttons = [self padButtons];
    for (NSUInteger i = 0; i < buttons.count && i < 6; i++) {
        PadButton *button = buttons[i];
        NSString *name = kPadButtonNames[i];

        CGFloat factor = [self keyScaleForName:name];
        CGSize size = CGSizeMake(baseSizes[i].width * factor, baseSizes[i].height * factor);
        CGPoint center = defaultCenters[i];

        NSValue *custom = _customCenters[name];
        if (custom) {
            CGPoint n = custom.CGPointValue;
            center = CGPointMake(n.x * W, n.y * H);
        }

        CGFloat halfW = size.width * 0.5;
        CGFloat halfH = size.height * 0.5;
        center.x = MAX(halfW, MIN(W - halfW, center.x));
        center.y = MAX(halfH, MIN(H - halfH, center.y));

        button.bounds = CGRectMake(0.0, 0.0, size.width, size.height);
        button.center = center;
        button.titleLabel.font = [self titleFontForControlNamed:name side:side];
    }


    // AB 组合键：默认落在右手区连发键左侧空位，随连发键尺寸/位置联动，支持自定义拖动覆盖
    if (_btnAB) {
        CGSize abViewSize = self.view.bounds.size;
        CGFloat abUnit = (_btnTurboA && _btnTurboA.bounds.size.width > 1.0) ? _btnTurboA.bounds.size.width : 64.0;
        CGFloat abScale = [self keyScaleForName:@"ab"];
        CGFloat abW = MAX(26.0, MIN(abUnit * abScale, abViewSize.height * 0.34));
        // AB 组合键默认基准改为相对 B 键（rc - 1.72s, rb - 1.42s）：
        // 修掉旧默认 (0.60W, 0.28H) 在窄屏压画面顶边、以及跟随连发键时扎进摇杆圈的缺陷
        CGPoint abCenter = CGPointMake(bx - side * (compactPreset ? 1.60 : 1.72),
                                       by - side * (compactPreset ? 1.30 : 1.42));
        NSValue *abCustom = _customCenters[@"ab"];
        if (abCustom) {
            CGPoint abNorm = [abCustom CGPointValue];
            abCenter = CGPointMake(abNorm.x * abViewSize.width, abNorm.y * abViewSize.height);
        }
        _btnAB.bounds = CGRectMake(0, 0, abW, abW);
        _btnAB.center = CGPointMake(MAX(abW * 0.5 + 2.0, MIN(abCenter.x, abViewSize.width - abW * 0.5 - 2.0)),
                                    MAX(abW * 0.5 + 2.0, MIN(abCenter.y, abViewSize.height - abW * 0.5 - 2.0)));
        _btnAB.titleLabel.font = [UIFont systemFontOfSize:MAX(12.0, abW * 0.34) weight:UIFontWeightHeavy];
    }

    // D 批：底排五图标与按键共用同一套缩放几何
    [self layoutPadTools];
}

#pragma mark - 游戏内底排五图标（速加 / 声音 / 存档 / 读档 / 菜单）

/// 底排图标视觉尺寸：28pt 基准，随按键大小整体缩放
- (CGFloat)padToolIconSide {
    CGFloat side = kPadToolIconBaseSide * _padScale;
    if (side < 16.0) side = 16.0;
    return side;
}

/// 底排图标命中区：44pt 基准，随按键大小缩放，且始终包住图标
- (CGFloat)padToolHitSide {
    CGFloat hit = kPadToolHitMinSide * _padScale;
    CGFloat iconSide = [self padToolIconSide];
    if (hit < iconSide + 6.0) hit = iconSide + 6.0;
    if (hit < 24.0) hit = 24.0;
    return hit;
}

/// 是否处于日间主题（与主界面共用 nesmenu.theme.night，未设置时沿用夜间皮肤）
- (BOOL)isDayTheme {
    NSNumber *flag = [[NSUserDefaults standardUserDefaults] objectForKey:kPrefMenuThemeNight];
    if (!flag) return NO;
    return !flag.boolValue;
}

/// 图标素材名：夜间用基名，日间用 "_day" 变体，日间素材缺失时回退原图
- (NSString *)padToolIconNameForIndex:(NSInteger)index {
    if (index < 0 || index >= kPadToolCount) return nil;
    NSString *base = kPadToolIconBase[index];
    if ([self isDayTheme]) {
        NSString *dayName = [base stringByAppendingString:@"_day"];
        if ([UIImage imageNamed:dayName] != nil) return dayName;
    }
    return base;
}

- (void)buildPadTools {
    if (_padToolBar) return;
    _padToolBar = [[UIView alloc] initWithFrame:CGRectZero];
    _padToolBar.backgroundColor = [UIColor clearColor];
    _padToolBar.userInteractionEnabled = YES;
    [self.view addSubview:_padToolBar];

    if (!_padToolButtons) _padToolButtons = [NSMutableArray arrayWithCapacity:kPadToolCount];
    [_padToolButtons removeAllObjects];
    for (NSInteger i = 0; i < kPadToolCount; i++) {
        PadToolButton *button = [[PadToolButton alloc] initWithFrame:CGRectZero];
        button.tag = i;
        button.iconRatio = 0.62;
        button.accessibilityLabel = kPadToolTitles[i];
        // 批次十九：SELECT / START 无图标素材，改为玻璃胶囊 + 英文文字；
        // 批次44：其余五项改为纯图标，不再挂中文字幕（只有胶囊保留英文 SELECT / START）
        BOOL pill = (i == kPadToolSelectIndex || i == kPadToolStartIndex);
        button.pillStyle = pill;
        button.captionText = pill ? kPadToolTitles[i] : nil;
        [button addTarget:self action:@selector(padToolTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_padToolBar addSubview:button];
        [_padToolButtons addObject:button];
    }
    [self refreshPadToolIcons];
    [self applyPadOpacity:_padOpacity];
}

/// 批次十九：底排改为"贴安全区底边 + 两端分布"
/// 左端 SELECT 贴左、右端菜单贴右，中间五项均分剩余宽度；窄屏时整排等比收缩，菜单键仍保 44pt 命中
- (void)layoutPadTools {
    if (!_padToolBar || _padToolButtons.count == 0) return;
    CGFloat W = self.view.bounds.size.width;
    CGFloat H = self.view.bounds.size.height;
    if (W < 10.0 || H < 10.0) return;

    UIEdgeInsets inset = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) inset = self.view.safeAreaInsets;

    CGFloat hit = [self padToolHitSide];
    CGFloat edge = MAX(6.0, hit * 0.16);              // 与屏幕左右边缘的间距
    CGFloat capW = MAX(hit, hit * 1.55);              // SELECT / START 胶囊键宽度
    CGFloat availW = W - inset.left - inset.right - edge * 2.0;

    NSInteger count = MIN((NSInteger)_padToolButtons.count, 8);
    CGFloat widths[8] = {0};
    CGFloat sumW = 0.0;
    for (NSInteger i = 0; i < count; i++) {
        PadToolButton *b = _padToolButtons[(NSUInteger)i];
        widths[i] = b.pillStyle ? capW : hit;
        sumW += widths[i];
    }

    CGFloat minGap = MAX(4.0, hit * 0.12);
    CGFloat gap = (availW - sumW) / (CGFloat)MAX((NSInteger)1, count - 1);
    if (gap < minGap) {
        gap = minGap;
        CGFloat k = (availW - gap * (CGFloat)(count - 1)) / MAX(sumW, 1.0);
        if (k < 1.0) {
            for (NSInteger i = 0; i < count; i++) widths[i] *= k;
        }
    }

    // 真正贴底：底排底边距安全区底边 6pt；手柄区（摇杆 / A / B）在 layoutPadControls 中整体上移让位
    CGFloat barH = hit;
    CGFloat barY = H - inset.bottom - 6.0 - barH;
    if (barY < inset.top + 4.0) barY = inset.top + 4.0;
    _padToolBar.frame = CGRectMake(inset.left + edge, floor(barY), ceil(availW), ceil(barH));

    // 批次44：五项已去中文字，不能再为文字预留一行，否则图标被压小约 24%
    CGFloat iconSide = [self padToolIconSide];
    CGFloat fullIconRatio = MIN(1.0, iconSide / MAX(barH, 1.0));
    CGFloat cursor = 0.0;
    for (NSInteger i = 0; i < count; i++) {
        PadToolButton *button = _padToolButtons[(NSUInteger)i];
        CGFloat w = widths[i];
        button.frame = CGRectMake(floor(cursor), 0.0, ceil(w), ceil(barH));
        button.iconRatio = button.pillStyle ? 1.0 : fullIconRatio;
        cursor += w + gap;
    }
}

- (void)refreshPadToolIcons {
    if (_padToolButtons.count == 0) return;
    // 批次十九：胶囊与文字配色跟随日夜主题，与自绘玻璃保持同一套灰阶
    BOOL day = [self isDayTheme];
    UIColor *pillFill = day ? [UIColor colorWithWhite:0.0 alpha:0.08] : [UIColor colorWithWhite:1.0 alpha:0.12];
    UIColor *pillStroke = day ? [UIColor colorWithWhite:0.0 alpha:0.38] : [UIColor colorWithWhite:1.0 alpha:0.58];
    UIColor *captionColor = day ? [UIColor colorWithWhite:0.12 alpha:0.92] : [UIColor colorWithWhite:1.0 alpha:0.94];

    for (NSInteger i = 0; i < (NSInteger)_padToolButtons.count && i < kPadToolCount; i++) {
        PadToolButton *button = _padToolButtons[(NSUInteger)i];
        NSString *name = [self padToolIconNameForIndex:i];
        UIImage *icon = name.length > 0 ? [UIImage imageNamed:name] : nil;
        [button setImage:icon forState:UIControlStateNormal];
        button.accessibilityLabel = kPadToolTitles[i];
        button.pillFillColor = pillFill;
        button.pillStrokeColor = pillStroke;
        button.captionColor = captionColor;

        // 批次44：五项纯图标，不再有中文字幕；静音的动态文字与斜线标记一并去掉，
        // 静音状态只通过无障碍值向旁白系统说明，视觉上不做叠层。
        button.captionText = button.pillStyle ? kPadToolTitles[i] : nil;
        button.accessibilityValue = (i == kPadToolSoundIndex && _muted) ? @"已静音" : nil;
        if (button.muteSlash) {
            [button.muteSlash removeFromSuperlayer];
            button.muteSlash = nil;
        }
        [button setNeedsLayout];
    }
    [self layoutPadTools];
}

/// 批次十九：底排 SELECT / START 单击注入，按下后约 80ms 自动抬起
- (void)tapCoreButton:(NESButton)button {
    if (!_core) return;
    [_core setButton:button pressed:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_core) [self->_core setButton:button pressed:NO];
    });
}

- (void)padToolTapped:(PadToolButton *)sender {
    switch (sender.tag) {
        case kPadToolSelectIndex:   // SELECT：直连注入核心按键
            [self tapCoreButton:NESButtonSelect];
            break;
        case kPadToolSpeedIndex:    // 快进：循环切换变速档位
            [self setSpeedIndex:(_speedIndex + 1) % 8 announce:YES];
            [self refreshPadToolIcons];
            break;
        case kPadToolSoundIndex:    // 声音：静音开关（持久化到 nespad.muted）
            [self setMuted:!_muted announce:YES];
            break;
        case kPadToolQuickSaveIndex:    // 快速存档：直接落盘，不弹面板
            [self quickSaveDirect];
            break;
        case kPadToolQuickLoadIndex:    // 快速读档：直接读取，无二次确认
            [self quickLoadDirect];
            break;
        case kPadToolStartIndex:    // START：直连注入核心按键
            [self tapCoreButton:NESButtonStart];
            break;
        case kPadToolMenuIndex:     // 菜单：玻璃面板
            [self showMenu];
            break;
        default:
            break;
    }
}

- (void)loadMutedPreference {
    NSNumber *saved = [[NSUserDefaults standardUserDefaults] objectForKey:kPrefMuted];
    _muted = saved ? saved.boolValue : NO;
    if (_core) [_core setMuted:_muted];
}

- (void)setMuted:(BOOL)muted announce:(BOOL)announce {
    _muted = muted;
    [[NSUserDefaults standardUserDefaults] setBool:muted forKey:kPrefMuted];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (_core) [_core setMuted:muted];
    [self refreshPadToolIcons];
    if (announce) {
        [self flashTip:(muted ? @"已静音" : @"声音已开启") resumeAfter:NO];
    }
}

/// 「按键大小」二级页里的一键隐藏入口
- (void)padHideAllTapped:(UIButton *)sender {
    [self applyPadAllHidden:!_padAllHidden];
    [sender setTitle:(_padAllHidden ? @"已隐藏全部（点按恢复）" : @"一键隐藏全部按键")
            forState:UIControlStateNormal];
    [self flashTip:(_padAllHidden ? @"已隐藏全部按键，点此可恢复" : @"已显示全部按键") resumeAfter:NO];
}

/// 按控件类型给出随尺寸变化的字号
- (UIFont *)titleFontForControlNamed:(NSString *)name side:(CGFloat)side {
    if ([name isEqualToString:@"aturbo"] || [name isEqualToString:@"bturbo"]) {
        return [UIFont systemFontOfSize:MAX(12.0, side * 0.26) weight:UIFontWeightSemibold];
    }
    if ([name isEqualToString:@"start"] || [name isEqualToString:@"select"]) {
        return [UIFont systemFontOfSize:MAX(11.0, side * 0.19) weight:UIFontWeightSemibold];
    }
    return [UIFont systemFontOfSize:MAX(15.0, side * 0.42) weight:UIFontWeightSemibold];
}

/// 强制层级：屏幕最底 → 摇杆 → 按键 → 菜单 → 提示 → 暂停 → 底排五图标 → 输入层
- (void)enforceViewOrder {
    if (_screenView.superview == self.view) {
        [self.view sendSubviewToBack:_screenView];
    }
    [self.view bringSubviewToFront:_stick];
    for (PadButton *button in [self padButtons]) {
        [self.view bringSubviewToFront:button];
    }
    if (_menuButton) [self.view bringSubviewToFront:_menuButton];
    if (_hintLabel) [self.view bringSubviewToFront:_hintLabel];
    if (_pauseLabel) [self.view bringSubviewToFront:_pauseLabel];
    if (_layoutBar) [self.view bringSubviewToFront:_layoutBar];
    if (_padToolBar) [self.view bringSubviewToFront:_padToolBar];
    // 全屏输入层永远位于最上层：保证触摸先到达它，再由它统一分发到摇杆/按键
    if (_inputLayer) [self.view bringSubviewToFront:_inputLayer];


    if (_savePanel) [self.view bringSubviewToFront:_savePanel];
}

#pragma mark - ROM 加载

- (NSString *)resolveROMPath {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 优先使用菜单传入的 ROM 路径
    if (self.romPath.length > 0 && [fm fileExistsAtPath:self.romPath]) {
        return self.romPath;
    }

    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs) return nil;

    NSString *docROM = [docs stringByAppendingPathComponent:kROMFileName];
    if ([fm fileExistsAtPath:docROM]) return docROM;

    NSString *bundled = [[NSBundle mainBundle] pathForResource:@"game" ofType:@"nes"];
    if (!bundled) return nil;

    [fm copyItemAtPath:bundled toPath:docROM error:nil];
    if ([fm fileExistsAtPath:docROM]) return docROM;
    return bundled;
}

- (void)loadGame {
    NSString *path = [self resolveROMPath];
    if (!path) {
        [self showHint:@"未找到游戏 ROM\n请把 game.nes 放入 App 的「文档」目录后重新打开"];
        return;
    }

    if (![_core loadROMAtPath:path]) {
        [self showHint:@"游戏加载失败\n请确认 ROM 文件完整"];
        return;
    }

    _romReady = YES;
    _hintLabel.hidden = YES;

    double fps = _core.frameRate > 1.0 ? _core.frameRate : 60.0;
    _autoSaveFrameInterval = (NSUInteger)MAX(60.0, fps * kAutoSaveIntervalSeconds);
    _frameCount = 0;

    if ([[NSFileManager defaultManager] fileExistsAtPath:_savePath]) {
        [_core loadBatteryFromPath:_savePath];
    }

    // ROM 就绪后统一重排一次：确保控件按最终几何落位并置顶
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self layoutPadControls];
    [self enforceViewOrder];

    [self startLoop];

    // 菜单长按「快速读档」：ROM 与电池存档就绪后，再把指定即时存档套上去
    if (self.pendingStatePath.length > 0) {
        NSString *pending = self.pendingStatePath;
        self.pendingStatePath = nil;
        if ([[NSFileManager defaultManager] fileExistsAtPath:pending]) {
            if ([self loadStateFromPath:pending]) {
                NSLog(@"[快速读档] 已加载 %@", pending.lastPathComponent);
            } else {
                NSLog(@"[快速读档] 读取失败 %@", pending.lastPathComponent);
            }
        }
    }
}

#pragma mark - 即时存档路径

- (NSString *)documentsDirectory {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

/// 槽位文件：<key>.slot1.sta ... <key>.slot5.sta
- (NSString *)statePathForSlot:(NSInteger)slot {
    NSString *docs = [self documentsDirectory];
    if (!docs) return nil;
    NSString *name = [NSString stringWithFormat:@"%@.slot%ld.sta", _saveKey, (long)(slot + 1)];
    return [docs stringByAppendingPathComponent:name];
}

/// 自动存档独立槽位：<key>.auto.sta
- (NSString *)autoStatePath {
    NSString *docs = [self documentsDirectory];
    if (!docs) return nil;
    NSString *name = [NSString stringWithFormat:@"%@.auto.sta", _saveKey];
    return [docs stringByAppendingPathComponent:name];
}

- (NSString *)describeTimeForPath:(nullable NSString *)path {
    if (path.length == 0) return @"空";

    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSDate *date = attrs ? attrs[NSFileModificationDate] : nil;
    if (!date) return @"空";

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"MM-dd HH:mm";
    return [fmt stringFromDate:date];
}

- (BOOL)saveStateToPath:(nullable NSString *)path {
    if (!_romReady || path.length == 0) return NO;
    BOOL ok = [_core saveStateToPath:path];
    if (!ok) {
        NSLog(@"[存档] 即时存档写入失败: %@", path);
    }
    return ok;
}

- (BOOL)loadStateFromPath:(nullable NSString *)path {
    if (!_romReady || path.length == 0) return NO;
    BOOL ok = [_core loadStateFromPath:path];
    if (ok) {
        _frameCount = 0;
        [self releaseAllPadButtons];
        [_core releaseAllButtons];
    }
    return ok;
}

#pragma mark - 主循环

- (void)startLoop {
    if (_link) {
        [_link invalidate];
        _link = nil;
    }
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    if (@available(iOS 15.0, *)) {
        _link.preferredFrameRateRange = CAFrameRateRangeMake(60.0, 60.0, 60.0);
    }
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)stopLoop {
    if (_link) {
        [_link invalidate];
        _link = nil;
    }
}

- (void)tick {
    if (_paused || !_romReady) return;

    // 变速：以 1 次 tick = 1 个基准帧为时钟，按倍速累加决定本次要推进几个模拟帧
    double speed = [self currentSpeed];
    NSInteger frames = 0;
    if (speed < 0.5) speed = 0.5;
    if (speed > 4.0) speed = 4.0;

    _speedAcc += speed;
    while (_speedAcc >= 1.0 && frames < 4) {
        _speedAcc -= 1.0;
        frames += 1;
    }
    if (_speedAcc > 4.0) _speedAcc = 0.0;   // 防御：异常累积直接归零

    if (frames <= 0) {
        // 低于 1 倍速时的空帧：不推进、不重复 present，避免闪黑
        return;
    }

    const uint32_t *buf = NULL;
    double tickStart = CACurrentMediaTime();
    for (NSInteger f = 0; f < frames; f++) {
        // 单帧时间预算：模拟帧超时就放弃本 tick 剩余帧，防止高倍速下主线程过载造成菜单 / 面板无响应
        if (f > 0 && CACurrentMediaTime() - tickStart > 0.012) {
            _speedAcc += (double)(frames - f);
            if (_speedAcc > 4.0) _speedAcc = 4.0;
            break;
        }
        // 连发在每帧回调里推进，不使用任何定时器或后台线程
        [self advanceTurboIfNeeded];

        [_core runFrame];
        // 音频必须每帧冲刷一次：核心一帧内会多次回调音频，暂存区若不冲刷会积压近 1 秒
        // 才批量送出，表现为音乐断续、爆音，变速时进一步恶化成卡顿
        [_core flushAudioStage];
        buf = _core.pixelBuffer;

        if (_autoSaveEnabled) {
            _frameCount++;
            // 批次十九：自动存档改为按真实时间计时（5 秒），不再依赖帧计数，
            // 变速、掉帧、后台恢复都不会让实际间隔漂移
            CFTimeInterval autoNow = CACurrentMediaTime();
            if ((autoNow - _lastAutoSaveTime) >= kAutoSaveIntervalSeconds) {
                _lastAutoSaveTime = autoNow;
                [self performAutoSave];
            }
        }
    }

    // 多帧推进时只上屏最后一帧，避免高频 CGImage 创建
    if (buf) {
        [_screenView presentBuffer:buf width:_core.screenWidth height:_core.screenHeight];
    }

    _lastPresentTime = CACurrentMediaTime();
}

/// 每 5 帧翻转一次连发输出状态（约 12 次/秒）
- (void)advanceTurboIfNeeded {
    if (!_heldKeys.count) return;

    if ([_heldKeys containsObject:@"aturbo"]) {
        _turboAFrames++;
        if (_turboAFrames >= 5) {
            _turboAFrames = 0;
            _turboAPhase = !_turboAPhase;
            [self updateOutputForKey:@"aturbo"];
        }
    }
    if ([_heldKeys containsObject:@"bturbo"]) {
        _turboBFrames++;
        if (_turboBFrames >= 5) {
            _turboBFrames = 0;
            _turboBPhase = !_turboBPhase;
            [self updateOutputForKey:@"bturbo"];
        }
    }
}

- (void)performAutoSave {
    if (!_romReady) return;
    NSString *path = [self autoStatePath];
    if (![self saveStateToPath:path]) {
        if (!_autoSaveWarned) {
            _autoSaveWarned = YES;
            NSLog(@"[自动存档] 写入失败，已停止重复提示");
        }
        return;
    }
    [self saveBattery];
}


#pragma mark - 前后台

- (void)handleResignActive {
    [self acquirePauseSource:NESPauseSourceExternal];
    [self setPaused:YES];
    [self saveBattery];
    if (_autoSaveEnabled) {
        [self performAutoSave];
    }
}

- (void)handleBecomeActive {
    // 批次十九：面板在场时保持暂停；仅普通暂停在回前台后恢复
    [self releasePauseSource:NESPauseSourceExternal];
    if (_pauseSources == 0) [self setPaused:NO];
    // 从菜单返回后主题可能变化，底排图标与 select/start 需按日夜配色重取
    [self refreshPadToolIcons];
}

- (void)setPaused:(BOOL)paused {
    _paused = paused;
    // 批次十九：面板来源（玻璃面板 / 存档槽 / 布局编辑）在场时不显示"暂停"角标
    [self refreshPauseLabelState];

    // 暂停、编辑布局或整体隐藏按键时，控件不再驱动游戏输入
    BOOL inputOn = (!paused && !_layoutEditing && !_padAllHidden);
    for (PadButton *b in [self padButtons]) {
        b.inputEnabled = (inputOn && ![self isPadControlHidden:[self nameForPadButton:b]]);
        if (!b.inputEnabled) [b releaseIfNeeded];
    }
    _stick.inputEnabled = (inputOn && ![self isPadControlHidden:kPadStickName]);
    if (!_stick.inputEnabled) [_stick releaseIfNeeded];

    if (paused) {
        [self releaseAllPadButtons];
        if (_core) [_core releaseAllButtons];
    }
}

- (void)saveBattery {
    if (!_romReady || !_savePath) return;
    if (![_core saveBatteryToPath:_savePath]) {
        NSLog(@"[存档] 电池存档写入失败，可能该 ROM 不支持电池存档");
    }
}

#pragma mark - 输入核心

/// 功能键（顺序与 kPadButtonNames 一致）
- (NSArray<PadButton *> *)padButtons {
    NSMutableArray<PadButton *> *list = [NSMutableArray arrayWithCapacity:7];
    if (_btnA) [list addObject:_btnA];
    if (_btnB) [list addObject:_btnB];
    if (_btnTurboA) [list addObject:_btnTurboA];
    if (_btnTurboB) [list addObject:_btnTurboB];
    if (_btnStart) [list addObject:_btnStart];
    if (_btnSelect) [list addObject:_btnSelect];
    if (_btnAB) [list addObject:_btnAB];
    return list;
}

/// 全部可编辑控件（顺序与 kPadControlNames 一致）
- (NSArray<UIView *> *)padControls {
    if (!_stick) return @[];
    NSArray<PadButton *> *buttons = [self padButtons];
    if (buttons.count == 0) return @[];
    NSMutableArray<UIView *> *list = [NSMutableArray arrayWithObject:_stick];
    [list addObjectsFromArray:buttons];
    return list;
}

- (nullable NSString *)nameForPadButton:(nullable PadButton *)button {
    if (!button) return nil;
    NSArray<PadButton *> *buttons = [self padButtons];
    NSInteger index = (NSInteger)[buttons indexOfObjectIdenticalTo:button];
    if (index == NSNotFound || index < 0 || index >= 7) return nil;
    return kPadButtonNames[index];
}

/// 统一的按键按下态入口：通道 A 与通道 B 都走这里，重复调用无副作用
- (void)setHeld:(BOOL)held forKey:(nullable NSString *)key {
    if (key.length == 0) return;
    BOOL wasHeld = [_heldKeys containsObject:key];
    if (wasHeld == held) return;   // 幂等：同一状态重复上报直接忽略

    if (held) {
        [_heldKeys addObject:key];
    } else {
        [_heldKeys removeObject:key];
    }

    if ([key isEqualToString:@"aturbo"]) {
        _turboAPhase = NO;
        _turboAFrames = 0;
    } else if ([key isEqualToString:@"bturbo"]) {
        _turboBPhase = NO;
        _turboBFrames = 0;
    }

    [self updateOutputForKey:key];
}

/// 把某个键的当前状态写到核心（位运算置位/清位，幂等）
- (void)updateOutputForKey:(NSString *)key {
    if (!_core || key.length == 0) return;

    if ([key isEqualToString:@"start"]) {
        [_core setButton:NESButtonStart pressed:[_heldKeys containsObject:@"start"]];
        return;
    }
    if ([key isEqualToString:@"select"]) {
        [_core setButton:NESButtonSelect pressed:[_heldKeys containsObject:@"select"]];
        return;
    }

    // A 与 B 必须各自独立刷新：AB 组合键同时驱动两路，写成 else-if 会导致只亮 A
    if ([key isEqualToString:@"a"] || [key isEqualToString:@"aturbo"] || [key isEqualToString:@"ab"]) {
        BOOL a = [_heldKeys containsObject:@"a"]
              || ([_heldKeys containsObject:@"aturbo"] && _turboAPhase)
              || [_heldKeys containsObject:@"ab"];
        [_core setButton:NESButtonA pressed:a];
    }
    if ([key isEqualToString:@"b"] || [key isEqualToString:@"bturbo"] || [key isEqualToString:@"ab"]) {
        BOOL b = [_heldKeys containsObject:@"b"]
              || ([_heldKeys containsObject:@"bturbo"] && _turboBPhase)
              || [_heldKeys containsObject:@"ab"];
        [_core setButton:NESButtonB pressed:b];
    }
}

/// 摇杆方向位 -> 四个方向键（对角线同时置位两个方向）
- (void)applyStickMask:(NSInteger)mask {
    _stickMask = mask;
    if (mask != 0) {   // 通道 A 命中的按键同样并入本帧输入
    }
    if (_core) {
        [_core setButton:NESButtonUp pressed:(mask & kNESDirUp) != 0];
        [_core setButton:NESButtonDown pressed:(mask & kNESDirDown) != 0];
        [_core setButton:NESButtonLeft pressed:(mask & kNESDirLeft) != 0];
        [_core setButton:NESButtonRight pressed:(mask & kNESDirRight) != 0];
    }
}

- (void)releaseAllPadButtons {
    [_heldKeys removeAllObjects];
    [_fallbackTargets removeAllObjects];
    [_stickOrigins removeAllObjects];
    _fallbackStickActive = NO;
    _fallbackStickOrigin = CGPointZero;
    _stickMask = 0;

    for (PadButton *button in [self padButtons]) button.pressed = NO;
    if (_stick) [_stick applyExternalOffset:CGPointZero pressed:NO];

    if (_core) {
        [_core setButton:NESButtonUp pressed:NO];
        [_core setButton:NESButtonDown pressed:NO];
        [_core setButton:NESButtonLeft pressed:NO];
        [_core setButton:NESButtonRight pressed:NO];
        [_core setButton:NESButtonA pressed:NO];
        [_core setButton:NESButtonB pressed:NO];
        [_core setButton:NESButtonStart pressed:NO];
        [_core setButton:NESButtonSelect pressed:NO];
    }
}

#pragma mark 通道 B：自行命中

- (nullable PadButton *)padButtonAtPoint:(CGPoint)point {
    NSArray<PadButton *> *buttons = [self padButtons];
    for (NSInteger i = (NSInteger)buttons.count - 1; i >= 0; i--) {
        PadButton *button = buttons[(NSUInteger)i];
        if (button.hidden || button.alpha <= 0.01) continue;
        if (!button.inputEnabled) continue;
        CGPoint local = [button convertPoint:point fromView:self.view];
        if (CGRectContainsPoint(button.bounds, local)) return button;
    }
    return nil;
}

- (void)fallbackTouchBeganAtPoint:(CGPoint)point ref:(NSValue *)ref {
    if (!ref) return;

    if (_paused || !_romReady || _layoutEditing) {
        return;
    }

    PadButton *button = [self padButtonAtPoint:point];
    if (button) {
        NSString *name = [self nameForPadButton:button];
        if (name.length > 0) {
            _fallbackTargets[ref] = name;
            button.pressed = YES;      // 同步外观，同时触发统一状态入口
            [self setHeld:YES forKey:name];
        }
    } else if (_stick.inputEnabled && [_stick containsGlobalPoint:point]) {
        _fallbackTargets[ref] = kPadStickName;
        if (!_fallbackStickActive) {
            _fallbackStickActive = YES;
            _fallbackStickOrigin = [self stickFixedCenterPoint];
            CGPoint fallbackDelta = CGPointMake(point.x - _fallbackStickOrigin.x, point.y - _fallbackStickOrigin.y);
            [self applyStickMask:[NESStickView directionMaskForOffset:[self normalizedStickOffset:fallbackDelta] radius:_stick.radius]];
        }
    } else {
    }
}

- (void)fallbackTouchMovedAtPoint:(CGPoint)point ref:(NSValue *)ref {
    if (!ref) return;
    NSString *target = _fallbackTargets[ref];
    if (![target isEqualToString:kPadStickName]) return;

    CGPoint delta = CGPointMake(point.x - _fallbackStickOrigin.x, point.y - _fallbackStickOrigin.y);
    NSInteger mask = [NESStickView directionMaskForOffset:delta radius:_stick.radius];
    [self applyStickMask:mask];
}

- (void)fallbackTouchEndedWithRef:(NSValue *)ref {
    if (!ref) return;
    NSString *target = _fallbackTargets[ref];
    if (target.length == 0) return;
    [_fallbackTargets removeObjectForKey:ref];

    if ([target isEqualToString:kPadStickName]) {
        _fallbackStickActive = NO;
        [self applyStickMask:0];
        return;
    }

    [self setHeld:NO forKey:target];
    for (PadButton *button in [self padButtons]) {
        NSString *name = [self nameForPadButton:button];
        if ([name isEqualToString:target]) {
            button.pressed = NO;
            break;
        }
    }
}

- (void)fallbackTouchCancelledWithRef:(NSValue *)ref {
    [self fallbackTouchEndedWithRef:ref];
}

- (void)fallbackReset {
    if (_fallbackTargets.count == 0) {
        if (_fallbackStickActive) {
            _fallbackStickActive = NO;
            [self applyStickMask:0];
        }
        return;
    }

    NSArray<NSString *> *targets = [_fallbackTargets allValues];
    [_fallbackTargets removeAllObjects];

    for (NSString *target in targets) {
        if ([target isEqualToString:kPadStickName]) {
            _fallbackStickActive = NO;
            [self applyStickMask:0];
        } else {
            [self setHeld:NO forKey:target];
        }
    }
}


#pragma mark - 摇杆半屏响应区

// 摇杆固定圆心（self.view 坐标系）：方向偏移恒以该点为基准，
// 使左半屏摇杆区内任意位置按下都能立即得到相对圆心的方向。
- (CGPoint)stickFixedCenterPoint {
    if (_stick && !_stick.hidden && _stick.frame.size.width > 1.0 && _stick.superview) {
        UIView *host = _stick.superview;
        if (host != self.view) {
            return [host convertPoint:_stick.center toView:self.view];
        }
        return _stick.center;
    }
    return _fallbackStickOrigin;
}

/// 摇杆响应区：左半屏（起手阶段生效；已锁定的手指走粘滞路径，不再调用此处）
/// 顶部让出约一指高度的快捷操作区，避免此后放置快捷键时与摇杆起手区冲突
- (BOOL)isPointInStickZone:(CGPoint)point {
    if (!_stick || _stick.hidden || !_stick.inputEnabled || _stick.radius <= 0.0) return NO;
    CGFloat width = self.view.bounds.size.width;
    if (width <= 1.0) return NO;
    CGFloat topGuard = kStickZoneTopGuard;
    if (@available(iOS 11.0, *)) {
        topGuard = MAX(topGuard, self.view.safeAreaInsets.top + 12.0);
    }
    if (point.y < topGuard) return NO;         // 屏幕最上方留给快捷操作区
    if (point.x > width * 0.5) return NO;      // 右半屏归其他按键
    // 兜底：按键优先，避免半屏区抢走「选择」「开始」等按键
    if ([self nameForPadButton:[self padButtonAtPoint:point]].length > 0) return NO;
    return YES;
}

/// 是否已有另一根手指占用摇杆（同一时刻只允许一根手指操作摇杆）
- (BOOL)hasActiveStickRefExcluding:(nullable NSValue *)ref {
    for (NSValue *key in _fallbackTargets) {
        if (ref && key == ref) continue;
        if ([_fallbackTargets[key] isEqualToString:kPadStickName]) return YES;
    }
    return NO;
}

/// 方向判定用偏移：长度按 radius*1.25 归一化，保证手指远离圆心时换向依旧灵敏
- (CGPoint)normalizedStickOffset:(CGPoint)delta {
    CGFloat radius = _stick ? _stick.radius : 0.0;
    CGFloat limit = radius > 1.0 ? radius * 1.25 : 1.0;
    CGFloat len = sqrt(delta.x * delta.x + delta.y * delta.y);
    if (len <= limit || len < 0.0001) return delta;
    CGFloat k = limit / len;
    return CGPointMake(delta.x * k, delta.y * k);
}

#pragma mark - 通道 B 实现：全屏权威输入层

- (BOOL)isPointInInteractiveChrome:(CGPoint)point {
    if (_menuButton && !_menuButton.hidden && CGRectContainsPoint(_menuButton.frame, point)) return YES;
    if (_layoutBar && !_layoutBar.hidden && CGRectContainsPoint(_layoutBar.frame, point)) return YES;
    if (_padToolBar && !_padToolBar.hidden && CGRectContainsPoint(_padToolBar.frame, point)) return YES;
    if (_glassPanel && _glassPanel.superview && CGRectContainsPoint(_glassPanel.frame, point)) return YES;
    if (_savePanel && !_savePanel.hidden && CGRectContainsPoint(_savePanel.frame, point)) return YES;
    if (_tunePanel && !_tunePanel.hidden && CGRectContainsPoint(_tunePanel.frame, point)) return YES;
    if (_quickPanel && !_quickPanel.hidden && CGRectContainsPoint(_quickPanel.frame, point)) return YES;
    if ([self quickButtonAtPoint:point] != nil) return YES;
    return NO;
}

/// 全量快照同步：以 UIEvent.allTouches 为唯一真源，重算每一根活跃手指各自命中的按键，
/// 再按「并集」整体提交给核心。多指同按互不覆盖，任一根手指抬起也不会误清其他键。
- (void)syncTouchesFromEvent:(UIEvent *)event {
    if (_paused || _layoutEditing) return;

    NSSet<UITouch *> *allTouches = event.allTouches;
    if (allTouches.count == 0) return;   // 空集不释放，避免异常事件把按键全部清掉
    if (!_stickOrigins) _stickOrigins = [NSMutableDictionary dictionary];

    NSMutableSet<NSValue *> *aliveRefs = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    NSValue *stickMovePoint = nil;
    NSValue *stickMoveRef = nil;

    for (UITouch *touch in allTouches) {
        UITouchPhase phase = touch.phase;
        if (phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled) continue;

        UIView *host = touch.view;
        if (host != self.view && host != _inputLayer) continue;

        NSValue *ref = [NSValue valueWithNonretainedObject:touch];
        [aliveRefs addObject:ref];

        CGPoint point = [touch locationInView:self.view];

        // 已锁定为摇杆的手指：粘滞跟随，不再参与区域重算，也不因掠过 chrome 而掉线
        if ([_fallbackTargets[ref] isEqualToString:kPadStickName]) {
            if (!_stickOrigins[ref]) _stickOrigins[ref] = [NSValue valueWithCGPoint:[self stickFixedCenterPoint]];
            counts[kPadStickName] = @(counts[kPadStickName].integerValue + 1);
            stickMovePoint = [NSValue valueWithCGPoint:point];
            stickMoveRef = ref;
            continue;
        }

        // 起手阶段：菜单键 / 布局工具条 / 底排五图标 / 存档面板区域不放行
        if ([self isPointInInteractiveChrome:point]) {
            [_fallbackTargets removeObjectForKey:ref];
            [_stickOrigins removeObjectForKey:ref];
            continue;
        }

        // 按键优先：命中按键即归按键，避免半屏摇杆区抢走按键
        NSString *buttonName = [self nameForPadButton:[self padButtonAtPoint:point]];
        if (buttonName.length > 0) {
            _fallbackTargets[ref] = buttonName;
            [_stickOrigins removeObjectForKey:ref];
            counts[buttonName] = @(counts[buttonName].integerValue + 1);
            continue;
        }

        // 摇杆：左半屏全区可起手，方向基准恒为摇杆固定圆心（不取手指按下点）
        if ([self isPointInStickZone:point] && ![self hasActiveStickRefExcluding:ref]) {
            _fallbackTargets[ref] = kPadStickName;
            _stickOrigins[ref] = [NSValue valueWithCGPoint:[self stickFixedCenterPoint]];
            counts[kPadStickName] = @(counts[kPadStickName].integerValue + 1);
            stickMovePoint = [NSValue valueWithCGPoint:point];
            stickMoveRef = ref;
            continue;
        }

        [_fallbackTargets removeObjectForKey:ref];
        [_stickOrigins removeObjectForKey:ref];
    }

    for (NSValue *ref in [_fallbackTargets.allKeys copy]) {
        if (![aliveRefs containsObject:ref]) [_fallbackTargets removeObjectForKey:ref];
    }
    for (NSValue *ref in [_stickOrigins.allKeys copy]) {
        if (![aliveRefs containsObject:ref]) [_stickOrigins removeObjectForKey:ref];
    }

    if (stickMoveRef) {
        NSValue *originValue = _stickOrigins[stickMoveRef];
        CGPoint originPoint = originValue ? [originValue CGPointValue] : [self stickFixedCenterPoint];
        _fallbackStickOrigin = originPoint;
        _fallbackStickActive = YES;
        [self authoritativeTouchMovedAtPoint:[stickMovePoint CGPointValue] ref:stickMoveRef];
    } else if (_fallbackStickActive && counts[kPadStickName].integerValue == 0) {
        // 仅当确实没有手指在操作摇杆时才回中，避免多指场景误回正
        _fallbackStickActive = NO;
        [_stick applyExternalOffset:CGPointZero pressed:NO];
        [self applyStickMask:0];
    }

    NSArray<PadButton *> *buttons = [self padButtons];
    for (NSUInteger i = 0; i < buttons.count && i < 7; i++) {
        NSString *name = kPadButtonNames[i];
        BOOL pressed = counts[name].integerValue > 0;
        PadButton *button = buttons[i];
        button.pressed = pressed;
        [self setHeld:pressed forKey:name];
    }

}

- (void)authoritativeTouchBeganAtPoint:(CGPoint)point ref:(nullable NSValue *)ref {
    if (!ref) return;


    // 暂停 / 编辑布局：只记录触摸状态，不驱动游戏输入
    if (_paused || _layoutEditing) {
        return;
    }

    if (!_stickOrigins) _stickOrigins = [NSMutableDictionary dictionary];

    // 按键优先，其次整个左半屏都作为摇杆起手区
    NSString *buttonName = [self nameForPadButton:[self padButtonAtPoint:point]];
    if (buttonName.length > 0) {
        _fallbackTargets[ref] = buttonName;
        PadButton *button = [self padButtonAtPoint:point];
        button.pressed = YES;
        [self setHeld:YES forKey:buttonName];
        return;
    }

    if ([self isPointInStickZone:point] && ![self hasActiveStickRefExcluding:ref]) {
        _fallbackTargets[ref] = kPadStickName;
        _stickOrigins[ref] = [NSValue valueWithCGPoint:[self stickFixedCenterPoint]];
        _fallbackStickActive = YES;
        _fallbackStickOrigin = [self stickFixedCenterPoint];
        // 按下即按“该点相对圆心”的方向立即输出，无需先点住圆心再拖动
        CGPoint stickStartDelta = CGPointMake(point.x - _fallbackStickOrigin.x, point.y - _fallbackStickOrigin.y);
        [_stick applyExternalOffset:stickStartDelta pressed:YES];
        [self applyStickMask:[NESStickView directionMaskForOffset:[self normalizedStickOffset:stickStartDelta] radius:_stick.radius]];
        return;
    }

    [_fallbackTargets removeObjectForKey:ref];
    [_stickOrigins removeObjectForKey:ref];
}

- (void)authoritativeTouchMovedAtPoint:(CGPoint)point ref:(nullable NSValue *)ref {
    if (!ref) return;
    NSString *target = _fallbackTargets[ref];
    if (target.length == 0) return;

    if ([target isEqualToString:kPadStickName]) {
        // 按手指各自的起点计算偏移，越界不裁剪、不自动回正
        NSValue *originValue = _stickOrigins[ref];
        CGPoint origin = originValue ? [originValue CGPointValue] : _fallbackStickOrigin;
        CGPoint delta = CGPointMake(point.x - origin.x, point.y - origin.y);
        [_stick applyExternalOffset:delta pressed:YES];
        // 远距离换向：先按半径归一化再判方向，避免大偏移下角度迟滞
        CGPoint judging = [self normalizedStickOffset:delta];
        NSInteger mask = [NESStickView directionMaskForOffset:judging radius:_stick.radius];
        [self applyStickMask:mask];
        return;
    }

    // 手指滑出原按键：滑到另一键则切换，完全移出则抬键
    PadButton *hit = [self padButtonAtPoint:point];
    NSString *hitName = [self nameForPadButton:hit];

    if (hitName.length == 0) {
        [_fallbackTargets removeObjectForKey:ref];
        [self setHeld:NO forKey:target];
        for (PadButton *button in [self padButtons]) {
            if ([[self nameForPadButton:button] isEqualToString:target]) {
                button.pressed = NO;
                break;
            }
        }
        return;
    }

    if (![hitName isEqualToString:target]) {
        [self setHeld:NO forKey:target];
        for (PadButton *button in [self padButtons]) {
            if ([[self nameForPadButton:button] isEqualToString:target]) {
                button.pressed = NO;
                break;
            }
        }
        _fallbackTargets[ref] = hitName;
        hit.pressed = YES;
        [self setHeld:YES forKey:hitName];
    }
}

- (void)authoritativeTouchEndedWithRef:(nullable NSValue *)ref {
    if (!ref) return;
    NSString *target = _fallbackTargets[ref];
    if (target.length == 0) return;
    [_fallbackTargets removeObjectForKey:ref];

    if ([target isEqualToString:kPadStickName]) {
        _fallbackStickActive = NO;
        [_stick applyExternalOffset:CGPointZero pressed:NO];
        [self applyStickMask:0];
        return;
    }

    [self setHeld:NO forKey:target];
    for (PadButton *button in [self padButtons]) {
        if ([[self nameForPadButton:button] isEqualToString:target]) {
            button.pressed = NO;
            break;
        }
    }
}

#pragma mark - UIGestureRecognizerDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;   // 允许与系统手势、控件内部手势并行
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return YES;   // 任何触摸都进入通道 B
}

#pragma mark - 菜单

- (void)showMenu {
    // 批次十九：菜单改为"暂停 + 玻璃面板"，不再走 ActionSheet
    [self presentGlassPanel];
}

#pragma mark - 批次十九：底排菜单玻璃面板

/// 暂停角标只在"暂停且无面板来源"时出现
- (void)refreshPauseLabelState {
    _pauseLabel.hidden = !(_paused && _pauseSources == 0);
}

- (void)acquirePauseSource:(NESPauseSource)source {
    _pauseSources |= (NSUInteger)source;
    [self refreshPauseLabelState];
}

- (void)releasePauseSource:(NESPauseSource)source {
    _pauseSources &= ~(NSUInteger)source;
    [self refreshPauseLabelState];
}

- (void)presentGlassPanel {
    if (!self.view || _glassPanel) return;
    if (!_paused) [self setPaused:YES];
    [self acquirePauseSource:NESPauseSourceGlassPanel];

    NESGlassPanelView *panel = [[NESGlassPanelView alloc] initWithFrame:CGRectZero];
    panel.dayTheme = [self isDayTheme];
    __weak PlayViewController *weakSelf = self;
    panel.onOutsideTap = ^{
        [weakSelf dismissGlassPanelAndResume:YES];
    };
    _glassPanel = panel;

    CGFloat W = self.view.bounds.size.width;
    CGFloat panelW = MIN(MAX(260.0, W - 28.0), 460.0);

    UIEdgeInsets inset = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) inset = self.view.safeAreaInsets;
    // 面板坐在底排之上，底排仍可见；点底排等同点面板外
    CGFloat bottomInset = inset.bottom + [self padToolHitSide] + 14.0;

    // 批次44：高度必须夹取到 宿主高 - 底部安全区 - 顶部安全区 - 8，超限先压行距再夹取
    CGFloat maxPanelH = MAX(240.0, self.view.bounds.size.height - bottomInset - inset.top - 8.0);
    _glassRowScale = 1.0;
    CGFloat panelH = [self buildGlassPanelContentWithWidth:panelW];
    if (panelH > maxPanelH) {
        _glassRowScale = MAX(0.55, (maxPanelH - 120.0) / MAX(1.0, panelH - 120.0));
        panelH = [self buildGlassPanelContentWithWidth:panelW];
        _glassRowScale = 1.0;
    }
    if (panelH > maxPanelH) panelH = maxPanelH;

    [panel presentInView:self.view
                    size:CGSizeMake(panelW, panelH)
             bottomInset:bottomInset
              widthInset:14.0];
    [self refreshGlassPanelDynamicLabels];
}

/// 收起玻璃面板；resume=YES 表示无其他面板来源时恢复运行
- (void)dismissGlassPanelAndResume:(BOOL)resume {
    NESGlassPanelView *panel = _glassPanel;
    _glassPanel = nil;
    _glassOpacityValueLabel = nil;
    _glassSpeedValueLabel = nil;
    [self releasePauseSource:NESPauseSourceGlassPanel];
    if (panel) [panel dismissAnimated:YES completion:nil];
    if (resume && _pauseSources == 0) [self setPaused:NO];
}

/// 批次44：面板素材取图，日间优先 _day 变体，缺图回退基名
- (UIImage *)glassIconNamed:(NSString *)base {
    if (!base.length) return nil;
    UIImage *image = nil;
    if ([self isDayTheme]) image = [UIImage imageNamed:[base stringByAppendingString:@"_day"]];
    if (!image) image = [UIImage imageNamed:base];
    return image;
}

/// 批次44：12×20 窄滑块，避免细滑轨被大圆滑块淹没
- (UIImage *)glassSliderThumbImage {
    CGSize size = CGSizeMake(12.0, 20.0);
    UIGraphicsBeginImageContextWithOptions(size, NO, [UIScreen mainScreen].scale);
    CGRect rect = CGRectMake(0.5, 0.5, size.width - 1.0, size.height - 1.0);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:4.5];
    [[UIColor colorWithWhite:1.0 alpha:0.92] setFill];
    [path fill];
    [[UIColor colorWithWhite:0.0 alpha:0.22] setStroke];
    path.lineWidth = 1.0;
    [path stroke];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return image;
}

/// 批次44：面板顶部纯图标胶囊按钮。退出键的红色只放在胶囊上，图标保持素材原色（禁止 template 染平渐变）
- (UIButton *)glassIconButtonNamed:(NSString *)iconName danger:(BOOL)danger {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    BOOL day = [self isDayTheme];
    UIColor *stroke = danger ? [UIColor colorWithRed:0.96 green:0.30 blue:0.34 alpha:0.85]
                             : (day ? [UIColor colorWithWhite:0.0 alpha:0.22]
                                    : [UIColor colorWithWhite:1.0 alpha:0.38]);
    UIColor *fill = danger ? [UIColor colorWithRed:0.96 green:0.30 blue:0.34 alpha:0.12]
                           : (day ? [UIColor colorWithWhite:1.0 alpha:0.35]
                                  : [UIColor colorWithWhite:1.0 alpha:0.08]);
    button.backgroundColor = fill;
    button.layer.cornerRadius = 21.0;      // 42pt 行高 → 全圆角胶囊
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = stroke.CGColor;

    UIImageView *iconView = [[UIImageView alloc] initWithImage:[self glassIconNamed:iconName]];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.userInteractionEnabled = NO;
    iconView.tag = 5551;
    iconView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
                              | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [button addSubview:iconView];
    button.accessibilityLabel = danger ? @"退出游戏" : @"重启游戏";
    return button;
}

- (UILabel *)glassLabelWithText:(NSString *)text color:(UIColor *)color size:(CGFloat)size weight:(UIFontWeight)weight {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.textColor = color;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.backgroundColor = [UIColor clearColor];
    label.numberOfLines = 1;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    return label;
}

/// 构建面板内容并返回面板高度
- (CGFloat)buildGlassPanelContentWithWidth:(CGFloat)width {
    UIView *content = _glassPanel ? _glassPanel.contentView : nil;
    if (!content) return 0.0;
    for (UIView *v in [content.subviews copy]) [v removeFromSuperview];

    BOOL day = [self isDayTheme];
    UIColor *textColor = day ? [UIColor colorWithWhite:0.10 alpha:0.94] : [UIColor colorWithWhite:1.0 alpha:0.95];
    UIColor *dimColor = day ? [UIColor colorWithWhite:0.10 alpha:0.60] : [UIColor colorWithWhite:1.0 alpha:0.66];
    UIColor *lineColor = day ? [UIColor colorWithWhite:0.0 alpha:0.10] : [UIColor colorWithWhite:1.0 alpha:0.12];

    CGFloat pad = 18.0;
    CGFloat innerW = MAX(120.0, width - pad * 2.0);
    CGFloat hair = 1.0 / MAX(1.0, [UIScreen mainScreen].scale);
    // 批次44：行距压缩系数。屏幕矮时只压行距，不裁内容
    CGFloat rowScale = MAX(0.55, _glassRowScale);
    CGFloat y = pad;

    // ---- 顶部：重启 / 退出（纯图标，红色只放在退出按钮的胶囊上）----
    CGFloat topRowH = 42.0;
    CGFloat gapW = 10.0;
    CGFloat btnW = floor((innerW - gapW) * 0.5);
    UIButton *restart = [self glassIconButtonNamed:@"panel_restart" danger:NO];
    restart.frame = CGRectMake(pad, y, btnW, topRowH);
    [restart addTarget:self action:@selector(glassRestartTapped:) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:restart];

    UIButton *exitGame = [self glassIconButtonNamed:@"panel_exit" danger:YES];
    exitGame.frame = CGRectMake(pad + btnW + gapW, y, innerW - btnW - gapW, topRowH);
    [exitGame addTarget:self action:@selector(glassExitTapped:) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:exitGame];
    for (UIButton *topButton in @[restart, exitGame]) {
        UIView *iconView = [topButton viewWithTag:5551];
        iconView.frame = CGRectMake(floor((topButton.bounds.size.width - 26.0) * 0.5),
                                    floor((topButton.bounds.size.height - 26.0) * 0.5),
                                    26.0, 26.0);
    }
    y += topRowH + 14.0 * rowScale;

    UIView *line1 = [[UIView alloc] initWithFrame:CGRectMake(pad, y, innerW, hair)];
    line1.backgroundColor = lineColor;
    [content addSubview:line1];
    y += 16.0;

    // ---- 按键透明度（无级，下限 kPadOpacityMin）----
    CGFloat rowIconSide = 26.0;
    CGFloat labelH = 22.0;
    CGFloat textX = pad + rowIconSide + 10.0;
    CGFloat valueW = floor(innerW * 0.40);

    UIImageView *opIcon = [[UIImageView alloc] initWithImage:[self glassIconNamed:@"panel_opacity"]];
    opIcon.contentMode = UIViewContentModeScaleAspectFit;
    opIcon.userInteractionEnabled = NO;
    opIcon.frame = CGRectMake(pad, floor(y - 2.0), rowIconSide, rowIconSide);
    [content addSubview:opIcon];

    UILabel *opTitle = [self glassLabelWithText:@"按键透明度" color:dimColor size:13.0 weight:UIFontWeightMedium];
    opTitle.frame = CGRectMake(textX, y, floor(innerW * 0.52), labelH);
    [content addSubview:opTitle];
    _glassOpacityValueLabel = [self glassLabelWithText:@"" color:textColor size:13.0 weight:UIFontWeightSemibold];
    _glassOpacityValueLabel.textAlignment = NSTextAlignmentRight;
    _glassOpacityValueLabel.frame = CGRectMake(width - pad - valueW, y, valueW, labelH);
    [content addSubview:_glassOpacityValueLabel];
    y += MAX(labelH, rowIconSide) + 4.0 * rowScale;

    // 批次44：滑轨缩短到行宽 60%，滑块收窄至 12×20，图标后接滑轨
    CGFloat sliderW = floor(innerW * 0.60);
    UISlider *opacitySlider = [[UISlider alloc] initWithFrame:CGRectMake(textX, y, sliderW, 30.0)];
    opacitySlider.minimumValue = (float)kPadOpacityMin;
    opacitySlider.maximumValue = 1.0f;
    opacitySlider.value = (float)MAX(kPadOpacityMin, MIN(1.0, _padOpacity));
    opacitySlider.tag = 901;
    UIImage *thumb = [self glassSliderThumbImage];
    [opacitySlider setThumbImage:thumb forState:UIControlStateNormal];
    [opacitySlider setThumbImage:thumb forState:UIControlStateHighlighted];
    [opacitySlider addTarget:self action:@selector(glassOpacityChanged:) forControlEvents:UIControlEventValueChanged];
    [opacitySlider addTarget:self action:@selector(glassOpacityCommitted:)
                     forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [content addSubview:opacitySlider];
    y += 34.0 + 6.0 * rowScale;

    // ---- 游戏速度（8 档，带进度刻度）----
    UIImageView *speedIcon = [[UIImageView alloc] initWithImage:[self glassIconNamed:@"panel_speed"]];
    speedIcon.contentMode = UIViewContentModeScaleAspectFit;
    speedIcon.userInteractionEnabled = NO;
    speedIcon.frame = CGRectMake(pad, floor(y - 2.0), rowIconSide, rowIconSide);
    [content addSubview:speedIcon];

    UILabel *speedTitle = [self glassLabelWithText:@"游戏速度" color:dimColor size:13.0 weight:UIFontWeightMedium];
    speedTitle.frame = CGRectMake(textX, y, floor(innerW * 0.46), labelH);
    [content addSubview:speedTitle];
    _glassSpeedValueLabel = [self glassLabelWithText:@"" color:textColor size:13.0 weight:UIFontWeightSemibold];
    _glassSpeedValueLabel.textAlignment = NSTextAlignmentRight;
    _glassSpeedValueLabel.frame = CGRectMake(width - pad - valueW, y, valueW, labelH);
    [content addSubview:_glassSpeedValueLabel];
    y += MAX(labelH, rowIconSide) + 4.0 * rowScale;

    NSInteger speedIdx = _speedIndex;
    if (speedIdx < 0) speedIdx = 0;
    if (speedIdx > 7) speedIdx = 7;
    UISlider *speedSlider = [[UISlider alloc] initWithFrame:CGRectMake(textX, y, sliderW, 30.0)];
    speedSlider.minimumValue = 0.0f;
    speedSlider.maximumValue = 7.0f;
    speedSlider.value = (float)speedIdx;
    speedSlider.tag = 902;
    [speedSlider setThumbImage:thumb forState:UIControlStateNormal];
    [speedSlider setThumbImage:thumb forState:UIControlStateHighlighted];
    [speedSlider addTarget:self action:@selector(glassSpeedChanged:) forControlEvents:UIControlEventValueChanged];
    [content addSubview:speedSlider];
    y += 32.0 + 4.0 * rowScale;

    CGFloat tickTrack = MAX(1.0, sliderW - 24.0);
    CGFloat tickOrigin = textX + 12.0;
    for (NSInteger i = 0; i < 8; i++) {
        CGFloat tx = tickOrigin + tickTrack * (CGFloat)i / 7.0;
        CGFloat th = (i == 0 || i == 7) ? 9.0 : 5.0;
        UIView *tick = [[UIView alloc] initWithFrame:CGRectMake(floor(tx), y, 1.0, th)];
        tick.backgroundColor = (i == speedIdx) ? textColor : lineColor;
        [content addSubview:tick];
    }
    y += 12.0 + 14.0 * rowScale;

    UIView *line2 = [[UIView alloc] initWithFrame:CGRectMake(pad, y, innerW, hair)];
    line2.backgroundColor = lineColor;
    [content addSubview:line2];
    y += 14.0 * rowScale;

    // ---- 下部：存档槽 / 自动存档 / 快捷按键 / 按键位置 / 按键大小 ----
    // 批次44：图标在上、中文在下（与底排纯图标相反）；功能绑定保持原样，一项不丢
    NSArray<NSString *> *titles = @[@"存档槽", @"自动存档", @"快捷按键", @"按键位置", @"按键大小"];
    NSArray<NSString *> *iconNames = @[@"panel2_slots", @"panel2_autosave", @"panel2_quickkeys",
                                       @"panel2_padpos", @"panel2_padsize"];
    CGFloat optionH = 62.0;
    CGFloat itemW = floor(innerW / (CGFloat)titles.count);
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        PadToolButton *button = [[PadToolButton alloc] initWithFrame:CGRectZero];
        button.tag = 100 + i;
        [button setImage:[self glassIconNamed:iconNames[(NSUInteger)i]] forState:UIControlStateNormal];
        button.imageView.contentMode = UIViewContentModeScaleAspectFit;
        button.iconRatio = 0.5;                 // 图标占上 3/4 区域的一半，约 24pt
        button.captionText = titles[(NSUInteger)i];
        button.captionColor = textColor;
        button.accessibilityLabel = titles[(NSUInteger)i];
        [button addTarget:self action:@selector(glassOptionTapped:) forControlEvents:UIControlEventTouchUpInside];
        button.frame = CGRectMake(floor(pad + itemW * (CGFloat)i), y, floor(itemW), optionH);
        if (i == 1) button.alpha = _autoSaveEnabled ? 1.0 : 0.45;   // 自动存档开/关用明暗区分
        [content addSubview:button];
    }
    y += optionH + MAX(pad, kNESGlassBottomPadding);

    return ceil(y);
}

/// 给已有面板（如存档槽）套一层同款玻璃材质：插在最底层，不接管触摸
- (void)applyGlassChromeToPanel:(UIView *)panel {
    if (!panel) return;
    panel.backgroundColor = [UIColor clearColor];
    panel.layer.borderWidth = 0.0;
    panel.layer.cornerRadius = kNESGlassCornerRadius;
    NESGlassPanelView *glass = [[NESGlassPanelView alloc] initWithFrame:panel.bounds];
    glass.tag = 9871;
    glass.dayTheme = [self isDayTheme];
    glass.userInteractionEnabled = NO;
    glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [panel insertSubview:glass atIndex:0];
}

- (void)refreshGlassPanelDynamicLabels {
    if (_glassOpacityValueLabel) {
        CGFloat shown = MAX(kPadOpacityMin, MIN(1.0, _padOpacity));
        _glassOpacityValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lround(shown * 100.0)];
    }
    if (_glassSpeedValueLabel) {
        _glassSpeedValueLabel.text = [NSString stringWithFormat:@"%.1f 倍 · 第 %ld/8 档",
                                      [self currentSpeed], (long)(_speedIndex + 1)];
    }
}

- (void)glassOpacityChanged:(UISlider *)slider {
    CGFloat v = [self clampedOpacity:(CGFloat)slider.value];
    [self applyPadOpacity:v];
    [self refreshGlassPanelDynamicLabels];
}

- (void)glassOpacityCommitted:(UISlider *)slider {
    CGFloat v = [self clampedOpacity:(CGFloat)slider.value];
    [self applyPadOpacity:v];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:(double)v forKey:kPrefPadOpacity];
    [defaults synchronize];
    [self refreshGlassPanelDynamicLabels];
}

- (void)glassSpeedChanged:(UISlider *)slider {
    NSInteger idx = (NSInteger)floor((double)slider.value + 0.5);
    if (idx < 0) idx = 0;
    if (idx > 7) idx = 7;
    slider.value = (float)idx;
    if (idx != _speedIndex) [self setSpeedIndex:idx announce:NO];
    [self refreshGlassPanelDynamicLabels];
}

- (void)glassRestartTapped:(UIButton *)sender {
    [self dismissGlassPanelAndResume:NO];
    if (_core) [_core reset];
    [self releaseAllPadButtons];
    _pauseSources = NESPauseSourceNone;
    [self setPaused:NO];
}

- (void)glassExitTapped:(UIButton *)sender {
    [self dismissGlassPanelAndResume:NO];
    [self saveBattery];
    if (_autoSaveEnabled) [self performAutoSave];
    [self setPaused:YES];
    [self stopLoop];
    _pauseSources = NESPauseSourceNone;
    if ([self.delegate respondsToSelector:@selector(playViewControllerDidRequestExit:)]) {
        [self.delegate playViewControllerDidRequestExit:self];
    }
}

- (void)glassOptionTapped:(UIButton *)sender {
    NSInteger idx = sender.tag - 100;
    switch (idx) {
        case 0:
            // 存档槽：面板立即收回，游戏仍暂停，交给存档槽继续
            [self dismissGlassPanelAndResume:NO];
            [self showSaveSlotsPanelPreferRead:NO];
            break;
        case 1:
            // 自动存档：原地切换，面板不关
            [self setAutoSaveEnabled:!_autoSaveEnabled];
            sender.alpha = _autoSaveEnabled ? 1.0 : 0.45;
            [self flashTip:(_autoSaveEnabled ? @"自动存档已开启" : @"自动存档已关闭") resumeAfter:NO];
            break;
        case 2:
            [self dismissGlassPanelAndResume:YES];
            [self showQuickButtonsPanel];
            break;
        case 3:
            [self dismissGlassPanelAndResume:YES];
            [self showPadLayoutPanel];
            break;
        case 4:
            [self dismissGlassPanelAndResume:YES];
            [self showKeySizePanel];
            break;
        default:
            break;
    }
}

/// 安全呈现：等上一个弹窗完全消失后再弹下一个
- (void)presentSheet:(UIAlertController *)sheet attempt:(NSInteger)attempt {
    if (self.presentedViewController) {
        if (attempt >= 12) return;
        __weak PlayViewController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.32 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong PlayViewController *s = weakSelf;
            if (s) [s presentSheet:sheet attempt:attempt + 1];
        });
        return;
    }

    if (sheet.popoverPresentationController) {
        if (_menuButton) {
            sheet.popoverPresentationController.sourceView = _menuButton;
            sheet.popoverPresentationController.sourceRect = _menuButton.bounds;
        } else {
            sheet.popoverPresentationController.sourceView = self.view;
            sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1.0, 1.0);
        }
        sheet.popoverPresentationController.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }

    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)presentMainMenu {
    NSString *title = self.romTitle.length > 0 ? self.romTitle : @"菜单";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title
                                                                  message:nil
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    __weak PlayViewController *weakSelf = self;

    [sheet addAction:[UIAlertAction actionWithTitle:@"继续游戏"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s setPaused:NO];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"存档槽（保存 / 读取）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s presentSlotListMenu];
    }]];

    NSString *speedTitle = [NSString stringWithFormat:@"游戏变速：%.1f 倍（共 8 档）", [self currentSpeed]];
    [sheet addAction:[UIAlertAction actionWithTitle:speedTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s showSpeedPanel];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"按键透明度（无级调节）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s showPadOpacityPanel];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"按键大小（整体 / 单键，无级）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s showKeySizePanel];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"快捷按键（显示到屏幕 / 位置）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s showQuickButtonsPanel];
    }]];

    NSString *autoTitle = _autoSaveEnabled
        ? [NSString stringWithFormat:@"自动存档：已开启（每 %d 秒）", (int)kAutoSaveIntervalSeconds]
        : @"自动存档：已关闭";
    [sheet addAction:[UIAlertAction actionWithTitle:autoTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        [s setAutoSaveEnabled:!s->_autoSaveEnabled];
        [s presentMainMenu];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"调整按键位置（预设 / 自由拖动）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s showPadLayoutPanel];
    }]];

    NSString *smoothTitle = _smooth ? @"画质：平滑缩放" : @"画质：像素清晰";
    [sheet addAction:[UIAlertAction actionWithTitle:smoothTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        s->_smooth = !s->_smooth;
        s->_screenView.smoothScaling = s->_smooth;
        [s presentMainMenu];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"重新开始"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        [s->_core reset];
        [s releaseAllPadButtons];
        [s setPaused:NO];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"返回游戏列表"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        [s saveBattery];
        if (s->_autoSaveEnabled) {
            [s performAutoSave];
        }
        [s setPaused:YES];
        [s stopLoop];
        id<PlayViewControllerDelegate> d = s.delegate;
        if (d) {
            [d playViewControllerDidRequestExit:s];
        }
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s setPaused:NO];
    }]];

    [self presentSheet:sheet attempt:0];
}

- (void)presentSlotListMenu {
    // 改为自绘面板：每槽直接提供「读」「存」两个按钮，一屏展示，无需二次进入
    [self showSaveSlotsPanel];
}

/// slot < 0 表示自动存档槽
- (void)presentSlotActionMenuForSlot:(NSInteger)slot {
    NSString *path = slot < 0 ? [self autoStatePath] : [self statePathForSlot:slot];
    NSString *name = slot < 0 ? @"自动存档" : [NSString stringWithFormat:@"槽 %ld", (long)(slot + 1)];

    BOOL exists = path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path];
    NSString *message = exists
        ? [NSString stringWithFormat:@"保存时间：%@", [self describeTimeForPath:path]]
        : @"该槽位还没有存档";

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:name
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    __weak PlayViewController *weakSelf = self;

    if (exists) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"读取此存档"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            __strong PlayViewController *s = weakSelf;
            if (!s) return;
            BOOL ok = [s loadStateFromPath:path];
            [s flashTip:(ok ? @"已读取存档" : @"读取失败") resumeAfter:YES];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"保存到此槽"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        BOOL ok = [s saveStateToPath:path];
        [s saveBattery];
        [s flashTip:(ok ? @"已保存到该槽位" : @"保存失败") resumeAfter:YES];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"返回存档槽列表"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s presentSlotListMenu];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s setPaused:NO];
    }]];

    [self presentSheet:sheet attempt:0];
}



#pragma mark - 自绘存档面板（每槽「读」「存」直连）

- (NSString *)savePanelPathForTag:(NSInteger)tag {
    if (tag == kSaveQuickTag) return [self quickStatePath];
    if (tag <= 0) return [self autoStatePath];
    return [self statePathForSlot:tag - 1];
}

- (void)closeSaveSlotsPanel {
    // 批次十九：存档槽是独立出口，关闭时只释放自己的暂停来源位
    if (_savePanel) {
        [_savePanel removeFromSuperview];
        _savePanel = nil;
    }
    [self releasePauseSource:NESPauseSourceSlotPanel];
}

- (void)showSaveSlotsPanel {
    [self showSaveSlotsPanelPreferRead:NO];
}

- (void)showSaveSlotsPanelPreferRead:(BOOL)preferRead {
    [self closeSaveSlotsPanel];
    if (!_paused) [self setPaused:YES];

    CGRect viewBounds = self.view.bounds;
    CGFloat W = viewBounds.size.width;
    CGFloat H = viewBounds.size.height;
    if (W < 10.0 || H < 10.0) return;

    // 批次十九：存档槽自持暂停来源位（玻璃面板已收回时仍保持暂停）
    [self acquirePauseSource:NESPauseSourceSlotPanel];

    NSInteger rows = kSaveSlotCount + 2;
    CGFloat panelW = MIN(W - 32.0, 620.0);
    CGFloat headerH = 46.0;
    CGFloat footerH = 44.0;
    CGFloat rowH = 38.0;
    CGFloat panelH = headerH + rowH * rows + footerH;
    if (panelH > H - 12.0) {
        rowH = MAX(25.0, (H - 12.0 - headerH - footerH) / (CGFloat)rows);
        panelH = headerH + rowH * rows + footerH;
    }

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(floor((W - panelW) * 0.5),
                                                             floor((H - panelH) * 0.5),
                                                             panelW, panelH)];
    panel.backgroundColor = [UIColor clearColor];
    panel.layer.cornerRadius = 14.0;
    panel.layer.borderWidth = 1.5;
    panel.layer.borderColor = [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:0.85].CGColor;
    panel.clipsToBounds = NO;
    [self.view addSubview:panel];
    // 批次十九：与底排菜单同款玻璃材质
    [self applyGlassChromeToPanel:panel];
    _savePanel = panel;

    // 标题条：FC 红
    UIView *titleBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, panelW, headerH)];
    titleBar.backgroundColor = [UIColor colorWithRed:0.760 green:0.118 blue:0.157 alpha:0.34];
    titleBar.layer.cornerRadius = 14.0;
    [panel addSubview:titleBar];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 0, panelW - 32.0, headerH)];
    title.text = preferRead ? @"存档槽 · 点「读」载入存档" : @"存档槽 · 点「存」保存进度";
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.97];
    title.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    [titleBar addSubview:title];

    CGFloat nameW = floor(panelW * 0.22);
    CGFloat buttonW = 54.0;
    CGFloat buttonH = MAX(22.0, rowH - 10.0);
    CGFloat pad = 14.0;
    CGFloat storeX = panelW - pad - buttonW;
    CGFloat readX = storeX - 8.0 - buttonW;
    CGFloat timeX = pad + nameW + 8.0;
    CGFloat timeW = MAX(60.0, readX - 8.0 - timeX);

    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSInteger i = 0; i <= kSaveSlotCount + 1; i++) {
        BOOL isQuick = (i == kSaveSlotCount + 1);
        BOOL isAuto = (i == kSaveSlotCount);
        NSInteger tag = isQuick ? kSaveQuickTag : (isAuto ? 0 : (i + 1));
        NSString *path = isQuick ? [self quickStatePath]
                                 : (isAuto ? [self autoStatePath] : [self statePathForSlot:i]);
        BOOL exists = path.length > 0 && [fm fileExistsAtPath:path];
        CGFloat rowY = headerH + rowH * (CGFloat)i;

        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, rowY, panelW, rowH)];
        row.backgroundColor = (i % 2 == 0)
            ? [UIColor colorWithWhite:1.0 alpha:0.03]
            : [UIColor clearColor];
        [panel addSubview:row];

        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(pad, 0, nameW, rowH)];
        name.text = isQuick ? @"快速存档（快捷面板）"
                            : (isAuto ? @"自动存档" : [NSString stringWithFormat:@"槽 %ld", (long)(i + 1)]);
        name.textColor = exists ? [UIColor colorWithWhite:1.0 alpha:0.95] : [UIColor colorWithWhite:1.0 alpha:0.55];
        name.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [row addSubview:name];

        UILabel *time = [[UILabel alloc] initWithFrame:CGRectMake(timeX, 0, timeW, rowH)];
        time.text = exists ? [self describeTimeForPath:path] : @"空";
        time.textColor = exists
            ? [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.32];
        time.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightMedium];
        [row addSubview:time];

        UIButton *read = [UIButton buttonWithType:UIButtonTypeCustom];
        read.frame = CGRectMake(readX, floor((rowH - buttonH) * 0.5), buttonW, buttonH);
        read.tag = tag;
        [read setTitle:@"读" forState:UIControlStateNormal];
        [read setTitleColor:[UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:1.0] forState:UIControlStateNormal];
        [read setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.35] forState:UIControlStateDisabled];
        read.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
        read.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        read.layer.cornerRadius = 8.0;
        read.layer.borderWidth = 1.0;
        read.layer.borderColor = [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:0.70].CGColor;
        read.enabled = exists;
        [read addTarget:self action:@selector(savePanelReadTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:read];

        UIButton *store = [UIButton buttonWithType:UIButtonTypeCustom];
        store.frame = CGRectMake(storeX, floor((rowH - buttonH) * 0.5), buttonW, buttonH);
        store.tag = tag;
        [store setTitle:@"存" forState:UIControlStateNormal];
        [store setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.97] forState:UIControlStateNormal];
        [store setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.40] forState:UIControlStateDisabled];
        store.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
        store.backgroundColor = [UIColor colorWithRed:0.760 green:0.118 blue:0.157 alpha:0.92];
        store.layer.cornerRadius = 8.0;
        store.enabled = _romReady;
        [store addTarget:self action:@selector(savePanelWriteTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:store];

        UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(pad, rowH - 0.5, panelW - pad * 2.0, 0.5)];
        sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.07];
        [row addSubview:sep];
    }

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(floor((panelW - 96.0) * 0.5), panelH - footerH + 6.0, 96.0, footerH - 14.0);
    [close setTitle:@"返回游戏" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.92] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    close.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    close.layer.cornerRadius = 9.0;
    close.layer.borderWidth = 1.0;
    close.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
    [close addTarget:self action:@selector(savePanelCloseTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];
}

- (void)savePanelReadTapped:(UIButton *)sender {
    NSString *path = [self savePanelPathForTag:sender.tag];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (path.length == 0 || ![fm fileExistsAtPath:path]) {
        [self flashTip:@"该槽位还没有存档" resumeAfter:NO];
        return;
    }
    BOOL ok = [self loadStateFromPath:path];
    if (!ok) {
        [self flashTip:@"读取失败" resumeAfter:NO];
        return;
    }
    [self closeSaveSlotsPanel];
    [self flashTip:@"已读取存档" resumeAfter:YES];
}

- (void)savePanelWriteTapped:(UIButton *)sender {
    NSString *path = [self savePanelPathForTag:sender.tag];
    BOOL ok = [self saveStateToPath:path];
    [self saveBattery];
    if (!ok) {
        [self flashTip:@"保存失败" resumeAfter:NO];
        return;
    }
    // 批次十九：存盘后直接收面板并恢复运行（不再重建刷新行）
    [self closeSaveSlotsPanel];
    [self flashTip:@"已保存" resumeAfter:YES];
}

- (void)savePanelCloseTapped:(UIButton *)sender {
    [self closeSaveSlotsPanel];
    [self setPaused:NO];
}

#pragma mark - 布局持久化

- (CGFloat)keyScaleForName:(NSString *)name {
    NSNumber *number = _keyScales[name];
    if (!number) return 1.0;
    double v = number.doubleValue;
    if (v <= 0.1) return 1.0;
    return (CGFloat)v;
}

/// 当前倍率最接近的档位下标（用于同步分段控件）
- (NSInteger)sizeOptionIndexForName:(NSString *)name {
    CGFloat v = [self keyScaleForName:name];
    NSInteger best = 1;
    CGFloat bestDiff = 1.0e9;
    for (NSInteger i = 0; i < 4; i++) {
        CGFloat diff = fabs(v - kPadKeySizeOptions[i]);
        if (diff < bestDiff) {
            bestDiff = diff;
            best = i;
        }
    }
    return best;
}

/// 拖动松手后按归一化坐标保存位置（摇杆额外保存半径）
- (void)persistControlCenterAtIndex:(NSInteger)index {
    NSArray<UIView *> *controls = [self padControls];
    if (index < 0 || index >= 8 || index >= (NSInteger)controls.count) return;

    UIView *control = controls[(NSUInteger)index];
    CGSize containerSize = self.view.bounds.size;
    if (containerSize.width <= 0.0 || containerSize.height <= 0.0) return;

    CGFloat nx = control.center.x / containerSize.width;
    CGFloat ny = control.center.y / containerSize.height;
    nx = MAX(0.02, MIN(0.98, nx));
    ny = MAX(0.02, MIN(0.98, ny));

    NSString *name = kPadControlNames[index];
    _customCenters[name] = [NSValue valueWithCGPoint:CGPointMake(nx, ny)];

    NSString *value = nil;
    if ([name isEqualToString:kPadStickName]) {
        CGFloat minEdge = MIN(containerSize.width, containerSize.height);
        CGFloat r = 0.0;
        if (minEdge > 1.0) {
            r = _stick.radius / minEdge;
        }
        r = MAX(0.05, MIN(0.60, r));
        _stickRadiusNormalized = r;
        value = [NSString stringWithFormat:@"%.4f,%.4f,%.4f", nx, ny, r];
    } else {
        value = [NSString stringWithFormat:@"%.4f,%.4f", nx, ny];
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *layout = [NSMutableDictionary dictionary];
    NSDictionary *saved = [defaults dictionaryForKey:kPrefPadLayout];
    if ([saved isKindOfClass:[NSDictionary class]]) {
        [layout addEntriesFromDictionary:saved];
    }
    layout[name] = value;
    [defaults setObject:layout forKey:kPrefPadLayout];
    [defaults synchronize];
}

/// 保存单个控件的尺寸倍率
- (void)persistKeyScale:(CGFloat)scale forName:(NSString *)name {
    if (name.length == 0) return;

    _keyScales[name] = [NSNumber numberWithDouble:scale];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *sizes = [NSMutableDictionary dictionary];
    NSDictionary *saved = [defaults dictionaryForKey:kPrefPadKeySize];
    if ([saved isKindOfClass:[NSDictionary class]]) {
        [sizes addEntriesFromDictionary:saved];
    }
    sizes[name] = [NSNumber numberWithDouble:scale];
    [defaults setObject:sizes forKey:kPrefPadKeySize];
    [defaults synchronize];
}

#pragma mark - 布局编辑模式

- (void)enterLayoutEditMode {
    if (_layoutEditing) return;

    // 按键整体隐藏时先展开，否则没有可控对象可拖
    if (_padAllHidden) [self applyPadAllHidden:NO];

    _layoutEditing = YES;
    _selectedPadIndex = NSNotFound;

    [self setPaused:YES];
    _pauseLabel.hidden = YES;
    _hintLabel.hidden = YES;

    // 编辑模式下让出触摸：由控件自身接管拖放与点选
    _inputLayer.userInteractionEnabled = NO;

    _stick.editingLayout = YES;
    _stick.selectedInEditing = NO;
    for (PadButton *b in [self padButtons]) {
        b.editingLayout = YES;
        b.selectedInEditing = NO;
    }
    for (PadButton *b in _quickButtons) {
        b.editingLayout = YES;
        b.selectedInEditing = NO;
    }

    [self buildLayoutBar];
    [self layoutPadControls];
    [self enforceViewOrder];
    [self flashTip:@"拖动摇杆或按键调整位置（只改位置，大小请用菜单「按键大小」）" resumeAfter:NO];
}

- (void)exitLayoutEditMode {
    if (!_layoutEditing) return;

    _layoutEditing = NO;
    _selectedPadIndex = NSNotFound;

    _stick.editingLayout = NO;
    _stick.selectedInEditing = NO;
    for (PadButton *b in [self padButtons]) {
        b.editingLayout = NO;
        b.selectedInEditing = NO;
    }
    for (PadButton *b in _quickButtons) {
        b.editingLayout = NO;
        b.selectedInEditing = NO;
    }
    [self layoutQuickButtons];

    [_layoutBar removeFromSuperview];
    _layoutBar = nil;
    _sizeSegmented = nil;

    // 退出编辑后恢复全屏输入层
    _inputLayer.userInteractionEnabled = YES;

    [self layoutPadControls];
    [self enforceViewOrder];
    [self setPaused:NO];
}

- (void)buildLayoutBar {
    [_layoutBar removeFromSuperview];

    CGRect bounds = self.view.bounds;
    CGFloat barW = MIN(bounds.size.width - 40.0, 760.0);
    if (barW < 320.0) barW = bounds.size.width - 16.0;
    CGFloat barH = 76.0;

    CGFloat doneW = 72.0;
    CGFloat resetW = 104.0;
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake((bounds.size.width - barW) * 0.5, 12.0, barW, barH)];
    bar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.72];
    bar.layer.cornerRadius = 12.0;
    bar.layer.borderWidth = 1.0;
    bar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
    bar.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;

    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(14.0, 6.0, barW - 28.0, 20.0)];
    tip.text = @"拖动摇杆或按键调整位置（只改位置，大小请用菜单「按键大小」）";
    tip.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    tip.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    [bar addSubview:tip];

    // 编辑模式下不再提供任何大小调节入口：大小统一走菜单「按键大小」
    _sizeSegmented = nil;

    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    reset.frame = CGRectMake(barW - 14.0 - doneW - 8.0 - resetW, 32.0, resetW, 32.0);
    [reset setTitle:@"恢复默认布局" forState:UIControlStateNormal];
    [reset setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.92] forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    reset.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    reset.layer.cornerRadius = 8.0;
    [reset addTarget:self action:@selector(handleResetLayoutTapped) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:reset];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    done.frame = CGRectMake(barW - 14.0 - doneW, 32.0, doneW, 32.0);
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    done.backgroundColor = [UIColor colorWithRed:0.20 green:0.60 blue:1.00 alpha:0.90];
    done.layer.cornerRadius = 8.0;
    [done addTarget:self action:@selector(handleLayoutDoneTapped) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:done];

    [self.view addSubview:bar];
    _layoutBar = bar;
}

/// 点选某个控件：设为当前选中项并同步尺寸档位
- (void)selectPadControlAtIndex:(NSInteger)index {
    if (!_layoutEditing) return;

    NSArray<UIView *> *controls = [self padControls];
    if (index < 0 || index >= 8 || index >= (NSInteger)controls.count) return;

    _selectedPadIndex = index;

    _stick.selectedInEditing = (index == 0);
    NSArray<PadButton *> *buttons = [self padButtons];
    for (NSUInteger i = 0; i < buttons.count; i++) {
        buttons[i].selectedInEditing = ((NSInteger)i + 1 == index);
    }

    if (_sizeSegmented) {
        _sizeSegmented.selectedSegmentIndex = [self sizeOptionIndexForName:kPadControlNames[index]];
    }
}

- (void)handleSizeSegmentChanged:(UISegmentedControl *)seg {
    if (_selectedPadIndex == NSNotFound) {
        seg.selectedSegmentIndex = -1;
        [self flashTip:@"请先点选要调整的摇杆或按键" resumeAfter:NO];
        return;
    }

    NSInteger idx = seg.selectedSegmentIndex;
    if (idx < 0 || idx >= 4) return;

    NSString *name = kPadControlNames[_selectedPadIndex];
    [self persistKeyScale:kPadKeySizeOptions[idx] forName:name];
    [self layoutPadControls];
    [self enforceViewOrder];
}

- (void)handleResetLayoutTapped {
    [_customCenters removeAllObjects];
    _stickRadiusNormalized = 0.0;

    // 只复位位置：按键大小由「按键大小」面板独立管理，这里不再清空
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:kPrefPadLayout];
    [defaults removeObjectForKey:kPrefPadPreset];
    [defaults removeObjectForKey:kPrefQuickLayout];
    _padPreset = kPadPresetClassic;
    if (_quickCenters) [_quickCenters removeAllObjects];
    [self layoutQuickButtons];
    [defaults synchronize];

    _selectedPadIndex = NSNotFound;
    _stick.selectedInEditing = NO;
    for (PadButton *b in [self padButtons]) {
        b.selectedInEditing = NO;
    }
    if (_sizeSegmented) {
        _sizeSegmented.selectedSegmentIndex = -1;
    }

    [self layoutPadControls];
    [self enforceViewOrder];
    [self flashTip:@"已恢复默认布局" resumeAfter:NO];
}

- (void)handleLayoutDoneTapped {
    [self exitLayoutEditMode];
}

#pragma mark - 提示

- (void)showHint:(NSString *)text {
    _hintLabel.text = text;
    _hintLabel.hidden = NO;
    [self enforceViewOrder];
    NSLog(@"[提示] %@", text);
}

- (void)flashTip:(NSString *)text resumeAfter:(BOOL)resume {
    _hintLabel.text = text;
    _hintLabel.hidden = NO;
    _pauseLabel.hidden = YES;

    _tipToken++;
    NSUInteger token = _tipToken;
    __weak PlayViewController *weakSelf = self;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        if (s->_tipToken != token) return;
        s->_hintLabel.hidden = YES;
        if (resume) [s setPaused:NO];
    });
}

#pragma mark - 变速（0.5 ~ 4.0 共 8 档）

/// 当前倍速
- (double)currentSpeed {
    NSInteger idx = _speedIndex;
    if (idx < 0) idx = 0;
    if (idx > 7) idx = 7;
    return kSpeedSteps[idx];
}

/// 读取倍速偏好并同步给音频重采样器
- (void)loadSpeedPreference {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSInteger idx = kSpeedDefaultIndex;
    if ([defaults objectForKey:kPrefSpeedIndex] != nil) {
        idx = [defaults integerForKey:kPrefSpeedIndex];
    }
    if (idx < 0) idx = 0;
    if (idx > 7) idx = 7;
    _speedIndex = idx;
    _speedAcc = 0.0;
    [_core setPlaybackSpeed:[self currentSpeed]];
}

/// 切换倍速：同步音频重采样、清空累加器、持久化
- (void)setSpeedIndex:(NSInteger)index announce:(BOOL)announce {
    if (index < 0) index = 0;
    if (index > 7) index = 7;

    _speedIndex = index;
    _speedAcc = 0.0;
    _lastPresentTime = CACurrentMediaTime();

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setInteger:index forKey:kPrefSpeedIndex];
    [defaults synchronize];

    [_core setPlaybackSpeed:[self currentSpeed]];

    if (announce) {
        [self flashTip:[NSString stringWithFormat:@"变速 %.1f 倍", kSpeedSteps[index]] resumeAfter:NO];
    }
}

/// 8 档变速菜单
- (void)speedSliderChanged:(UISlider *)slider {
    NSInteger best = 0;
    CGFloat diff = (CGFloat)fabs((double)slider.value - kSpeedSteps[0]);
    for (NSInteger i = 1; i < 8; i++) {
        CGFloat d = (CGFloat)fabs((double)slider.value - kSpeedSteps[i]);
        if (d < diff) {
            diff = d;
            best = i;
        }
    }
    if (best != _speedIndex) {
        [self setSpeedIndex:best announce:NO];
    }
    UILabel *valueLabel = (UILabel *)[_tunePanel viewWithTag:811];
    if (valueLabel && [valueLabel isKindOfClass:[UILabel class]]) {
        valueLabel.text = [NSString stringWithFormat:@"当前 %.1f 倍（音画同步）", kSpeedSteps[best]];
    }
}

- (void)presentSpeedMenu {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"游戏变速（音画同步）"
                                                                  message:@"0.5 倍 ~ 4 倍共 8 档，切换时音频自动做增益斜坡"
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    __weak PlayViewController *weakSelf = self;

    for (NSInteger i = 0; i < 8; i++) {
        NSString *title = (i == _speedIndex)
            ? [NSString stringWithFormat:@"%.1f 倍（当前）", kSpeedSteps[i]]
            : [NSString stringWithFormat:@"%.1f 倍", kSpeedSteps[i]];
        NSInteger idx = i;
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            __strong PlayViewController *s = weakSelf;
            if (!s) return;
            [s setSpeedIndex:idx announce:YES];
            [s setPaused:NO];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"返回菜单"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (s) [s presentMainMenu];
    }]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1.0, 1.0);
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - 透明度（无级）

- (void)loadPadOpacityPreference {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    CGFloat opacity = 1.0;
    if ([defaults objectForKey:kPrefPadOpacity] != nil) {
        opacity = (CGFloat)[defaults doubleForKey:kPrefPadOpacity];
    }
    if (!isfinite(opacity)) opacity = 1.0;
    _padOpacity = [self clampedOpacity:opacity];
}

- (CGFloat)clampedOpacity:(CGFloat)opacity {
    CGFloat v = opacity;
    if (!isfinite(v)) v = 1.0;
    if (v < kPadOpacityMin) v = kPadOpacityMin;
    if (v > 1.0) v = 1.0;
    return v;
}

- (void)applyPadOpacity:(CGFloat)opacity {
    CGFloat v = [self clampedOpacity:opacity];
    _padOpacity = v;

    _stick.alpha = v;
    for (PadButton *b in [self padButtons]) b.alpha = v;
    for (PadButton *b in _quickButtons) b.alpha = v;
    // D 批：底排五图标纳入透明度作用范围（不参与拖动）
    _padToolBar.alpha = _padAllHidden ? MIN(v, 0.45) : v;
}

/// 全部模拟按键（摇杆方向键 + AB 等功能键）整体隐藏/显示
- (NSArray<NSString *> *)hidePadControlNames {
    NSMutableArray<NSString *> *list = [NSMutableArray arrayWithCapacity:13];
    [list addObjectsFromArray:@[kPadStickName, @"a", @"b", @"aturbo", @"bturbo", @"ab", @"start", @"select"]];
    for (NSInteger i = 0; i < kQuickButtonCount; i++) [list addObject:kQuickButtonKeys[i]];
    return list;
}

- (NSArray<NSString *> *)hidePadToggleNames {
    NSMutableArray<NSString *> *list = [NSMutableArray arrayWithCapacity:10];
    // 批次44：start / select 已永久隐藏（入口只在底排胶囊），不再出现在可勾选列表里
    [list addObjectsFromArray:@[kPadStickName, @"a", @"b", @"aturbo", @"bturbo", @"ab"]];
    for (NSInteger i = 0; i < kQuickButtonCount; i++) [list addObject:kQuickButtonKeys[i]];
    return list;
}

- (NSString *)hidePadToggleTitle:(NSString *)name {
    if ([name isEqualToString:kPadStickName]) return @"摇杆（方向键）";
    if ([name isEqualToString:@"a"]) return @"A 键";
    if ([name isEqualToString:@"b"]) return @"B 键";
    if ([name isEqualToString:@"aturbo"]) return @"A+ 键（连发）";
    if ([name isEqualToString:@"bturbo"]) return @"B+ 键（连发）";
    if ([name isEqualToString:@"ab"]) return @"AB 组合键";
    if ([name isEqualToString:@"start"]) return @"开始 START";
    if ([name isEqualToString:@"select"]) return @"选择 SELECT";
    if ([name isEqualToString:@"qsave"]) return @"快存";
    if ([name isEqualToString:@"qload"]) return @"快读";
    if ([name isEqualToString:@"speedup"]) return @"加速";
    if ([name isEqualToString:@"reset"]) return @"复位";
    return name;
}

- (BOOL)defaultHiddenForControl:(NSString *)name {
    if ([name isEqualToString:@"aturbo"] || [name isEqualToString:@"bturbo"]) return YES;
    return NO;
}

- (BOOL)isPadControlHidden:(NSString *)name {
    if (!name || name.length == 0) return NO;
    if (!_padHiddenMap) [self loadPadHidePreferences];
    NSNumber *flag = _padHiddenMap[name];
    return flag ? flag.boolValue : [self defaultHiddenForControl:name];
}

- (void)loadPadHidePreferences {
    if (!_padHiddenMap) _padHiddenMap = [NSMutableDictionary dictionary];
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kPrefPadHideMap];
    for (NSString *name in [self hidePadControlNames]) {
        NSNumber *flag = saved[name];
        _padHiddenMap[name] = @(flag ? flag.boolValue : [self defaultHiddenForControl:name]);
    }
}

- (void)persistPadHideMap {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *store = [NSMutableDictionary dictionary];
    NSMutableDictionary *quickStore = [NSMutableDictionary dictionary];
    for (NSString *name in [self hidePadControlNames]) {
        BOOL hidden = [self isPadControlHidden:name];
        store[name] = @(hidden);
        for (NSInteger i = 0; i < kQuickButtonCount; i++) {
            if ([kQuickButtonKeys[i] isEqualToString:name]) quickStore[name] = @(!hidden);
        }
    }
    [defaults setObject:store forKey:kPrefPadHideMap];
    if (quickStore.count > 0) [defaults setObject:quickStore forKey:kPrefQuickShow];
    [defaults synchronize];
}

- (void)setPadControlHidden:(BOOL)hidden forName:(NSString *)name {
    if (!name || name.length == 0) return;
    if (!_padHiddenMap) [self loadPadHidePreferences];
    _padHiddenMap[name] = @(hidden);
    [self persistPadHideMap];
}

- (void)applyPadVisibility {
    if (!_padHiddenMap) [self loadPadHidePreferences];
    BOOL allowInput = (!_paused && !_layoutEditing && !_padAllHidden);

    NSArray<PadButton *> *buttons = [self padButtons];
    for (NSUInteger i = 0; i < buttons.count && i < 7; i++) {
        PadButton *btn = buttons[i];
        // 批次44：start / select 恒隐藏且不接收输入，旧显隐表也翻不回来
        BOOL hidden = PadNameIsRetiredCoreKey(kPadButtonNames[i]) ? YES : [self isPadControlHidden:kPadButtonNames[i]];
        btn.hidden = hidden;
        btn.inputEnabled = (allowInput && !hidden);
        if (!btn.inputEnabled) [btn releaseIfNeeded];
    }

    BOOL stickHidden = [self isPadControlHidden:kPadStickName];
    _stick.hidden = stickHidden;
    _stick.inputEnabled = (allowInput && !stickHidden);
    if (!_stick.inputEnabled) [_stick releaseIfNeeded];

    // D 批：底排五图标是工具入口，不随「一键隐藏」消失；全部隐藏时降低不透明度提示当前无键可点
    if (_padToolBar) {
        _padToolBar.hidden = NO;
        _padToolBar.userInteractionEnabled = YES;
        _padToolBar.alpha = _padAllHidden ? MIN(_padOpacity, 0.45) : _padOpacity;
        for (PadToolButton *tb in _padToolButtons) tb.userInteractionEnabled = YES;
    }
    [self layoutPadTools];

    if (!_quickVisible) _quickVisible = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < _quickButtons.count && i < kQuickButtonCount; i++) {
        _quickVisible[kQuickButtonKeys[i]] = @(![self isPadControlHidden:kQuickButtonKeys[i]]);
    }
    [self refreshQuickButtonsVisibility];
    [self layoutQuickButtons];

    [self releaseAllPadButtons];
    if (_core) [_core releaseAllButtons];
}

- (void)applyPadAllHidden:(BOOL)hidden {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray<NSString *> *names = [self hidePadControlNames];

    if (!_padHiddenMap) [self loadPadHidePreferences];

    if (hidden) {
        if (!_padAllHidden) {
            NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
            for (NSString *name in names) snapshot[name] = @([self isPadControlHidden:name]);
            [defaults setObject:snapshot forKey:kPrefPadHideSnapshot];
        }
        for (NSString *name in names) {
            if (_padHiddenMap) _padHiddenMap[name] = @YES;
        }
    } else if (_padAllHidden) {
        NSDictionary *snapshot = [defaults dictionaryForKey:kPrefPadHideSnapshot];
        for (NSString *name in names) {
            NSNumber *flag = snapshot[name];
            if (_padHiddenMap) _padHiddenMap[name] = @(flag ? flag.boolValue : [self defaultHiddenForControl:name]);
        }
    }

    _padAllHidden = hidden;
    [defaults setBool:hidden forKey:kPrefPadHiddenAll];
    [defaults synchronize];
    [self persistPadHideMap];
    [self applyPadVisibility];
}


#pragma mark - 大小无级调节面板

- (void)showPadOpacityPanel {
    [self closeTunePanel];
    [self setPaused:YES];

    CGRect bounds = self.view.bounds;
    if (bounds.size.width < 10.0 || bounds.size.height < 10.0) return;

    CGFloat panelW = MIN(bounds.size.width - 32.0, 520.0);
    CGFloat panelH = 156.0;
    if (panelH > bounds.size.height - 20.0) panelH = bounds.size.height - 20.0;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(floor((bounds.size.width - panelW) * 0.5),
                                                             floor((bounds.size.height - panelH) * 0.5),
                                                             panelW, panelH)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
    panel.layer.cornerRadius = 14.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    [self.view addSubview:panel];
    _tunePanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 10.0, panelW - 32.0, 26.0)];
    title.text = @"按键透明度（无级）";
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    title.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    [panel addSubview:title];

    UILabel *opacityLabel = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 46.0, panelW - 32.0, 20.0)];
    opacityLabel.tag = 801;
    opacityLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.84];
    opacityLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [panel addSubview:opacityLabel];

    UISlider *opacitySlider = [[UISlider alloc] initWithFrame:CGRectMake(16.0, 66.0, panelW - 32.0, 30.0)];
    opacitySlider.minimumValue = (float)kPadOpacityMin;
    opacitySlider.maximumValue = 1.0f;
    opacitySlider.value = (float)_padOpacity;
    [opacitySlider addTarget:self action:@selector(padOpacitySliderChanged:) forControlEvents:UIControlEventValueChanged];
    [opacitySlider addTarget:self action:@selector(padOpacitySliderCommitted:)
            forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [panel addSubview:opacitySlider];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    done.frame = CGRectMake(panelW - 104.0, panelH - 46.0, 88.0, 34.0);
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    done.layer.cornerRadius = 8.0;
    done.layer.borderWidth = 1.0;
    done.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
    [done addTarget:self action:@selector(closeTunePanelTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:done];

    [self refreshTunePanelLabels];
}

/// 按键位置面板：只调位置（预设 / 自由拖动），不改变任何按键大小
- (void)showPadLayoutPanel {
    [self closeTunePanel];
    [self setPaused:YES];
    [self acquirePauseSource:NESPauseSourceLayoutEdit];

    CGRect bounds = self.view.bounds;
    if (bounds.size.width < 10.0 || bounds.size.height < 10.0) return;

    CGFloat panelW = MIN(bounds.size.width - 32.0, 520.0);
    CGFloat panelH = 226.0;
    if (panelH > bounds.size.height - 20.0) panelH = bounds.size.height - 20.0;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(floor((bounds.size.width - panelW) * 0.5),
                                                             floor((bounds.size.height - panelH) * 0.5),
                                                             panelW, panelH)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
    panel.layer.cornerRadius = 14.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    [self.view addSubview:panel];
    _tunePanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 10.0, panelW - 32.0, 26.0)];
    title.text = @"按键位置（只改位置，不改大小）";
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    title.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    [panel addSubview:title];

    UILabel *presetLabel = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 44.0, panelW - 32.0, 18.0)];
    presetLabel.tag = 806;
    presetLabel.text = @"排布预设（点按立即切换，只改位置）";
    presetLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.84];
    presetLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [panel addSubview:presetLabel];

    CGFloat presetBtnW = floor((panelW - 32.0 - 8.0) * 0.5);
    for (NSInteger i = 0; i < 2; i++) {
        UIButton *presetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        presetBtn.tag = 804 + i;
        presetBtn.frame = CGRectMake(16.0 + i * (presetBtnW + 8.0), 64.0, presetBtnW, 36.0);
        [presetBtn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
        presetBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        presetBtn.layer.cornerRadius = 8.0;
        presetBtn.layer.borderWidth = 1.0;
        presetBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
        if (i == 0) {
            [presetBtn addTarget:self action:@selector(padPresetClassicButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
        } else {
            [presetBtn addTarget:self action:@selector(padPresetCompactButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
        }
        [panel addSubview:presetBtn];
    }

    UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 108.0, panelW - 32.0, 34.0)];
    note.text = @"大小请用菜单里的「按键大小」单独调，两边互不干扰";
    note.numberOfLines = 2;
    note.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    note.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    [panel addSubview:note];

    UIButton *freeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    freeBtn.tag = 807;
    freeBtn.frame = CGRectMake(16.0, 148.0, panelW - 32.0, 34.0);
    [freeBtn setTitle:@"进入自由拖动（只调位置）" forState:UIControlStateNormal];
    [freeBtn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
    freeBtn.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    freeBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    freeBtn.layer.cornerRadius = 8.0;
    freeBtn.layer.borderWidth = 1.0;
    freeBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
    [freeBtn addTarget:self action:@selector(enterLayoutFromTunePanel:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:freeBtn];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    done.tag = 808;
    done.frame = CGRectMake(panelW - 104.0, panelH - 46.0, 88.0, 34.0);
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    done.backgroundColor = [UIColor colorWithRed:0.20 green:0.60 blue:1.00 alpha:0.90];
    done.layer.cornerRadius = 8.0;
    [done addTarget:self action:@selector(closeTunePanelTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:done];

    [self refreshTunePanelLabels];
}

/// 按键大小面板：只调大小（整体 + 单键），完全不改变任何按键位置
- (void)showKeySizePanel {
    [self closeTunePanel];
    [self setPaused:YES];
    [self acquirePauseSource:NESPauseSourceLayoutEdit];

    CGRect bounds = self.view.bounds;
    if (bounds.size.width < 10.0 || bounds.size.height < 10.0) return;

    CGFloat panelW = MIN(bounds.size.width - 32.0, 520.0);
    CGFloat panelH = 330.0;
    if (panelH > bounds.size.height - 20.0) panelH = bounds.size.height - 20.0;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(floor((bounds.size.width - panelW) * 0.5),
                                                             floor((bounds.size.height - panelH) * 0.5),
                                                             panelW, panelH)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
    panel.layer.cornerRadius = 14.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    [self.view addSubview:panel];
    _tunePanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 10.0, panelW - 32.0, 26.0)];
    title.text = @"按键大小（只改大小，不改位置）";
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    title.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    [panel addSubview:title];

    UILabel *scaleLabel = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 42.0, panelW - 32.0, 20.0)];
    scaleLabel.tag = 802;
    scaleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.84];
    scaleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [panel addSubview:scaleLabel];

    UISlider *scaleSlider = [[UISlider alloc] initWithFrame:CGRectMake(16.0, 62.0, panelW - 32.0, 30.0)];
    scaleSlider.minimumValue = (float)kPadScaleMin;
    scaleSlider.maximumValue = (float)kPadScaleMax;
    scaleSlider.value = (float)_padScale;
    [scaleSlider addTarget:self action:@selector(padScaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [scaleSlider addTarget:self action:@selector(padScaleSliderCommitted:)
         forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [panel addSubview:scaleSlider];
    _padScaleSlider = scaleSlider;

    UILabel *keyLabel = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 100.0, panelW - 32.0, 20.0)];
    keyLabel.tag = 803;
    keyLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.84];
    keyLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [panel addSubview:keyLabel];

    // 单键目标选择：批次44 起只列 6 个可见控件（start / select 已隐藏，不再提供选中），两行三列
    NSArray<NSString *> *titles = @[@"摇杆", @"A", @"B", @"连发A", @"连发B", @"A+B"];
    CGFloat gap = 8.0;
    CGFloat btnW = floor((panelW - 32.0 - gap * 2.0) / 3.0);
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        NSInteger realIndex = PadControlIndexForEditable(i);
        if (realIndex == NSNotFound) continue;
        NSInteger row = i / 3;
        NSInteger col = i % 3;
        UIButton *t = [UIButton buttonWithType:UIButtonTypeSystem];
        t.tag = 900 + realIndex;
        t.frame = CGRectMake(16.0 + col * (btnW + gap), 122.0 + row * 38.0, btnW, 32.0);
        [t setTitle:titles[(NSUInteger)i] forState:UIControlStateNormal];
        [t setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
        t.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        t.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        t.layer.cornerRadius = 8.0;
        t.layer.borderWidth = 1.0;
        t.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
        [t addTarget:self action:@selector(keySizeTargetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [panel addSubview:t];
    }

    UISlider *keySlider = [[UISlider alloc] initWithFrame:CGRectMake(16.0, 204.0, panelW - 32.0, 30.0)];
    keySlider.tag = 810;
    keySlider.minimumValue = (float)kPadScaleMin;
    keySlider.maximumValue = (float)kPadScaleMax;
    NSInteger sel = _selectedPadIndex;
    if (sel != NSNotFound && sel >= 0 && sel < 8) {
        keySlider.value = (float)[self keyScaleForName:kPadControlNames[sel]];
    } else {
        keySlider.value = 1.0f;
    }
    [keySlider addTarget:self action:@selector(keyScaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [keySlider addTarget:self action:@selector(keyScaleSliderCommitted:)
        forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [panel addSubview:keySlider];
    _keyScaleSlider = keySlider;

    UIButton *resetSize = [UIButton buttonWithType:UIButtonTypeSystem];
    resetSize.tag = 813;
    resetSize.frame = CGRectMake(16.0, panelH - 46.0, 112.0, 34.0);
    [resetSize setTitle:@"恢复默认大小" forState:UIControlStateNormal];
    [resetSize setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.90] forState:UIControlStateNormal];
    resetSize.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    resetSize.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    resetSize.layer.cornerRadius = 8.0;
    [resetSize addTarget:self action:@selector(padSizeResetTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:resetSize];

    // D 批：一键隐藏并入「按键大小」二级页（原独立入口取消）
    UIButton *hideAll = [UIButton buttonWithType:UIButtonTypeSystem];
    hideAll.tag = 814;
    hideAll.frame = CGRectMake(136.0, panelH - 46.0, MAX(72.0, panelW - 248.0), 34.0);
    [hideAll setTitle:(_padAllHidden ? @"已隐藏全部（点按恢复）" : @"一键隐藏全部按键") forState:UIControlStateNormal];
    [hideAll setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.92] forState:UIControlStateNormal];
    hideAll.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    hideAll.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    hideAll.layer.cornerRadius = 8.0;
    [hideAll addTarget:self action:@selector(padHideAllTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:hideAll];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    done.tag = 808;
    done.frame = CGRectMake(panelW - 104.0, panelH - 46.0, 88.0, 34.0);
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    done.backgroundColor = [UIColor colorWithRed:0.20 green:0.60 blue:1.00 alpha:0.90];
    done.layer.cornerRadius = 8.0;
    [done addTarget:self action:@selector(closeTunePanelTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:done];

    [self refreshTunePanelLabels];
}

/// 恢复默认大小（只影响大小，不动任何位置）
- (void)padSizeResetTapped:(UIButton *)sender {
    _padScale = 1.0;
    if (_keyScales) [_keyScales removeAllObjects];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:1.0 forKey:kPrefPadScale];
    [defaults removeObjectForKey:kPrefPadKeySize];
    [defaults synchronize];

    if (_padScaleSlider) _padScaleSlider.value = 1.0f;
    UISlider *keySlider = (UISlider *)[_tunePanel viewWithTag:810];
    if (keySlider && [keySlider isKindOfClass:[UISlider class]]) keySlider.value = 1.0f;

    [self layoutPadControls];
    [self layoutQuickButtons];
    [self refreshTunePanelLabels];
}

/// 选择要单独调大小的控件（不影响任何位置）
- (void)keySizeTargetTapped:(UIButton *)sender {
    NSInteger idx = sender.tag - 900;
    if (idx < 0 || idx >= 8) return;
    _selectedPadIndex = idx;

    for (NSInteger i = 0; i < kPadEditableControlCount; i++) {
        NSInteger realIndex = PadControlIndexForEditable(i);
        if (realIndex == NSNotFound) continue;
        UIButton *b = (UIButton *)[_tunePanel viewWithTag:900 + realIndex];
        if (![b isKindOfClass:[UIButton class]]) continue;
        BOOL active = (realIndex == idx);
        b.backgroundColor = active ? [UIColor colorWithRed:0.20 green:0.60 blue:1.00 alpha:0.85]
                                   : [UIColor colorWithWhite:1.0 alpha:0.12];
    }

    UISlider *keySlider = (UISlider *)[_tunePanel viewWithTag:810];
    if ([keySlider isKindOfClass:[UISlider class]]) {
        keySlider.value = (float)[self keyScaleForName:kPadControlNames[idx]];
    }
    [self refreshTunePanelLabels];
}

/// 变速面板：滑杆即时生效，关闭后立刻恢复运行
- (void)showSpeedPanel {
    [self closeTunePanel];
    // 关键修复：变速必须边拖边看到画面和音调变化，因此这里强制恢复运行；
    // 同时保证从菜单进入本面板后不会停留在暂停态（旧版选完速度仍冻结，必须再进一次菜单才恢复）
    if (_paused) [self setPaused:NO];

    CGRect bounds = self.view.bounds;
    if (bounds.size.width < 10.0 || bounds.size.height < 10.0) return;

    CGFloat panelW = MIN(bounds.size.width - 32.0, 520.0);
    CGFloat panelH = 196.0;
    if (panelH > bounds.size.height - 20.0) panelH = bounds.size.height - 20.0;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(floor((bounds.size.width - panelW) * 0.5),
                                                             floor((bounds.size.height - panelH) * 0.5),
                                                             panelW, panelH)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
    panel.layer.cornerRadius = 14.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    [self.view addSubview:panel];
    _tunePanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 10.0, panelW - 32.0, 26.0)];
    title.text = @"游戏变速（0.5 ~ 4.0 倍）";
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    title.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    [panel addSubview:title];

    UILabel *valueLabel = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 46.0, panelW - 32.0, 24.0)];
    valueLabel.tag = 811;
    valueLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    valueLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    [panel addSubview:valueLabel];

    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(16.0, 76.0, panelW - 32.0, 30.0)];
    slider.tag = 812;
    slider.minimumValue = (float)kSpeedSteps[0];
    slider.maximumValue = (float)kSpeedSteps[7];
    slider.value = (float)[self currentSpeed];
    [slider addTarget:self action:@selector(speedSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:slider];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    done.tag = 808;
    done.frame = CGRectMake(panelW - 104.0, panelH - 46.0, 88.0, 34.0);
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    done.backgroundColor = [UIColor colorWithRed:0.20 green:0.60 blue:1.00 alpha:0.90];
    done.layer.cornerRadius = 8.0;
    [done addTarget:self action:@selector(closeTunePanelTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:done];

    [self refreshTunePanelLabels];
}

- (void)closeTunePanelTapped:(UIButton *)sender {
    [self closeTunePanel];
}

#pragma mark - 布局面板内的预设按钮

- (void)padPresetClassicButtonTapped:(UIButton *)sender {
    [self applyPadPreset:kPadPresetClassic];
    [self refreshTunePanelLabels];
}

- (void)padPresetCompactButtonTapped:(UIButton *)sender {
    [self applyPadPreset:kPadPresetCompact];
    [self refreshTunePanelLabels];
}

- (void)enterLayoutFromTunePanel:(UIButton *)sender {
    [self closeTunePanel];
    [self enterLayoutEditMode];
}

- (void)closeTunePanel {
    if (!_tunePanel) return;
    [_tunePanel removeFromSuperview];
    _tunePanel = nil;
    _padScaleSlider = nil;
    _keyScaleSlider = nil;
    _selectedPadIndex = NSNotFound;

    [self releasePauseSource:NESPauseSourceLayoutEdit];

    // 面板关闭后立即恢复运行：菜单/面板是暂停态打开，若这里不恢复，画面会一直停在冻结帧
    if (!_layoutEditing && _paused && _romReady && _pauseSources == 0) {
        [self setPaused:NO];
    }
}

- (void)refreshTunePanelLabels {
    if (!_tunePanel) return;

    UILabel *speedLabel = (UILabel *)[_tunePanel viewWithTag:811];
    if (speedLabel && [speedLabel isKindOfClass:[UILabel class]]) {
        speedLabel.text = [NSString stringWithFormat:@"当前 %.1f 倍（音画同步）", kSpeedSteps[_speedIndex]];
    }

    UILabel *opacityLabel = (UILabel *)[_tunePanel viewWithTag:801];
    if (opacityLabel) {
        opacityLabel.text = [NSString stringWithFormat:@"按键透明度：%.0f%%（下限 %.0f%%）",
                             _padOpacity * 100.0, kPadOpacityMin * 100.0];
    }

    UILabel *scaleLabel = (UILabel *)[_tunePanel viewWithTag:802];
    if (scaleLabel) {
        scaleLabel.text = [NSString stringWithFormat:@"整体按键大小：%.2f 倍（下限 %.2f 倍）",
                           _padScale, kPadScaleMin];
    }

    UILabel *keyLabel = (UILabel *)[_tunePanel viewWithTag:803];
    if (keyLabel) {
        NSInteger idx = _selectedPadIndex;
        if (idx == NSNotFound || idx < 0 || idx >= 8) {
            keyLabel.text = @"单键大小：请先点选下方目标按键";
        } else {
            keyLabel.text = [NSString stringWithFormat:@"单键大小（%@）：%.2f 倍",
                             kPadControlNames[idx], [self keyScaleForName:kPadControlNames[idx]]];
        }
    }

    for (NSInteger i = 0; i < 2; i++) {
        UIButton *btn = (UIButton *)[_tunePanel viewWithTag:804 + i];
        if (![btn isKindOfClass:[UIButton class]]) continue;
        BOOL isClassic = (i == 0);
        BOOL active = isClassic ? ![_padPreset isEqualToString:kPadPresetCompact]
                                : [_padPreset isEqualToString:kPadPresetCompact];
        NSString *base = isClassic ? @"经典家用机" : @"掌机紧凑";
        [btn setTitle:(active ? [NSString stringWithFormat:@"✓ %@", base] : base)
             forState:UIControlStateNormal];
        btn.backgroundColor = active ? [UIColor colorWithWhite:1.0 alpha:0.22]
                                     : [UIColor colorWithWhite:1.0 alpha:0.06];
    }
}

- (void)padOpacitySliderChanged:(UISlider *)slider {
    [self applyPadOpacity:(CGFloat)slider.value];
    [self refreshTunePanelLabels];
}

- (void)padOpacitySliderCommitted:(UISlider *)slider {
    CGFloat v = [self clampedOpacity:(CGFloat)slider.value];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:(double)v forKey:kPrefPadOpacity];
    [defaults synchronize];
    [self applyPadOpacity:v];
    [self refreshTunePanelLabels];
}

/// 整体大小无级调节：只重排布局，松手才写盘
- (void)applyPadScaleContinuous:(double)scale persist:(BOOL)persist {
    double v = [self normalizedScale:scale];
    _padScale = (CGFloat)v;

    [self layoutPadControls];
    [self layoutQuickButtons];
    [self enforceViewOrder];

    if (_padScaleSlider) _padScaleSlider.value = (float)v;
    [self refreshTunePanelLabels];

    if (persist) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setDouble:v forKey:kPrefPadScale];
        [defaults synchronize];
    }
}

- (void)padScaleSliderChanged:(UISlider *)slider {
    [self applyPadScaleContinuous:(double)slider.value persist:NO];
}

- (void)padScaleSliderCommitted:(UISlider *)slider {
    [self applyPadScaleContinuous:(double)slider.value persist:YES];
}

- (void)keyScaleSliderChanged:(UISlider *)slider {
    NSInteger idx = _selectedPadIndex;
    if (idx == NSNotFound || idx < 0 || idx >= 8) return;

    double v = [self normalizedScale:(double)slider.value];
    NSString *name = kPadControlNames[idx];
    if (!_keyScales) _keyScales = [NSMutableDictionary dictionary];
    _keyScales[name] = @(v);

    [self layoutPadControls];
    [self layoutQuickButtons];
    [self refreshTunePanelLabels];
}

- (void)keyScaleSliderCommitted:(UISlider *)slider {
    NSInteger idx = _selectedPadIndex;
    if (idx == NSNotFound || idx < 0 || idx >= 8) return;

    double v = [self normalizedScale:(double)slider.value];
    [self persistKeyScale:v forName:kPadControlNames[idx]];
    [self layoutPadControls];
    [self refreshTunePanelLabels];
}

#pragma mark - 两套默认排布预设

- (void)applyPadPreset:(NSString *)preset {
    NSString *target = [preset isEqualToString:kPadPresetCompact] ? kPadPresetCompact : kPadPresetClassic;
    _padPreset = target;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:target forKey:kPrefPadPreset];

    // 只清掉 8 个控件的位置条目，保留其余自定义数据
    NSDictionary *saved = [defaults dictionaryForKey:kPrefPadLayout];
    if ([saved isKindOfClass:[NSDictionary class]] && saved.count > 0) {
        NSMutableDictionary *rest = [saved mutableCopy];
        for (NSInteger i = 0; i < 8; i++) {
            [rest removeObjectForKey:kPadControlNames[i]];
        }
        if (rest.count > 0) {
            [defaults setObject:rest forKey:kPrefPadLayout];
        } else {
            [defaults removeObjectForKey:kPrefPadLayout];
        }
    }
    [defaults synchronize];

    if (_customCenters) [_customCenters removeAllObjects];
    _stickRadiusNormalized = 0.0;

    [self layoutPadControls];
    [self enforceViewOrder];

    [self flashTip:([target isEqualToString:kPadPresetCompact] ? @"已切换：掌机紧凑排布"
                                                               : @"已切换：经典家用机排布")
       resumeAfter:NO];
}

- (void)handlePresetTapped {
    NSString *next = [_padPreset isEqualToString:kPadPresetCompact] ? kPadPresetClassic : kPadPresetCompact;
    [self applyPadPreset:next];
}

- (void)handlePresetClassicTapped {
    [self applyPadPreset:kPadPresetClassic];
}

- (void)handlePresetCompactTapped {
    [self applyPadPreset:kPadPresetCompact];
}

#pragma mark - 快捷按键面板

- (void)buildQuickButtons {
    for (PadButton *old in _quickButtons) {
        [old removeFromSuperview];
    }
    if (!_quickButtons) _quickButtons = [NSMutableArray array];
    [_quickButtons removeAllObjects];

    __weak PlayViewController *weakSelf = self;

    for (NSInteger i = 0; i < kQuickButtonCount; i++) {
        PadButton *btn = [PadButton buttonWithShape:PadButtonShapeRoundedRect];
        btn.tag = i;
        btn.inputEnabled = YES;
        btn.core = _core;
        btn.titleLabel.text = kQuickButtonTitles[i];
        btn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
        // 批次44：浮层改纯图标，文字全部隐藏（PadButton 无图标能力，这里内嵌 UIImageView 承载）
        btn.titleLabel.hidden = YES;

        UIImageView *iconView = [[UIImageView alloc] initWithImage:[self glassIconNamed:kQuickButtonIcons[i]]];
        iconView.contentMode = UIViewContentModeScaleAspectFit;
        iconView.userInteractionEnabled = NO;
        iconView.tag = 951;
        [btn addSubview:iconView];

        NSString *key = kQuickButtonKeys[i];
        __weak PadButton *weakButton = btn;

        btn.onPressChanged = ^(BOOL pressed) {
            if (!pressed) return;
            __strong PlayViewController *s = weakSelf;
            if (s) [s triggerQuickActionForKey:key];
        };
        btn.onLayoutChanged = ^{
            __strong PlayViewController *s = weakSelf;
            PadButton *strongButton = weakButton;
            if (s && strongButton) [s persistQuickCenterForButton:strongButton];
        };
        btn.onSelectRequested = ^{
            __strong PlayViewController *s = weakSelf;
            if (s) [s flashTip:@"快捷按键不支持单独选大小，请用统一的按键大小调节" resumeAfter:NO];
        };

        [self.view addSubview:btn];
        [_quickButtons addObject:btn];
    }

    [self refreshQuickButtonsVisibility];
    [self layoutQuickButtons];
}

- (void)loadQuickPreferences {
    if (!_quickVisible) _quickVisible = [NSMutableDictionary dictionary];
    if (!_quickCenters) _quickCenters = [NSMutableDictionary dictionary];
    if (!_quickScales) _quickScales = [NSMutableDictionary dictionary];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    NSDictionary *show = [defaults dictionaryForKey:kPrefQuickShow];
    for (NSInteger i = 0; i < kQuickButtonCount; i++) {
        NSString *key = kQuickButtonKeys[i];
        BOOL on = YES;
        if ([show isKindOfClass:[NSDictionary class]] && show[key] != nil) {
            on = [show[key] boolValue];
        }
        _quickVisible[key] = @(on);
    }

    NSDictionary *savedLayout = [defaults dictionaryForKey:kPrefQuickLayout];
    if ([savedLayout isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in savedLayout) {
            // 批次44：speeddown 已整条删除，旧存档里残留的键直接丢弃
            if (![self isQuickKeySupported:key]) continue;
            NSString *value = savedLayout[key];
            if (![value isKindOfClass:[NSString class]]) continue;
            NSArray *parts = [value componentsSeparatedByString:@","];
            if (parts.count < 2) continue;
            CGFloat nx = (CGFloat)[parts[0] doubleValue];
            CGFloat ny = (CGFloat)[parts[1] doubleValue];
            nx = MAX(0.02, MIN(0.98, nx));
            ny = MAX(0.02, MIN(0.98, ny));
            _quickCenters[key] = [NSValue valueWithCGPoint:CGPointMake(nx, ny)];
            if (parts.count >= 3) {
                _quickScales[key] = @([self normalizedScale:[parts[2] doubleValue]]);
            }
        }
    }

    [self refreshQuickButtonsVisibility];
    [self layoutQuickButtons];
}

- (void)refreshQuickButtonsVisibility {
    if (!_quickVisible) _quickVisible = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < _quickButtons.count && i < kQuickButtonCount; i++) {
        PadButton *btn = _quickButtons[i];
        NSString *key = kQuickButtonKeys[i];
        BOOL on = ![self isPadControlHidden:key];
        _quickVisible[key] = @(on);
        btn.hidden = !on;
        btn.inputEnabled = (on && _savePanel == nil);
    }
}


- (void)layoutQuickButtons {
    CGSize size = self.view.bounds.size;
    if (size.width < 40.0 || size.height < 40.0) return;

    CGFloat top = 96.0;
    if (@available(iOS 11.0, *)) {
        top = MAX(top, self.view.safeAreaInsets.top + 54.0);
    }

    for (NSUInteger i = 0; i < _quickButtons.count && i < kQuickButtonCount; i++) {
        PadButton *btn = _quickButtons[i];
        NSString *key = kQuickButtonKeys[i];

        CGFloat scale = 1.0;
        NSNumber *savedScale = _quickScales[key];
        if (savedScale) scale = (CGFloat)[self normalizedScale:savedScale.doubleValue];

        CGFloat baseSide = MIN(size.width * 0.13, 58.0);
        CGFloat side = MAX(30.0, baseSide * scale);
        CGFloat w = side * 1.34;
        CGFloat h = side;

        CGPoint center = CGPointMake(size.width - w * 0.5 - 12.0,
                                     top + h * 0.5 + (CGFloat)i * (h + 10.0));

        NSValue *saved = _quickCenters[key];
        if (saved) {
            CGPoint n = saved.CGPointValue;
            center = CGPointMake(n.x * size.width, n.y * size.height);
        }

        center.x = MAX(w * 0.5, MIN(size.width - w * 0.5, center.x));
        center.y = MAX(h * 0.5, MIN(size.height - h * 0.5, center.y));

        btn.bounds = CGRectMake(0.0, 0.0, w, h);
        btn.center = center;

        // 批次44：纯图标浮层，图标居中留 4pt 内边距
        UIImageView *iconView = (UIImageView *)[btn viewWithTag:951];
        if ([iconView isKindOfClass:[UIImageView class]]) {
            CGFloat inset = 4.0;
            iconView.frame = CGRectMake(inset, inset, MAX(0.0, w - inset * 2.0), MAX(0.0, h - inset * 2.0));
        }
    }
}

- (nullable PadButton *)quickButtonAtPoint:(CGPoint)point {
    for (NSInteger i = (NSInteger)_quickButtons.count - 1; i >= 0; i--) {
        PadButton *btn = _quickButtons[(NSUInteger)i];
        if (btn.hidden) continue;
        if (CGRectContainsPoint(btn.frame, point)) return btn;
    }
    return nil;
}

- (nullable NSString *)quickKeyForButton:(nullable PadButton *)button {
    if (!button) return nil;
    NSUInteger idx = [_quickButtons indexOfObjectIdenticalTo:button];
    if (idx == NSNotFound || idx >= kQuickButtonCount) return nil;
    return kQuickButtonKeys[idx];
}

- (BOOL)isQuickKeySupported:(NSString *)key {
    if (key.length == 0) return NO;
    for (NSInteger i = 0; i < kQuickButtonCount; i++) {
        if ([kQuickButtonKeys[i] isEqualToString:key]) return YES;
    }
    return NO;
}

- (NSString *)quickStatePath {
    NSString *docs = [self documentsDirectory];
    if (!docs) return nil;
    NSString *name = [NSString stringWithFormat:@"%@.quick.sta", _saveKey];
    return [docs stringByAppendingPathComponent:name];
}

/// 快捷动作：不暂停游戏，读档后直接继续
- (void)triggerQuickActionForKey:(NSString *)key {
    if (key.length == 0) return;

    if ([key isEqualToString:@"qsave"]) {
        NSString *path = [self quickStatePath];
        if (path.length == 0) {
            [self flashTip:@"快速存档失败：路径无效" resumeAfter:NO];
            return;
        }
        BOOL ok = [_core saveStateToPath:path];
        [self flashTip:(ok ? @"已快速存档" : @"快速存档失败") resumeAfter:NO];
        return;
    }

    if ([key isEqualToString:@"qload"]) {
        // 批次十九：取消 3 秒双击确认，点一次即直接读取快速存档
        NSString *path = [self quickStatePath];
        if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [self flashTip:@"还没有快速存档" resumeAfter:NO];
            return;
        }
        BOOL ok = [_core loadStateFromPath:path];
        [self flashTip:(ok ? @"已读取快速存档" : @"快速读档失败") resumeAfter:NO];
        return;
    }

    if ([key isEqualToString:@"speedup"]) {
        [self setSpeedIndex:(_speedIndex + 1) announce:YES];
        return;
    }

    if ([key isEqualToString:@"hideall"]) {
        BOOL next = !_padAllHidden;
        [self applyPadAllHidden:next];
        [self flashTip:(next ? @"已隐藏全部按键（「显示按键」可恢复）" : @"已显示全部按键") resumeAfter:NO];
        return;
    }

    if ([key isEqualToString:@"reset"]) {
        [_core reset];
        [self releaseAllPadButtons];
        for (PadButton *qb in _quickButtons) qb.pressed = NO;
        [self flashTip:@"已复位游戏" resumeAfter:NO];
        return;
    }
}

/// 底排「快速存档」：直接写 .quick.sta，不弹面板
- (void)quickSaveDirect {
    [self triggerQuickActionForKey:@"qsave"];
}

/// 底排「快速读档」：直接读 .quick.sta，无二次确认
- (void)quickLoadDirect {
    [self triggerQuickActionForKey:@"qload"];
}

- (void)persistQuickCenterForButton:(PadButton *)button {
    if (!button) return;
    NSString *key = [self quickKeyForButton:button];
    if (key.length == 0) return;

    CGSize size = self.view.bounds.size;
    if (size.width < 1.0 || size.height < 1.0) return;

    if (!_quickCenters) _quickCenters = [NSMutableDictionary dictionary];
    CGFloat nx = MAX(0.02, MIN(0.98, button.center.x / size.width));
    CGFloat ny = MAX(0.02, MIN(0.98, button.center.y / size.height));
    _quickCenters[key] = [NSValue valueWithCGPoint:CGPointMake(nx, ny)];

    NSMutableDictionary *store = [NSMutableDictionary dictionary];
    for (NSString *name in _quickCenters) {
        CGPoint n = [_quickCenters[name] CGPointValue];
        store[name] = [NSString stringWithFormat:@"%.4f,%.4f", n.x, n.y];
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:store forKey:kPrefQuickLayout];
    [defaults synchronize];
}

- (void)showQuickButtonsPanel {
    [self closeQuickPanel];

    CGRect bounds = self.view.bounds;
    if (bounds.size.width < 10.0 || bounds.size.height < 10.0) return;

    const NSInteger rows = 7;
    CGFloat panelW = MIN(bounds.size.width - 28.0, 520.0);
    CGFloat headerH = 46.0;
    CGFloat rowH = 46.0;
    CGFloat footerH = 54.0;
    CGFloat panelH = headerH + rowH * (CGFloat)rows + footerH;
    CGFloat maxPanelH = bounds.size.height - 16.0;
    if (panelH > maxPanelH) {
        rowH = floor((maxPanelH - headerH - footerH) / (CGFloat)rows);
        rowH = MAX(34.0, rowH);
        panelH = MIN(maxPanelH, headerH + rowH * (CGFloat)rows + footerH);
    }

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(floor((bounds.size.width - panelW) * 0.5),
                                                             floor((bounds.size.height - panelH) * 0.5),
                                                             panelW, panelH)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
    panel.layer.cornerRadius = 14.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    [self.view addSubview:panel];
    _quickPanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 8.0, panelW - 32.0, 28.0)];
    title.text = @"按键显示（勾选后显示到屏幕）";
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    title.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
    [panel addSubview:title];

    CGFloat sideInset = 12.0;
    CGFloat colGap = 10.0;
    CGFloat colW = floor((panelW - sideInset * 2.0 - colGap) / 2.0);
    CGFloat toggleW = MIN(74.0, floor(colW * 0.52));
    NSArray<NSString *> *names = [self hidePadToggleNames];

    for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
        NSInteger col = i / rows;
        NSInteger row = i % rows;
        NSString *name = names[(NSUInteger)i];
        CGFloat x = sideInset + (CGFloat)col * (colW + colGap);
        CGFloat y = headerH + rowH * (CGFloat)row;

        UILabel *rowLabel = [[UILabel alloc] initWithFrame:CGRectMake(x + 8.0, y, colW - toggleW - 16.0, rowH)];
        rowLabel.text = [self hidePadToggleTitle:name];
        rowLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
        rowLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        rowLabel.adjustsFontSizeToFitWidth = YES;
        rowLabel.minimumScaleFactor = 0.7;
        [panel addSubview:rowLabel];

        UIButton *toggle = [UIButton buttonWithType:UIButtonTypeSystem];
        toggle.frame = CGRectMake(x + colW - toggleW, y + floor((rowH - 30.0) * 0.5), toggleW, 30.0);
        toggle.tag = i;
        NSString *stateTitle = [self isPadControlHidden:name] ? @"已隐藏" : @"显示中";
        [toggle setTitle:stateTitle forState:UIControlStateNormal];
        [toggle setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
        toggle.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        toggle.layer.cornerRadius = 8.0;
        toggle.layer.borderWidth = 1.0;
        toggle.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
        [toggle addTarget:self action:@selector(padToggleTapped:) forControlEvents:UIControlEventTouchUpInside];
        [panel addSubview:toggle];
    }

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16.0, panelH - 44.0, panelW - 140.0, 32.0)];
    hint.text = @"隐藏的按键不再响应触摸，位置在「调整按键布局」中拖动";
    hint.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    hint.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    hint.numberOfLines = 2;
    [panel addSubview:hint];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(panelW - 104.0, panelH - 44.0, 88.0, 32.0);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    close.layer.cornerRadius = 8.0;
    close.layer.borderWidth = 1.0;
    close.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
    [close addTarget:self action:@selector(quickPanelCloseTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];
}


- (void)closeQuickPanel {
    if (!_quickPanel) return;
    [_quickPanel removeFromSuperview];
    _quickPanel = nil;
}

- (void)padToggleTapped:(UIButton *)sender {
    NSArray<NSString *> *names = [self hidePadToggleNames];
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)names.count) return;
    NSString *name = names[(NSUInteger)idx];

    if (_padAllHidden) {
        _padAllHidden = NO;
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kPrefPadHiddenAll];
    }
    [self setPadControlHidden:![self isPadControlHidden:name] forName:name];
    [self applyPadVisibility];
    [self showQuickButtonsPanel];
}


- (void)quickPanelCloseTapped:(UIButton *)sender {
    [self closeQuickPanel];
}

@end

