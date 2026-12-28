//
//  MenuViewController.mm
//  红白机合集 - 首页容器（六列玻璃卡片游戏库 + 拼音搜索 + 玻璃门开启动效）
//
//  S2（已实机通过）：底部四段玻璃标签栏 + 页面容器 + 切页状态保持 + 底图三级回退
//
//  S3 游戏库美化：
//  1. 原 3~4 列 / 高 58pt 的列表式网格改为横屏固定 6 列毛玻璃卡片，内容区左右边距 20pt、
//     列距 12pt，单列宽随屏宽推算（844pt 逻辑宽下约 126pt），卡片高 150pt；
//  2. 卡片伪玻璃四层：半透明白底衬（8%~14%）+ 封面色块竖向渐变（55%~70%）+
//     顶部高光带与斜向反光条 + 1pt 白 35% 外描边与底部暗线收口；
//  3. 封面中央金色双环图形，序号 9pt、标题 11pt；每行卡片底部由玻璃搁板贯穿收口；
//  4. 阴影统一 layer.shadowPath + shouldRasterize，卡片内绝不使用 UIVisualEffectView。
//
//  S3b 搜索：
//  1. 顶部标题区右侧新增真玻璃搜索栏（UIVisualEffectView）与红色搜索按钮；
//  2. 检索交给 NESSearchIndex：全拼 / 首字母 / 标题子串，前缀命中优先；
//  3. 搜索态隐藏底部标签栏并让列表区向下延伸，退出后完整恢复，无结果时给空态。
//
//  S4 开启动效：
//  1. 双扇玻璃门自中轴向左右滑出，连续进度 p∈[0,1] 直接驱动门缝宽度，
//     ease-out cubic 曲线，总时长 500ms；
//  2. 冷启动只播一次（NSUserDefaults 标记），二次进入不重播；
//  3. 中途退出立即停止并移除门板，不留残影，也不拦截触摸。
//

#import "MenuViewController.h"
#import "PlayViewController.h"
#import "NESSearchIndex.h"
#import "NESGameArchiveStore.h"
#import "NESCardActionMenu.h"
#import "NESActionLog.h"
#import "AudioOut.h"
#import "PadSkin.h"
#import "NESSettings.h"
#import "NESLANSession.h"
#import "NESSeriesOpening.h"

#import <math.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <dispatch/dispatch.h>

#pragma mark - 存档判断

static NSString *DocsDirectory(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

static BOOL HasSaveForIdentifier(NSString *identifier) {
    if (identifier.length == 0) return NO;

    // 批次十五根因：存档实际落盘是「<id>.auto.sta」和「<id>.slot1~6.sta」，
    // 这里原来只探「<id>.sav」，于是手动 / 自动存档后一律判不到存档，
    // 金点永远不亮、也永远走不到变色分支。改为一律问存档库要最新存档路径。
    NSString *latest = [[NESGameArchiveStore sharedStore] latestSavePathForIdentifier:identifier];
    if (latest.length > 0) return YES;

    // 兼容更早版本遗留的「<id>.sav」（非空才算有档）
    NSString *docs = DocsDirectory();
    if (!docs) return NO;
    NSString *path = [docs stringByAppendingPathComponent:[identifier stringByAppendingPathExtension:@"sav"]];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return attrs != nil && [attrs fileSize] > 0;
}

#pragma mark - 布局常量

// 长按弹层出现后的一小段时间内，不得把「抬手」当成选中进游戏（上一版直接进游戏的根因）
static CFTimeInterval gMenuSuppressSelectionUntil = 0.0;
/// 飞卡叠飞守卫：同一时刻只允许一张卡带在飞，连续收藏多款时不叠成一团
static BOOL gFlyCardInFlight = NO;
static CFTimeInterval gTabSuppressUntil = 0.0;   // 批次二十九：长按菜单关闭瞬间的残余触摸不许切页

static const CGFloat kSideMargin        = 20.0;   // 标签栏左右外距
static const CGFloat kContentSideInset  = 20.0;   // 内容区左右内距（S3 由 22 收到 20，对齐 6 列口径）
static const CGFloat kTopBarTopGap      = 6.0;
static const CGFloat kTopBarHeight      = 48.0;
static const CGFloat kContentTopGap     = 64.0;
static const CGFloat kContentBottomGap  = 10.0;
static const CGFloat kTabBarHeight      = 56.0;
static const CGFloat kTabBarBottomGap   = 6.0;
static const CGFloat kTabBarCorner      = 26.0;
static const CGFloat kTabItemInset      = 6.0;

// 批次B：标签栏改纯图标无文字。药丸净高 = 56 - 6*2 = 44pt，图标取 24pt，
// 上下各留 10pt，与原来 15pt 粗体标题的视觉重量对齐。
static const CGFloat kTabIconSize       = 34.0; // v1.7.2 五图标无胶囊放大
// 日夜换套图的阈值：与毛玻璃材质同步（syncThemeMaterialsIfNeeded 也用 0.5），
// 保证「玻璃已经变深了但图标还是加深版」这种半截状态不会出现。
static const CGFloat kTabIconNightSwitch = 0.5;
// 图标透明度：素材自带玻璃半透，日夜两套都不再额外压低，避免二次变暗；
// 只在「未选中 + 日间」这一档轻收一点，让选中态的折射提亮更明显。
static const CGFloat kTabIconAlphaIdleDay   = 0.90;
static const CGFloat kTabIconAlphaIdleNight = 1.00;
static const CGFloat kTabIconAlphaOn        = 1.00;
// 选中态不给图标换图（口径：同一套图不做选中变体），但实测「日间加深图 #5B5B60
// 落在红药丸 #D93538 上」对比度只有 1.45，几乎糊成一块。所以在选中时沿图标 alpha
// 轮廓加一圈极轻的白色辉光，把图标从药丸上托起来——和药丸折射提亮是同一路数，
// 既不动素材也不新增选中态图片。数值来自 A 批实测，验收后可单独调这两个常量。
static const CGFloat kTabIconGlowOpacity    = 0.50;
static const CGFloat kTabIconGlowRadius     = 2.0;

static const NSInteger kGridColumns     = 6;      // Build97 主人定:收藏/主页一排6个一页两排
static const CGFloat kGridColumnGap     = 10.0;   // 列距
static const CGFloat kGridRowGap        = 14.0;   // 行距（含挂钩区）
static const CGFloat kGridCardHeight    = 112.0;  // v1.6.9 大卡带高（图片区+底部印字标签区）
static const CGFloat kGridShelfSpace    = 22.0;   // 卡片上方挂钩区 + 下方留白

// 批次三十八：置顶卡片落位规格
// 行高 222 = 卡片高 145.5 + 倾斜后外接框多出来的部分（145.5*cos35 + 列宽*sin35 ≈ 193.8）留白，
// 顶部内边距单独再留 34，避免倾斜后的上角顶到副标题。
static const CGFloat kPinnedRowHeight      = 222.0;   // 批次四十起废弃：行高改按格宽动态算（pinnedRowHeightForWidth:）
// 批次四十：置顶区改横向流式。倾斜 35° 后卡片外接框比卡面宽，一格里必须放得下外接框 + 列距，
// 否则相邻两枚的边角会压在一起。格宽按屏宽均分后向下取整，排满自动换行。
static const CGFloat kPinnedCellMinWidth   = 141.0;
static const CGFloat kPinnedRowBottomPad   = 12.0;
// 竖屏夜间压暗罩强度：与 nightShade 0.45 叠加后，252 的白孔约落到 75 灰（目标 72~78）
static const CGFloat kPortraitDimmerAlpha = 0.16;  // v1.6.8 减弱灰罩
static const CGFloat kPinnedRowTopInset    = 34.0;
static const CGFloat kPinnedCardScale      = 0.92;
static const CGFloat kPinnedTiltDegrees    = 35.0;   // 逆时针 35 度
/// 置顶飞行是否在进行（与收藏飞行动效 gFlyCardInFlight 各自独立，互不吞掉）
static BOOL gPinnedFlightInFlight = NO;
static const CGFloat kCardCorner        = 14.0;
static const CGFloat kCardTitleBandH    = 36.0;   // 卡片底部深色标题带
static const CGFloat kShelfOverhang     = 6.0;    // 搁板左右外扩半列距，行内连成整条

// v1.6.16：新横长方形卡带壳 card_shell.png（1778×1132）窗洞实测比例
static const CGFloat kShellWindowX      = 0.055;
static const CGFloat kShellWindowY      = 0.070;
static const CGFloat kShellWindowW      = 0.890;
static const CGFloat kShellWindowH      = 0.660;   // v1.6.9 图片拉伸填满上方区域，下方留印字标签区

// S5：玻璃门改为「每次进入前台播一次」——冷启动与后台切回都播，菜单内部跳转不播，
// 因此不再使用持久化标记（旧的 nesmenu.glassdoor.played 在覆盖安装/清理缓存后会失效）。
// 批次二：整段时长 2.0s -> 3.0s，开门手感从「太快」放缓到有明显推进感的 3 秒。
// 批次八：整段时长 3.0s -> 4.0s，进一步放慢推进节奏；滑门 / 定格比例与淡出起点都不动。
static const CGFloat kGlassDoorDuration    = 4.0;   // 整段 4000ms
static const CGFloat kGlassDoorSlidePhase  = 0.80;  // 前 80%（3200ms）开门，后 20%（800ms）定格
static const CGFloat kGlassDoorFadeStart   = 0.86;  // 门板滑出这之后才开始淡出，避免途中变透明
static const CGFloat kGlassDoorWatchdog    = 4.35;  // 兜底强制解除触摸拦截（4.0s + 0.35s 余量），防动画回调丢失导致界面卡死
/// 批次八：门板毛玻璃的烘焙模糊半径（以 1pt=1px 的降采样快照为基准，等效屏幕半径约 3 倍）
static const CGFloat kGlassDoorBlurRadius  = 14.0;

// 批次三：日夜主题（灯）
// 1. 灯本身就是开关，画面上不放任何额外按钮；
// 2. 一次点灯 → 2 秒交叉淡化 + 一次轻震，渐变期间再点直接丢弃（不做排队）；
// 3. 每次点灯到下一次可响应至少间隔 2 秒（kLampTapCooldown）；
// 4. 状态写入 NSUserDefaults，重启后恢复上次日夜；
// 5. 开门动画期间不启动主题过渡（门本身拦截触摸，这里再兜一层判定）。
static const CGFloat kThemeFadeDuration    = 2.0;  // v1.6.9：日夜 2 秒交叉淡入+色温渐变，过渡感更强   // 日夜交叉淡化时长（秒）
static const NSTimeInterval kLampTapCooldown = 2.05; // 两次点灯最小间隔（秒）
static NSString * const kThemeNightDefaultsKey = @"nesmenu.theme.night";

// v1.6.16 五套主题：0 洞洞板挂墙 / 1 木质柜子 / 2 玻璃展柜 / 3 街机游戏厅 / 4 太空舱
static NSString * const kNESThemeStyleDefaultsKey = @"nesmenu.theme.style";
static NSString * const kNESThemeStyleDidChangeNotification = @"NESThemeStyleDidChange";
static NSInteger NESCurrentThemeIndex(void) {
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:kNESThemeStyleDefaultsKey];
    return (v < 0 || v > 4) ? 0 : v;
}
static NSArray<NSString *> *NESThemeNames(void) {
    return @[@"洞洞板挂墙", @"木质柜子", @"玻璃展柜", @"街机游戏厅", @"太空舱"];
}
static NSString *NESThemeBackgroundName(NSInteger idx, BOOL night) {
    switch (idx) {
        case 1: return @"theme_wood";
        case 2: return @"theme_glass";
        case 3: return @"theme_arcade";
        case 4: return @"theme_space";
        default: return night ? @"menu_bg_night" : @"menu_bg_day";
    }
}

// v1.6.8：灯做独立高清素材层（从原背景裁切抠图+锐化，背景已去掉灯），
// 不随背景 aspectFill 缩放裁切，完整露出顶部中央、不被卡带遮挡。
static NSString *NESThemeLampName(NSInteger idx, BOOL night) {
    switch (idx) {
        case 1: return @"lamp_wood";            // 黄铜吊灯
        case 2: return @"lamp_glass";           // 轨道射灯
        case 3: return @"lamp_arcade";          // 霓虹圆灯
        case 4: return @"lamp_space";           // 环形吊灯
        default: return night ? @"lamp_pegboard_night" : @"lamp_pegboard_day";  // 双管灯 日灭/夜亮
    }
}
/// 灯显示宽度占屏宽比例（横屏 844pt：洞洞310/木118/玻璃320/街机68/太空150，高度均≤72pt 不挤卡带两排）
static CGFloat NESThemeLampWidthFraction(NSInteger idx) {
    switch (idx) {
        case 1: return 0.140;
        case 2: return 0.380;
        case 3: return 0.081;
        case 4: return 0.178;
        default: return 0.368;
    }
}
/// 各主题背景图真实宽高比（旧代码误用 2.4 把灯裁出屏外，v1.6.8 按实图修正）
static CGFloat NESThemeBackgroundAspect(NSInteger idx) {
    switch (idx) {
        case 1: return 2048.0 / 1152.0;   // theme_wood
        case 2: case 3: case 4: return 2288.0 / 1088.0;
        default: return 2048.0 / 973.0;    // menu_bg_day/night
    }
}

// 灯具在底图（3840×1600）上的归一化外接框：灯架整体不是圆形，是一副装两根平行灯管的
// 长方形金属灯架，外框约占原图宽 29.4%~70.6%、高 9.6%~18.0%，点击命中区按这个框走。
// 批次四：逐像素核对底图后，把外框改为「灯罩上沿 7.8% ～ 灯架下沿 18.2%」，
// 右沿再多放 0.6% 给夜间红光外溢，让搜索胶囊的避让距离算得准。
static const CGFloat kLampNormX0 = 0.325;
static const CGFloat kLampNormY0 = 0.018;
static const CGFloat kLampNormX1 = 0.675;
static const CGFloat kLampNormY1 = 0.115;

// 批次四：搜索胶囊与灯架必须错开。胶囊右对齐顶栏右沿，宽度由「灯架右沿到顶栏右沿」
// 的剩余空间决定，所以 4.7 吋以上 iPhone 仍留在顶栏原位、只自动收窄；
// 空间跌破 kSearchMinWidth（约「找游戏」三字 + 放大镜 + 清除按钮还放得下的下限）时，
// 整条胶囊下移到灯架下方（iPhone SE、iPad 4:3 走这条路）。
static const CGFloat kSearchMaxWidth = 210.0;
static const CGFloat kSearchMinWidth = 88.0;
static const CGFloat kSearchLampGap  = 14.0;

// 日间遮罩（白 55% 压住洞洞板）/ 夜间遮罩（黑 45%）
static const CGFloat kDayShadeAlpha = 0.0;    // v1.6.8：去掉全屏发白罩，改局部光效+色彩分级
static const CGFloat kNightShadeAlpha = 0.0;  // v1.6.8：去掉全屏发黑罩，画面保持鲜艳不灰蒙蒙

// ===== 批次三十三：竖屏灯架完整化（资源零改动）=====
// 底图是 2.4:1，竖屏画布（iPad 竖屏约 3:4）按 ScaleAspectFill 会以「高度铺满」为基准，
// 结果底图被横向放大到屏宽的 2.3 倍，灯架左端与右端直接落在屏幕外。
// 这里给竖屏换一套映射：先把底图缩到「整盏灯横向放得下」，再顶对齐呈现，
// 下方空出来的区域由 _backgroundView2 的底色与白/黑遮罩兜住（与横屏同色系，不露缝）。
static const CGFloat kLampFitMarginRatio = 0.94;   // 竖屏时整盏灯最多占屏宽的比例

// 批次五：液态玻璃折射（路线 B 最小验证）。只给「搜索胶囊」与「标签栏药丸」两处做，
// 灯不做。位移没用离线 PNG 贴图：控件尺寸随布局变（批次四的灯架避让会让胶囊下移、
// iPhone SE 与 iPad 走另一条分支），固定尺寸的位移图对不上；SDF 位移是几十行纯运算，
// 就地算完烘焙成一张 UIImage，播放期只做「换图」这一件事。
static const CGFloat kRefractionBakeScale   = 2.0;    // 烘焙光栅倍率（低于屏幕 3x，省内存省时间）
static const CGFloat kSearchRefractionEdge  = 7.0;    // 搜索胶囊边缘折射带宽（pt）
static const CGFloat kSearchRefractionDisp  = 2.4;    // 搜索胶囊边缘最大位移（pt）
static const CGFloat kPillRefractionEdge    = 6.0;    // 标签栏药丸边缘折射带宽（pt，药丸只 44pt 高，带宽过大会整颗都在扭）
static const CGFloat kPillRefractionDisp    = 3.2;    // 标签栏药丸边缘最大位移（pt）
static const CGFloat kRefractionZoom        = 1.035;  // 内部轻微放大
static const CGFloat kRefractionRebakeDelta = 0.25;   // 日夜渐变跨过该幅度才重烘焙一次

/// 首页四个标签位
typedef NS_ENUM(NSInteger, MenuTabIndex) {
    MenuTabIndexLibrary = 0,   // 游戏库
    MenuTabIndexSaves,         // 存档
    MenuTabIndexFavorites,     // 收藏
    MenuTabIndexSeries,        // 系列 v1.7.2
    MenuTabIndexSettings,      // 设置
    MenuTabIndexCount
};

#pragma mark - 主题色

static UIColor *MenuAccentRed(void) {
    return [UIColor colorWithRed:0.851 green:0.208 blue:0.220 alpha:1.0];   // #D93538
}

static UIColor *MenuDeepRed(void) {
    return [UIColor colorWithRed:0.298 green:0.086 blue:0.098 alpha:1.0];   // #4C1619
}

static UIColor *MenuInkColor(void) {
    return [UIColor colorWithRed:0.400 green:0.129 blue:0.145 alpha:0.92];
}

/// 金色：双环、序号统一取这个色
static UIColor *MenuGoldColor(void) {
    return [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:1.0];   // #E6B23C
}

/// 批次十五：存档点本体红——存档（手动 / 自动）落地后必须是红点，不再是金色
static UIColor *MenuSaveDotRedColor(void) {
    return [UIColor colorWithRed:0.972 green:0.212 blue:0.208 alpha:1.0];   // #F83635
}

/// 批次十五：存档点白金炫光——暖白偏金的柔光，压在红点外圈
static UIColor *MenuSaveGlowColor(void) {
    return [UIColor colorWithRed:1.000 green:0.945 blue:0.812 alpha:1.0];   // #FFF1CF
}

#pragma mark - 收藏标记（五角星，纯贝塞尔绘制，不依赖字体符号）

/// 五角星路径：中心对称，外径取 size 的一半，内径 44%
static UIBezierPath *NESStarPath(CGFloat size) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    CGFloat c = size * 0.5;
    CGFloat R = size * 0.5;
    CGFloat r = R * 0.44;
    for (int i = 0; i < 10; i++) {
        CGFloat ang = (CGFloat)(-M_PI_2) + (CGFloat)i * (CGFloat)M_PI / 5.0;
        CGFloat rad = (i % 2 == 0) ? R : r;
        CGPoint pt = CGPointMake(c + cos(ang) * rad, c + sin(ang) * rad);
        if (i == 0) [p moveToPoint:pt];
        else [p addLineToPoint:pt];
    }
    [p closePath];
    return p;
}

/// 金色星标图层，尺寸与线宽由调用方在布局时按卡宽重设
static CAShapeLayer *NESStarShapeLayer(void) {
    CAShapeLayer *shape = [CAShapeLayer layer];
    shape.name = @"star";
    shape.fillColor = MenuGoldColor().CGColor;
    shape.strokeColor = [MenuDeepRed() colorWithAlphaComponent:0.92].CGColor;
    shape.lineJoin = kCALineJoinRound;
    shape.lineWidth = 1.0;
    return shape;
}

/// 按当前尺寸刷新星标图层
static void NESStarShapeLayerResize(CAShapeLayer *shape, CGFloat size) {
    if (![shape isKindOfClass:[CAShapeLayer class]]) return;
    shape.frame = CGRectMake(0.0, 0.0, size, size);
    shape.path = NESStarPath(size).CGPath;
    shape.lineWidth = MAX(0.5, size * 0.085);
}

#pragma mark - 日夜配色（批次三）

/// RGB 线性插值：日夜两套色之间的过渡全靠它，避免出现中间发灰的死色
static UIColor *MenuLerpColor(UIColor *from, UIColor *to, CGFloat t) {
    UIColor *a = from ?: [UIColor clearColor];
    UIColor *b = to ?: [UIColor clearColor];
    if (t <= 0.0) return a;
    if (t >= 1.0) return b;
    CGFloat ar = 0.0, ag = 0.0, ab = 0.0, aa = 1.0;
    CGFloat br = 0.0, bg = 0.0, bb = 0.0, ba = 1.0;
    if (![a getRed:&ar green:&ag blue:&ab alpha:&aa]) {
        a = [UIColor whiteColor];
        [a getRed:&ar green:&ag blue:&ab alpha:&aa];
    }
    if (![b getRed:&br green:&bg blue:&bb alpha:&ba]) {
        b = [UIColor blackColor];
        [b getRed:&br green:&bg blue:&bb alpha:&ba];
    }
    return [UIColor colorWithRed:ar + (br - ar) * t
                           green:ag + (bg - ag) * t
                            blue:ab + (bb - ab) * t
                           alpha:aa + (ba - aa) * t];
}

/// 主文字：日间深棕红（压在亮底上），夜间暖白（压在暗底上）
static UIColor *MenuThemeInk(CGFloat n) {
    return MenuLerpColor([UIColor colorWithRed:0.400 green:0.129 blue:0.145 alpha:0.92],
                         [UIColor colorWithRed:0.976 green:0.949 blue:0.910 alpha:0.95], n);
}

/// 次级文字 / 副标题：日间主题红，夜间暖金
static UIColor *MenuThemeSubInk(CGFloat n) {
    return MenuLerpColor([MenuAccentRed() colorWithAlphaComponent:0.88],
                         [UIColor colorWithRed:0.933 green:0.780 blue:0.470 alpha:0.92], n);
}

/// 卡片底部搁板：日间亮白玻璃，夜间被灯光烘成暖金
static UIColor *MenuThemeShelf(CGFloat n) {
    return MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.78],
                         [UIColor colorWithRed:0.961 green:0.827 blue:0.545 alpha:0.82], n);
}

/// 卡片封面色：8 色轮转，低饱和复古色板
static UIColor *MenuCoverColor(NSUInteger index) {
    static const CGFloat kPalette[8][3] = {
        {0.851, 0.208, 0.220},   // 朱红
        {0.902, 0.549, 0.145},   // 橙
        {0.878, 0.741, 0.216},   // 金
        {0.396, 0.678, 0.443},   // 绿
        {0.243, 0.573, 0.678},   // 青
        {0.318, 0.400, 0.718},   // 蓝
        {0.573, 0.365, 0.706},   // 紫
        {0.780, 0.290, 0.451},   // 玫红
    };
    NSUInteger i = index % 8;
    return [UIColor colorWithRed:kPalette[i][0] green:kPalette[i][1] blue:kPalette[i][2] alpha:1.0];
}

#pragma mark - 图标绘制（不依赖 SF Symbols，避免符号缺失出现空白）

static UIImage *MenuMagnifierImage(CGFloat size, UIColor *color) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef c = context.CGContext;
        CGContextSetStrokeColorWithColor(c, color.CGColor);
        CGContextSetLineWidth(c, MAX(1.2, size * 0.12));
        CGContextSetLineCap(c, kCGLineCapRound);
        CGFloat r = size * 0.30;
        CGPoint center = CGPointMake(size * 0.42, size * 0.42);
        CGContextStrokeEllipseInRect(c, CGRectMake(center.x - r, center.y - r, r * 2.0, r * 2.0));
        CGContextMoveToPoint(c, center.x + r * 0.72, center.y + r * 0.72);
        CGContextAddLineToPoint(c, size * 0.88, size * 0.88);
        CGContextStrokePath(c);
    }];
}

__attribute__((unused))
static UIImage *MenuCloseImage(CGFloat size, UIColor *color) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef c = context.CGContext;
        CGContextSetStrokeColorWithColor(c, color.CGColor);
        CGContextSetLineWidth(c, MAX(1.6, size * 0.14));
        CGContextSetLineCap(c, kCGLineCapRound);
        CGFloat pad = size * 0.26;
        CGContextMoveToPoint(c, pad, pad);
        CGContextAddLineToPoint(c, size - pad, size - pad);
        CGContextMoveToPoint(c, size - pad, pad);
        CGContextAddLineToPoint(c, pad, size - pad);
        CGContextStrokePath(c);
    }];
}

// 批次九（P4）：收藏区「展开 / 收起」用的上下双向箭头。
// 展开＝两头朝外（像把两摞东西拆开），收起＝两头朝内（合拢），同一位置上原地翻转。
static UIImage *MenuExpandArrowsImage(CGFloat size, UIColor *color, BOOL collapsed) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef c = context.CGContext;
        CGContextSetStrokeColorWithColor(c, color.CGColor);
        CGContextSetLineWidth(c, MAX(1.3, size * 0.115));
        CGContextSetLineCap(c, kCGLineCapRound);
        CGContextSetLineJoin(c, kCGLineJoinRound);

        CGFloat x0 = size * 0.26, x1 = size * 0.5, x2 = size * 0.74;
        CGFloat outTop = size * 0.16, outBot = size * 0.84;
        CGFloat inTop = size * 0.40, inBot = size * 0.60;

        if (!collapsed) {
            CGContextMoveToPoint(c, x0, inTop);
            CGContextAddLineToPoint(c, x1, outTop);
            CGContextAddLineToPoint(c, x2, inTop);
            CGContextMoveToPoint(c, x0, inBot);
            CGContextAddLineToPoint(c, x1, outBot);
            CGContextAddLineToPoint(c, x2, inBot);
        } else {
            CGContextMoveToPoint(c, x0, outTop);
            CGContextAddLineToPoint(c, x1, inTop);
            CGContextAddLineToPoint(c, x2, outTop);
            CGContextMoveToPoint(c, x0, outBot);
            CGContextAddLineToPoint(c, x1, inBot);
            CGContextAddLineToPoint(c, x2, outBot);
        }
        CGContextStrokePath(c);
    }];
}

#pragma mark - 批次六（C 方案）：真帧 + 共享动效层

// 每款 ROM 一张 96×90 真实画面帧（bundle 内 frames/gNNN.png），其上叠四层共享动效：
// 扫描线滚动 / 画面上下抖动 / 呼吸 / 偶发白闪。参数全部由 id 的 CRC32 派生，确定性且零存储。
static const NSTimeInterval kFrameStartDelay  = 0.15;   // 卡片停稳 150ms 才起播
static const NSInteger      kFrameCacheLimit  = 200;    // 首帧 LRU 上限（款）
static const CGFloat        kFrameScanStep    = 4.0;    // 扫描线 1 亮 + 3 暗 = 4pt 一个循环
static const CGFloat        kFrameScanAlpha   = 0.12;   // 单条扫描线不透明度
static const CGFloat        kFrameShakeAmp    = 0.5;    // 上下抖动 ±0.5pt（@2x 恰为 1 物理像素）
static const CGFloat        kFrameBreathLow   = 0.94;   // 呼吸下沿
static const CGFloat        kFrameFlashAlpha  = 0.12;   // 白闪峰值
static const CGFloat        kFrameFlashWindow = 0.06;   // 白闪持续 60ms
static const CGFloat kFrameNightVeil = 0.12;  // v1.6.8 减弱灰罩   // 夜间对画面的压暗上限

/// 标准 CRC32（多项式 0xEDB88320），用于把 ROM 标识变成稳定的动效种子。
static uint32_t MenuFrameCRC32(NSString *text) {
    static uint32_t table[256];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t i = 0; i < 256u; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++) {
                c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }
            table[i] = c;
        }
    });
    const char *bytes = text.UTF8String;
    if (bytes == NULL) return 0u;
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0; bytes[i] != '\0'; i++) {
        crc = table[(crc ^ (uint8_t)bytes[i]) & 0xFFu] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFFu;
}

/// 首帧懒加载 + LRU 200 款。键是 roms.json 里的 id（gNNN），文件名为 frames/gNNN.png。
/// 找不到帧就返回 nil，卡片回退到 v1.0.12 的渐变封面 + 金环占位样式——不留白、不改布局、不崩。
static UIImage *MenuFrameImageForIdentifier(NSString *identifier) {
    if (identifier.length == 0) return nil;
    static NSCache *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = kFrameCacheLimit;
    });
    NSString *key = [identifier lowercaseString];
    UIImage *hit = [cache objectForKey:key];
    if (hit != nil) return hit;

    NSString *name = [key hasPrefix:@"g"] ? key : [@"g" stringByAppendingString:key];
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *path = [bundle pathForResource:name ofType:@"png" inDirectory:@"frames"];
    if (path.length == 0) {
        path = [bundle pathForResource:name ofType:@"png"];
    }
    if (path.length == 0) return nil;

    UIImage *image = [UIImage imageWithContentsOfFile:path];
    if (image == nil) return nil;
    [cache setObject:image forKey:key];
    return image;
}


/// v1.6.16 金属挂钩：两个爪插进洞洞板孔里，金属圆柱高光质感，代码绘制日夜适配
@interface NESHookView : UIView
@property (nonatomic, assign) CGFloat night;
@property (nonatomic, assign) NSInteger themeMode;   // 0 挂钩 / 1 木层板 / 2 玻璃搁板 / 3 黑金属架 / 4 光圈展台
@property (nonatomic, assign) CGFloat hookTop;       // 挂钩区顶（本视图坐标）
@property (nonatomic, assign) CGFloat supportY;      // 卡带底边（本视图坐标，搁板/展台画在这里）
@property (nonatomic, assign) CGFloat cardInset;     // 卡带左右内缩（本视图比卡带宽出的单边）
@end
@implementation NESHookView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) { self.backgroundColor = [UIColor clearColor]; self.userInteractionEnabled = NO; self.opaque = NO; }
    return self;
}
- (void)setNight:(CGFloat)night { _night = night; [self setNeedsDisplay]; }
- (void)setThemeMode:(NSInteger)m { _themeMode = m; [self setNeedsDisplay]; }
- (void)drawSupport:(CGRect)rect {
    CGFloat W = CGRectGetWidth(rect);
    CGFloat y = _supportY;
    CGFloat x0 = MAX(0.0, _cardInset - 7.0), x1 = W - MAX(0.0, _cardInset - 7.0);
    if (_themeMode == 1) {           // 木层板：暖木板 + 前沿高光 + 下方阴影
        [[UIColor colorWithRed:0.42 green:0.27 blue:0.15 alpha:1.0] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x0, y, x1 - x0, 7.0) cornerRadius:2.0] fill];
        [[UIColor colorWithRed:0.62 green:0.42 blue:0.24 alpha:1.0] setFill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(x0, y, x1 - x0, 2.5)] fill];
        [[UIColor colorWithWhite:0.0 alpha:0.28] setFill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(x0 + 3.0, y + 7.0, x1 - x0 - 6.0, 3.0)] fill];
    } else if (_themeMode == 2) {    // 玻璃搁板：半透明板 + 亮边 + 下方倒影渐隐条
        [[UIColor colorWithWhite:1.0 alpha:0.30] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x0, y, x1 - x0, 5.0) cornerRadius:2.0] fill];
        [[UIColor colorWithWhite:1.0 alpha:0.85] setFill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(x0, y, x1 - x0, 1.5)] fill];
        for (int i = 0; i < 4; i++) {
            [[UIColor colorWithWhite:1.0 alpha:0.16 - i * 0.04] setFill];
            [[UIBezierPath bezierPathWithRect:CGRectMake(x0 + 6.0, y + 5.0 + i * 2.0, x1 - x0 - 12.0, 2.0)] fill];
        }
    } else if (_themeMode == 3) {    // 黑色金属架：黑杆 + 粉蓝霓虹描边
        [[UIColor colorWithWhite:0.07 alpha:1.0] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x0, y, x1 - x0, 6.0) cornerRadius:2.0] fill];
        [[UIColor colorWithRed:1.0 green:0.25 blue:0.75 alpha:0.85] setFill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(x0, y, (x1 - x0) * 0.5, 1.6)] fill];
        [[UIColor colorWithRed:0.20 green:0.75 blue:1.0 alpha:0.85] setFill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(x0 + (x1 - x0) * 0.5, y, (x1 - x0) * 0.5, 1.6)] fill];
    } else if (_themeMode == 4) {    // 光圈展台：发光椭圆环 + 中心柔光
        CGRect ring = CGRectMake(x0 + 4.0, y + 1.0, x1 - x0 - 8.0, 11.0);
        [[UIColor colorWithRed:0.35 green:0.85 blue:1.0 alpha:0.20] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:ring] fill];
        UIBezierPath *stroke = [UIBezierPath bezierPathWithOvalInRect:ring];
        stroke.lineWidth = 2.2;
        [[UIColor colorWithRed:0.45 green:0.90 blue:1.0 alpha:0.95] setStroke];
        [stroke stroke];
    }
}
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGFloat W = CGRectGetWidth(rect), H = CGRectGetHeight(rect);
    if (_themeMode != 0) { [self drawSupport:rect]; return; }
    CGFloat cardW = W - _cardInset * 2.0;
    CGFloat xs[2] = {_cardInset + cardW * 0.23, _cardInset + cardW * 0.77};
    CGFloat top = _hookTop;
    H = top + 22.0;
    for (int i = 0; i < 2; i++) {
        CGFloat x = xs[i];
        // 洞口暗圈
        [[UIColor colorWithWhite:0.08 alpha:0.85] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(x - 6.5, top + 0.5, 13.0, 13.0)] fill];
        [[UIColor colorWithWhite:1.0 alpha:0.35] setStroke];
        UIBezierPath *rim = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(x - 6.5, 0.5, 13.0, 13.0)];
        rim.lineWidth = 1.0; [rim stroke];
        // 金属爪：暗边 + 本体 + 高光线
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.28 alpha:1.0].CGColor);
        CGContextSetLineWidth(ctx, 6.5);
        CGContextMoveToPoint(ctx, x, top + 7.0); CGContextAddLineToPoint(ctx, x, H - 3.0); CGContextStrokePath(ctx);
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:(_night > 0.5 ? 0.62 : 0.72) alpha:1.0].CGColor);
        CGContextSetLineWidth(ctx, 5.0);
        CGContextMoveToPoint(ctx, x, top + 7.0); CGContextAddLineToPoint(ctx, x, H - 3.0); CGContextStrokePath(ctx);
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.97 alpha:0.95].CGColor);
        CGContextSetLineWidth(ctx, 1.6);
        CGContextMoveToPoint(ctx, x - 1.4, top + 8.0); CGContextAddLineToPoint(ctx, x - 1.4, H - 4.0); CGContextStrokePath(ctx);
        // 爪头圆球
        [[UIColor colorWithWhite:0.80 alpha:1.0] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(x - 4.0, H - 8.0, 8.0, 8.0)] fill];
    }
}
@end

#pragma mark - GameCell（六列毛玻璃卡片：白底衬 + 色块封面 + 高光与反光条 + 描边暗线 + 金色双环 + 玻璃搁板）

@interface GameCell : UICollectionViewCell

@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) CAGradientLayer *coverLayer;
@property (nonatomic, strong) UIImageView *shellView;   // 批次七：卡带框架图（铺满 cell，最底层）
@property (nonatomic, strong) UILabel *indexLabel;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIView *labelBand;   // v1.6.9 卡带内部下沿印字标签区
@property (nonatomic, strong) UIView *saveDot;
@property (nonatomic, strong) UIView *saveGlow;   // 批次十五：存档点白金炫光外圈（红点+柔光）
@property (nonatomic, strong) UIView *bottomLine;
@property (nonatomic, strong) NESHookView *hookView;
@property (nonatomic, assign) NSUInteger swayOrdinal;
@property (nonatomic, strong) UIView *shelfView;
@property (nonatomic, strong) UIView *shelfShade;

// 收藏星标：缩到卡宽 8%，落在卡壳顶边框带内，不压真帧窗洞
@property (nonatomic, strong) UIView *starBadge;
@property (nonatomic, strong) UIView *playedTint; // v1.7.0 已打开蓝卡带
@property (nonatomic, strong) UIView *favGlow; // v1.7.0 收藏呼吸光
@property (nonatomic, assign) BOOL favoriteMarked;

// 批次三十八：置顶呈现的内部状态（pinnedPresentation 只表示「这一格是置顶卡」，
// pinnedCardWidth 是卡片本体宽度，pressed 记录按下态，两者叠加进 cardView 的 transform）
@property (nonatomic, assign) BOOL pinnedPresentation;
@property (nonatomic, assign) CGFloat pinnedCardWidth;
@property (nonatomic, assign) BOOL pressed;
- (void)applyCardTransform;

// 批次三：卡片整套配色跟随日夜（描边、底衬、标题带、暗线、搁板、投影）
@property (nonatomic, assign) CGFloat themeNight;

- (void)configureWithGame:(NSDictionary *)game ordinal:(NSUInteger)ordinal hasSave:(BOOL)hasSave;

// 批次三十八：置顶卡以「整行宽 cell + 居中窄卡片 + 长期逆时针 35 度倾斜」呈现。
// 卡片本体仍按列宽绘制，倾斜与缩放统一走 applyCardTransform，reload 与复用都不会丢。
- (void)setPinnedPresentation:(BOOL)pinned cardWidth:(CGFloat)cardWidth;
// 批次六（C 方案）：真帧 + 动效层。有帧才显示，缺帧一律走原占位样式。
@property (nonatomic, strong) UIView *frameClip;         // 封面裁切容器（圆角，遮住溢出）
@property (nonatomic, strong) UIImageView *frameView;    // 96×90 真帧，最近邻放大保留像素颗粒
@property (nonatomic, strong) CAShapeLayer *scanLayer;   // 1×4 竖条纹扫描线（水平细线，垂直滚动）
@property (nonatomic, strong) UIView *flashViewShade;    // 白闪罩
@property (nonatomic, strong) UIView *nightVeil;         // 夜间压暗罩
@property (nonatomic, copy)   NSString *frameId;
@property (nonatomic, assign) BOOL frameEffectsActive;
@property (nonatomic, assign) uint32_t frameSeed;

- (void)setFrameEffectsActive:(BOOL)active;
- (void)updateFrameEffectsAtTime:(CFTimeInterval)t;

- (void)applyThemeNight:(CGFloat)night animated:(BOOL)animated;
- (void)setFavoriteMarked:(BOOL)marked;

@end

@implementation GameCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.contentView.backgroundColor = [UIColor clearColor];
    self.contentView.clipsToBounds = NO;

    // 卡片容器：直角矩形，卡带图铺满后承担全部外观
    _cardView = [[UIView alloc] initWithFrame:CGRectZero];
    _cardView.backgroundColor = [UIColor clearColor];   // 批次七：底色交给卡带框架图，不再叠白底衬
    _cardView.layer.cornerRadius = 0.0;                // 卡带是直角矩形，圆角会把卡带四角切掉
    _cardView.layer.masksToBounds = YES;
    _hookView = [[NESHookView alloc] initWithFrame:CGRectZero];
    [self.contentView addSubview:_hookView];
    [self.contentView addSubview:_cardView];

    // 批次七：第 1 层——卡带框架图，铺满整张 cell，之后所有封面元素都落在它的窗洞里
    _shellView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _shellView.image = [UIImage imageNamed:@"card_shell"];
    _shellView.contentMode = UIViewContentModeScaleToFill;
    _shellView.clipsToBounds = YES;
    _shellView.userInteractionEnabled = NO;
    [_cardView addSubview:_shellView];
    _playedTint=[[UIView alloc]initWithFrame:CGRectZero]; _playedTint.backgroundColor=[UIColor colorWithRed:0.35 green:0.78 blue:1.0 alpha:0.55]; _playedTint.userInteractionEnabled=NO; _playedTint.hidden=YES; [_cardView addSubview:_playedTint];
    _favGlow=[[UIView alloc]initWithFrame:CGRectZero]; _favGlow.backgroundColor=[UIColor clearColor]; _favGlow.userInteractionEnabled=NO; _favGlow.hidden=YES; _favGlow.layer.cornerRadius=8; _favGlow.layer.borderWidth=2; _favGlow.layer.borderColor=[UIColor colorWithRed:1 green:0.78 blue:0.25 alpha:0.95].CGColor; _favGlow.layer.shadowColor=[UIColor colorWithRed:1 green:0.72 blue:0.20 alpha:1].CGColor; _favGlow.layer.shadowOffset=CGSizeZero; [self.contentView insertSubview:_favGlow belowSubview:_cardView];

    // 第 2 层：封面色块（竖向渐变，不透明度 55%~70%，由 configure 注入颜色）
    _coverLayer = [CAGradientLayer layer];
    _coverLayer.startPoint = CGPointMake(0.0, 0.0);
    _coverLayer.endPoint = CGPointMake(0.0, 1.0);
    _coverLayer.locations = @[@0.0, @0.55, @1.0];
    [_cardView.layer addSublayer:_coverLayer];

    // v1.6.9 印字标签区：深色带印在卡带内部下沿，编号橙胶囊+游戏名白字加粗
    _labelBand = [[UIView alloc] initWithFrame:CGRectZero];
    _labelBand.backgroundColor = [UIColor colorWithRed:0.078 green:0.067 blue:0.047 alpha:0.94];
    _labelBand.layer.cornerRadius = 6.0;
    _labelBand.layer.masksToBounds = YES;
    _labelBand.userInteractionEnabled = NO;
    [_cardView addSubview:_labelBand];
    _indexLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _indexLabel.textColor = [UIColor colorWithRed:0.08 green:0.06 blue:0.0 alpha:1.0];
    _indexLabel.font = [UIFont monospacedDigitSystemFontOfSize:6.5 weight:UIFontWeightBold]; // Build98 编号缩小
    _indexLabel.textAlignment = NSTextAlignmentCenter;
    _indexLabel.backgroundColor = [UIColor colorWithRed:1.0 green:0.69 blue:0.0 alpha:1.0];
    _indexLabel.layer.cornerRadius = 5.0;
    _indexLabel.layer.masksToBounds = YES;
    [_cardView addSubview:_indexLabel];

    // 批次十五：存档点改「红点 + 白金炫光」——外圈柔光先入，红点压在上面
    _saveGlow = [[UIView alloc] initWithFrame:CGRectZero];
    // 半透明暖白填充 + 亮边 + 外发光，红点周围才真有一圈白金炫光；
    // 原来填充留空，layer 里只有一个 clear 底，阴影不落地，屏幕上基本看不见。
    _saveGlow.backgroundColor = [MenuSaveGlowColor() colorWithAlphaComponent:0.30];
    _saveGlow.userInteractionEnabled = NO;
    _saveGlow.hidden = YES;
    _saveGlow.layer.cornerRadius = 5.0;
    _saveGlow.layer.borderWidth = 1.0;
    _saveGlow.layer.borderColor = [MenuSaveGlowColor() colorWithAlphaComponent:0.90].CGColor;
    _saveGlow.layer.shadowColor = MenuSaveGlowColor().CGColor;
    _saveGlow.layer.shadowOpacity = 0.90;
    _saveGlow.layer.shadowRadius = 3.5;
    _saveGlow.layer.shadowOffset = CGSizeZero;
    [_cardView addSubview:_saveGlow];

    _saveDot = [[UIView alloc] initWithFrame:CGRectZero];
    _saveDot.backgroundColor = MenuSaveDotRedColor();
    _saveDot.layer.cornerRadius = 3.0;
    _saveDot.layer.shadowColor = MenuSaveGlowColor().CGColor;
    _saveDot.layer.shadowOpacity = 0.95;
    _saveDot.layer.shadowRadius = 2.0;
    _saveDot.layer.shadowOffset = CGSizeZero;
    _saveDot.hidden = YES;
    [_cardView addSubview:_saveDot];

    // 批次七：游戏名独立画在窗洞下方的卡带留白区（单行居中，深色字压琥珀色底）
    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.textColor = [UIColor whiteColor];
    _titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
    _titleLabel.numberOfLines = 1;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.72; // Build98 游戏名不缩太小
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.textAlignment = NSTextAlignmentLeft;
    _titleLabel.backgroundColor = [UIColor clearColor];
    [_cardView addSubview:_titleLabel];

    // 底部暗线收口
    _bottomLine = [[UIView alloc] initWithFrame:CGRectZero];
    _bottomLine.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.30];
    _bottomLine.userInteractionEnabled = NO;
    [_cardView addSubview:_bottomLine];

    // 玻璃搁板：每张卡自带一段，行内相邻段拼成贯穿整行的白色搁板
    _shelfView = [[UIView alloc] initWithFrame:CGRectZero];
    _shelfView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.78];
    _shelfView.layer.cornerRadius = 2.5;
    _shelfView.userInteractionEnabled = NO;
    [self.contentView addSubview:_shelfView];

    _shelfShade = [[UIView alloc] initWithFrame:CGRectZero];
    _shelfShade.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.16];
    _shelfShade.userInteractionEnabled = NO;
    [self.contentView addSubview:_shelfShade];

    // 批次七：金色双环、高光带、反光条、标题带全部下线，卡片外观交给卡带框架图

    // 阴影挂在 cell 自身图层（cardView 已 masksToBounds，阴影会被裁掉）
    self.layer.masksToBounds = NO;
    self.layer.shadowColor = [UIColor blackColor].CGColor;
    self.layer.shadowOpacity = 0.18;
    self.layer.shadowRadius = 7.0;
    self.layer.shadowOffset = CGSizeMake(0.0, 3.0);
    self.layer.shouldRasterize = YES;
    // ---- 批次六：真帧与四层动效（全部挂在 cardView 内，随卡片一起被圆角裁切）----
    _frameClip = [[UIView alloc] initWithFrame:CGRectZero];
    _frameClip.backgroundColor = [UIColor clearColor];
    _frameClip.userInteractionEnabled = NO;
    _frameClip.clipsToBounds = YES;
    _frameClip.hidden = YES;
    [_cardView addSubview:_frameClip];

    _frameView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _frameView.contentMode = UIViewContentModeScaleToFill; _frameView.layer.contentsGravity = kCAGravityResize; _frameView.layer.contentsRect = CGRectMake(0,0,1,1); // Build97 横向拉伸填满不留边
    _frameView.clipsToBounds = YES;
    _frameView.userInteractionEnabled = NO;
    // 96×90 放大到约 126×114，线性插值会把 NES 的硬边涂成糊，必须最近邻
    _frameView.layer.magnificationFilter = kCAFilterNearest;
    _frameView.layer.minificationFilter = kCAFilterNearest;
    [_frameClip addSubview:_frameView];

    _scanLayer = [CAShapeLayer layer];
    _scanLayer.fillColor = [UIColor colorWithWhite:1.0 alpha:kFrameScanAlpha].CGColor;
    _scanLayer.strokeColor = [UIColor clearColor].CGColor;
    [_frameClip.layer addSublayer:_scanLayer];

    _flashViewShade = [[UIView alloc] initWithFrame:CGRectZero];
    _flashViewShade.backgroundColor = [UIColor whiteColor];
    _flashViewShade.userInteractionEnabled = NO;
    _flashViewShade.alpha = 0.0;
    [_frameClip addSubview:_flashViewShade];

    _nightVeil = [[UIView alloc] initWithFrame:CGRectZero];
    _nightVeil.backgroundColor = [UIColor colorWithWhite:0.02 alpha:1.0];
    _nightVeil.userInteractionEnabled = NO;
    _nightVeil.alpha = 0.0;
    [_cardView addSubview:_nightVeil];

    // 批次七层次（自下而上）：卡带框架图 → 封面色块 → 真帧窗口 → 夜间暗罩 → 文字/点缀
    [_cardView.layer insertSublayer:_frameClip.layer above:_coverLayer];
    [_cardView.layer insertSublayer:_nightVeil.layer above:_frameClip.layer];
    [_cardView bringSubviewToFront:_labelBand];
    [_cardView bringSubviewToFront:_indexLabel];
    [_cardView bringSubviewToFront:_titleLabel];

    self.layer.rasterizationScale = [UIScreen mainScreen].scale;

    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = self.bounds.size.width;
    if (W <= 0.0) return;

    CGFloat cardH = _pinnedPresentation ? kGridCardHeight : MAX(72.0, self.bounds.size.height - kGridShelfSpace);
    CGFloat cardW = W;

    // 批次三十八：置顶 cell 是整行宽，卡片本体按列宽居中摆放，四周留白给倾斜后的外接框
    CGFloat cardX = 0.0;
    CGFloat cardY = _pinnedPresentation ? 0.0 : 16.0;   // 上方留挂钩区
    if (_pinnedPresentation && _pinnedCardWidth > 0.0 && _pinnedCardWidth < W) {
        cardW = _pinnedCardWidth;
        cardX = floor((W - cardW) * 0.5);
        cardY = MAX(0.0, floor((self.bounds.size.height - cardH) * 0.5));
    }
    self.cardView.layer.anchorPoint = _pinnedPresentation ? CGPointMake(0.5, 0.5) : CGPointMake(0.5, 0.0);

    // 批次三十八：置顶卡带带 tilt/scale 变换时不能直接改 frame。
    // frame 是按当前变换反算出来的，每次 layout 都会把 bounds 再除以 0.92，
    // 卡面内容会被逐次放大错位；先清成 identity 再量尺寸，末尾 applyCardTransform 重新穿上。
    if (!CGAffineTransformIsIdentity(_cardView.transform)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _cardView.transform = CGAffineTransformIdentity;
        [CATransaction commit];
    }

    // 批次七：卡带框架图铺满整张 cell，真帧窗口按卡带图窗洞实测比例落位
    CGRect win = CGRectMake(cardW * kShellWindowX,
                            cardH * kShellWindowY,
                            cardW * kShellWindowW,
                            cardH * kShellWindowH);

    _cardView.frame = CGRectMake(cardX, cardY, cardW, cardH);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _shellView.frame = CGRectMake(0.0, 0.0, cardW, cardH); _playedTint.frame=_shellView.frame; _favGlow.frame=CGRectMake(cardX-2,cardY-2,cardW+4,cardH+4); _favGlow.hidden=!_favoriteMarked; if(_favoriteMarked && ![_favGlow.layer animationForKey:@"favBreath"]){CABasicAnimation *ba=[CABasicAnimation animationWithKeyPath:@"shadowOpacity"];ba.fromValue=@0.25;ba.toValue=@0.95;ba.duration=1.1;ba.autoreverses=YES;ba.repeatCount=HUGE_VALF;[_favGlow.layer addAnimation:ba forKey:@"favBreath"];CABasicAnimation *br=[CABasicAnimation animationWithKeyPath:@"shadowRadius"];br.fromValue=@3;br.toValue=@11;br.duration=1.1;br.autoreverses=YES;br.repeatCount=HUGE_VALF;[_favGlow.layer addAnimation:br forKey:@"favBreathR"];}   // 卡带图铺满单元格，不变形交给图片自身比例
    _coverLayer.frame = win;                             // 占位色块只落在窗洞内，不再盖住卡带
    _frameClip.frame = win;                              // 窗口四角直角，边框交给卡带图
    _frameView.frame = _frameClip.bounds;
    _flashViewShade.frame = _frameClip.bounds;
    _nightVeil.frame = win;

    // 扫描线层比窗口上下各多出一循环用于无缝滚动，宽度严格等于窗口宽
    CGFloat scanH = win.size.height + kFrameScanStep * 2.0;
    _scanLayer.bounds = CGRectMake(0.0, 0.0, win.size.width, scanH);
    _scanLayer.position = CGPointMake(win.size.width * 0.5, scanH * 0.5 - kFrameScanStep);
    UIBezierPath *scanPath = [UIBezierPath bezierPath];
    for (CGFloat y = 0.0; y < scanH; y += kFrameScanStep) {
        [scanPath appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(0.0, y, win.size.width, 1.0)]];
    }
    _scanLayer.path = scanPath.CGPath;
    [CATransaction commit];

    // 窗口四角直角：旧版给上面两角做过圆角遮罩，这里彻底清掉
    _frameClip.layer.mask = nil;
    _frameClip.layer.cornerRadius = 0.0;

    // v1.6.9 编号+游戏名印在卡带内部下沿标签区，不占图片区、不溢出
    CGFloat bandH = 28.0; // Build98 小卡带标签加高,游戏名为主
    CGFloat bandY = cardH - bandH - 5.0;
    _labelBand.frame = CGRectMake(5.0, bandY, cardW - 10.0, bandH);
    CGFloat codeW = 26.0; // Build98 编号胶囊缩小
    _indexLabel.frame = CGRectMake(8.0, bandY + 7.0, codeW, bandH - 14.0);
    CGFloat titleSize = MAX(13.0, MIN(16.0, cardW * 0.11));
    if (fabs(_titleLabel.font.pointSize - titleSize) > 0.01) {
        _titleLabel.font = [UIFont systemFontOfSize:titleSize weight:UIFontWeightBold];
    }
    _titleLabel.frame = CGRectMake(8.0 + codeW + 4.0, bandY + 1.0,
                                   MAX(10.0, cardW - codeW - 24.0), bandH - 2.0); // Build98 游戏名占满剩余宽
    _saveDot.frame = CGRectMake(cardX + cardW - 13.0, cardY + 5.0, 6.0, 6.0);
    _bottomLine.frame = CGRectMake(CGRectGetMinX(win), CGRectGetMaxY(win) - 1.0, win.size.width, 1.0);

    // 搁板：位于卡片下方，左右各外扩半列距
    // 置顶卡是倾斜漂浮的，不再挂在搁板上
    _shelfView.hidden = YES;   // v1.6.16 改挂钩，搁板下线
    _shelfShade.hidden = YES;
    _hookView.hidden = _pinnedPresentation;
    _hookView.frame = CGRectMake(cardX - 8.0, 0.0, cardW + 16.0, cardY + cardH + 16.0);
    _hookView.cardInset = 8.0;
    _hookView.hookTop = MAX(0.0, cardY - 16.0);
    _hookView.supportY = cardY + cardH + 1.0;
    _hookView.themeMode = NESCurrentThemeIndex();
    _hookView.night = _themeNight;
    CGFloat shelfY = cardY + cardH + 4.0;
    _shelfView.frame = CGRectMake(cardX - kShelfOverhang, shelfY, cardW + kShelfOverhang * 2.0, 5.0);
    _shelfShade.frame = CGRectMake(cardX - kShelfOverhang, shelfY + 5.0, cardW + kShelfOverhang * 2.0, 1.0);

    // 收藏星标：口径定 14pt 固定尺寸（矢量 CAShapeLayer 绘制），落在卡壳顶边框带内，不压真帧
    CGFloat starSize = 14.0;
    if (!_starBadge) {
        _starBadge = [[UIView alloc] initWithFrame:CGRectZero];
        _starBadge.backgroundColor = [UIColor clearColor];
        _starBadge.userInteractionEnabled = NO;
        [_starBadge.layer addSublayer:NESStarShapeLayer()];
        [self.contentView addSubview:_starBadge];
    }
    _starBadge.hidden = YES; // v1.7.0 星星去掉
    CGFloat starTop = MAX(1.0, (win.origin.y - starSize) * 0.5);
    _starBadge.frame = CGRectMake(cardX + cardW - starSize - 6.0, cardY + starTop, starSize, starSize);
    for (CALayer *sub in _starBadge.layer.sublayers) {
        NESStarShapeLayerResize((CAShapeLayer *)sub, starSize);
    }

    // 存档点让位：有星标时左移，避免右上角两块挤在一起
    if (_favoriteMarked) {
        _saveDot.frame = CGRectMake(cardX + cardW - 13.0 - (starSize + 6.0), cardY + 5.0, 6.0, 6.0);
    }

    // 批次十五：白金炫光外圈跟着红点走，比点大 5pt 并居中包住
    _saveGlow.frame = CGRectInset(_saveDot.frame, -2.5, -2.5);
    _saveGlow.layer.cornerRadius = CGRectGetHeight(_saveGlow.frame) * 0.5;

    self.layer.shadowPath = [UIBezierPath bezierPathWithRect:CGRectMake(cardX, cardY, cardW, cardH)].CGPath;

  // 批次三十八：每帧按当前状态重算一次卡片变换。此前只在 configure 时设过，
  // reloadData 之后复用的 cell 会把上一张的 transform 带过来（或被清成 identity 而丢掉倾斜）。
  [self applyCardTransform];
}

- (void)setFavoriteMarked:(BOOL)marked {
    if (_favoriteMarked == marked) return;
    _favoriteMarked = marked;
    [self setNeedsLayout];
}

- (void)configureWithGame:(NSDictionary *)game ordinal:(NSUInteger)ordinal hasSave:(BOOL)hasSave {
    _swayOrdinal = ordinal;
    [_cardView.layer removeAnimationForKey:@"hookSway"];
    NSString *title = nil;
    id rawTitle = [game isKindOfClass:[NSDictionary class]] ? game[@"title"] : nil;
    if ([rawTitle isKindOfClass:[NSString class]] && [(NSString *)rawTitle length] > 0) {
        title = (NSString *)rawTitle;
    }
    _titleLabel.text = title ?: @"未命名";

    id codeId = [game isKindOfClass:[NSDictionary class]] ? game[@"id"] : nil;
    _indexLabel.text = [codeId isKindOfClass:[NSString class]] && [(NSString *)codeId length] > 0 ? (NSString *)codeId : [NSString stringWithFormat:@"%02lu", (unsigned long)(ordinal + 1)];
    // 批次十五：存档点与白金炫光同进同出（有 .sav 才亮）
    _saveDot.hidden = YES; _saveGlow.hidden = YES; _playedTint.hidden = hasSave; // v1.7.1 没玩过天蓝,玩过黄色卡带

    id rawId = [game isKindOfClass:[NSDictionary class]] ? game[@"id"] : nil;
    self.accessibilityLabel = [NSString stringWithFormat:@"%@ %@", _indexLabel.text ?: @"",
                              [rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : @""];

    // 批次六：按 id 找真帧；g033 等无素材的款回退到原渐变封面 + 金环占位，布局与交互完全不变
    UIImage *frame = MenuFrameImageForIdentifier([rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : nil);
    _frameId = [rawId isKindOfClass:[NSString class]] ? [(NSString *)rawId copy] : nil;
    _frameSeed = MenuFrameCRC32(_frameId.length > 0 ? _frameId : (title ?: @""));
    _frameView.image = frame;
    _frameClip.hidden = (frame == nil);
    _nightVeil.alpha = frame ? (kFrameNightVeil * _themeNight) : 0.0;
    if (frame == nil) {
        [self setFrameEffectsActive:NO];
    }

    UIColor *cover = MenuCoverColor(ordinal);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _coverLayer.colors = @[(__bridge id)[cover colorWithAlphaComponent:0.70].CGColor,
                           (__bridge id)[cover colorWithAlphaComponent:0.62].CGColor,
                           (__bridge id)[cover colorWithAlphaComponent:0.55].CGColor];
    [CATransaction commit];

    [self setNeedsLayout];
}

/// 批次三：卡片随日夜换一套配色。
/// 过渡只在跨越中点时以 0.45s 一次性动画落地，不逐帧改属性——卡片开了 shouldRasterize，
/// 每帧改颜色会反复重栅格化，24 张卡同时变会把主线程拖垮。
- (void)applyThemeNight:(CGFloat)night animated:(BOOL)animated {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;
    _themeNight = night;

    UIColor *lineBg   = MenuLerpColor([UIColor colorWithWhite:0.0 alpha:0.30],
                                      [UIColor colorWithWhite:0.0 alpha:0.44], night);
    UIColor *shelfBg  = MenuThemeShelf(night);
    UIColor *shadeBg  = MenuLerpColor([UIColor colorWithWhite:0.0 alpha:0.16],
                                      [UIColor colorWithWhite:0.0 alpha:0.32], night);

    void (^assign)(void) = ^{
        self->_bottomLine.backgroundColor = lineBg;
        self->_shelfView.backgroundColor = shelfBg;
        self->_shelfShade.backgroundColor = shadeBg;
    };

    if (animated) {
        [UIView animateWithDuration:0.45
                              delay:0.0
                            options:(UIViewAnimationOptionBeginFromCurrentState |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:assign
                         completion:nil];
    } else {
        assign();
    }


    // 批次六：真帧在夜间压暗一档，与卡面色块同向；无帧的款不挂罩子
    if (_frameView.image != nil) {
        CGFloat veil = kFrameNightVeil * night;
        if (animated) {
            [UIView animateWithDuration:0.45
                                  delay:0.0
                                options:(UIViewAnimationOptionBeginFromCurrentState |
                                         UIViewAnimationOptionAllowUserInteraction)
                             animations:^{
                                 self->_nightVeil.alpha = veil;
                             }
                             completion:nil];
        } else {
            _nightVeil.alpha = veil;
        }
    }

    self.layer.shadowOpacity = 0.18 + 0.16 * night;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    // 批次三十八：按下只叠 0.965，倾斜角必须保住，否则点一下置顶卡会「弹正」
    _pressed = highlighted;
    [self applyCardTransform];
    _cardView.alpha = highlighted ? 0.90 : 1.0;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    // 批次三十八：置顶样式属于「这一格」，复用前必须彻底清掉
    _pinnedPresentation = NO;
    _pinnedCardWidth = 0.0;
    _pressed = NO;
    _shelfView.hidden = NO;
    _shelfShade.hidden = NO;
    _cardView.transform = CGAffineTransformIdentity;
    [_cardView.layer removeAnimationForKey:@"hookSway"];
    _cardView.alpha = 1.0;
    _saveDot.hidden = YES;
    _saveGlow.hidden = YES;
    // 批次六：复用前把动效停掉、帧清掉，绝不让上一款的画面或相位漏到下一款
    [self setFrameEffectsActive:NO];
    _frameView.image = nil;
    _frameClip.hidden = YES;
    _nightVeil.alpha = 0.0;
    _frameId = nil;
    _frameSeed = 0u;
}

#pragma mark 批次三十八：置顶样式

/// 置顶样式开关：pinned=YES 时卡片长期逆时针 -35 度、缩到 0.92
- (void)setPinnedPresentation:(BOOL)pinned cardWidth:(CGFloat)cardWidth {
    _pinnedPresentation = pinned;
    _pinnedCardWidth = pinned ? MAX(1.0, cardWidth) : 0.0;
    [self setNeedsLayout];
    [self applyCardTransform];
}

/// 全类唯一的卡片变换入口：倾斜 → 缩放 → 按下微缩，三者叠加而不是互相覆盖
- (void)applyCardTransform {
    if (!_cardView) return;
    CGAffineTransform t = CGAffineTransformIdentity;
    if (_pinnedPresentation) {
        t = CGAffineTransformMakeRotation((CGFloat)(-kPinnedTiltDegrees * M_PI / 180.0));
        t = CGAffineTransformScale(t, kPinnedCardScale, kPinnedCardScale);
    }
    if (_pressed) {
        t = CGAffineTransformScale(t, 0.965, 0.965);
    }
    // v1.6.16 主题动效：洞洞板绕挂钩摇晃 ±1.6°；太空舱上下悬浮；其余立放静止
    NSInteger themeIdx = NESCurrentThemeIndex();
    if (!_pinnedPresentation && !_pressed && themeIdx == 0) {
        [_cardView.layer removeAnimationForKey:@"spaceFloat"];
        if (![_cardView.layer animationForKey:@"hookSway"]) {
            CABasicAnimation *sway = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            sway.fromValue = @(-1.6 * M_PI / 180.0);
            sway.toValue = @(1.6 * M_PI / 180.0);
            sway.duration = 2.6;
            sway.autoreverses = YES;
            sway.repeatCount = HUGE_VALF;
            sway.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            sway.beginTime = CACurrentMediaTime() - (CFTimeInterval)(_swayOrdinal % 12) * 0.43;
            [_cardView.layer addAnimation:sway forKey:@"hookSway"];
        }
    } else if (!_pinnedPresentation && !_pressed && themeIdx == 4) {
        [_cardView.layer removeAnimationForKey:@"hookSway"];
        if (![_cardView.layer animationForKey:@"spaceFloat"]) {
            CABasicAnimation *flt = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
            flt.fromValue = @(-3.0);
            flt.toValue = @(3.0);
            flt.duration = 2.2;
            flt.autoreverses = YES;
            flt.repeatCount = HUGE_VALF;
            flt.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            flt.beginTime = CACurrentMediaTime() - (CFTimeInterval)(_swayOrdinal % 12) * 0.37;
            [_cardView.layer addAnimation:flt forKey:@"spaceFloat"];
        }
    } else {
        [_cardView.layer removeAnimationForKey:@"hookSway"];
        [_cardView.layer removeAnimationForKey:@"spaceFloat"];
    }
    if (CGAffineTransformEqualToTransform(_cardView.transform, t)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _cardView.transform = t;
    [CATransaction commit];
}

/// 批次三十八：倾斜后的命中区要跟着卡片走。
/// 默认命中判定按 cell 的矩形算，置顶 cell 是整行宽、卡片只占中间一小块且是斜的，
/// 结果就是「点空白处进了游戏」「点这张卡却选中旁边那张」。这里把触点反变换回卡片自身坐标再判。
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (_pinnedPresentation && _cardView) {
        CGPoint local = [self convertPoint:point toView:_cardView];
        return CGRectContainsPoint(_cardView.bounds, local);
    }
    return [super pointInside:point withEvent:event];
}

#pragma mark 批次六：动效层的开合与逐帧更新

/// 起停开关。动画期间关掉卡片自己的栅格化：画面每帧都在变，缓存只会反复失效，白烧一次绘制。
- (void)setFrameEffectsActive:(BOOL)active {
    if (_frameView.image == nil) active = NO;
    if (_frameEffectsActive == active) return;
    _frameEffectsActive = active;
    self.layer.shouldRasterize = !active;

    if (!active) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _frameClip.layer.transform = CATransform3DIdentity;
        _frameClip.layer.opacity = 1.0;
        _flashViewShade.layer.opacity = 0.0;
        if (_scanLayer.superlayer != nil) {
            _scanLayer.position = CGPointMake(_scanLayer.bounds.size.width * 0.5,
                                              _scanLayer.bounds.size.height * 0.5 - kFrameScanStep);
        }
        [CATransaction commit];
    }
}

/// 由菜单页唯一的 CADisplayLink 统一驱动，t 是共享时间轴（秒）。
/// 四组参数全部由 frameSeed（id 的 CRC32）派生：同一款每次进来相位一致，且不落任何存储。
- (void)updateFrameEffectsAtTime:(CFTimeInterval)t {
    if (!_frameEffectsActive || _frameView.image == nil) return;

    uint32_t seed = _frameSeed;
    double scanPeriod  = 0.95 + (double)(seed % 5u) * 0.09;                 // 0.95–1.31s 走完 4pt
    double shakePeriod = 0.42 + (double)((seed >> 3) % 4u) * 0.06;          // 0.42–0.60s 一个来回
    double breathPeriod = 3.1 + (double)((seed >> 7) % 7u) * 0.22;          // 3.1–4.4s
    double flashPeriod = 4.0 + (double)((seed >> 11) % 6u);                 // 4–9s
    double flashOffset = (double)((seed >> 15) % 1000u) / 1000.0 * flashPeriod;

    // 1) 扫描线：整层在 4pt 内循环位移，条纹本身是 1px 亮线
    double scanUnit = fmod(t / scanPeriod, 1.0);
    CGFloat scanShift = (CGFloat)(scanUnit * kFrameScanStep);

    // 2) 画面本体上下抖动
    double shakeUnit = fmod(t / shakePeriod, 1.0);
    CGFloat shakeY = (CGFloat)(sin(shakeUnit * M_PI * 2.0) * kFrameShakeAmp);

    // 3) 呼吸：0.94 → 1.0
    double breathUnit = 0.5 - 0.5 * cos(fmod(t / breathPeriod, 1.0) * M_PI * 2.0);
    CGFloat breath = (CGFloat)(kFrameBreathLow + (1.0 - kFrameBreathLow) * breathUnit);

    // 4) 白闪：每 4–9 秒一次，60ms 内线性收掉
    double flashUnit = fmod(t + flashOffset, flashPeriod);
    CGFloat flash = 0.0;
    if (flashUnit < (double)kFrameFlashWindow) {
        flash = (CGFloat)(kFrameFlashAlpha * (1.0 - flashUnit / (double)kFrameFlashWindow));
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _frameClip.layer.transform = CATransform3DMakeTranslation(0.0, shakeY, 0.0);
    _frameClip.layer.opacity = breath;
    _scanLayer.position = CGPointMake(_scanLayer.bounds.size.width * 0.5,
                                      _scanLayer.bounds.size.height * 0.5 - kFrameScanStep + scanShift);
    _flashViewShade.layer.opacity = flash;
    [CATransaction commit];
}

@end

#pragma mark - MenuTabItem（标签栏单段）

/// 批次B：标签项 → A 批图标基名（ASCII，已按 iOS 资源规范落进 app 目录）。
/// 命名约定：原图 = 基名（夜间用），加深图 = 基名 + "_day"（日间用）；
/// 2x/3x 由 imageNamed: 按 @2x/@3x 后缀自动挑选，这里只写基名。
/// 注意 MenuTabIndexSaves 这个枚举名是批次八改「分类」时特意保留的，
/// 图标按语义走 tab_category，不要改回 tab_saves（该文件不存在）。
static NSString *MenuTabIconBaseName(MenuTabIndex idx) {
    switch (idx) {
        case MenuTabIndexLibrary:   return @"tab_library";
        case MenuTabIndexSaves:     return @"tab_category";
        case MenuTabIndexFavorites: return @"tab_favorites";
        case MenuTabIndexSeries:    return @"tab_series";
        case MenuTabIndexSettings:  return @"tab_settings";
        case MenuTabIndexCount:
        default:                    return nil;
    }
}

@interface MenuTabItem : UIControl
@property (nonatomic, assign) MenuTabIndex tabIndex;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIView *pillView;
// 批次B：标签栏改纯图标。图标双套（夜间 = 原图 base，日间 = 加深图 base_day），
// 同一套图不做选中变体；换套只在跨越 kTabIconNightSwitch 时发生一次。
@property (nonatomic, copy) NSString *iconBaseName;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, assign) BOOL iconUsingDayVariant;   // 当前挂的是加深图（YES）还是原图（NO）
// 批次三：记住选中态与当前日夜，日夜切换时文字与药丸一起换色（选中态不能被冲掉）
@property (nonatomic, assign) BOOL selectedState;
@property (nonatomic, assign) CGFloat themeNight;
// 批次五：液态玻璃折射层。药丸底色、阴影、文字一律不动，折射层只叠在最上面负责边缘那一圈
@property (nonatomic, strong) UIImageView *refractionView;
@property (nonatomic, assign) CGRect bakedRect;      // 上次烘焙用的药丸矩形（view 坐标），用于去重
@property (nonatomic, assign) CGFloat bakedNight;    // 上次烘焙用的日夜值
- (instancetype)initWithTitle:(NSString *)title tabIndex:(MenuTabIndex)tabIndex;
- (void)applySelectedState:(BOOL)selected;
- (void)applyThemeNight:(CGFloat)night;
- (void)applyRefractionImage:(UIImage *)image;
- (void)playPillSpring;
/// 批次B：按当前日夜值挂对应套图（变体未变时只更新透明度，不做任何重绘）
- (void)applyTabIconForNight:(CGFloat)night force:(BOOL)force;
/// 批次B：图标透明度 + 选中辉光（不换图，只调 alpha 与一层白色轮廓）
- (void)applyIconEmphasisForNight:(CGFloat)night selected:(BOOL)selected;
@end

@implementation MenuTabItem

- (instancetype)initWithTitle:(NSString *)title tabIndex:(MenuTabIndex)tabIndex {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    _tabIndex = tabIndex;
    self.backgroundColor = [UIColor clearColor];

    _pillView = [[UIView alloc] initWithFrame:CGRectZero];
    _pillView.backgroundColor = [MenuAccentRed() colorWithAlphaComponent:0.92];
    _pillView.userInteractionEnabled = NO;
    _pillView.layer.cornerRadius = 22.0;
    _pillView.layer.shadowColor = MenuAccentRed().CGColor;
    _pillView.layer.shadowOpacity = 0.26;
    _pillView.layer.shadowRadius = 6.0;
    _pillView.layer.shadowOffset = CGSizeMake(0.0, 2.0);
    [self addSubview:_pillView];

    // 批次五：折射层叠在药丸内部最上层。药丸 backgroundColor 与 shadow 原样保留，
    // 折射图不透明区覆盖它、圆角外的透明像素把红色药丸露出来，正好成一道边。
    _refractionView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _refractionView.contentMode = UIViewContentModeScaleToFill;
    _refractionView.userInteractionEnabled = NO;
    _refractionView.hidden = YES;
    [_pillView addSubview:_refractionView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = title;
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.backgroundColor = [UIColor clearColor];
    // 批次B：口径「纯图标无文字」——文字不再显示，但对象保留当兜底：
    // 万一某套图缺失（imageNamed: 返回 nil），把 titleLabel 放出来顶位，
    // 绝不出现「一个空白标签点不到也看不懂」的残废态。
    _titleLabel.hidden = YES;
    [self addSubview:_titleLabel];

    // 批次B：图标视图叠在药丸之上、文字之下，尺寸与位置交给 layoutSubviews 统一摆。
    _iconBaseName = MenuTabIconBaseName(tabIndex);
    _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.userInteractionEnabled = NO;
    _iconView.backgroundColor = [UIColor clearColor];
    _iconView.alpha = kTabIconAlphaIdleDay;
    [self addSubview:_iconView];

    // 批次B：改成纯图标后屏幕上没有字了，VoiceOver 还得能念出这一格是什么，
    // 否则 TalkBack/VoiceOver 用户进来只会听到四个「按钮」。
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = title;

    [self applySelectedState:NO];
    // 这里故意不预先挂图：setupTabBar 之后 setupThemeSystem 会把真实日夜值
    // 经 applyChromeThemeNight: → applyThemeNight: 打进来，首帧就落对那一套；
    // 若在此先按默认日间挂一次，夜启动的机器会看到「先亮一帧日间加深图再淡化」。
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect b = self.bounds;
    _pillView.frame = CGRectInset(b, kTabItemInset, kTabItemInset);
    _pillView.layer.cornerRadius = CGRectGetHeight(_pillView.frame) * 0.5;
    _pillView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_pillView.bounds
                                                           cornerRadius:_pillView.layer.cornerRadius].CGPath;
    _refractionView.frame = _pillView.bounds;
    _titleLabel.frame = b;

    // 批次B：图标在整格内居中。药丸本身内缩 6pt（净高 44），24pt 图标与药丸同心，
    // 上下正好各留 10pt；窄屏/iPad 上格子再矮也不会把图标顶出格子。
    CGFloat iconSide = MIN(kTabIconSize,
                           MAX(0.0, MIN(CGRectGetWidth(b), CGRectGetHeight(b)) - 4.0));
    _iconView.frame = CGRectMake(floor((CGRectGetWidth(b) - iconSide) * 0.5),
                                 floor((CGRectGetHeight(b) - iconSide) * 0.5),
                                 iconSide, iconSide);
}

- (void)applySelectedState:(BOOL)selected {
    BOOL wasSelected = _selectedState;
    _selectedState = selected;
    self.accessibilityTraits = selected ? (UIAccessibilityTraitButton | UIAccessibilityTraitSelected)
                                        : UIAccessibilityTraitButton;
    _pillView.hidden = YES; // v1.7.2 去长条胶囊，选中靠图标辉光
    _pillView.backgroundColor = MenuLerpColor([MenuAccentRed() colorWithAlphaComponent:0.92],
                                               [UIColor colorWithRed:0.780 green:0.243 blue:0.196 alpha:0.94],
                                               _themeNight);
    _titleLabel.textColor = selected ? [UIColor whiteColor] : MenuThemeInk(_themeNight);
    _titleLabel.font = [UIFont systemFontOfSize:15.0
                                          weight:selected ? UIFontWeightBold : UIFontWeightSemibold];

    // 批次B：图标不随选中换图（口径：同一套图不做选中变体），
    // 选中只靠药丸底色 + 折射层提亮；这里只调透明度与白色轮廓辉光。
    [self applyIconEmphasisForNight:_themeNight selected:selected];

    // 批次五：只有"从未选中变选中"才弹，布局重入时反复 apply 不会一直抖
    if (selected && !wasSelected) {
        [self playPillSpring];
    }
}

/// 批次五：折射层换图。image 传 nil 表示这次不显示（未选中 / 还没烘焙好）
- (void)applyRefractionImage:(UIImage *)image {
    if (!_refractionView) return;
    _refractionView.image = image;
    _refractionView.hidden = (image == nil);
}

/// 批次五：弹簧膨胀。只动 transform 不动 frame，烘焙好的折射图跟着一起胀，边缘不会糊
- (void)playPillSpring {
    if (_pillView.hidden) return;
    // 首次建立标签栏时 window 还没给过来，这一下不该弹，否则一进菜单就抖一下
    if (!self.window) return;
    _pillView.transform = CGAffineTransformMakeScale(0.86, 0.86);
    [UIView animateWithDuration:0.52
                          delay:0.0
         usingSpringWithDamping:0.60
          initialSpringVelocity:0.5
                        options:(UIViewAnimationOptionAllowUserInteraction |
                                 UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
                         self->_pillView.transform = CGAffineTransformIdentity;
                     }
                     completion:nil];
}

/// 批次三：标签栏文字与药丸随日夜换色，选中态保持
- (void)applyThemeNight:(CGFloat)night {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;
    _themeNight = night;

    _pillView.backgroundColor = MenuLerpColor([MenuAccentRed() colorWithAlphaComponent:0.92],
                                               [UIColor colorWithRed:0.780 green:0.243 blue:0.196 alpha:0.94],
                                               night);
    _pillView.layer.shadowColor = MenuLerpColor(MenuAccentRed(),
                                                [UIColor colorWithRed:1.0 green:0.600 blue:0.300 alpha:1.0],
                                                night).CGColor;
    _titleLabel.textColor = _selectedState ? [UIColor whiteColor] : MenuThemeInk(night);

    // 批次B：日夜渐变逐帧都会进来（2 秒），换套图只在跨中点那一次真正发生
    [self applyTabIconForNight:night force:NO];
}

/// 批次B：图标强调。未选中按日夜取两档 alpha，选中给满并在图标 alpha 轮廓上
/// 加一圈白色辉光——素材本身不换，选中差异靠药丸 + 折射 + 这层辉光叠出来。
- (void)applyIconEmphasisForNight:(CGFloat)night selected:(BOOL)selected {
    if (!_iconView) return;
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;

    _iconView.alpha = selected ? kTabIconAlphaOn
                               : (night >= kTabIconNightSwitch ? kTabIconAlphaIdleNight
                                                               : kTabIconAlphaIdleDay);

    CALayer *iconLayer = _iconView.layer;
    iconLayer.shadowColor = [UIColor whiteColor].CGColor;
    iconLayer.shadowOpacity = selected ? kTabIconGlowOpacity : 0.0;
    iconLayer.shadowRadius = kTabIconGlowRadius;
    iconLayer.shadowOffset = CGSizeZero;
}

/// 批次B：标签图标换套。夜间挂原图（浅灰玻璃），日间挂加深图（与 #3F3F44 混合版）。
/// 变体没变时只更新 alpha 直接返回，所以挂在这个每帧都会被调到的链路上也不会解码图片。
- (void)applyTabIconForNight:(CGFloat)night force:(BOOL)force {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;

    if (!_iconView) return;

    [self applyIconEmphasisForNight:night selected:_selectedState];
    if (_iconBaseName.length == 0) return;

    BOOL wantDay = (night < kTabIconNightSwitch);
    if (!force && _iconView.image && wantDay == _iconUsingDayVariant) return;

    NSString *name = wantDay ? [_iconBaseName stringByAppendingString:@"_day"] : _iconBaseName;
    UIImage *img = [UIImage imageNamed:name];
    if (!img && wantDay) {
        // 日间加深图没打进包：退回原图。宁可日间偏淡，也不要出现空槽
        img = [UIImage imageNamed:_iconBaseName];
        wantDay = NO;
    }

    if (!img) {
        // 两套都没找到：图标位让回文字，至少标签还能看懂、还能点
        NSLog(@"[MenuTab] 批次B 图标缺失：%@ / %@_day，已回退文字标签", _iconBaseName, _iconBaseName);
        _iconView.image = nil;
        _iconView.hidden = YES;
        _titleLabel.hidden = NO;
        return;
    }

    _iconView.hidden = NO;
    _titleLabel.hidden = YES;
    _iconUsingDayVariant = wantDay;

    // 只有「原本就有图、现在换另一套」才做交叉淡化；首帧直接落图不淡入
    BOOL crossFade = (!force && _iconView.image != nil);
    _iconView.image = [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (crossFade) {
        [UIView transitionWithView:_iconView
                          duration:0.24
                           options:(UIViewAnimationOptionTransitionCrossDissolve |
                                    UIViewAnimationOptionAllowUserInteraction)
                        animations:nil
                        completion:nil];
    }
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.62 : 1.0;
}

@end

#pragma mark - 收藏页（上区：我的收藏　下区：经常访问）

// 收藏页卡带：与库页同款壳 + 封面色块，但一定要把「名字」画出来，
// 否则用户收藏完回来看不出收藏的是哪个游戏（上一版只剩一个空壳方框）
/// 取消收藏动效进行中的约定标记（tag 值，避免与业务用 tag 冲突）
static const NSInteger kNESFavCellUnfavTag = 9817;

static const CGFloat kFavCardW = 141.0;
static const CGFloat kFavCardH = 133.0;
static const CGFloat kFavCardAspect = 0.667;
static const CGFloat kFavWoodH = 30.0;
static const CGFloat kFavTopGap = 10.0;
static const CGFloat kFavBottomGap = 28.0;
static const CGFloat kFavStarRatio = 0.10;
static const CGFloat kFavHintH = 30.0;
static const CGFloat kFavSectionGap = 14.0;
static const CGFloat kFavSectionTitleH = 20.0;
static const CGFloat kFavSideInset = 14.0;

#pragma mark - 批次九（P4）：收藏区玻璃控件（实时模糊·真透明，不做白瓷磨砂）

// 与搜索胶囊的区别：搜索胶囊是全圆角长条 + 88pt 以上宽度；
// 这里是 9pt 小圆角矩形、内描边更细、底衬几乎不放白，
// 靠实时模糊直接透出背后的木纹和底色，玻璃感来自「透」而不是「白」。
typedef NS_ENUM(NSInteger, NESGlassActionStyle) {
    NESGlassActionStyleText = 0,     // 只有文字（批量取消 / 全部清除 / 取消 / 确认）
    NESGlassActionStyleArrows,       // 只有上下双向箭头（展开 / 收起）
};

@interface NESGlassActionButton : UIControl
@property (nonatomic, assign) NESGlassActionStyle style;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) BOOL arrowsCollapsed;
@property (nonatomic, assign) BOOL dimmed;
- (void)applyNight:(CGFloat)night;
- (void)applyContent;
- (UIVisualEffect *)currentEffect;
@end

@implementation NESGlassActionButton {
    UIVisualEffectView *_blur;
    UIView *_veil;
    CAGradientLayer *_sheen;
    CAShapeLayer *_rim;
    UILabel *_label;
    UIImageView *_arrows;
    CGFloat _nightT;
    BOOL _nightSet;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.layer.cornerRadius = 9.0;
    self.layer.masksToBounds = YES;
    self.exclusiveTouch = YES;

    _nightT = 0.0;

    _blur = [[UIVisualEffectView alloc] initWithEffect:[self currentEffect]];
    _blur.userInteractionEnabled = NO;
    _blur.layer.cornerRadius = 9.0;
    _blur.layer.masksToBounds = YES;
    [self addSubview:_blur];

    // 极淡底衬：只为了压一点点亮度，白瓷感靠这一层「不放量」来避开
    _veil = [[UIView alloc] initWithFrame:CGRectZero];
    _veil.userInteractionEnabled = NO;
    [_blur.contentView addSubview:_veil];

    // 液面高光：上亮下暗，玻璃才有厚度
    _sheen = [CAGradientLayer layer];
    _sheen.startPoint = CGPointMake(0.0, 0.0);
    _sheen.endPoint = CGPointMake(0.0, 1.0);
    [_blur.contentView.layer addSublayer:_sheen];

    _rim = [CAShapeLayer layer];
    _rim.fillColor = [UIColor clearColor].CGColor;
    _rim.lineWidth = 1.0;
    [_blur.contentView.layer addSublayer:_rim];

    _arrows = [[UIImageView alloc] initWithFrame:CGRectZero];
    _arrows.contentMode = UIViewContentModeCenter;
    _arrows.userInteractionEnabled = NO;
    _arrows.hidden = YES;
    [_blur.contentView addSubview:_arrows];

    _label = [[UILabel alloc] initWithFrame:CGRectZero];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.numberOfLines = 1;
    _label.adjustsFontSizeToFitWidth = YES;
    _label.minimumScaleFactor = 0.72;
    _label.userInteractionEnabled = NO;
    [_blur.contentView addSubview:_label];

    _style = NESGlassActionStyleText;

    return self;
}

- (UIVisualEffect * _Nonnull)currentEffect {
    if (@available(iOS 13.0, *)) {
        UIBlurEffectStyle style = (_nightT >= 0.5)
            ? UIBlurEffectStyleSystemUltraThinMaterialDark
            : UIBlurEffectStyleSystemUltraThinMaterialLight;
        return [UIBlurEffect effectWithStyle:style];
    }
    return [UIBlurEffect effectWithStyle:(_nightT >= 0.5 ? UIBlurEffectStyleDark : UIBlurEffectStyleLight)];
}

- (void)applyNight:(CGFloat)night {
    CGFloat t = MAX(0.0, MIN(1.0, night));
    // 夜晚值没变就不换 effect：换 effect 会重建 contentView，白花一次开销
    if (_nightSet && fabs(t - _nightT) < 0.02) return;
    _nightSet = YES;
    _nightT = t;

    _blur.effect = [self currentEffect];
    // effect 变更会清空 contentView，把玻璃内这几层重新挂回去
    [_blur.contentView addSubview:_veil];
    [_blur.contentView.layer addSublayer:_sheen];
    [_blur.contentView.layer addSublayer:_rim];
    [_blur.contentView addSubview:_arrows];
    [_blur.contentView addSubview:_label];

    [self applyContent];
}

- (void)setStyle:(NESGlassActionStyle)style {
    _style = style;
    [self applyContent];
}

- (void)setTitle:(NSString *)title {
    _title = [title copy];
    [self applyContent];
}

- (void)setArrowsCollapsed:(BOOL)arrowsCollapsed {
    _arrowsCollapsed = arrowsCollapsed;
    [self applyContent];
}

- (void)setDimmed:(BOOL)dimmed {
    _dimmed = dimmed;
    [self applyContent];
}

- (void)applyContent {
    BOOL night = (_nightT >= 0.5);
    UIColor *ink = night ? [UIColor colorWithWhite:0.97 alpha:0.96] : MenuDeepRed();
    CGFloat contentAlpha = (_dimmed ? 0.34 : 1.0) * (self.isHighlighted ? 0.66 : 1.0);

    _label.text = (_title.length > 0) ? _title : nil;
    _label.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    _label.textColor = ink;
    _label.alpha = contentAlpha;
    _label.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45].CGColor;
    _label.layer.shadowOffset = CGSizeMake(0.0, 1.0);
    _label.layer.shadowRadius = 1.2;
    _label.layer.shadowOpacity = 1.0;
    _label.layer.masksToBounds = NO;
    _label.hidden = (_style != NESGlassActionStyleText);

    _arrows.image = MenuExpandArrowsImage(14.0, ink, _arrowsCollapsed);
    _arrows.alpha = contentAlpha;
    _arrows.hidden = (_style != NESGlassActionStyleArrows);

    // 批次三十四：磨砂玻璃回归 —— 取 1.3.10 原值的 0.6 倍（0.10 → 0.06，0.035 → 0.021），
    // 霜层拉满保留真实磨砂模糊，叠层后有效遮挡落在 0.35–0.45
    _veil.backgroundColor = night ? [UIColor colorWithWhite:0.06 alpha:0.06]
                                  : [UIColor colorWithWhite:1.0 alpha:0.021];

    _sheen.colors = night
        ? @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.132].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.012].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.042].CGColor]
        : @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.204].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.018].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.06].CGColor];
    _sheen.locations = @[@0.0, @0.32, @0.74, @1.0];

    // 批次三十四：描边取原值 0.6 倍（0.30 → 0.18，0.34 → 0.204）
    _rim.strokeColor = night ? [UIColor colorWithWhite:1.0 alpha:0.18].CGColor
                             : [UIColor colorWithWhite:0.34 alpha:0.204].CGColor;
    _rim.lineWidth = 1.0;
    _rim.fillColor = [UIColor clearColor].CGColor;

    [self setNeedsLayout];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12
                          delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.94, 0.94) : CGAffineTransformIdentity;
    } completion:nil];
    [self applyContent];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W <= 0.0 || H <= 0.0) return;

    _blur.frame = self.bounds;
    CGRect inner = _blur.contentView.bounds;
    _veil.frame = inner;
    _sheen.frame = inner;

    CGFloat radius = self.layer.cornerRadius;
    _blur.layer.cornerRadius = radius;
    _rim.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(inner, 0.5, 0.5)
                                           cornerRadius:MAX(0.0, radius - 0.5)].CGPath;

    if (_style == NESGlassActionStyleArrows) {
        CGFloat s = MIN(14.0, MAX(9.0, H - 8.0));
        _arrows.frame = CGRectMake(round((W - s) * 0.5), round((H - s) * 0.5), s, s);
        _label.frame = CGRectZero;
    } else {
        CGSize textSize = [_label sizeThatFits:CGSizeMake(MAX(0.0, W - 6.0), H)];
        CGFloat labelW = MIN(MAX(0.0, W - 6.0), textSize.width + 2.0);
        _label.frame = CGRectMake(round((W - labelW) * 0.5),
                                  round((H - textSize.height) * 0.5),
                                  labelW, round(textSize.height));
        _arrows.frame = CGRectZero;
    }
}

@end

#pragma mark - 批次九（P4）：收藏区底部批量操作条（玻璃条 + 已选计数 + 取消 / 确认）

@interface NESFavBulkBar : UIView
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, strong) UIButton *confirmButton;
- (void)applyNight:(CGFloat)night;
- (UIButton *)makeBarButton;
- (UIVisualEffect *)currentEffect;
@end

@implementation NESFavBulkBar {
    UIVisualEffectView *_blur;
    UIView *_veil;
    CAGradientLayer *_sheen;
    CAShapeLayer *_rim;
    CGFloat _nightT;
    BOOL _nightSet;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.layer.cornerRadius = 16.0;
    self.layer.masksToBounds = NO;

    _blur = [[UIVisualEffectView alloc] initWithEffect:[self currentEffect]];
    _blur.userInteractionEnabled = NO;
    _blur.layer.cornerRadius = 16.0;
    _blur.layer.masksToBounds = YES;
    [self addSubview:_blur];

    _veil = [[UIView alloc] initWithFrame:CGRectZero];
    _veil.userInteractionEnabled = NO;
    [_blur.contentView addSubview:_veil];

    _sheen = [CAGradientLayer layer];
    _sheen.startPoint = CGPointMake(0.0, 0.0);
    _sheen.endPoint = CGPointMake(0.0, 1.0);
    [_blur.contentView.layer addSublayer:_sheen];

    _rim = [CAShapeLayer layer];
    _rim.fillColor = [UIColor clearColor].CGColor;
    _rim.lineWidth = 1.0;
    [_blur.contentView.layer addSublayer:_rim];

    _countLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _countLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    _countLabel.textAlignment = NSTextAlignmentLeft;
    [_blur.contentView addSubview:_countLabel];

    _cancelButton = [self makeBarButton];
    [_blur.contentView addSubview:_cancelButton];

    _confirmButton = [self makeBarButton];
    [_blur.contentView addSubview:_confirmButton];

    self.hidden = YES;

    return self;
}

- (UIButton *)makeBarButton {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = [UIColor clearColor];
    b.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    b.layer.cornerRadius = 8.0;
    b.layer.borderWidth = 1.0;
    b.layer.masksToBounds = YES;
    return b;
}

- (UIVisualEffect * _Nonnull)currentEffect {
    if (@available(iOS 13.0, *)) {
        return [UIBlurEffect effectWithStyle:(_nightT >= 0.5
            ? UIBlurEffectStyleSystemUltraThinMaterialDark
            : UIBlurEffectStyleSystemUltraThinMaterialLight)];
    }
    return [UIBlurEffect effectWithStyle:(_nightT >= 0.5 ? UIBlurEffectStyleDark : UIBlurEffectStyleLight)];
}

- (void)applyNight:(CGFloat)night {
    CGFloat t = MAX(0.0, MIN(1.0, night));
    if (_nightSet && fabs(t - _nightT) < 0.02) return;
    _nightSet = YES;
    _nightT = t;

    _blur.effect = [self currentEffect];
    [_blur.contentView addSubview:_veil];
    [_blur.contentView.layer addSublayer:_sheen];
    [_blur.contentView.layer addSublayer:_rim];
    [_blur.contentView addSubview:_countLabel];
    [_blur.contentView addSubview:_cancelButton];
    [_blur.contentView addSubview:_confirmButton];

    BOOL nightOn = (_nightT >= 0.5);
    // 批次三十四：取原值 0.6 倍（0.14 → 0.084，0.04 → 0.024）
    _veil.backgroundColor = nightOn ? [UIColor colorWithWhite:0.04 alpha:0.084]
                                    : [UIColor colorWithWhite:1.0 alpha:0.024];
    _sheen.colors = nightOn
        ? @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.012].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.036].CGColor]
        : @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.192].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.018].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.054].CGColor];
    _sheen.locations = @[@0.0, @0.32, @0.74, @1.0];
    // 批次三十四：描边取原值 0.6 倍（0.28 → 0.168，0.30 → 0.18）
    _rim.strokeColor = nightOn ? [UIColor colorWithWhite:1.0 alpha:0.168].CGColor
                               : [UIColor colorWithWhite:0.34 alpha:0.18].CGColor;

    _countLabel.textColor = nightOn ? [UIColor colorWithWhite:0.97 alpha:0.95] : MenuDeepRed();
    [_cancelButton setTitleColor:(nightOn ? [UIColor colorWithWhite:0.97 alpha:0.95] : MenuDeepRed())
                        forState:UIControlStateNormal];
    _cancelButton.layer.borderColor = (nightOn ? [UIColor colorWithWhite:1.0 alpha:0.34]
                                               : [UIColor colorWithWhite:0.34 alpha:0.32]).CGColor;
    [_confirmButton setTitleColor:MenuAccentRed() forState:UIControlStateNormal];
    _confirmButton.layer.borderColor = [MenuAccentRed() colorWithAlphaComponent:0.62].CGColor;

    [self setNeedsLayout];
}

- (void)setHidden:(BOOL)hidden {
    if (self.hidden == hidden) return;
    [super setHidden:hidden];
    if (!hidden) {
        self.alpha = 0.0;
        self.transform = CGAffineTransformMakeTranslation(0.0, 12.0);
        [UIView animateWithDuration:0.22
                              delay:0.0
                            options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                         animations:^{
            self.alpha = 1.0;
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W <= 0.0 || H <= 0.0) return;

    _blur.frame = self.bounds;
    CGRect inner = _blur.contentView.bounds;
    _veil.frame = inner;
    _sheen.frame = inner;
    _blur.layer.cornerRadius = self.layer.cornerRadius;
    _rim.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(inner, 0.5, 0.5)
                                           cornerRadius:MAX(0.0, self.layer.cornerRadius - 0.5)].CGPath;

    CGFloat pad = 12.0;
    CGFloat btnH = 30.0;
    CGFloat confirmW = 92.0;
    CGFloat cancelW = 60.0;
    CGFloat gap = 8.0;

    CGFloat by = round((H - btnH) * 0.5);
    _confirmButton.frame = CGRectMake(W - pad - confirmW, by, confirmW, btnH);
    _cancelButton.frame = CGRectMake(W - pad - confirmW - gap - cancelW, by, cancelW, btnH);
    _countLabel.frame = CGRectMake(pad, 0.0, MAX(0.0, CGRectGetMinX(_cancelButton.frame) - pad - 6.0), H);
}

@end

#pragma mark - 批次九（P4）：玻璃确认弹窗（是否确认清理 + 不会删除游戏）

@interface NESGlassConfirmView : UIView
+ (void)presentInView:(UIView *)host
                title:(NSString *)title
                 note:(NSString *)note
                night:(CGFloat)night
        confirmTitle:(NSString *)confirmTitle
            onConfirm:(void (^)(void))onConfirm;
/// 批次三十六：note 下排再多一行小字说明（如「删除后游戏从包体直接移除」）
+ (void)presentInView:(UIView *)host
                title:(NSString *)title
                 note:(NSString *)note
                 hint:(NSString *)hint
                night:(CGFloat)night
        confirmTitle:(NSString *)confirmTitle
            onConfirm:(void (^)(void))onConfirm;
+ (void)dismissAllFromView:(UIView *)host animated:(BOOL)animated;
- (void)buildWithTitle:(NSString *)title
                  note:(NSString *)note
                  hint:(NSString *)hint
          confirmTitle:(NSString *)confirmTitle;
/// 批次四十：单按钮玻璃提示。日志位置这类「只报信息、不需要二选一」的弹框统一走这里，
/// 与导出日志的确认框共用同一套磨砂参数（超薄材质 + 霜层 + 顶部高光 + 外环）。
+ (void)presentNoticeInView:(UIView *)host
                      title:(NSString *)title
                       note:(NSString *)note
                      night:(CGFloat)night
                buttonTitle:(NSString *)buttonTitle;
/// 批次五十九：列表面板。按键皮肤、自动存档这类「多选一」统一走这里，
/// 外观与「导出日志」「日志位置」共用同一套磨砂参数，不再另造第二套面板。
+ (void)presentOptionsInView:(UIView *)host
                       title:(NSString *)title
                        note:(NSString *)note
                       night:(CGFloat)night
                     options:(NSArray<NSString *> *)options
                    selected:(NSInteger)selectedIndex
                    onSelect:(void (^)(NSInteger index))onSelect;
@end

@interface NESGlassConfirmView ()
- (void)buildOptionRows:(NSArray<NSString *> *)items selected:(NSInteger)selectedIndex;
- (void)optionRowTapped:(UIButton *)sender;
@end

@implementation NESGlassConfirmView {
    UIView *_scrim;
    UIView *_card;
    UIVisualEffectView *_cardBlur;
    UIView *_cardVeil;
    CAGradientLayer *_cardSheen;
    CAShapeLayer *_cardRim;
    UILabel *_titleLabel;
    UILabel *_noteLabel;
    UILabel *_hintLabel;
    UIButton *_cancelButton;
    UIButton *_confirmButton;
    void (^_onConfirm)(void);
    CGFloat _nightT;
    BOOL _singleButton;   // 批次四十：单按钮提示（日志位置这类只报信息的场景）
    NSArray<UIButton *> *_optionRows;   // 批次五十九：列表面板的选项行（按键皮肤 / 自动存档）
    UIScrollView *_optionsScroll;       // v1.6.8：选项多时纵向滚动，全部可达可选
    void (^_onSelect)(NSInteger);
    NSInteger _selectedIndex;
}

+ (void)presentInView:(UIView *)host
                title:(NSString *)title
                 note:(NSString *)note
                night:(CGFloat)night
        confirmTitle:(NSString *)confirmTitle
            onConfirm:(void (^)(void))onConfirm {
    [self presentInView:host
                  title:title
                   note:note
                   hint:nil
                  night:night
           confirmTitle:confirmTitle
              onConfirm:onConfirm];
}

+ (void)presentInView:(UIView *)host
                title:(NSString *)title
                 note:(NSString *)note
                 hint:(NSString *)hint
                night:(CGFloat)night
        confirmTitle:(NSString *)confirmTitle
            onConfirm:(void (^)(void))onConfirm {
    if (!host) return;
    NESGlassConfirmView *view = [[NESGlassConfirmView alloc] initWithFrame:host.bounds];
    view->_nightT = MAX(0.0, MIN(1.0, night));
    [view buildWithTitle:title note:note hint:hint confirmTitle:confirmTitle];
    view->_onConfirm = [onConfirm copy];
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:view];

    view.alpha = 0.0;
    view->_card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        view.alpha = 1.0;
        view->_card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

+ (void)presentNoticeInView:(UIView *)host
                      title:(NSString *)title
                       note:(NSString *)note
                      night:(CGFloat)night
                buttonTitle:(NSString *)buttonTitle {
    if (!host) return;
    [self dismissAllFromView:host animated:NO];
    NESGlassConfirmView *view = [[NESGlassConfirmView alloc] initWithFrame:host.bounds];
    view->_nightT = MAX(0.0, MIN(1.0, night));
    view->_singleButton = YES;
    [view buildWithTitle:title note:note hint:nil confirmTitle:buttonTitle];
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:view];

    view.alpha = 0.0;
    view->_card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        view.alpha = 1.0;
        view->_card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

+ (void)presentOptionsInView:(UIView *)host
                       title:(NSString *)title
                        note:(NSString *)note
                       night:(CGFloat)night
                     options:(NSArray<NSString *> *)options
                    selected:(NSInteger)selectedIndex
                    onSelect:(void (^)(NSInteger index))onSelect {
    if (!host) return;
    NSArray<NSString *> *items = ([options isKindOfClass:[NSArray class]] ? options : nil);
    if (items.count == 0) return;

    [self dismissAllFromView:host animated:NO];

    NESGlassConfirmView *view = [[NESGlassConfirmView alloc] initWithFrame:host.bounds];
    view->_nightT = MAX(0.0, MIN(1.0, night));
    [view buildWithTitle:title note:note hint:nil confirmTitle:@"确认"];
    [view buildOptionRows:items selected:selectedIndex];
    view->_onSelect = [onSelect copy];
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:view];

    view.alpha = 0.0;
    view->_card.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        view.alpha = 1.0;
        view->_card.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)buildWithTitle:(NSString *)title
                  note:(NSString *)note
                  hint:(NSString *)hint
          confirmTitle:(NSString *)confirmTitle {
    self.backgroundColor = [UIColor clearColor];

    _scrim = [[UIView alloc] initWithFrame:self.bounds];
    // 批次三十四：遮罩取原值 0.6 倍（0.42 → 0.25），弹框背后成幕但不压死
    _scrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.25];
    _scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:_scrim];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissSelf)];
    tap.cancelsTouchesInView = NO;   // 不能因为遮罩手势把卡内按钮的触摸吃掉
    [_scrim addGestureRecognizer:tap];

    self.userInteractionEnabled = YES;

    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.backgroundColor = [UIColor clearColor];
    _card.layer.cornerRadius = 18.0;
    _card.layer.masksToBounds = NO;
    [self addSubview:_card];

    BOOL nightCard = (_nightT >= 0.5);
    if (@available(iOS 13.0, *)) {
        UIBlurEffectStyle bs = nightCard ? UIBlurEffectStyleSystemUltraThinMaterialDark
                                        : UIBlurEffectStyleSystemUltraThinMaterialLight;
        _cardBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:bs]];
    } else {
        _cardBlur = [[UIVisualEffectView alloc] initWithEffect:
                     [UIBlurEffect effectWithStyle:(nightCard ? UIBlurEffectStyleDark : UIBlurEffectStyleLight)]];
    }
    // 注意：取消/确认按钮挂在 _cardBlur.contentView 上，若此处禁用交互会导致整块卡片
    // （含按钮）不参与 hitTest，表现为弹窗可见但点击无响应，故必须保持为 YES。
    _cardBlur.userInteractionEnabled = YES;
    // 批次三十四：卡片霜层回到近满强度（0.88）保留真实磨砂模糊，叠色按 0.6 倍，有效遮挡落在 0.35–0.45
    // 批次三十七：父层不再压 alpha。此前 0.88 会把挂在 contentView 上的所有 label
    // 一起打薄，文字再叠自己的 alpha 就成了双重衰减（发虚主因）。
    _cardBlur.alpha = 1.0;
    _cardBlur.layer.cornerRadius = 18.0;
    _cardBlur.layer.masksToBounds = YES;
    [_card addSubview:_cardBlur];

    _cardVeil = [[UIView alloc] initWithFrame:CGRectZero];
    _cardVeil.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.024];
    _cardVeil.userInteractionEnabled = NO;
    [_cardBlur.contentView addSubview:_cardVeil];

    _cardSheen = [CAGradientLayer layer];
    _cardSheen.startPoint = CGPointMake(0.0, 0.0);
    _cardSheen.endPoint = CGPointMake(0.0, 1.0);
    _cardSheen.colors = @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor,
                          (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.018].CGColor,
                          (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
                          (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.048].CGColor];
    _cardSheen.locations = @[@0.0, @0.32, @0.74, @1.0];
    [_cardBlur.contentView.layer addSublayer:_cardSheen];

    _cardRim = [CAShapeLayer layer];
    _cardRim.fillColor = [UIColor clearColor].CGColor;
    // 批次三十四：描边取原值 0.6 倍（0.34 → 0.204）
    _cardRim.strokeColor = [UIColor colorWithWhite:0.34 alpha:0.204].CGColor;
    _cardRim.lineWidth = 1.0;
    [_cardBlur.contentView.layer addSublayer:_cardRim];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = title;
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    UIColor *cardInk = nightCard ? [UIColor colorWithWhite:0.97 alpha:0.96] : MenuDeepRed();
    _titleLabel.textColor = cardInk;
    // 深色低半径投影：白阴影低锐度扩散正是「发虚」观感的来源
    _titleLabel.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.34].CGColor;
    _titleLabel.layer.shadowOffset = CGSizeZero;
    _titleLabel.layer.shadowRadius = 0.5;
    _titleLabel.layer.shadowOpacity = 1.0;
    _titleLabel.layer.masksToBounds = NO;
    [_cardBlur.contentView addSubview:_titleLabel];

    _noteLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _noteLabel.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.30].CGColor;
    _noteLabel.layer.shadowOffset = CGSizeZero;
    _noteLabel.layer.shadowRadius = 0.5;
    _noteLabel.layer.shadowOpacity = 1.0;
    _noteLabel.layer.masksToBounds = NO;
    _noteLabel.text = note;
    _noteLabel.textAlignment = NSTextAlignmentCenter;
    // 批次四十：单按钮提示要铺开整段路径，放开行数限制
    _noteLabel.numberOfLines = _singleButton ? 0 : 2;
    _noteLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    _noteLabel.adjustsFontSizeToFitWidth = YES;
    _noteLabel.minimumScaleFactor = 0.72;
    _noteLabel.textColor = [cardInk colorWithAlphaComponent:0.98];
    [_cardBlur.contentView addSubview:_noteLabel];

    // 批次三十六：可选的下排小字（删除确认用来写明「从包体直接移除」）
    NSString *hintText = ([hint isKindOfClass:[NSString class]] ? hint : nil);
    if (hintText.length > 0) {
        _hintLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _hintLabel.text = hintText;
        _hintLabel.textAlignment = NSTextAlignmentCenter;
        _hintLabel.numberOfLines = 1;
        _hintLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
        _hintLabel.textColor = [cardInk colorWithAlphaComponent:0.88];
        _hintLabel.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.28].CGColor;
        _hintLabel.layer.shadowOffset = CGSizeZero;
        _hintLabel.layer.shadowRadius = 0.5;
        _hintLabel.layer.shadowOpacity = 1.0;
        _hintLabel.layer.masksToBounds = NO;
        [_cardBlur.contentView addSubview:_hintLabel];
    }

    _cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_cancelButton setTitle:@"取消" forState:UIControlStateNormal];
    _cancelButton.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    [_cancelButton setTitleColor:cardInk forState:UIControlStateNormal];
    _cancelButton.layer.cornerRadius = 10.0;
    _cancelButton.layer.borderWidth = 1.0;
    _cancelButton.layer.borderColor = (nightCard ? [UIColor colorWithWhite:1.0 alpha:0.28].CGColor
                                                : [UIColor colorWithWhite:0.34 alpha:0.32].CGColor);
    _cancelButton.layer.masksToBounds = YES;
    // 按钮必须挂在 _card 上（而不是 _cardBlur.contentView）：UIVisualEffectView 的
    // contentView 交互行为受其父视图与 effect 状态影响，挂进去会出现弹窗可见但点不动
    [_cancelButton addTarget:self action:@selector(dismissSelf) forControlEvents:UIControlEventTouchUpInside];
    _cancelButton.hidden = _singleButton;
    [_card addSubview:_cancelButton];

    _confirmButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_confirmButton setTitle:(confirmTitle.length > 0 ? confirmTitle : @"确认")
                    forState:UIControlStateNormal];
    _confirmButton.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    [_confirmButton setTitleColor:MenuAccentRed() forState:UIControlStateNormal];
    _confirmButton.layer.cornerRadius = 10.0;
    _confirmButton.layer.borderWidth = 1.0;
    _confirmButton.layer.borderColor = [MenuAccentRed() colorWithAlphaComponent:0.62].CGColor;
    _confirmButton.layer.masksToBounds = YES;
    [_confirmButton addTarget:self action:@selector(confirmTapped) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:_confirmButton];
}

/// 批次五十九：把选项铺成纵向列表行，描边/圆角/字号沿用导出日志确认框的按钮规格；
/// 当前生效项打勾并改用强调红描边，其余项走中性描边，一眼能看出现在是哪一项。
- (void)buildOptionRows:(NSArray<NSString *> *)items selected:(NSInteger)selectedIndex {
    _selectedIndex = selectedIndex;
    _confirmButton.hidden = YES;

    BOOL nightCard = (_nightT >= 0.5);
    UIColor *normalInk = nightCard ? [UIColor colorWithWhite:0.97 alpha:0.96] : MenuDeepRed();
    NSMutableArray<UIButton *> *rows = [NSMutableArray arrayWithCapacity:items.count];

    for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
        NSString *text = items[(NSUInteger)i];
        BOOL isCurrent = (i == selectedIndex);

        UIButton *row = [UIButton buttonWithType:UIButtonTypeSystem];
        [row setTitle:(isCurrent ? [NSString stringWithFormat:@"✓ %@", text] : text)
             forState:UIControlStateNormal];
        row.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        row.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        row.layer.cornerRadius = 10.0;
        row.layer.borderWidth = 1.0;
        row.layer.masksToBounds = YES;
        if (isCurrent) {
            row.backgroundColor = [MenuAccentRed() colorWithAlphaComponent:0.12];
            row.layer.borderColor = [MenuAccentRed() colorWithAlphaComponent:1.0].CGColor;
            [row setTitleColor:MenuAccentRed() forState:UIControlStateNormal];
        } else {
            row.backgroundColor = [UIColor clearColor];
            row.layer.borderColor = (nightCard ? [UIColor colorWithWhite:1.0 alpha:0.28].CGColor
                                               : [UIColor colorWithWhite:0.34 alpha:0.32].CGColor);
            [row setTitleColor:normalInk forState:UIControlStateNormal];
        }
        row.tag = i;
        [row addTarget:self action:@selector(optionRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        if (!_optionsScroll) {
            _optionsScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
            _optionsScroll.showsVerticalScrollIndicator = YES;
            _optionsScroll.alwaysBounceVertical = YES;
            [_card addSubview:_optionsScroll];
        }
        [_optionsScroll addSubview:row];
        [rows addObject:row];
    }

    _optionRows = rows;
}

- (void)optionRowTapped:(UIButton *)sender {
    NSInteger index = sender.tag;
    void (^blk)(NSInteger) = _onSelect;
    _onSelect = nil;
    [self dismissSelf];
    if (blk) blk(index);
}

- (void)dismissSelf {
    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self.alpha = 0.0;
        self->_card.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
    }];
}

+ (void)dismissAllFromView:(UIView *)host animated:(BOOL)animated {
    if (!host) return;
    NSMutableArray<NESGlassConfirmView *> *victims = [NSMutableArray array];
    for (UIView *sub in host.subviews) {
        if ([sub isKindOfClass:[NESGlassConfirmView class]]) {
            [victims addObject:(NESGlassConfirmView *)sub];
        }
    }
    for (NESGlassConfirmView *view in victims) {
        if (animated) {
            [view dismissSelf];
        } else {
            [view removeFromSuperview];
        }
    }
}

- (void)confirmTapped {
    void (^blk)(void) = _onConfirm;
    _onConfirm = nil;
    [self dismissSelf];
    if (blk) blk();
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W <= 0.0 || H <= 0.0) return;

    _scrim.frame = self.bounds;

    CGFloat cardW = MIN(300.0, MAX(240.0, W - 84.0));
    // 批次三十六：带小字说明时卡片加高，避免 hint 压到按钮
    // 批次三十七：note 12pt / hint 11pt 后行高变大，同步加高卡片，保证两行不截断
    // 批次五十九：列表面板按「选项行数」算高，选项越多卡片越高
    NSUInteger optionCount = _optionRows.count;
    CGFloat optionRowH = 38.0;
    CGFloat optionRowGap = 8.0;
    CGFloat noteTop = 52.0;
    CGFloat noteH = (_noteLabel.text.length > 0) ? 20.0 : 0.0;
    CGFloat rowsTop = noteTop + (noteH > 0.0 ? noteH + 8.0 : 0.0);
    CGFloat cardH = 0.0;
    if (optionCount > 0) {
        cardH = rowsTop + optionCount * optionRowH + (optionCount - 1) * optionRowGap + 12.0 + optionRowH + 22.0;
    } else {
        cardH = _singleButton ? 232.0 : (_hintLabel ? 206.0 : 182.0);
    }
    // 屏矮（横屏小机型）时压回可用高度，宁可紧一点也不出屏
    cardH = MIN(cardH, MAX(H - 36.0, 160.0));
    _card.frame = CGRectMake(round((W - cardW) * 0.5), round((H - cardH) * 0.5), cardW, cardH);

    _cardBlur.frame = _card.bounds;
    CGRect inner = _cardBlur.contentView.bounds;
    _cardVeil.frame = inner;
    _cardSheen.frame = inner;
    _cardRim.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(inner, 0.5, 0.5)
                                              cornerRadius:17.5].CGPath;

    _titleLabel.frame = CGRectMake(18.0, 26.0, cardW - 36.0, 22.0);
    if (optionCount > 0) {
        _noteLabel.numberOfLines = 1;
        _noteLabel.frame = CGRectMake(18.0, noteTop, cardW - 36.0, MAX(noteH, 1.0));
        // v1.6.8：选项区可滚动，取消按钮固定在卡片底部不再压住下方选项
        CGFloat cancelTop = cardH - optionRowH - 22.0;
        CGFloat scrollH = MAX(44.0, cancelTop - 12.0 - rowsTop);
        _optionsScroll.frame = CGRectMake(18.0, rowsTop, cardW - 36.0, scrollH);
        for (NSUInteger i = 0; i < optionCount; i++) {
            _optionRows[i].frame = CGRectMake(0.0,
                                              i * (optionRowH + optionRowGap),
                                              cardW - 36.0,
                                              optionRowH);
        }
        _optionsScroll.contentSize = CGSizeMake(cardW - 36.0,
            optionCount * optionRowH + (optionCount - 1) * optionRowGap);
        _cancelButton.frame = CGRectMake(18.0, cardH - optionRowH - 22.0, cardW - 36.0, optionRowH);
        _confirmButton.frame = CGRectZero;
        return;
    }
    if (_singleButton) {
        // 单按钮：note 从标题下一直铺到按钮上方
        _noteLabel.frame = CGRectMake(18.0, 52.0, cardW - 36.0, cardH - 52.0 - 38.0 - 30.0);
    } else {
        _noteLabel.frame = CGRectMake(18.0, 52.0, cardW - 36.0, 36.0);
    }
    if (_hintLabel) {
        _hintLabel.frame = CGRectMake(18.0, 92.0, cardW - 36.0, 18.0);
    }

    CGFloat btnH = 38.0;
    CGFloat gap = 10.0;
    CGFloat btnW = round((cardW - 36.0 - gap) * 0.5);
    if (_singleButton) {
        _cancelButton.frame = CGRectZero;
        _confirmButton.frame = CGRectMake(18.0, cardH - btnH - 22.0, cardW - 36.0, btnH);
    } else {
        _cancelButton.frame = CGRectMake(18.0, cardH - btnH - 22.0, btnW, btnH);
        _confirmButton.frame = CGRectMake(18.0 + btnW + gap, cardH - btnH - 22.0, btnW, btnH);
    }
}

@end

#pragma mark 收藏卡带（壳 + 封面 + 标题带 + 星标）

/// 批次C：勾选角标取图。夜间挂原图，日间挂加深变体；缺图逐级回退，绝不返回空。
/// xl=YES 用 card_check_xl（宽卡时放大一档），否则 card_check。
static UIImage *MenuCheckIconImage(BOOL night, BOOL xl) {
    NSString *base = xl ? @"card_check_xl" : @"card_check";
    NSArray<NSString *> *names = night
        ? @[base, [base stringByAppendingString:@"_day"]]
        : @[[base stringByAppendingString:@"_day"], base];
    for (NSString *name in names) {
        UIImage *img = [UIImage imageNamed:name];
        if (img) return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    }
    return nil;
}

@interface NESFavCardCell : UIControl
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, strong) UIImageView *shellView;
@property (nonatomic, strong) UIImageView *frameView;
@property (nonatomic, strong) UIView *coverVeil;
@property (nonatomic, strong) UIView *starBadge;
@property (nonatomic, strong) UILabel *titleLabel;
- (void)applyCoverColor:(UIColor *)color;
- (void)applyThemeNight:(CGFloat)night;
- (void)applyTitle:(NSString *)title;
- (void)applyFrameImageForIdentifier:(NSString *)identifier;
- (void)updateVeilForFrame;
/// 批量取消：卡片进入勾选态（只有收藏区会用到），左上角浮出圆勾角标
@property (nonatomic, assign) BOOL selecting;
@property (nonatomic, assign) BOOL checked;
/// 批次十五：星标是否显示。收藏区恒 YES；经常访问区只有真收藏过的款才 YES
/// （此前两区共用同一套卡且无条件画星标，导致经常访问页出现「没收藏却有星」）
@property (nonatomic, assign) BOOL showsStar;
@end

@implementation NESFavCardCell {
    CGFloat _cellNight;
    UIView *_checkBadge;
    CAShapeLayer *_checkRing;
    UIImageView *_checkIcon;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.exclusiveTouch = YES;

    _shellView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _shellView.image = [UIImage imageNamed:@"card_shell"];
    _shellView.contentMode = UIViewContentModeScaleToFill;
    _shellView.clipsToBounds = YES;
    _shellView.userInteractionEnabled = NO;
    [self addSubview:_shellView];

    _coverVeil = [[UIView alloc] initWithFrame:CGRectZero];
    _coverVeil.userInteractionEnabled = NO;
    _coverVeil.alpha = 0.85;
    _coverVeil.layer.cornerRadius = 3.0;
    _coverVeil.layer.masksToBounds = YES;
    [self addSubview:_coverVeil];

    // 真帧：与游戏库共用 frames/gNNN.png，贴进壳子窗洞，最近邻放大保留像素颗粒
    _frameView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _frameView.contentMode = UIViewContentModeScaleToFill; _frameView.layer.contentsGravity = kCAGravityResize; _frameView.layer.contentsRect = CGRectMake(0,0,1,1); // Build97 横向拉伸填满不留边
    _frameView.clipsToBounds = YES;
    _frameView.userInteractionEnabled = NO;
    _frameView.layer.cornerRadius = 3.0;
    _frameView.layer.masksToBounds = YES;
    _frameView.layer.magnificationFilter = kCAFilterNearest;
    _frameView.layer.minificationFilter = kCAFilterNearest;
    _frameView.hidden = YES;
    [self addSubview:_frameView];

    // 标题带压在封面色块下沿：深色底 + 白字，保证任何封面色上都读得清
    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.numberOfLines = 1;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.62;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.97];
    _titleLabel.backgroundColor = [UIColor colorWithRed:0.078 green:0.067 blue:0.047 alpha:0.94];
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.layer.cornerRadius = 6.0;
    _titleLabel.layer.masksToBounds = YES;
    [self addSubview:_titleLabel];

    _starBadge = [[UIView alloc] initWithFrame:CGRectZero];
    _starBadge.backgroundColor = [UIColor clearColor];
    _starBadge.userInteractionEnabled = NO;
    [_starBadge.layer addSublayer:NESStarShapeLayer()];
    // 批次十五：默认按收藏区口径显示；经常访问区的卡由 buildCellsFromItems 明确关掉
    _showsStar = YES;
    _starBadge.hidden = YES;   // 交给第一次 layoutSubviews 按 _showsStar 落地
    [self addSubview:_starBadge];

    // 批量取消的勾选角标：放左上角，避开右上角的收藏星标
    _checkBadge = [[UIView alloc] initWithFrame:CGRectZero];
    _checkBadge.backgroundColor = [UIColor clearColor];
    _checkBadge.userInteractionEnabled = NO;
    _checkBadge.alpha = 0.0;

    _checkRing = [CAShapeLayer layer];
    _checkRing.fillColor = [UIColor colorWithWhite:0.0 alpha:0.34].CGColor;
    _checkRing.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.92].CGColor;
    _checkRing.lineWidth = 1.2;
    [_checkBadge.layer addSublayer:_checkRing];

    // 勾选图标：位图 card_check / card_check_xl，禁止 AlwaysTemplate，统一 AspectFit
    _checkIcon = [[UIImageView alloc] initWithFrame:CGRectZero];
    _checkIcon.backgroundColor = [UIColor clearColor];
    _checkIcon.contentMode = UIViewContentModeScaleAspectFit;
    _checkIcon.userInteractionEnabled = NO;
    _checkIcon.image = MenuCheckIconImage(NO, NO);
    _checkIcon.hidden = YES;
    [_checkBadge addSubview:_checkIcon];

    [self addSubview:_checkBadge];

    return self;
}

- (void)setSelecting:(BOOL)selecting {
    if (_selecting == selecting) return;
    _selecting = selecting;
    if (!selecting) self.checked = NO;
    [self updateCheckBadgeAnimated:YES];
}

- (void)setChecked:(BOOL)checked {
    if (_checked == checked) return;
    _checked = checked;
    [self updateCheckBadgeAnimated:YES];
}

- (void)updateCheckBadgeAnimated:(BOOL)animated {
    CGFloat target = (_selecting ? 1.0 : 0.0);

    _checkRing.fillColor = (_checked ? MenuAccentRed()
                                     : [UIColor colorWithWhite:0.0 alpha:0.34]).CGColor;
    _checkIcon.hidden = !_checked;
    if (_checked) {
        _checkIcon.image = MenuCheckIconImage(_cellNight >= 0.5, self.bounds.size.width >= 150.0);
    }

    void (^apply)(void) = ^{
        self->_checkBadge.alpha = target;
        self->_checkBadge.transform = (self->_checked && self->_selecting)
            ? CGAffineTransformMakeScale(1.06, 1.06)
            : CGAffineTransformIdentity;
    };

    if (!animated) { apply(); return; }

    [UIView animateWithDuration:0.14
                          delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction)
                     animations:apply
                     completion:nil];
}

- (void)applyCoverColor:(UIColor *)color {
    _coverVeil.backgroundColor = color ?: [UIColor clearColor];
}

- (void)applyThemeNight:(CGFloat)night {
    CGFloat n = MAX(0.0, MIN(1.0, night));
    _cellNight = n;
    [self updateVeilForFrame];
    _titleLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.46 + 0.10 * n];
    // 勾选图标跟随日夜换图（日间用加深变体）
    if (!_checkIcon.hidden) {
        _checkIcon.image = MenuCheckIconImage(n >= 0.5, self.bounds.size.width >= 150.0);
    }
}

- (void)applyTitle:(NSString *)title {
    _titleLabel.text = (title.length > 0) ? title : @"未命名";
}

/// 批次十五：星标显隐的唯一开关（收藏区恒 YES；经常访问区只看是否真收藏过）
- (void)setShowsStar:(BOOL)showsStar {
    _showsStar = showsStar;
    _starBadge.hidden = YES; // v1.7.0 星星去掉,收藏呼吸光
    self.layer.cornerRadius=8; self.layer.borderWidth=showsStar?2:0; self.layer.borderColor=[UIColor colorWithRed:1 green:0.78 blue:0.25 alpha:0.95].CGColor; self.layer.shadowColor=[UIColor colorWithRed:1 green:0.72 blue:0.20 alpha:1].CGColor; self.layer.shadowOffset=CGSizeZero;
    if(showsStar && ![self.layer animationForKey:@"favBreath"]){CABasicAnimation *ba=[CABasicAnimation animationWithKeyPath:@"shadowOpacity"];ba.fromValue=@0.25;ba.toValue=@0.95;ba.duration=1.1;ba.autoreverses=YES;ba.repeatCount=HUGE_VALF;[self.layer addAnimation:ba forKey:@"favBreath"];CABasicAnimation *br=[CABasicAnimation animationWithKeyPath:@"shadowRadius"];br.fromValue=@3;br.toValue=@11;br.duration=1.1;br.autoreverses=YES;br.repeatCount=HUGE_VALF;[self.layer addAnimation:br forKey:@"favBreathR"];}
    if(!showsStar){[self.layer removeAnimationForKey:@"favBreath"];[self.layer removeAnimationForKey:@"favBreathR"];self.layer.shadowOpacity=0;}
}

- (void)applyFrameImageForIdentifier:(NSString *)identifier {
    UIImage *frame = (identifier.length > 0) ? MenuFrameImageForIdentifier(identifier) : nil;
    _frameView.image = frame;
    _frameView.hidden = (frame == nil);
    [self updateVeilForFrame];
    [self setNeedsLayout];
}

/// 有真帧时色块退成薄纱，只留一点调性；无真帧保持原遮盖力度
- (void)updateVeilForFrame {
    _coverVeil.alpha = _frameView.image ? (0.18 - 0.08 * _cellNight) : (0.85 - 0.20 * _cellNight);
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W <= 0.0 || H <= 0.0) return;

    _shellView.frame = CGRectMake(0.0, 0.0, W, H);
    _coverVeil.frame = CGRectMake(W * kShellWindowX, H * kShellWindowY, W * kShellWindowW, H * kShellWindowH);
    _frameView.frame = _coverVeil.frame;

    CGFloat bandH = 24.0;
    CGFloat bandY = H - bandH - 7.0;
    _titleLabel.frame = CGRectMake(7.0, bandY, W - 14.0, bandH);
    _titleLabel.font = [UIFont systemFontOfSize:MAX(11.0, MIN(15.0, round(W * 0.095))) weight:UIFontWeightBold];

    // 收藏标志统一 14pt（与库页卡带星标口径一致，不随卡宽漂移）
    CGFloat starSize = 14.0;
    _starBadge.hidden = YES;
    _starBadge.frame = CGRectMake(W - starSize - 6.0,
                                  MAX(1.0, (H * kShellWindowY - starSize) * 0.5),
                                  starSize, starSize);
    for (CALayer *sub in _starBadge.layer.sublayers) {
        NESStarShapeLayerResize((CAShapeLayer *)sub, starSize);
    }

    // 勾选角标：左上角，位图图标（19pt；卡宽 >= 150 时用 24pt 的 _xl 一档）
    BOOL useXL = (W >= 150.0);
    CGFloat checkSize = useXL ? 24.0 : 19.0;
    _checkBadge.frame = CGRectMake(6.0, 4.0, checkSize, checkSize);
    _checkRing.path = [UIBezierPath bezierPathWithOvalInRect:_checkBadge.bounds].CGPath;
    _checkIcon.frame = CGRectInset(_checkBadge.bounds, 2.0, 2.0);
    if (_checked || !_checkIcon.hidden) {
        _checkIcon.image = MenuCheckIconImage(_cellNight >= 0.5, useXL);
    }
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.1 animations:^{
        self.alpha = highlighted ? 0.78 : 1.0;
    }];
}

@end

#pragma mark - 木隔板（自绘真木纹：水平细纹 + 圆角倒边 + 顶高光 + 底投影，不依赖图片资源）

@interface NESWoodBoardView : UIView
@property (nonatomic, assign) CGFloat night;
@end

@implementation NESWoodBoardView

/// 固定种子伪随机：每次重绘纹理一致，不会自己抖动
static CGFloat NESWoodRand(uint32_t *seed) {
    *seed = (*seed * 1664525u) + 1013904223u;
    return (CGFloat)((*seed >> 8) & 0xFFFF) / 65535.0;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.userInteractionEnabled = NO;
    self.contentMode = UIViewContentModeRedraw;

    self.layer.shadowColor = [UIColor blackColor].CGColor;
    self.layer.shadowOpacity = 0.26;
    self.layer.shadowRadius = 7.0;
    self.layer.shadowOffset = CGSizeMake(0.0, 3.0);
    self.layer.masksToBounds = NO;

    return self;
}

- (void)setNight:(CGFloat)night {
    _night = MAX(0.0, MIN(1.0, night));
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef c = UIGraphicsGetCurrentContext();
    if (!c) return;

    CGFloat n = MAX(0.0, MIN(1.0, _night));
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W <= 0.0 || H <= 0.0) return;

    // 参考图：深棕木（约 RGB 90,50,30），上亮下暗，倒角圆润
    CGFloat damp = 1.0 - 0.45 * n;
    UIColor *top = [UIColor colorWithRed:0.478 * damp green:0.267 * damp blue:0.157 * damp alpha:1.0];
    UIColor *mid = [UIColor colorWithRed:0.353 * damp green:0.196 * damp blue:0.118 * damp alpha:1.0];
    UIColor *bottom = [UIColor colorWithRed:0.243 * damp green:0.133 * damp blue:0.082 * damp alpha:1.0];

    UIBezierPath *board = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:4.0];
    CGContextSaveGState(c);
    [board addClip];

    // 板身渐变
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSArray *colors = @[(__bridge id)top.CGColor, (__bridge id)mid.CGColor, (__bridge id)bottom.CGColor];
    CGFloat locations[3] = { 0.0, 0.46, 1.0 };
    CGGradientRef grad = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, locations);
    if (grad) {
        CGContextDrawLinearGradient(c, grad, CGPointMake(0.0, 0.0), CGPointMake(0.0, H), 0);
        CGGradientRelease(grad);
    }

    // 木纹：水平走向的细密波线，深浅两层交替
    uint32_t seed = 0x9E3779B9u;
    for (NSInteger layer = 0; layer < 2; layer++) {
        BOOL light = (layer == 1);
        for (NSInteger i = 0; i < 22; i++) {
            CGFloat y0 = (CGFloat)i * (H / 22.0) + NESWoodRand(&seed) * (H / 22.0);
            CGFloat alpha = (light ? 0.035 : 0.055) + NESWoodRand(&seed) * (light ? 0.045 : 0.085);
            CGFloat amp = 0.35 + NESWoodRand(&seed) * 1.15;
            CGFloat phase = NESWoodRand(&seed) * 6.2831853;
            CGFloat width = 0.5 + NESWoodRand(&seed) * 0.9;

            UIColor *ink = light
                ? [UIColor colorWithRed:0.86 green:0.68 blue:0.50 alpha:alpha]
                : [UIColor colorWithRed:0.11 green:0.06 blue:0.03 alpha:alpha];
            CGContextSetStrokeColorWithColor(c, ink.CGColor);
            CGContextSetLineWidth(c, width);
            CGContextSetLineCap(c, kCGLineCapRound);

            CGContextMoveToPoint(c, 0.0, y0);
            CGFloat step = W / 9.0;
            for (CGFloat x = step; x <= W + step * 0.5; x += step) {
                CGFloat cx = MIN(x, W);
                CGFloat y = y0 + sinf((float)(cx / W * 3.4 + phase)) * amp;
                CGContextAddLineToPoint(c, cx, y);
            }
            CGContextStrokePath(c);
        }
    }

    // 顶部倒角高光 + 底部深影，做出 1.5~2cm 的板厚感
    [self drawRidgeInContext:c
                        rect:CGRectMake(0.0, 0.0, W, MIN(6.0, H * 0.24))
                         red:1.0 green:1.0 blue:1.0
                    fromAlpha:0.26 toAlpha:0.0
                   topToBottom:YES];
    [self drawRidgeInContext:c
                        rect:CGRectMake(0.0, MAX(0.0, H - MIN(7.0, H * 0.28)), W, MIN(7.0, H * 0.28))
                         red:0.0 green:0.0 blue:0.0
                    fromAlpha:0.0 toAlpha:0.36
                   topToBottom:YES];

    // 左右两头压暗，避免板子两端像贴片
    CGContextSetFillColorWithColor(c, [UIColor colorWithWhite:0.0 alpha:0.10].CGColor);
    CGContextFillRect(c, CGRectMake(0.0, 0.0, 8.0, H));
    CGContextFillRect(c, CGRectMake(W - 8.0, 0.0, 8.0, H));

    CGContextRestoreGState(c);
    CGColorSpaceRelease(space);

    // 板上下各一条细线，交代它是「一块搁板」
    CGContextSetStrokeColorWithColor(c, [UIColor colorWithWhite:1.0 alpha:0.20].CGColor);
    CGContextSetLineWidth(c, 0.5);
    CGContextMoveToPoint(c, 1.0, 0.5);
    CGContextAddLineToPoint(c, W - 1.0, 0.5);
    CGContextStrokePath(c);
    CGContextSetStrokeColorWithColor(c, [UIColor colorWithWhite:0.0 alpha:0.30].CGColor);
    CGContextMoveToPoint(c, 1.0, H - 0.5);
    CGContextAddLineToPoint(c, W - 1.0, H - 0.5);
    CGContextStrokePath(c);
}

- (void)drawRidgeInContext:(CGContextRef)c
                       rect:(CGRect)rect
                        red:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b
                  fromAlpha:(CGFloat)a0 toAlpha:(CGFloat)a1
                topToBottom:(BOOL)topToBottom {
    if (CGRectGetHeight(rect) <= 0.0) return;

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGFloat comps0[4] = { r, g, b, a0 };
    CGFloat comps1[4] = { r, g, b, a1 };
    CGColorRef c0 = CGColorCreate(space, comps0);
    CGColorRef c1 = CGColorCreate(space, comps1);
    NSArray *colors = @[(__bridge id)c0, (__bridge id)c1];
    CGGradientRef grad = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
    if (grad) {
        CGContextSaveGState(c);
        CGContextClipToRect(c, rect);
        CGContextDrawLinearGradient(c, grad,
                                    CGPointMake(CGRectGetMinX(rect), CGRectGetMinY(rect)),
                                    CGPointMake(CGRectGetMinX(rect), CGRectGetMaxY(rect)), 0);
        CGContextRestoreGState(c);
        CGGradientRelease(grad);
    }
    CGColorRelease(c0);
    CGColorRelease(c1);
    CGColorSpaceRelease(space);
}

@end

#pragma mark - 收藏页
@interface NESFavoritesPageView : UIView
@property (nonatomic, copy) void (^onOpenIdentifier)(NSString *identifier);
@property (nonatomic, copy) void (^onLongPressIdentifier)(NSString *identifier);
- (void)reloadWithFavorites:(NSArray<NSDictionary *> *)favorites
                     visits:(NSArray<NSDictionary *> *)visits
                      night:(CGFloat)night;
- (void)reloadWithFavorites:(NSArray<NSDictionary *> *)favorites
                     visits:(NSArray<NSDictionary *> *)visits
                      night:(CGFloat)night
                   animated:(BOOL)animated;
- (void)applyThemeNight:(CGFloat)night;

/// 取消收藏动效：卡带原地跳起，随后慢慢淡出消失，动画结束后回调
- (void)playUnfavoriteAnimationForIdentifier:(NSString *)identifier completion:(void (^)(void))completion;

/// 批量取消：勾选确认后把一批 identifier 交给控制器一次落地
@property (nonatomic, copy) void (^onBulkUnfavorite)(NSArray<NSString *> *identifiers);
/// 批量清除经常访问：控制器先弹玻璃确认，确认后按勾选集合动存储
/// 回调带勾选快照与当前经常访问总数，清除范围与文案都由控制器按快照决定
@property (nonatomic, copy) void (^onClearVisitsRequest)(NSArray<NSString *> *identifiers, NSInteger totalCount);

/// 切页离开时复位：退出勾选、恢复双区，回来不能还是上次那副样子
- (void)resetTransientState;
@end

@interface NESFavoritesPageView ()
- (void)playBulkHintShake;
@end

@implementation NESFavoritesPageView {
    UIScrollView *_scroll;
    UILabel *_favTitle;
    NESWoodBoardView *_wood;
    UILabel *_visitTitle;
    NSMutableArray<NESFavCardCell *> *_favCells;
    NSMutableArray<NESFavCardCell *> *_visitCells;
    NSArray<NSDictionary *> *_favItems;
    NSArray<NSDictionary *> *_visitItems;
    CGFloat _night;

    NESGlassActionButton *_bulkButton;       // 收藏区：批量取消
    NESGlassActionButton *_favExpandButton;  // 收藏区：上下箭头
    NESGlassActionButton *_clearButton;      // 经常访问区：批量清除
    NESGlassActionButton *_visitExpandButton;// 经常访问区：上下箭头
    NESFavBulkBar *_bulkBar;                 // 底部玻璃操作条（Build 30 起停用，不再上屏）
    NESGlassActionButton *_bulkConfirmButton;// 收藏区：「确认取消」（勾选态才出现，位于批量按钮左侧）
    NESGlassActionButton *_bulkSelectAllButton;  // 收藏区：「全选 / 取消全选」（位于确认取消左侧）
    NESGlassActionButton *_clearConfirmButton;   // 经常访问区：「确认清除」（清除确认态才出现）
    NESGlassActionButton *_visitSelectAllButton; // 经常访问区：「全选 / 取消全选」
    NSMutableSet<NSString *> *_selectedIdents;
    NSInteger _focusSection;                 // 0=双区 1=收藏独占 2=经常访问独占
    BOOL _bulkMode;
    BOOL _clearMode;                         // 经常访问区清除确认态（与 _bulkMode 互斥）
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.clipsToBounds = YES;

    _night = 0.0;
    _favCells = [NSMutableArray array];
    _visitCells = [NSMutableArray array];
    _favItems = @[];
    _visitItems = @[];

    _scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scroll.backgroundColor = [UIColor clearColor];
    _scroll.showsVerticalScrollIndicator = YES;
    _scroll.alwaysBounceVertical = YES;
    [self addSubview:_scroll];
    // 标题行的玻璃按钮点下去要立刻响应，别被 scroll 的点击延迟吃掉
    _scroll.delaysContentTouches = NO;

    _favTitle = [self makeSectionLabel];

    _wood = [[NESWoodBoardView alloc] initWithFrame:CGRectZero];
    [_scroll addSubview:_wood];

    _visitTitle = [self makeSectionLabel];
    _visitTitle.text = @"经常访问";

    _favTitle.text = @"我的收藏";

    // 批次九（P4）：两个区标题行右侧各挂一组「文字按钮 + 上下箭头」
    _selectedIdents = [NSMutableSet set];
    _focusSection = 0;
    _bulkMode = NO;
    _clearMode = NO;

    _bulkButton = [self makeGlassButtonWithStyle:NESGlassActionStyleText title:@"批量取消"];
    [_bulkButton addTarget:self action:@selector(handleBulkButtonTap) forControlEvents:UIControlEventTouchUpInside];

    _favExpandButton = [self makeGlassButtonWithStyle:NESGlassActionStyleArrows title:nil];
    [_favExpandButton addTarget:self action:@selector(handleFavExpandTap) forControlEvents:UIControlEventTouchUpInside];

    _clearButton = [self makeGlassButtonWithStyle:NESGlassActionStyleText title:@"批量清除"];
    [_clearButton addTarget:self action:@selector(handleClearButtonTap) forControlEvents:UIControlEventTouchUpInside];

    _visitExpandButton = [self makeGlassButtonWithStyle:NESGlassActionStyleArrows title:nil];
    [_visitExpandButton addTarget:self action:@selector(handleVisitExpandTap) forControlEvents:UIControlEventTouchUpInside];

    // Build 30：「批量取消」不再是「弹底部横梁」，全程只在标题行这一排里完成
    // 点「批量取消」→ 自身文字变「退出选择」，左侧多出一个「确认取消」，横梁彻底不上屏
    _bulkConfirmButton = [self makeGlassButtonWithStyle:NESGlassActionStyleText title:@"确认取消"];
    [_bulkConfirmButton addTarget:self action:@selector(handleBulkConfirmTap) forControlEvents:UIControlEventTouchUpInside];
    _bulkConfirmButton.hidden = YES;
    _bulkConfirmButton.userInteractionEnabled = NO;
    _bulkConfirmButton.alpha = 1.0;

    // Build 31：「确认取消」左侧再加「全选」，下方「批量清除」也做成同一套「确认清除 + 全选」
    _bulkSelectAllButton = [self makeGlassButtonWithStyle:NESGlassActionStyleText title:@"全选"];
    [_bulkSelectAllButton addTarget:self action:@selector(handleBulkSelectAllTap) forControlEvents:UIControlEventTouchUpInside];
    _bulkSelectAllButton.hidden = YES;
    _bulkSelectAllButton.userInteractionEnabled = NO;
    _bulkSelectAllButton.alpha = 1.0;

    _clearConfirmButton = [self makeGlassButtonWithStyle:NESGlassActionStyleText title:@"确认清除"];
    [_clearConfirmButton addTarget:self action:@selector(handleClearConfirmTap) forControlEvents:UIControlEventTouchUpInside];
    _clearConfirmButton.hidden = YES;
    _clearConfirmButton.userInteractionEnabled = NO;
    _clearConfirmButton.alpha = 1.0;

    _visitSelectAllButton = [self makeGlassButtonWithStyle:NESGlassActionStyleText title:@"全选"];
    [_visitSelectAllButton addTarget:self action:@selector(handleVisitSelectAllTap) forControlEvents:UIControlEventTouchUpInside];
    _visitSelectAllButton.hidden = YES;
    _visitSelectAllButton.userInteractionEnabled = NO;
    _visitSelectAllButton.alpha = 1.0;

    [self refreshButtonStates];

    return self;
}

- (NESGlassActionButton *)makeGlassButtonWithStyle:(NESGlassActionStyle)style title:(NSString *)title {
    NESGlassActionButton *button = [[NESGlassActionButton alloc] initWithFrame:CGRectZero];
    button.style = style;
    button.title = title;
    [button applyNight:_night];
    [_scroll addSubview:button];
    return button;
}

/// 文字按钮宽度跟着文案走，避免「批量取消」被挤成省略号
- (CGFloat)glassButtonWidthForTitle:(NSString *)title {
    if (title.length == 0) return 64.0;
    UIFont *font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    CGSize size = [title sizeWithAttributes:@{ NSFontAttributeName : font }];
    return ceil(size.width) + 22.0;
}

/// 按钮的置灰 / 可点 / 显隐，一处收口，避免各分支各写一套
- (void)refreshButtonStates {
    BOOL favEmpty = (_favItems.count == 0);
    BOOL visitEmpty = (_visitItems.count == 0);

    // 勾选态下「退出选择」必须永远可点，否则点进去再也出不来
    _bulkButton.dimmed = (favEmpty && !_bulkMode);
    _bulkButton.userInteractionEnabled = (_bulkMode || !favEmpty);
    _bulkConfirmButton.userInteractionEnabled = _bulkMode;
    _bulkSelectAllButton.userInteractionEnabled = (_bulkMode && !favEmpty);

    // 经常访问区同一套：点「批量清除」先变「退出清除」，右侧出「确认清除 + 全选」
    _clearButton.title = (_clearMode ? @"退出清除" : @"批量清除");
    _clearButton.dimmed = ((visitEmpty && !_clearMode) || _bulkMode);
    _clearButton.userInteractionEnabled = (_clearMode || (!visitEmpty && !_bulkMode));
    _clearConfirmButton.userInteractionEnabled = (_clearMode && !visitEmpty);
    _visitSelectAllButton.userInteractionEnabled = (_clearMode && !visitEmpty);

    // 勾选态下箭头让位；独占态下另一区的箭头跟着整行一起藏
    _favExpandButton.hidden = (_bulkMode || _clearMode || _focusSection == 2);
    _visitExpandButton.hidden = (_bulkMode || _clearMode || _focusSection == 1);

    _favExpandButton.arrowsCollapsed = (_focusSection == 1);
    _visitExpandButton.arrowsCollapsed = (_focusSection == 2);
}

- (UILabel *)makeSectionLabel {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    label.textColor = MenuThemeInk(_night);
    [_scroll addSubview:label];
    return label;
}

#pragma mark 数据

/// 是否有卡带正处在取消收藏动效中
- (BOOL)hasUnfavoriteInFlight {
    for (NESFavCardCell *cell in _favCells) {
        if (cell.tag == kNESFavCellUnfavTag) return YES;
    }
    for (NESFavCardCell *cell in _visitCells) {
        if (cell.tag == kNESFavCellUnfavTag) return YES;
    }
    return NO;
}

- (void)reloadWithFavorites:(NSArray<NSDictionary *> *)favorites
                     visits:(NSArray<NSDictionary *> *)visits
                      night:(CGFloat)night {
    [self reloadWithFavorites:favorites visits:visits night:night animated:NO];
}

- (void)reloadWithFavorites:(NSArray<NSDictionary *> *)favorites
                     visits:(NSArray<NSDictionary *> *)visits
                      night:(CGFloat)night
                   animated:(BOOL)animated {
    // 取消收藏动效正在播：先让卡带跳完、淡完，再落地刷新，避免瞬间被删掉
    if ([self hasUnfavoriteInFlight]) {
        static NSInteger kNESDeferDepth = 0;
        if (kNESDeferDepth < 2) {
            kNESDeferDepth++;
            __weak typeof(self) weakPage = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.98 * (double)NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                kNESDeferDepth--;
                [weakPage reloadWithFavorites:favorites visits:visits night:night animated:NO];
            });
            return;
        }
    }
    _night = MAX(0.0, MIN(1.0, night));
    _favItems = [favorites isKindOfClass:[NSArray class]] ? favorites : @[];
    _visitItems = [visits isKindOfClass:[NSArray class]] ? visits : @[];

    for (NESFavCardCell *cell in _favCells) [cell removeFromSuperview];
    for (NESFavCardCell *cell in _visitCells) [cell removeFromSuperview];
    [_favCells removeAllObjects];
    [_visitCells removeAllObjects];

    [self buildCellsFromItems:_favItems into:_favCells];
    [self buildCellsFromItems:_visitItems into:_visitCells];

    [self applyThemeNight:_night];

    // 数据变了：勾选集合里已被取消的卡要踢掉，全空就自动退出勾选态
    if (_bulkMode) {
        NSMutableSet<NSString *> *alive = [NSMutableSet set];
        for (NESFavCardCell *cell in _favCells) {
            if (cell.identifier.length > 0) [alive addObject:cell.identifier];
        }
        [_selectedIdents intersectSet:alive];
        [self updateBulkBarState];
        if (_favItems.count == 0) [self exitBulkModeAnimated:NO];
    }
    // 经常访问区已清空：清除确认态没有意义，直接收回去
    if (_clearMode && _visitItems.count == 0) [self exitClearModeAnimated:NO];

    [self refreshButtonStates];
    [self setNeedsLayout];
    [self layoutIfNeeded];

    if (animated) [self playAppearAnimation];
}

- (void)buildCellsFromItems:(NSArray<NSDictionary *> *)items
                       into:(NSMutableArray<NESFavCardCell *> *)bucket {
    for (NSDictionary *item in items) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;

        id ident = item[@"id"];
        if (![ident isKindOfClass:[NSString class]] || ((NSString *)ident).length == 0) continue;

        NESFavCardCell *cell = [[NESFavCardCell alloc] initWithFrame:CGRectMake(0.0, 0.0, kFavCardW, kFavCardH)];
        cell.identifier = (NSString *)ident;

        id cover = item[@"cover"];
        NSUInteger coverIndex = [cover isKindOfClass:[NSNumber class]] ? [cover unsignedIntegerValue] : 0;
        [cell applyCoverColor:MenuCoverColor(coverIndex)];

        id title = item[@"title"];
        [cell applyTitle:([title isKindOfClass:[NSString class]] ? (NSString *)title : nil)];
        // 批次十五：两个分区共用同一套卡，星标必须按分区判断——
        // 收藏区里必然收藏过，恒显示；经常访问区只给真收藏过的款显示，没收藏就不许有星
        BOOL isFavBucket = (bucket == _favCells);
        cell.showsStar = isFavBucket || [[NESGameArchiveStore sharedStore] isFavorite:(NSString *)ident];
        [cell applyFrameImageForIdentifier:(NSString *)ident];
        [cell applyThemeNight:_night];

        // 刷新重建卡片时要接住当前勾选态，否则取消一款后其它勾选会凭空消失
        if (_bulkMode && bucket == _favCells) {
            cell.selecting = YES;
            cell.checked = [_selectedIdents containsObject:(NSString *)ident];
        }

        // 清除确认态下重建经常访问卡：保持选择外观；勾选一律清空，删完不许残留半勾
        if (_clearMode && bucket == _visitCells) {
            cell.selecting = YES;
            cell.checked = NO;
        }

        [cell addTarget:self action:@selector(handleCellTap:) forControlEvents:UIControlEventTouchUpInside];

        [_scroll addSubview:cell];
        [bucket addObject:cell];
    }
}

#pragma mark 交互

- (void)handleCellTap:(NESFavCardCell *)cell {
    if (![cell isKindOfClass:[NESFavCardCell class]]) return;

    // 勾选态：点卡片＝切换勾选，不再打开游戏
    if (_bulkMode) {
        if ([_favCells containsObject:cell]) [self toggleSelectionForCell:cell];
        return;
    }

    // 清除确认态：经常访问区的卡也能单独勾 / 取消勾
    if (_clearMode) {
        if ([_visitCells containsObject:cell]) {
            cell.checked = !cell.checked;
            NESHapticImpact(UIImpactFeedbackStyleLight);
        }
        return;
    }

    if (cell.identifier.length > 0 && self.onOpenIdentifier) {
        self.onOpenIdentifier(cell.identifier);
    }
}

- (void)handleCellLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (_bulkMode || _clearMode) return;   // 勾选态屏蔽长按弹层，两种手势不打架
    if (![gesture.view isKindOfClass:[NESFavCardCell class]]) return;

    NESFavCardCell *cell = (NESFavCardCell *)gesture.view;
    if (cell.identifier.length == 0) return;

    NESHapticImpact(UIImpactFeedbackStyleMedium);

    if (self.onLongPressIdentifier) self.onLongPressIdentifier(cell.identifier);
}

#pragma mark 批量取消

- (void)toggleSelectionForCell:(NESFavCardCell *)cell {
    NSString *ident = cell.identifier;
    if (ident.length == 0) return;

    if ([_selectedIdents containsObject:ident]) {
        [_selectedIdents removeObject:ident];
        cell.checked = NO;
    } else {
        [_selectedIdents addObject:ident];
        cell.checked = YES;
        NESHapticImpact(UIImpactFeedbackStyleLight);
    }

    [self updateBulkBarState];
}

- (void)updateBulkBarState {
    // 横梁已下线，这里只负责「确认取消 / 全选」的视觉状态：没勾选时压淡，但仍可点（点了给提示）
    BOOL hasSelection = (_selectedIdents.count > 0);
    _bulkConfirmButton.dimmed = !hasSelection;

    // 已全部勾选时，「全选」自动变成「取消全选」
    NSUInteger favCount = _favCells.count;
    BOOL allSelected = (favCount > 0 && _selectedIdents.count >= favCount);
    _bulkSelectAllButton.title = (allSelected ? @"取消全选" : @"全选");
    _bulkSelectAllButton.dimmed = (favCount == 0);
}

- (void)handleBulkButtonTap {
    if (_bulkMode) { [self exitBulkModeAnimated:YES]; return; }
    if (_favItems.count == 0) return;
    if (_clearMode) [self exitClearModeAnimated:NO];
    [self enterBulkMode];
}

/// 收藏区「全选 / 取消全选」：一次把整排勾上，再点一次全撤
- (void)handleBulkSelectAllTap {
    if (!_bulkMode) return;

    NSMutableArray<NSString *> *idents = [NSMutableArray array];
    for (NESFavCardCell *cell in _favCells) {
        if (cell.identifier.length > 0) [idents addObject:cell.identifier];
    }
    if (idents.count == 0) return;

    BOOL allSelected = (_selectedIdents.count >= idents.count);
    [_selectedIdents removeAllObjects];
    if (!allSelected) [_selectedIdents addObjectsFromArray:idents];

    for (NESFavCardCell *cell in _favCells) {
        cell.checked = (!allSelected && cell.identifier.length > 0);
    }

    NESHapticImpact(UIImpactFeedbackStyleLight);

    [self updateBulkBarState];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (void)enterBulkMode {
    if (_bulkMode) return;

    // 勾选只在双区形态下发起，独占态先收回去，避免两套形态叠在一起
    if (_focusSection != 0) [self setFocusSection:0 animated:NO];

    _bulkMode = YES;
    [_selectedIdents removeAllObjects];

    for (NESFavCardCell *cell in _favCells) {
        cell.checked = NO;
        cell.selecting = YES;
    }
    for (NESFavCardCell *cell in _visitCells) {
        cell.checked = NO;
        cell.selecting = NO;
    }

    _bulkButton.title = @"退出选择";
    [self updateBulkBarState];
    _bulkConfirmButton.hidden = NO;
    _bulkConfirmButton.userInteractionEnabled = YES;
    _bulkSelectAllButton.hidden = NO;
    _bulkSelectAllButton.userInteractionEnabled = YES;
    [self refreshButtonStates];
    [self setNeedsLayout];
    [self layoutIfNeeded];

    // 只让「确认取消 + 全选」在原地淡入放大，不出现任何底部横梁
    _bulkConfirmButton.alpha = 0.0;
    _bulkConfirmButton.transform = CGAffineTransformMakeScale(0.9, 0.9);
    _bulkSelectAllButton.alpha = 0.0;
    _bulkSelectAllButton.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self->_bulkConfirmButton.alpha = 1.0;
        self->_bulkConfirmButton.transform = CGAffineTransformIdentity;
        self->_bulkSelectAllButton.alpha = 1.0;
        self->_bulkSelectAllButton.transform = CGAffineTransformIdentity;
        self->_visitTitle.alpha = 0.32;
        self->_wood.alpha = 0.55;
    } completion:nil];


    _scroll.scrollEnabled = YES;
}

- (void)exitBulkModeAnimated:(BOOL)animated {
    if (!_bulkMode) return;

    _bulkMode = NO;
    [_selectedIdents removeAllObjects];

    for (NESFavCardCell *cell in _favCells) {
        cell.checked = NO;
        cell.selecting = NO;
    }
    for (NESFavCardCell *cell in _visitCells) {
        cell.checked = NO;
        cell.selecting = NO;
    }

    _bulkButton.title = @"批量取消";
    [self updateBulkBarState];
    [self refreshButtonStates];

    void (^fadeOut)(void) = ^{
        self->_bulkConfirmButton.alpha = 0.0;
        self->_bulkSelectAllButton.alpha = 0.0;
        self->_visitTitle.alpha = 1.0;
        self->_wood.alpha = 1.0;
    };
    void (^finish)(BOOL) = ^(BOOL done) {
        self->_bulkConfirmButton.hidden = YES;
        self->_bulkConfirmButton.alpha = 1.0;
        self->_bulkConfirmButton.transform = CGAffineTransformIdentity;
        self->_bulkSelectAllButton.hidden = YES;
        self->_bulkSelectAllButton.alpha = 1.0;
        self->_bulkSelectAllButton.transform = CGAffineTransformIdentity;
        self->_bulkSelectAllButton.title = @"全选";
        [self setNeedsLayout];
        [self layoutIfNeeded];
    };

    if (!animated) { fadeOut(); finish(YES); return; }

    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction)
                     animations:fadeOut
                     completion:finish];
}

- (void)handleBulkExitTap {
    [self exitBulkModeAnimated:YES];
}

- (void)handleBulkConfirmTap {
    if (_selectedIdents.count == 0) { [self playBulkHintShake]; return; }

    NSArray<NSString *> *idents = [_selectedIdents.allObjects copy];
    [self exitBulkModeAnimated:YES];

    if (self.onBulkUnfavorite) self.onBulkUnfavorite(idents);
}

- (void)playBulkHintShake {
    // 一款没选就点「确认取消」时抖一下，别让用户以为是按钮坏了
    NESHapticImpact(UIImpactFeedbackStyleMedium);
    for (UIView *v in @[ _bulkConfirmButton, _bulkButton ]) {
        CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
        shake.values = @[ @(-6.0), @(5.0), @(-4.0), @(3.0), @(0.0) ];
        shake.keyTimes = @[ @0.0, @0.25, @0.5, @0.75, @1.0 ];
        shake.duration = 0.26;
        [v.layer addAnimation:shake forKey:@"nesBulkHintShake"];
    }
}

#pragma mark 批量清除

- (void)handleClearButtonTap {
    if (_bulkMode) return;
    if (_clearMode) { [self exitClearModeAnimated:YES]; return; }
    if (_visitItems.count == 0) return;
    [self enterClearMode];
}

#pragma mark 清除确认态（与收藏的勾选态同一套排法：退出 + 确认 + 全选）

- (void)enterClearMode {
    if (_clearMode) return;
    if (_focusSection != 0) [self setFocusSection:0 animated:NO];

    _clearMode = YES;
    for (NESFavCardCell *cell in _favCells) {
        cell.checked = NO;
        cell.selecting = NO;
    }
    for (NESFavCardCell *cell in _visitCells) {
        cell.checked = NO;
        cell.selecting = YES;
    }

    _visitSelectAllButton.title = @"全选";
    _clearConfirmButton.hidden = NO;
    _visitSelectAllButton.hidden = NO;
    [self refreshButtonStates];
    [self setNeedsLayout];
    [self layoutIfNeeded];

    _clearConfirmButton.alpha = 0.0;
    _clearConfirmButton.transform = CGAffineTransformMakeScale(0.9, 0.9);
    _visitSelectAllButton.alpha = 0.0;
    _visitSelectAllButton.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self->_clearConfirmButton.alpha = 1.0;
        self->_clearConfirmButton.transform = CGAffineTransformIdentity;
        self->_visitSelectAllButton.alpha = 1.0;
        self->_visitSelectAllButton.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)exitClearModeAnimated:(BOOL)animated {
    if (!_clearMode) return;
    _clearMode = NO;
    for (NESFavCardCell *cell in _visitCells) {
        cell.checked = NO;
        cell.selecting = NO;
    }
    [self refreshButtonStates];

    void (^fadeOut)(void) = ^{
        self->_clearConfirmButton.alpha = 0.0;
        self->_visitSelectAllButton.alpha = 0.0;
    };
    void (^finish)(BOOL) = ^(BOOL done) {
        self->_clearConfirmButton.hidden = YES;
        self->_visitSelectAllButton.hidden = YES;
        self->_clearConfirmButton.alpha = 1.0;
        self->_visitSelectAllButton.alpha = 1.0;
        self->_clearConfirmButton.transform = CGAffineTransformIdentity;
        self->_visitSelectAllButton.transform = CGAffineTransformIdentity;
        self->_visitSelectAllButton.title = @"全选";
        [self setNeedsLayout];
        [self layoutIfNeeded];
    };

    if (!animated) { fadeOut(); finish(YES); return; }

    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction)
                     animations:fadeOut
                     completion:finish];
}

- (void)handleClearConfirmTap {
    if (!_clearMode) return;
    if (_visitItems.count == 0) { [self exitClearModeAnimated:YES]; return; }

    // 只认此刻的勾选快照：拿记录的 id 当删除键，网格索引在搜索/重排后对不上数据
    NSMutableArray<NSString *> *selected = [NSMutableArray array];
    for (NESFavCardCell *cell in _visitCells) {
        if (!cell.checked) continue;
        if (cell.identifier.length == 0) continue;
        [selected addObject:cell.identifier];
    }
    if (selected.count == 0) { [self playBulkHintShake]; return; }   // 一条没勾：抖动提示，不弹窗

    if (self.onClearVisitsRequest) {
        self.onClearVisitsRequest([selected copy], (NSInteger)_visitItems.count);
    }
}

/// 经常访问区「全选 / 取消全选」
- (void)handleVisitSelectAllTap {
    if (!_clearMode) return;

    NSMutableArray<NESFavCardCell *> *cells = [NSMutableArray array];
    for (NESFavCardCell *cell in _visitCells) {
        if (cell.identifier.length > 0) [cells addObject:cell];
    }
    if (cells.count == 0) return;

    NSInteger checkedCount = 0;
    for (NESFavCardCell *cell in cells) {
        if (cell.checked) checkedCount++;
    }
    BOOL allChecked = (checkedCount >= (NSInteger)cells.count);
    for (NESFavCardCell *cell in cells) {
        cell.checked = !allChecked;
    }

    _visitSelectAllButton.title = (allChecked ? @"全选" : @"取消全选");
    NESHapticImpact(UIImpactFeedbackStyleLight);
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

#pragma mark 区独占（上下箭头）

- (void)handleFavExpandTap {
    [self setFocusSection:(_focusSection == 1 ? 0 : 1) animated:YES];
}

- (void)handleVisitExpandTap {
    [self setFocusSection:(_focusSection == 2 ? 0 : 2) animated:YES];
}

- (void)setFocusSection:(NSInteger)section animated:(BOOL)animated {
    if (_focusSection == section) return;
    _focusSection = section;

    BOOL showFav = (section != 2);
    BOOL showVisit = (section != 1);

    _favTitle.hidden = !showFav;
    _bulkButton.hidden = !showFav;
    _bulkConfirmButton.hidden = (!showFav || !_bulkMode);
    _bulkSelectAllButton.hidden = (!showFav || !_bulkMode);

    _visitTitle.hidden = !showVisit;
    _clearButton.hidden = !showVisit;
    _clearConfirmButton.hidden = (!showVisit || !_clearMode);
    _visitSelectAllButton.hidden = (!showVisit || !_clearMode);
    for (NESFavCardCell *cell in _visitCells) cell.hidden = !showVisit;

    // 木隔板是两区之间的分界，独占整页时它没意义
    _wood.hidden = (section != 0);

    [self refreshButtonStates];

    if (!animated) {
        [self setNeedsLayout];
        [self layoutIfNeeded];
        return;
    }

    [UIView animateWithDuration:0.26
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        [self setNeedsLayout];
        [self layoutIfNeeded];
    } completion:nil];
}

- (void)resetTransientState {
    [self exitBulkModeAnimated:NO];
    [self exitClearModeAnimated:NO];
    if (_focusSection != 0) [self setFocusSection:0 animated:NO];
    [self refreshButtonStates];
}

#pragma mark 主题

- (void)applyThemeNight:(CGFloat)night {
    _night = MAX(0.0, MIN(1.0, night));

    _favTitle.textColor = MenuThemeInk(_night);
    _visitTitle.textColor = MenuThemeInk(_night);

    _wood.night = _night;

    for (NESFavCardCell *cell in _favCells) [cell applyThemeNight:_night];
    for (NESFavCardCell *cell in _visitCells) [cell applyThemeNight:_night];

    // 玻璃件的实时模糊层会随主题重建，这里统一推一次
    [_bulkButton applyNight:_night];
    [_favExpandButton applyNight:_night];
    [_clearButton applyNight:_night];
    [_visitExpandButton applyNight:_night];
    [_bulkConfirmButton applyNight:_night];
}

#pragma mark 布局

- (NSInteger)columnCountForWidth:(CGFloat)width {
    if (width >= 520.0) return 6; // Build97 横屏一排6
    return 3;
}

/// 逐行铺卡，返回这些卡片占掉的最下沿
- (CGFloat)layoutCells:(NSArray<NESFavCardCell *> *)cells
                startY:(CGFloat)startY
                 cardW:(CGFloat)cardW
                 cardH:(CGFloat)cardH
                columns:(NSInteger)cols {
    CGFloat gap = kFavSectionGap * 0.0 + 12.0;
    CGFloat y = startY;
    for (NSUInteger i = 0; i < cells.count; i++) {
        NSInteger col = (NSInteger)(i % (NSUInteger)cols);
        NSInteger row = (NSInteger)(i / (NSUInteger)cols);
        CGFloat x = kFavSideInset + (CGFloat)col * (cardW + gap);
        CGFloat cy = startY + (CGFloat)row * (cardH + 8.0);
        cells[i].frame = CGRectMake(x, cy, cardW, cardH);
        y = cy + cardH;
    }
    return y;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = self.bounds.size.width;
    if (W <= 0.0) return;

    _scroll.frame = self.bounds;

    CGFloat pad = kFavSideInset;
    CGFloat contentW = MAX(0.0, W - pad * 2.0);
    NSInteger cols = [self columnCountForWidth:W];
    CGFloat gap = 12.0;
    CGFloat cardW = floor((contentW - gap * (CGFloat)(cols - 1)) / (CGFloat)cols);
    CGFloat cardH = round(cardW * kFavCardAspect);

    CGFloat H = self.bounds.size.height;
    CGFloat y = kFavTopGap;

    // 标题行高按玻璃按钮算，保证按钮不被裁边
    const CGFloat rowH = 26.0;
    const CGFloat btnH = 26.0;
    const CGFloat arrowW = 30.0;
    const CGFloat btnGap = 6.0;
    const CGFloat titleGap = 10.0;

    BOOL showFav = (_focusSection != 2);
    BOOL showVisit = (_focusSection != 1);
    { CGFloat chrome = kFavTopGap + (showFav?32.0:0.0) + (showVisit?32.0:0.0) + ((showFav&&showVisit)?(kFavWoodH+kFavSectionGap+10.0):4.0) + kFavBottomGap;
      CGFloat maxCardH = floor((H - chrome)/2.0); if (maxCardH > 56.0) cardH = MIN(cardH, maxCardH); } // Build97 一页两排

    // ---------- 收藏区标题行：左标题，右侧「批量取消 + 上下双向箭头」整组右对齐 ----------
    if (showFav) {
        CGFloat arrowX = W - pad - arrowW;
        CGFloat rowMidY = y + (rowH - btnH) * 0.5;

        _favExpandButton.frame = CGRectMake(arrowX, rowMidY, arrowW, btnH);

        CGFloat bulkW = [self glassButtonWidthForTitle:_bulkButton.title];
        _bulkButton.frame = CGRectMake(arrowX - btnGap - bulkW, rowMidY, bulkW, btnH);
        // 「确认取消」「全选」与「退出选择」同排，依次贴在它左侧，只有勾选态才占位
        CGFloat groupMinX = CGRectGetMinX(_bulkButton.frame);
        if (_bulkMode && !_bulkConfirmButton.hidden) {
            CGFloat confirmW = [self glassButtonWidthForTitle:_bulkConfirmButton.title];
            _bulkConfirmButton.frame = CGRectMake(groupMinX - btnGap - confirmW, rowMidY, confirmW, btnH);
            groupMinX = CGRectGetMinX(_bulkConfirmButton.frame);

            CGFloat allW = [self glassButtonWidthForTitle:_bulkSelectAllButton.title];
            _bulkSelectAllButton.frame = CGRectMake(groupMinX - btnGap - allW, rowMidY, allW, btnH);
            groupMinX = CGRectGetMinX(_bulkSelectAllButton.frame);
        } else {
            _bulkConfirmButton.frame = CGRectZero;
            _bulkSelectAllButton.frame = CGRectZero;
        }

        CGFloat titleW = MAX(48.0, groupMinX - titleGap - pad);
        _favTitle.frame = CGRectMake(pad, y + (rowH - kFavSectionTitleH) * 0.5, titleW, kFavSectionTitleH);

        y += rowH + 6.0;

        if (_favItems.count > 0) {
            y = [self layoutCells:_favCells startY:y cardW:cardW cardH:cardH columns:cols];
            y += 6.0;
        }
    } else {
        _favTitle.frame = CGRectZero;
        _bulkButton.frame = CGRectZero;
        _bulkConfirmButton.frame = CGRectZero;
        _bulkSelectAllButton.frame = CGRectZero;
        _favExpandButton.frame = CGRectZero;
    }

    // 木隔板：两区共存时才画（独占整页时它是多余的分界线）
    if (showFav && showVisit) {
        _wood.frame = CGRectMake(0.0, y + kFavSectionGap * 0.4, W, kFavWoodH);
        y = CGRectGetMaxY(_wood.frame) + kFavSectionGap;
    } else {
        _wood.frame = CGRectZero;
        y += 4.0;
    }

    // ---------- 经常访问区标题行：同一套排法 ----------
    if (showVisit) {
        CGFloat arrowX = W - pad - arrowW;
        CGFloat rowMidY = y + (rowH - btnH) * 0.5;

        _visitExpandButton.frame = CGRectMake(arrowX, rowMidY, arrowW, btnH);

        CGFloat clearW = [self glassButtonWidthForTitle:_clearButton.title];
        _clearButton.frame = CGRectMake(arrowX - btnGap - clearW, rowMidY, clearW, btnH);

        // 清除确认态下，「确认清除」「全选」依次贴在「退出清除」左侧
        CGFloat visitGroupMinX = CGRectGetMinX(_clearButton.frame);
        if (_clearMode && !_clearConfirmButton.hidden) {
            CGFloat clearConfirmW = [self glassButtonWidthForTitle:_clearConfirmButton.title];
            _clearConfirmButton.frame = CGRectMake(visitGroupMinX - btnGap - clearConfirmW, rowMidY, clearConfirmW, btnH);
            visitGroupMinX = CGRectGetMinX(_clearConfirmButton.frame);

            CGFloat visitAllW = [self glassButtonWidthForTitle:_visitSelectAllButton.title];
            _visitSelectAllButton.frame = CGRectMake(visitGroupMinX - btnGap - visitAllW, rowMidY, visitAllW, btnH);
            visitGroupMinX = CGRectGetMinX(_visitSelectAllButton.frame);
        } else {
            _clearConfirmButton.frame = CGRectZero;
            _visitSelectAllButton.frame = CGRectZero;
        }

        CGFloat titleW = MAX(48.0, visitGroupMinX - titleGap - pad);
        _visitTitle.frame = CGRectMake(pad, y + (rowH - kFavSectionTitleH) * 0.5, titleW, kFavSectionTitleH);

        y += rowH + 6.0;

        if (_visitItems.count > 0) {
            y = [self layoutCells:_visitCells startY:y cardW:cardW cardH:cardH columns:cols];
            y += 6.0;
        }
    } else {
        _visitTitle.frame = CGRectZero;
        _clearButton.frame = CGRectZero;
        _clearConfirmButton.frame = CGRectZero;
        _visitSelectAllButton.frame = CGRectZero;
        _visitExpandButton.frame = CGRectZero;
    }

    // Build 30：底部横梁已删除，内容不再给它让位，inset 恒为零
    _scroll.contentInset = UIEdgeInsetsZero;

    _scroll.contentSize = CGSizeMake(W, y + kFavBottomGap);
}

#pragma mark 出现动效（收藏页不是静态贴图，进来的卡片要自己长出来）

- (void)playAppearAnimation {
    NSMutableArray<UIView *> *all = [NSMutableArray array];
    [all addObjectsFromArray:_favCells];
    [all addObjectsFromArray:_visitCells];
    if (all.count == 0) return;

    NSUInteger limit = MIN(all.count, (NSUInteger)18);
    for (NSUInteger i = 0; i < limit; i++) {
        UIView *cell = all[i];
        cell.alpha = 0.0;
        cell.transform = CGAffineTransformMakeTranslation(0.0, 10.0);
    }

    [UIView animateWithDuration:0.34
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        for (NSUInteger i = 0; i < limit; i++) {
            all[i].alpha = 1.0;
            all[i].transform = CGAffineTransformIdentity;
        }
    } completion:nil];

    if (all.count > limit) {
        for (NSUInteger i = limit; i < all.count; i++) {
            all[i].alpha = 1.0;
            all[i].transform = CGAffineTransformIdentity;
        }
    }
}


#pragma mark 取消收藏动效（跳起来 → 慢慢消失）
/// 卡带原地弹跳起来，再缓缓上浮淡出，动画播完才回调刷新
- (void)playUnfavoriteAnimationForIdentifier:(NSString *)identifier
                                  completion:(void (^)(void))completion {
    if (identifier.length == 0) { if (completion) completion(); return; }

    NESFavCardCell *target = nil;
    for (NESFavCardCell *cell in _favCells) {
        if ([cell.identifier isEqualToString:identifier]) { target = cell; break; }
    }
    if (!target) {
        for (NESFavCardCell *cell in _visitCells) {
            if ([cell.identifier isEqualToString:identifier]) { target = cell; break; }
        }
    }
    if (!target) { if (completion) completion(); return; }

    target.userInteractionEnabled = NO;
    target.tag = kNESFavCellUnfavTag;
    target.layer.zPosition = 900.0;      // 跳起来时压在其它卡带上面，别被挡
    [target.layer removeAllAnimations];

    // 第一段：先胀一下再用力蹦起来（弹性十足，幅度够大才看得见）
    [UIView animateWithDuration:0.26
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        target.transform = CGAffineTransformConcat(CGAffineTransformMakeTranslation(0.0, -42.0),
                                                   CGAffineTransformMakeScale(1.06, 1.06));
        target.alpha = 0.98;
    } completion:^(BOOL finished) {
        // 第二段：一边继续上浮、一边慢慢变淡，直到彻底消失
        [UIView animateWithDuration:0.86
                              delay:0.02
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            target.transform = CGAffineTransformConcat(CGAffineTransformMakeTranslation(0.0, -78.0),
                                                       CGAffineTransformMakeScale(0.86, 0.86));
            target.alpha = 0.0;
        } completion:^(BOOL done) {
            target.layer.zPosition = 0.0;
            target.tag = 0;
            if (completion) completion();
        }];
    }];
}
@end

#pragma mark - MenuEmptyStateView（存档 / 收藏 / 设置 / 搜索无结果空态）

@interface MenuEmptyStateView : UIView
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UILabel *headlineLabel;
@property (nonatomic, strong) UILabel *detailLabel;
// 批次三：空态卡（存档/收藏/设置/搜索无结果）同样跟随日夜，保证四页观感一致
@property (nonatomic, assign) CGFloat themeNight;
- (instancetype)initWithHeadline:(NSString *)headline detail:(NSString *)detail;
- (void)applyThemeNight:(CGFloat)night;
@end

@implementation MenuEmptyStateView

- (instancetype)initWithHeadline:(NSString *)headline detail:(NSString *)detail {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];

    _cardView = [[UIView alloc] initWithFrame:CGRectZero];
    _cardView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    _cardView.layer.cornerRadius = 18.0;
    _cardView.layer.borderWidth = 1.0;
    _cardView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.85].CGColor;
    _cardView.layer.shadowColor = [UIColor blackColor].CGColor;
    _cardView.layer.shadowOpacity = 0.10;
    _cardView.layer.shadowRadius = 12.0;
    _cardView.layer.shadowOffset = CGSizeMake(0.0, 4.0);
    [self addSubview:_cardView];

    _headlineLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _headlineLabel.text = headline;
    _headlineLabel.textAlignment = NSTextAlignmentCenter;
    _headlineLabel.textColor = [UIColor colorWithRed:0.702 green:0.071 blue:0.090 alpha:1.0];  // #B31217
    _headlineLabel.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightBold];
    [_cardView addSubview:_headlineLabel];

    _detailLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _detailLabel.text = detail;
    _detailLabel.textAlignment = NSTextAlignmentCenter;
    _detailLabel.textColor = [UIColor colorWithRed:0.290 green:0.290 blue:0.290 alpha:0.90];
    _detailLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    _detailLabel.numberOfLines = 2;
    _detailLabel.lineBreakMode = NSLineBreakByWordWrapping;
    [_cardView addSubview:_detailLabel];

    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect b = self.bounds;
    CGFloat cardW = MIN(420.0, MAX(240.0, b.size.width - 80.0));
    CGFloat cardH = 148.0;
    _cardView.frame = CGRectMake(floor((b.size.width - cardW) * 0.5),
                                 floor((b.size.height - cardH) * 0.5),
                                 cardW, cardH);
    _cardView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_cardView.bounds
                                                            cornerRadius:_cardView.layer.cornerRadius].CGPath;

    _headlineLabel.frame = CGRectMake(0.0, 38.0, cardW, 26.0);
    _detailLabel.frame = CGRectMake(16.0, 72.0, cardW - 32.0, 44.0);
}

/// 批次三：夜间把白卡压成半透深卡，标题转暖金，避免整页只剩一块刺眼白玻璃
- (void)applyThemeNight:(CGFloat)night {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;
    _themeNight = night;

    _cardView.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.62],
                                               [UIColor colorWithWhite:0.09 alpha:0.46], night);
    _cardView.layer.borderColor =
        MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.85],
                      [UIColor colorWithWhite:1.0 alpha:0.20], night).CGColor;
    _cardView.layer.shadowOpacity = 0.10 + 0.18 * night;
    _headlineLabel.textColor =
        MenuLerpColor([UIColor colorWithRed:0.702 green:0.071 blue:0.090 alpha:1.0],
                      [UIColor colorWithRed:0.976 green:0.827 blue:0.545 alpha:1.0], night);
    _detailLabel.textColor =
        MenuLerpColor([UIColor colorWithRed:0.290 green:0.290 blue:0.290 alpha:0.90],
                      [UIColor colorWithWhite:0.902 alpha:0.88], night);
}

@end

#pragma mark - NESSettingsPillView（批次三十八：设置页的一枚胶囊）

// 批次三十八：设置页改为「单列 + 右对齐」胶囊列表。
// 页面里除这三枚胶囊外不再放任何文字（红字「设置」标题、「操作日志」「关于」两个灰色分组标全部删除）。
static const CGFloat kSettingsPillHeight = 46.0;
static const CGFloat kSettingsPillGap    = 12.0;
static const CGFloat kSettingsPillPadX   = 20.0;

@interface NESSettingsPillView : UIView
@property (nonatomic, copy) void (^onTap)(void);
- (instancetype)initWithTitle:(NSString *)title tappable:(BOOL)tappable;
- (CGFloat)preferredWidth;
- (void)applyThemeNight:(CGFloat)night;
@end

@implementation NESSettingsPillView {
    UILabel *_titleLabel;
    UILabel *_chevronLabel;
    BOOL _tappable;
}

- (instancetype)initWithTitle:(NSString *)title tappable:(BOOL)tappable {
    self = [super initWithFrame:CGRectMake(0.0, 0.0, 160.0, kSettingsPillHeight)];
    if (!self) return nil;

    _tappable = tappable;

    // 批次四十：造型与材质对齐分类页品类胶囊——半透白底 + 亮描边，去掉投影。
    // 原来是 0.94 的实白，压在洞洞板上就是一块不透明白片；改半透后能透出底纹，观感才统一。
    // 尺寸（高 46 / 字号 15 / 内距 20）按需求保持不变。
    self.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.60],
                                         [UIColor colorWithWhite:0.06 alpha:0.46], 0.0);
    self.layer.cornerRadius = kSettingsPillHeight * 0.5;
    self.layer.borderWidth = 1.0;
    self.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.82],
                                           [UIColor colorWithWhite:1.0 alpha:0.16], 0.0).CGColor;
    self.layer.shadowOpacity = 0.0;

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = title;
    _titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _titleLabel.textAlignment = NSTextAlignmentRight;
    _titleLabel.backgroundColor = [UIColor clearColor];
    [self addSubview:_titleLabel];

    if (_tappable) {
        _chevronLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _chevronLabel.text = @"\u203A";
        _chevronLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
        _chevronLabel.textAlignment = NSTextAlignmentCenter;
        _chevronLabel.backgroundColor = [UIColor clearColor];
        [self addSubview:_chevronLabel];
    }
    return self;
}

- (CGFloat)preferredWidth {
    CGFloat titleW = ceil([_titleLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, kSettingsPillHeight)].width);
    if (titleW < 1.0) titleW = 1.0;
    CGFloat w = kSettingsPillPadX * 2.0 + titleW;
    if (_chevronLabel) w += 18.0;
    return MAX(w, 96.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (W <= 0.0 || H <= 0.0) return;

    // 半高胶囊：圆角恒等于高度一半
    self.layer.cornerRadius = H * 0.5;

    CGFloat chevronW = (_chevronLabel ? 18.0 : 0.0);
    CGFloat titleW = W - kSettingsPillPadX * 2.0 - chevronW;
    _titleLabel.frame = CGRectMake(kSettingsPillPadX, 0.0, MAX(titleW, 1.0), H);
    if (_chevronLabel) {
        _chevronLabel.frame = CGRectMake(W - kSettingsPillPadX - chevronW, 0.0, chevronW, H);
    }
}

- (void)applyThemeNight:(CGFloat)night {
    // 批次四十：与品类胶囊同一组透明度（日 白0.60 / 夜 黑0.46），描边同样日亮夜淡
    self.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.60],
                                         [UIColor colorWithWhite:0.06 alpha:0.46], night);
    self.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.82],
                                           [UIColor colorWithWhite:1.0 alpha:0.16], night).CGColor;
    self.layer.shadowOpacity = 0.0;
    _titleLabel.textColor = MenuLerpColor([UIColor colorWithWhite:0.14 alpha:1.0],
                                          [UIColor colorWithWhite:0.96 alpha:1.0], night);
    _chevronLabel.textColor = MenuLerpColor([UIColor colorWithWhite:0.18 alpha:0.40],
                                            [UIColor colorWithWhite:0.92 alpha:0.52], night);
}

- (void)setPressed:(BOOL)pressed {
    [UIView animateWithDuration:(pressed ? 0.12 : 0.18) animations:^{
        self.transform = pressed ? CGAffineTransformMakeScale(0.985, 0.985) : CGAffineTransformIdentity;
        self.alpha = pressed ? 0.82 : 1.0;
    }];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_tappable) { [super touchesBegan:touches withEvent:event]; return; }
    [self setPressed:YES];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_tappable) { [super touchesEnded:touches withEvent:event]; return; }
    [self setPressed:NO];
    if (self.onTap) self.onTap();
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_tappable) { [super touchesCancelled:touches withEvent:event]; return; }
    [self setPressed:NO];
}

@end

#pragma mark - NESSettingsTileView（批次四十一：设置页图标卡片）

// 批次四十四：设置页由「透明玻璃胶囊卡片」改为「磨砂玻璃图标底板 + 标题」。
// 每格 = 42pt 磨砂玻璃底板（内置 22pt 模板图标）+ 12pt 两行标题，尺寸常量集中在这里。
static const CGFloat kSettingsTileHeight    = 104.0;  // 卡片净高（批次54 加高，为状态胶囊留出固定行）
static const CGFloat kSettingsTileTitleTop  = 62.0;   // 批次54：标题恒定的顶距，所有格子文字一条直线
static const CGFloat kSettingsTilePillTop   = 81.0;   // 批次54：磨砂胶囊恒定顶距
static const CGFloat kSettingsTilePillHeight = 18.0;  // 胶囊高度
static const CGFloat kSettingsTilePillPadX  = 7.0;    // 胶囊左右内距
static const CGFloat kSettingsTilePillRadius = 9.0;   // 胶囊圆角（拉满成半圆头）
static const CGFloat kSettingsTileGapX      = 10.0;   // 横向间距
static const CGFloat kSettingsTileGapY      = 14.0;   // 行间距
static const CGFloat kSettingsTilePlateSize = 42.0;   // 磨砂玻璃底板边长
static const CGFloat kSettingsTilePlateRadius = 13.0; // 磨砂玻璃底板圆角
static const CGFloat kSettingsTileIconSize  = 22.0;   // 底板内图标边长（模板渲染，强对比）
static const CGFloat kSettingsTileIconTop   = 13.0;   // 底板距卡片顶
static const CGFloat kSettingsTileTextGap   = 8.0;    // 底板与标题间距
static const CGFloat kSettingsTileTitleSize = 12.0;   // 标题字号
static const CGFloat kSettingsTileSubSize   = 9.0;    // 副标题字号
static const CGFloat kSettingsTilePadX      = 3.0;    // 标题左右内距（防长标题贴边）
static const CGFloat kSettingsTilePadY      = 12.0;   // 网格上下留白
static const CGFloat kSettingsTileRadius    = 16.0;   // 卡片圆角

// 自动存档偏好键：与 PlayViewController 的 kPrefAutoSave 同键，两处必须一致
static NSString *const kSettingsAutoSaveKey = @"nespad.autosave";
// 设置页改完自动存档后广播，游戏内面板据此同步内存态
static NSString *const kNESPrefAutoSaveDidChangeNotification = @"NESPrefAutoSaveDidChangeNotification";

@interface NESSettingsTileView : UIView
@property (nonatomic, copy) void (^onTap)(void);
- (instancetype)initWithTitle:(NSString *)title icon:(NSString *)icon tappable:(BOOL)tappable;
- (void)setSubtitle:(NSString *)subtitle highlighted:(BOOL)highlighted;
- (void)applyThemeNight:(CGFloat)night;
@end

@implementation NESSettingsTileView {
    NSString *_iconName;
    BOOL _tappable;
    UIView *_plateView;            // 批次四十四：磨砂玻璃图标底板（替代原透明胶囊卡片底）
    CAGradientLayer *_plateSheen;  // 底板液面高光：上亮下透，玻璃才有厚度
    UIImageView *_iconView;
    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIView *_pillView;             // 批次54：状态文案 / 版号的磨砂玻璃胶囊
    CAGradientLayer *_pillSheen;   // 胶囊液面高光，与图标底板同一套材质
    BOOL _subtitleHighlighted;
    CGFloat _night;
}

- (instancetype)initWithTitle:(NSString *)title icon:(NSString *)icon tappable:(BOOL)tappable {
    self = [super initWithFrame:CGRectMake(0.0, 0.0, 88.0, kSettingsTileHeight)];
    if (!self) return nil;
    _iconName = [icon copy];
    _tappable = tappable;
    _night = 0.0;

    // 批次四十四：卡片本体彻底去胶囊——不再有整块底色与描边，只留一个图标底板
    self.backgroundColor = [UIColor clearColor];
    self.layer.cornerRadius = 0.0;
    self.layer.borderWidth = 0.0;
    self.layer.shadowOpacity = 0.0;

    // 磨砂玻璃底板：半透明底 + 顶部液面高光 + 1pt 亮边，全部自绘（不叠 UIVisualEffectView）
    _plateView = [[UIView alloc] initWithFrame:CGRectZero];
    _plateView.userInteractionEnabled = NO;
    _plateView.backgroundColor = [UIColor clearColor];
    _plateView.layer.cornerRadius = kSettingsTilePlateRadius;
    _plateView.layer.masksToBounds = YES;
    _plateView.layer.borderWidth = 1.0;
    [self addSubview:_plateView];

    _plateSheen = [CAGradientLayer layer];
    _plateSheen.startPoint = CGPointMake(0.5, 0.0);
    _plateSheen.endPoint = CGPointMake(0.5, 1.0);
    [_plateView.layer addSublayer:_plateSheen];

    _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;   // 按底板内边长等比铺满，禁止拉伸变形
    _iconView.backgroundColor = [UIColor clearColor];
    [_plateView addSubview:_iconView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = title;
    _titleLabel.font = [UIFont systemFontOfSize:kSettingsTileTitleSize weight:UIFontWeightSemibold];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.numberOfLines = 2;
    _titleLabel.lineBreakMode = NSLineBreakByCharWrapping;
    _titleLabel.backgroundColor = [UIColor clearColor];
    [self addSubview:_titleLabel];

    // 批次54：磨砂玻璃胶囊——状态文案 / 版号装在胶囊里，位置恒定成一条直线
    _pillView = [[UIView alloc] initWithFrame:CGRectZero];
    _pillView.userInteractionEnabled = NO;
    _pillView.backgroundColor = [UIColor clearColor];
    _pillView.layer.cornerRadius = kSettingsTilePillRadius;
    _pillView.layer.masksToBounds = YES;
    _pillView.layer.borderWidth = 1.0;
    _pillView.hidden = YES;
    [self addSubview:_pillView];

    _pillSheen = [CAGradientLayer layer];
    _pillSheen.startPoint = CGPointMake(0.5, 0.0);
    _pillSheen.endPoint = CGPointMake(0.5, 1.0);
    [_pillView.layer addSublayer:_pillSheen];

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = [UIFont systemFontOfSize:kSettingsTileSubSize weight:UIFontWeightMedium];
    _subtitleLabel.textAlignment = NSTextAlignmentCenter;
    _subtitleLabel.numberOfLines = 1;
    _subtitleLabel.hidden = NO;      // 胶囊自带显隐，文字本身常态可见
    _subtitleLabel.backgroundColor = [UIColor clearColor];
    [_pillView addSubview:_subtitleLabel];

    [self applyThemeNight:0.0];
    return self;
}

- (void)setSubtitle:(NSString *)subtitle highlighted:(BOOL)highlighted {
    _subtitleHighlighted = highlighted;
    _subtitleLabel.text = subtitle;
    _subtitleLabel.hidden = (subtitle.length == 0);
    [self applyThemeNight:_night];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (W <= 0.0 || H <= 0.0) return;

    // 底板边长：格子被压窄时等比让位，不放大超过规格
    CGFloat plateSize = MIN(kSettingsTilePlateSize, MAX(W - 10.0, 24.0));
    CGFloat iconSize = MIN(kSettingsTileIconSize, MAX(plateSize - 10.0, 10.0));
    // 批次54：底板距顶恒定，不再因为有副标题而整体上移 5pt
    _plateView.frame = CGRectMake(round((W - plateSize) * 0.5), kSettingsTileIconTop, plateSize, plateSize);
    _plateView.layer.cornerRadius = MIN(kSettingsTilePlateRadius, round(plateSize * 0.28));
    _plateSheen.frame = _plateView.bounds;
    _iconView.frame = CGRectMake(round((plateSize - iconSize) * 0.5),
                                 round((plateSize - iconSize) * 0.5),
                                 iconSize, iconSize);

    // 批次54：标题一律单行、恒定顶距——有副标题的格子不再把标题抬高、图标上移，
    // 12 格文字从此全部落在同一条直线上
    CGFloat textW = MAX(W - kSettingsTilePadX * 2.0, 1.0);
    _titleLabel.numberOfLines = 1;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.8;
    _titleLabel.frame = CGRectMake(kSettingsTilePadX, kSettingsTileTitleTop, textW,
                                   MAX(kSettingsTilePillTop - kSettingsTileTitleTop - 2.0, 1.0));

    // 状态胶囊：文案决定宽度，位置与高度恒定，不会把上方元素顶歪
    BOOL hasSub = (_subtitleLabel.text.length > 0);
    _pillView.hidden = !hasSub;
    if (!hasSub) {
        _pillView.frame = CGRectZero;
        _subtitleLabel.frame = CGRectZero;
        return;
    }
    CGFloat innerW = MAX(textW - kSettingsTilePillPadX * 2.0, 1.0);
    CGSize fit = [_subtitleLabel sizeThatFits:CGSizeMake(innerW, kSettingsTilePillHeight)];
    CGFloat pillW = MIN(textW, ceil(fit.width) + kSettingsTilePillPadX * 2.0);
    pillW = MAX(pillW, kSettingsTilePillHeight);   // 极短文案也保持胶囊外形
    _pillView.frame = CGRectMake(round((W - pillW) * 0.5), kSettingsTilePillTop, pillW, kSettingsTilePillHeight);
    _pillView.layer.cornerRadius = MIN(kSettingsTilePillRadius, round(kSettingsTilePillHeight * 0.5));
    _pillSheen.frame = _pillView.bounds;
    _subtitleLabel.frame = _pillView.bounds;
}

- (void)refreshIcon {
    if (_iconName.length == 0) { _iconView.image = nil; return; }
    // 批次四十四：改模板渲染——只用 alpha 通道，颜色交给 tintColor，
    // 彻底解决原单色栅格 alpha 偏低、部分图形看不清的问题
    UIImage *img = [UIImage imageNamed:_iconName];
    if (!img) img = [UIImage imageNamed:[_iconName stringByAppendingString:@"_day"]];
    _iconView.image = img ? [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] : nil;
}

- (void)applyThemeNight:(CGFloat)night {
    _night = night;

    // 卡片本体恒为全透明：不画胶囊底、不描边、不投影
    self.backgroundColor = [UIColor clearColor];
    self.layer.borderWidth = 0.0;
    self.layer.shadowOpacity = 0.0;

    // 磨砂玻璃底板：日间白瓷半透 / 夜间深色半透，各自配一圈亮边
    _plateView.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.72],
                                                [UIColor colorWithWhite:1.0 alpha:0.12], night);
    _plateView.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.95],
                                                  [UIColor colorWithWhite:1.0 alpha:0.24], night).CGColor;

    // 液面高光：上亮下透，磨砂玻璃的厚度感全靠这层
    _plateSheen.colors = @[(id)MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.55],
                                             [UIColor colorWithWhite:1.0 alpha:0.16], night).CGColor,
                           (id)MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.06],
                                             [UIColor colorWithWhite:0.0 alpha:0.10], night).CGColor];
    _plateSheen.locations = @[@0.0, @1.0];

    // 图标模板色：日间深墨、夜间近白
    _iconView.tintColor = MenuLerpColor([UIColor colorWithWhite:0.14 alpha:1.0],
                                        [UIColor colorWithWhite:0.97 alpha:1.0], night);

    _titleLabel.textColor = MenuLerpColor([UIColor colorWithWhite:0.14 alpha:1.0],
                                          [UIColor colorWithWhite:0.96 alpha:1.0], night);
    // 批次54：状态胶囊——半透明底 + 1pt 亮边 + 上亮下透高光，与图标底板同一套磨砂玻璃语言
    _pillView.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.58],
                                               [UIColor colorWithWhite:1.0 alpha:0.12], night);
    _pillView.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.92],
                                                [UIColor colorWithWhite:1.0 alpha:0.22], night).CGColor;
    _pillSheen.colors = @[(id)MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.48],
                                            [UIColor colorWithWhite:1.0 alpha:0.12], night).CGColor,
                          (id)MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.04],
                                            [UIColor colorWithWhite:0.0 alpha:0.10], night).CGColor];
    _pillSheen.locations = @[@0.0, @1.0];

    // 胶囊内的文字必须压得住半透明白底：日间深一档、夜间提亮一档
    if (_subtitleHighlighted) {
        _subtitleLabel.textColor = MenuLerpColor([UIColor colorWithRed:0.04 green:0.42 blue:0.82 alpha:1.0],
                                                 [UIColor colorWithRed:0.56 green:0.85 blue:1.0 alpha:1.0], night);
    } else {
        _subtitleLabel.textColor = MenuLerpColor([UIColor colorWithWhite:0.24 alpha:1.0],
                                                 [UIColor colorWithWhite:0.88 alpha:1.0], night);
    }
    [self refreshIcon];
}

- (void)setPressed:(BOOL)pressed {
    [UIView animateWithDuration:(pressed ? 0.12 : 0.18) animations:^{
        self.transform = pressed ? CGAffineTransformMakeScale(0.985, 0.985) : CGAffineTransformIdentity;
        self.alpha = pressed ? 0.82 : 1.0;
    }];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_tappable) { [super touchesBegan:touches withEvent:event]; return; }
    [self setPressed:YES];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_tappable) { [super touchesEnded:touches withEvent:event]; return; }
    [self setPressed:NO];
    if (self.onTap) self.onTap();
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_tappable) { [super touchesCancelled:touches withEvent:event]; return; }
    [self setPressed:NO];
}

@end

#pragma mark - 批次58：设置页统一自绘磨砂玻璃面板（高透）

/// 设置页三个入口（按键皮肤 / 自动存档 / 版本信息）共用的弹层皮肤。
/// 视觉参数与设置页图标底板同一套：半透明底 + 顶部液面高光 + 1pt 亮边，全部自绘，
/// 不叠 UIVisualEffectView；只在设置页使用，游戏内 PlayViewController 的三处系统
/// ActionSheet（方向控制 / 存档槽位 / 游戏变速）不受影响。
@interface NESSettingsGlassPanel : UIView

/// 列表/确认形态：标题 + 状态副标题 + 若干条目（自动追加「取消」行）+ 可选确认回调。
+ (void)presentInView:(UIView *)host
                title:(NSString *)title
              message:(NSString *)message
                night:(CGFloat)night
                items:(NSArray<NSString *> *)items
             selected:(NSInteger)selectedIndex
             onSelect:(void (^)(NSInteger index))onSelect;

/// 提示形态：标题 + 多行说明 + 单个关闭按钮（版本信息用）。
+ (void)presentNoticeInView:(UIView *)host
                      title:(NSString *)title
                      lines:(NSArray<NSString *> *)lines
                      night:(CGFloat)night
                buttonTitle:(NSString *)buttonTitle;

/// 清掉宿主视图上已经挂着的面板，避免连点叠层。
+ (void)dismissAllFromView:(UIView *)host;

@end

@interface NESSettingsGlassPanel ()
+ (void)installPanel:(NESSettingsGlassPanel *)panel inView:(UIView *)host;
@end

static __weak NESSettingsGlassPanel *sSettingsGlassPanel = nil;

@implementation NESSettingsGlassPanel {
    UIView *_scrim;
    UIView *_card;
    UIStackView *_stack;
    CAGradientLayer *_sheen;
    CGFloat _night;
    void (^_onSelectBlock)(NSInteger);
}

#pragma mark 配色（与设置页底板同一函数组）

- (UIColor *)panelInkColor {
    return MenuLerpColor([UIColor colorWithWhite:0.14 alpha:1.0],
                         [UIColor colorWithWhite:0.97 alpha:1.0], _night);
}

- (UIColor *)panelMutedInkColor {
    return MenuLerpColor([UIColor colorWithWhite:0.42 alpha:1.0],
                         [UIColor colorWithWhite:0.78 alpha:1.0], _night);
}

- (UIColor *)panelAccentColor {
    return MenuLerpColor([UIColor colorWithRed:0.04 green:0.42 blue:0.82 alpha:1.0],
                         [UIColor colorWithRed:0.56 green:0.85 blue:1.0 alpha:1.0], _night);
}

- (UIColor *)panelHairlineColor {
    return MenuLerpColor([UIColor colorWithWhite:0.0 alpha:0.10],
                         [UIColor colorWithWhite:1.0 alpha:0.12], _night);
}

#pragma mark 构建

- (instancetype)initWithTitle:(NSString *)title
                      message:(NSString *)message
                        night:(CGFloat)night {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    _night = night;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    _scrim = [[UIView alloc] initWithFrame:CGRectZero];
    _scrim.translatesAutoresizingMaskIntoConstraints = NO;
    _scrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.25];
    [self addSubview:_scrim];

    UITapGestureRecognizer *scrimTap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                              action:@selector(handleScrimTap:)];
    scrimTap.cancelsTouchesInView = NO;
    [_scrim addGestureRecognizer:scrimTap];

    // 高透底：日间白瓷 0.70 / 夜间 0.14，比图标底板略透一档，背板内容仍可辨
    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.translatesAutoresizingMaskIntoConstraints = NO;
    _card.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.70],
                                          [UIColor colorWithWhite:1.0 alpha:0.14], night);
    _card.layer.cornerRadius = 20.0;
    _card.layer.masksToBounds = YES;
    _card.layer.borderWidth = 1.0;
    _card.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.95],
                                            [UIColor colorWithWhite:1.0 alpha:0.26], night).CGColor;
    [self addSubview:_card];

    _sheen = [CAGradientLayer layer];
    _sheen.startPoint = CGPointMake(0.5, 0.0);
    _sheen.endPoint = CGPointMake(0.5, 1.0);
    _sheen.colors = @[(__bridge id)MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.55],
                                                 [UIColor colorWithWhite:1.0 alpha:0.16], night).CGColor,
                      (__bridge id)MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.06],
                                                 [UIColor colorWithWhite:0.0 alpha:0.10], night).CGColor];
    _sheen.locations = @[@0.0, @1.0];
    [_card.layer addSublayer:_sheen];

    _stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.alignment = UIStackViewAlignmentFill;
    _stack.spacing = 0.0;
    [_card addSubview:_stack];

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    titleLabel.text = title;
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.numberOfLines = 1;
    titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    titleLabel.textColor = [self panelInkColor];
    [_stack addArrangedSubview:titleLabel];
    [_stack setCustomSpacing:6.0 afterView:titleLabel];

    if (message.length > 0) {
        UILabel *msg = [[UILabel alloc] initWithFrame:CGRectZero];
        msg.text = message;
        msg.textAlignment = NSTextAlignmentCenter;
        msg.numberOfLines = 1;
        msg.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
        msg.textColor = [self panelMutedInkColor];
        [_stack addArrangedSubview:msg];
        [_stack setCustomSpacing:12.0 afterView:msg];
    } else {
        [_stack setCustomSpacing:14.0 afterView:titleLabel];
    }

    return self;
}

/// 列表行：整行都是按钮，命中区覆盖标题与勾选标记，取 tag 区分被点的条目。
- (void)appendRowTitle:(NSString *)title
               checked:(BOOL)checked
                 index:(NSInteger)index {
    UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.backgroundColor = [UIColor clearColor];
    row.tag = 1000 + index;          // index = -1 表示「取消」行
    row.showsTouchWhenHighlighted = NO;
    [row addTarget:self action:@selector(handleRowTap:) forControlEvents:UIControlEventTouchUpInside];
    [row.heightAnchor constraintEqualToConstant:46.0].active = YES;

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = title;
    label.userInteractionEnabled = NO;
    label.numberOfLines = 1;
    BOOL isCancel = (index < 0);
    label.font = [UIFont systemFontOfSize:(isCancel ? 15.0 : 16.0)
                                   weight:(isCancel ? UIFontWeightRegular : UIFontWeightMedium)];
    label.textColor = isCancel ? [self panelMutedInkColor] : [self panelInkColor];
    [row addSubview:label];

    UILabel *mark = [[UILabel alloc] initWithFrame:CGRectZero];
    mark.translatesAutoresizingMaskIntoConstraints = NO;
    mark.text = @"✓";
    mark.userInteractionEnabled = NO;
    mark.hidden = !checked;
    mark.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    mark.textColor = [self panelAccentColor];
    [row addSubview:mark];

    UIView *line = [[UIView alloc] initWithFrame:CGRectZero];
    line.translatesAutoresizingMaskIntoConstraints = NO;
    line.backgroundColor = [self panelHairlineColor];
    [row addSubview:line];

    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:6.0],
        [label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [mark.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-6.0],
        [mark.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:mark.leadingAnchor constant:-8.0],
        [line.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:6.0],
        [line.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-6.0],
        [line.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        [line.heightAnchor constraintEqualToConstant:(1.0 / [UIScreen mainScreen].scale)],
    ]];

    [_stack addArrangedSubview:row];
}

- (void)appendPrimaryButtonTitle:(NSString *)title {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:[self panelInkColor] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    // 按钮同样走「半透明底 + 1pt 亮边」，与面板材质连成一体
    button.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.58],
                                           [UIColor colorWithWhite:1.0 alpha:0.12], _night);
    button.layer.cornerRadius = 13.0;
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.92],
                                             [UIColor colorWithWhite:1.0 alpha:0.22], _night).CGColor;
    [button.heightAnchor constraintEqualToConstant:44.0].active = YES;
    [button addTarget:self action:@selector(handlePrimaryTap:) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:button];
    [_stack setCustomSpacing:14.0 afterView:button];
}

#pragma mark 交互

- (void)handleRowTap:(UIButton *)sender {
    NSInteger index = (sender.tag == 1000 - 1) ? -1 : (sender.tag - 1000);
    void (^block)(NSInteger) = _onSelectBlock;
    _onSelectBlock = nil;
    [self dismissPanelAnimated:YES];
    if (index >= 0 && block) block(index);
}

- (void)handlePrimaryTap:(UIButton *)sender {
    [self dismissPanelAnimated:YES];
}

- (void)handleScrimTap:(UITapGestureRecognizer *)gesture {
    [self dismissPanelAnimated:YES];
}

- (void)dismissPanelAnimated:(BOOL)animated {
    if (!animated) {
        [self removeFromSuperview];
        if (sSettingsGlassPanel == self) sSettingsGlassPanel = nil;
        return;
    }
    [UIView animateWithDuration:0.16
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_card.alpha = 0.0;
        self->_card.transform = CGAffineTransformMakeScale(0.96, 0.96);
        self->_scrim.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
        if (sSettingsGlassPanel == self) sSettingsGlassPanel = nil;
    }];
}

- (void)appear {
    _card.alpha = 0.0;
    _card.transform = CGAffineTransformMakeScale(0.94, 0.94);
    _scrim.alpha = 0.0;
    [UIView animateWithDuration:0.20
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_card.alpha = 1.0;
        self->_card.transform = CGAffineTransformIdentity;
        self->_scrim.alpha = 1.0;
    } completion:nil];
}

#pragma mark 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    // 卡片高度由内容撑开，先把卡片子树布局推进到位，再同步顶部高光渐变尺寸
    [_card layoutIfNeeded];
    _sheen.frame = _card.bounds;
}

#pragma mark 对外

+ (void)presentInView:(UIView *)host
                title:(NSString *)title
              message:(NSString *)message
                night:(CGFloat)night
                items:(NSArray<NSString *> *)items
             selected:(NSInteger)selectedIndex
             onSelect:(void (^)(NSInteger))onSelect {
    if (!host) return;
    [self dismissAllFromView:host];

    NESSettingsGlassPanel *panel = [[self alloc] initWithTitle:title message:message night:night];
    panel->_onSelectBlock = [onSelect copy];

    NSInteger index = 0;
    for (NSString *item in items) {
        [panel appendRowTitle:item checked:(index == selectedIndex) index:index];
        index += 1;
    }
    [panel appendRowTitle:@"取消" checked:NO index:-1];

    [self installPanel:panel inView:host];
}

+ (void)presentNoticeInView:(UIView *)host
                      title:(NSString *)title
                      lines:(NSArray<NSString *> *)lines
                      night:(CGFloat)night
                buttonTitle:(NSString *)buttonTitle {
    if (!host) return;
    [self dismissAllFromView:host];

    NESSettingsGlassPanel *panel = [[self alloc] initWithTitle:title message:nil night:night];

    for (NSString *line in lines) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.text = line;
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 0;
        label.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular];
        label.textColor = [panel panelMutedInkColor];
        [panel->_stack addArrangedSubview:label];
        [panel->_stack setCustomSpacing:5.0 afterView:label];
    }
    [panel appendPrimaryButtonTitle:(buttonTitle.length > 0 ? buttonTitle : @"好")];

    [self installPanel:panel inView:host];
}

+ (void)installPanel:(NESSettingsGlassPanel *)panel inView:(UIView *)host {
    panel.frame = host.bounds;
    [host addSubview:panel];
    sSettingsGlassPanel = panel;

    CGFloat hostW = MAX(CGRectGetWidth(host.bounds), 1.0);
    CGFloat cardW = MIN(hostW - 44.0, 340.0);
    if (cardW < 220.0) cardW = MAX(hostW - 24.0, 180.0);

    [NSLayoutConstraint activateConstraints:@[
        [panel->_scrim.topAnchor constraintEqualToAnchor:panel.topAnchor],
        [panel->_scrim.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [panel->_scrim.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [panel->_scrim.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],

        [panel->_card.centerXAnchor constraintEqualToAnchor:panel.centerXAnchor],
        [panel->_card.centerYAnchor constraintEqualToAnchor:panel.centerYAnchor],
        [panel->_card.widthAnchor constraintEqualToConstant:cardW],
        [panel->_card.leadingAnchor constraintGreaterThanOrEqualToAnchor:panel.leadingAnchor constant:16.0],
        [panel->_card.trailingAnchor constraintLessThanOrEqualToAnchor:panel.trailingAnchor constant:-16.0],

        [panel->_stack.topAnchor constraintEqualToAnchor:panel->_card.topAnchor constant:20.0],
        [panel->_stack.leadingAnchor constraintEqualToAnchor:panel->_card.leadingAnchor constant:16.0],
        [panel->_stack.trailingAnchor constraintEqualToAnchor:panel->_card.trailingAnchor constant:-16.0],
        [panel->_stack.bottomAnchor constraintEqualToAnchor:panel->_card.bottomAnchor constant:-18.0],
    ]];

    [panel layoutIfNeeded];
    [panel appear];
}

+ (void)dismissAllFromView:(UIView *)host {
    NESSettingsGlassPanel *active = sSettingsGlassPanel;
    if (active && active.superview) [active dismissPanelAnimated:NO];
    sSettingsGlassPanel = nil;

    if (!host) return;
    for (UIView *sub in [host.subviews copy]) {
        if ([sub isKindOfClass:[NESSettingsGlassPanel class]]) [sub removeFromSuperview];
    }
}

@end

#pragma mark - NESLANPanelView（局域网双人房间）

@interface NESLANPanelView : UIView
+ (void)presentInView:(UIView *)host night:(CGFloat)night;
- (void)refresh;
@end

static __weak NESLANPanelView *sNESLANPanel = nil;
// 批次五十六：菜单层暂存的联机状态提示（游戏缺失 / 回大厅等待等）。
// 协议层 statusText 未必覆盖这些菜单语义，面板 refresh 时优先显示它；
// 下一次成功启动游戏或房间解散时清除，避免旧提示一直挂在面板上。
static NSString *sNESLANPanelStatusOverride = nil;

@implementation NESLANPanelView {
    UIView *_scrim;
    UIView *_card;
    UIScrollView *_scrollView;
    UIStackView *_stack;
    UILabel *_statusLabel;
    UIStackView *_roomsStack;
    NSLayoutConstraint *_cardWidthConstraint;
    NSLayoutConstraint *_cardHeightConstraint;
    CGFloat _night;
}

- (UIColor *)inkColor {
    return MenuLerpColor([UIColor colorWithWhite:0.14 alpha:1.0],
                         [UIColor colorWithWhite:0.97 alpha:1.0], _night);
}

- (UIColor *)mutedColor {
    return MenuLerpColor([UIColor colorWithWhite:0.42 alpha:1.0],
                         [UIColor colorWithWhite:0.78 alpha:1.0], _night);
}

- (UIColor *)accentColor {
    return MenuLerpColor([UIColor colorWithRed:0.04 green:0.42 blue:0.82 alpha:1.0],
                         [UIColor colorWithRed:0.56 green:0.85 blue:1.0 alpha:1.0], _night);
}

- (UIButton *)buttonWithTitle:(NSString *)title primary:(BOOL)primary {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:[self inkColor] forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    button.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:(primary ? 0.72 : 0.50)],
                                           [UIColor colorWithWhite:1.0 alpha:(primary ? 0.18 : 0.10)], _night);
    button.layer.cornerRadius = 13.0;
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.90],
                                             [UIColor colorWithWhite:1.0 alpha:0.24], _night).CGColor;
    [button.heightAnchor constraintEqualToConstant:42.0].active = YES;
    return button;
}

- (instancetype)initWithNight:(CGFloat)night {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _night = night;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    _scrim = [[UIView alloc] initWithFrame:CGRectZero];
    _scrim.translatesAutoresizingMaskIntoConstraints = NO;
    _scrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.25];
    [self addSubview:_scrim];
    UITapGestureRecognizer *scrimTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closePanel)];
    [_scrim addGestureRecognizer:scrimTap];

    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.translatesAutoresizingMaskIntoConstraints = NO;
    _card.backgroundColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.78],
                                          [UIColor colorWithWhite:0.07 alpha:0.96], _night);
    _card.layer.cornerRadius = 20.0;
    _card.layer.masksToBounds = YES;
    _card.layer.borderWidth = 1.0;
    _card.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.95],
                                            [UIColor colorWithWhite:1.0 alpha:0.26], _night).CGColor;
    [self addSubview:_card];

    _stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.alignment = UIStackViewAlignmentFill;
    _stack.spacing = 10.0;
    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.alwaysBounceVertical = YES;
    [_card addSubview:_scrollView];

    [_scrollView addSubview:_stack];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
    title.text = @"双人游戏";
    title.textAlignment = NSTextAlignmentCenter;
    title.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];
    title.textColor = [self inkColor];
    [_stack addArrangedSubview:title];

    UILabel *note = [[UILabel alloc] initWithFrame:CGRectZero];
    note.text = @"同一局域网内创建或加入游戏房间";
    note.textAlignment = NSTextAlignmentCenter;
    note.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    note.textColor = [self mutedColor];
    [_stack addArrangedSubview:note];

    _statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _statusLabel.text = [NESLANSession sharedSession].statusText;
    _statusLabel.textAlignment = NSTextAlignmentCenter;
    _statusLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    _statusLabel.textColor = [self accentColor];
    // 批次五十六：状态区改为多行（状态 + 身份/当前游戏 + 版本提示），不再截断成两行
    _statusLabel.numberOfLines = 0;
    [_stack addArrangedSubview:_statusLabel];

    UIButton *host = [self buttonWithTitle:@"创建房间" primary:YES];
    [host addTarget:self action:@selector(createRoom) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:host];

    UIButton *browse = [self buttonWithTitle:@"搜索附近房间" primary:NO];
    [browse addTarget:self action:@selector(searchRooms) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:browse];

    UILabel *roomsTitle = [[UILabel alloc] initWithFrame:CGRectZero];
    roomsTitle.text = @"附近房间";
    roomsTitle.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    roomsTitle.textColor = [self inkColor];
    [_stack addArrangedSubview:roomsTitle];

    _roomsStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _roomsStack.axis = UILayoutConstraintAxisVertical;
    _roomsStack.spacing = 6.0;
    [_stack addArrangedSubview:_roomsStack];

    UIButton *disconnect = [self buttonWithTitle:@"断开连接" primary:NO];
    [disconnect addTarget:self action:@selector(disconnect) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:disconnect];

    UIButton *close = [self buttonWithTitle:@"关闭" primary:NO];
    [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    [_stack addArrangedSubview:close];

    [self refresh];
    return self;
}

- (void)createRoom {
    // 批次五十六：开新房间先清上一局的暂存提示
    sNESLANPanelStatusOverride = nil;
    [[NESLANSession sharedSession] startHostingWithGameIdentifier:@"" title:@"红白机合集"];
    [self refresh];
}

- (void)searchRooms {
    sNESLANPanelStatusOverride = nil;
    [[NESLANSession sharedSession] startBrowsing];
    [self refresh];
}

- (void)disconnect {
    sNESLANPanelStatusOverride = nil;
    [[NESLANSession sharedSession] stop];
    [self refresh];
}

- (void)refresh {
    NESLANSession *session = [NESLANSession sharedSession];
    // 批次五十六：状态区增强。第一行是协议层 statusText（菜单层有暂存提示时优先），
    // 已连接时第二行显示身份（房主 / 玩家2）与当前游戏或等待语义，
    // 对方协议版本过旧（>0 且 <3，0 表示尚未握手拿到版本）时再加一行更新提示。
    NSMutableArray<NSString *> *statusLines = [NSMutableArray array];
    // 暂存提示只在仍连接时优先显示；已断开就让协议层 statusText 说话，不挂旧提示
    BOOL showOverride = sNESLANPanelStatusOverride.length > 0 && session.isConnected;
    NSString *statusText = showOverride ? sNESLANPanelStatusOverride : session.statusText;
    if (statusText.length > 0) [statusLines addObject:statusText];
    if (session.isConnected) {
        NSString *roleText = nil;
        if (session.role == NESLANRoleHost) {
            roleText = @"房主";
        } else if (session.role == NESLANRoleGuest) {
            roleText = @"玩家2";
        }
        if (roleText.length > 0) {
            NSMutableString *roleLine = [NSMutableString stringWithFormat:@"身份：%@", roleText];
            if (session.currentGameIdentifier.length > 0 &&
                session.currentGameTitle.length > 0) {
                [roleLine appendFormat:@" · 当前游戏：%@", session.currentGameTitle];
            } else if (!showOverride) {
                // 还没选定游戏：房主提示选游戏，玩家2提示等房主（有暂存提示时不重复说）
                [roleLine appendString:(session.role == NESLANRoleHost
                                            ? @" · 请选择游戏" : @" · 等待房主选游戏")];
            }
            [statusLines addObject:roleLine];
        }
        NSInteger peerVersion = session.peerProtocolVersion;
        if (peerVersion > 0 && peerVersion < 3) {
            [statusLines addObject:@"对方版本过旧，请更新到相同版本后联机"];
        }
    }
    _statusLabel.text = [statusLines componentsJoinedByString:@"\n"];
    while (_roomsStack.arrangedSubviews.count > 0) {
        UIView *view = _roomsStack.arrangedSubviews.lastObject;
        [_roomsStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    if (session.rooms.count == 0) {
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectZero];
        empty.text = @"暂无房间，点击“搜索附近房间”刷新";
        empty.textAlignment = NSTextAlignmentCenter;
        empty.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
        empty.textColor = [self mutedColor];
        [_roomsStack addArrangedSubview:empty];
    } else {
        for (NESLANRoom *room in session.rooms) {
            UIButton *join = [self buttonWithTitle:[NSString stringWithFormat:@"加入 %@", room.name] primary:NO];
            join.accessibilityIdentifier = room.identifier;
            [join addTarget:self action:@selector(joinRoom:) forControlEvents:UIControlEventTouchUpInside];
            [_roomsStack addArrangedSubview:join];
        }
    }
}

- (void)joinRoom:(UIButton *)sender {
    // 批次五十六：加入新房间先清上一局的暂存提示
    sNESLANPanelStatusOverride = nil;
    for (NESLANRoom *room in [NESLANSession sharedSession].rooms) {
        if ([room.identifier isEqualToString:sender.accessibilityIdentifier]) {
            [[NESLANSession sharedSession] joinRoom:room gameIdentifier:@"" title:@"红白机合集"];
            break;
        }
    }
    [self refresh];
}

- (void)closePanel {
    [UIView animateWithDuration:0.16 animations:^{
        self.alpha = 0.0;
        self->_card.transform = CGAffineTransformMakeScale(0.96, 0.96);
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
        if (sNESLANPanel == self) sNESLANPanel = nil;
    }];
}

+ (void)presentInView:(UIView *)host night:(CGFloat)night {
    if (!host) return;
    if (sNESLANPanel.superview) [sNESLANPanel removeFromSuperview];
    NESLANPanelView *panel = [[self alloc] initWithNight:night];
    panel.frame = host.bounds;
    [host addSubview:panel];
    sNESLANPanel = panel;

    [NSLayoutConstraint activateConstraints:@[
        [panel->_scrim.topAnchor constraintEqualToAnchor:panel.topAnchor],
        [panel->_scrim.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [panel->_scrim.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [panel->_scrim.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [panel->_card.centerXAnchor constraintEqualToAnchor:panel.centerXAnchor],
        [panel->_card.centerYAnchor constraintEqualToAnchor:panel.centerYAnchor],
        [panel->_card.topAnchor constraintGreaterThanOrEqualToAnchor:panel.topAnchor constant:16.0],
        [panel->_card.bottomAnchor constraintLessThanOrEqualToAnchor:panel.bottomAnchor constant:-16.0],
        [panel->_scrollView.topAnchor constraintEqualToAnchor:panel->_card.topAnchor],
        [panel->_scrollView.leadingAnchor constraintEqualToAnchor:panel->_card.leadingAnchor],
        [panel->_scrollView.trailingAnchor constraintEqualToAnchor:panel->_card.trailingAnchor],
        [panel->_scrollView.bottomAnchor constraintEqualToAnchor:panel->_card.bottomAnchor],
        [panel->_stack.topAnchor constraintEqualToAnchor:panel->_scrollView.contentLayoutGuide.topAnchor constant:18.0],
        [panel->_stack.leadingAnchor constraintEqualToAnchor:panel->_scrollView.frameLayoutGuide.leadingAnchor constant:16.0],
        [panel->_stack.trailingAnchor constraintEqualToAnchor:panel->_scrollView.frameLayoutGuide.trailingAnchor constant:-16.0],
        [panel->_stack.bottomAnchor constraintEqualToAnchor:panel->_scrollView.contentLayoutGuide.bottomAnchor constant:-18.0],
    ]];
    panel->_cardWidthConstraint = [panel->_card.widthAnchor constraintEqualToConstant:MIN(MAX(CGRectGetWidth(host.bounds) - 32.0, 220.0), 430.0)];
    panel->_cardHeightConstraint = [panel->_card.heightAnchor constraintEqualToConstant:MAX(180.0, MIN(CGRectGetHeight(host.bounds) - 32.0, 470.0))];
    panel->_cardWidthConstraint.active = YES;
    panel->_cardHeightConstraint.active = YES;
    panel.alpha = 0.0;
    panel->_card.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.20 animations:^{
        panel.alpha = 1.0;
        panel->_card.transform = CGAffineTransformIdentity;
    }];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _cardWidthConstraint.constant = MIN(MAX(CGRectGetWidth(self.bounds) - 32.0, 220.0), 430.0);
    _cardHeightConstraint.constant = MAX(180.0, MIN(CGRectGetHeight(self.bounds) - 32.0, 470.0));
}

@end


#pragma mark - v1.6.8 设置横向选择卡（主题 / 按键皮肤）

/// 横向滑动卡片栏里的一张卡：预览图 + 名称 + 选中勾。按下高亮缩小，绝不变黑。
@interface NESSettingsChoiceCard : UIControl
@property (nonatomic, assign) BOOL selectedState;
@property (nonatomic, copy) void (^onTap)(void);
- (instancetype)initWithTitle:(NSString *)title image:(UIImage *)image;
- (void)applyThemeNight:(CGFloat)night;
@end

@implementation NESSettingsChoiceCard {
    UIImageView *_previewView;
    UILabel *_nameLabel;
    UILabel *_checkLabel;
    CGFloat _night;
}
- (instancetype)initWithTitle:(NSString *)title image:(UIImage *)image {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    self.layer.cornerRadius = 14.0;
    self.layer.borderWidth = 1.0;
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    self.layer.masksToBounds = YES;
    self.exclusiveTouch = YES;
    _previewView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _previewView.image = image;
    _previewView.contentMode = UIViewContentModeScaleAspectFill;
    _previewView.clipsToBounds = YES;
    _previewView.userInteractionEnabled = NO;
    _previewView.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1.0];
    [self addSubview:_previewView];
    _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _nameLabel.text = title;
    _nameLabel.textAlignment = NSTextAlignmentCenter;
    _nameLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    _nameLabel.adjustsFontSizeToFitWidth = YES;
    _nameLabel.minimumScaleFactor = 0.75;
    _nameLabel.userInteractionEnabled = NO;
    [self addSubview:_nameLabel];
    _checkLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _checkLabel.text = @"✓";
    _checkLabel.textAlignment = NSTextAlignmentCenter;
    _checkLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
    _checkLabel.textColor = [UIColor whiteColor];
    _checkLabel.backgroundColor = MenuAccentRed();
    _checkLabel.layer.cornerRadius = 11.0;
    _checkLabel.layer.masksToBounds = YES;
    _checkLabel.userInteractionEnabled = NO;
    _checkLabel.hidden = YES;
    [self addSubview:_checkLabel];
    [self addTarget:self action:@selector(cardTapped) forControlEvents:UIControlEventTouchUpInside];
    [self applyThemeNight:0.0];
    return self;
}
- (void)cardTapped { if (self.onTap) self.onTap(); }
- (void)setSelectedState:(BOOL)selectedState {
    _selectedState = selectedState;
    _checkLabel.hidden = !selectedState;
    self.layer.borderWidth = selectedState ? 2.5 : 1.0;
    self.layer.borderColor = (selectedState ? MenuAccentRed()
                              : [UIColor colorWithWhite:1.0 alpha:0.35]).CGColor;
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    // v1.6.8 按下反馈：缩小+提亮，禁止变黑
    [UIView animateWithDuration:0.12 delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState |
                                 UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.96, 0.96)
                                     : CGAffineTransformIdentity;
        self->_previewView.alpha = highlighted ? 1.0 : 0.94;
    } completion:nil];
}
- (void)applyThemeNight:(CGFloat)night {
    _night = night;
    if (NESCurrentThemeIndex() == 4) night = 1.0;  // 太空舱黑底强制亮字
    _nameLabel.textColor = MenuThemeInk(night);
    _nameLabel.layer.shadowColor = [UIColor blackColor].CGColor;
    _nameLabel.layer.shadowOpacity = 0.65;
    _nameLabel.layer.shadowRadius = 2.0;
    _nameLabel.layer.shadowOffset = CGSizeMake(0, 1);
    self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:(night >= 0.5 ? 0.16 : 0.20)];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    _previewView.frame = CGRectMake(4.0, 4.0, W - 8.0, H - 34.0);
    _previewView.layer.cornerRadius = 10.0;
    _nameLabel.frame = CGRectMake(4.0, H - 28.0, W - 8.0, 22.0);
    _checkLabel.frame = CGRectMake(W - 28.0, 8.0, 22.0, 22.0);
}
@end

#pragma mark - NESSettingsPageView（批次四十一：图标卡片网格）

@interface NESSettingsPageView : UIScrollView
@property (nonatomic, copy) void (^onExportLog)(void);
@property (nonatomic, copy) void (^onShowLogPath)(void);
- (void)applyThemeNight:(CGFloat)night;
- (void)setDialogThemeNight:(BOOL)night;
- (void)refreshAutoSaveState;
// 批次57：按键皮肤
- (void)refreshSkinState;
- (void)presentSkinPicker;
- (void)presentThemePicker;
- (UILabel *)makeRailTitle:(NSString *)text;
- (UIScrollView *)makeRail;
- (UIImage *)previewImageNamed:(NSString *)name;
- (void)refreshChoiceSelection;
- (void)selectThemeIndex:(NSInteger)index;
- (void)applySkinKey:(NSString *)key;
// 批次58：设置页三个入口统一走自绘磨砂玻璃面板
- (void)presentAutoSavePanel;
- (void)presentVersionPanel;
- (void)presentMenuSoundsPanel;
- (void)presentMirrorPanel;
- (void)presentFPSPanel;
- (void)presentInterruptAudioPanel;
- (void)presentConfirmationsPanel;
- (void)presentHapticsPanel;
- (void)presentLANPanel;
- (UIView *)panelHostView;
@end

@implementation NESSettingsPageView {
    // 批次四十一：第一排 8 枚功能项（本批次仅「自动存档」接功能，其余 7 枚只放图标）
    NSMutableArray<UIView *> *_featurePills;
    // 固定在末尾的 3 枚，顺序不可变：导出日志 → 日志位置 → 版本信息
    NSMutableArray<UIView *> *_tailPills;
    NESSettingsTileView *_autoSaveTile;
    // 批次57：按键皮肤入口
    NESSettingsTileView *_skinTile;
    // v1.6.8：主题 / 皮肤横向滑动卡片栏（设置页整体纵向滚动，所有选项可达可选）
    UILabel *_themeRailTitle;
    UILabel *_skinRailTitle;
    UIScrollView *_themeRail;
    UIScrollView *_skinRail;
    NSMutableArray<NESSettingsChoiceCard *> *_themeCards;
    NSMutableArray<NESSettingsChoiceCard *> *_skinCards;
    UILabel *_openingRailTitle;
    UIScrollView *_openingRail;
    NSMutableArray<NESSettingsChoiceCard *> *_openingCards;
    CGFloat _themeNight;
    BOOL _dialogNight;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.scrollEnabled = YES;
    self.alwaysBounceVertical = YES;
    self.showsVerticalScrollIndicator = NO;
    self.backgroundColor = [UIColor clearColor];
    self.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.contentInset = UIEdgeInsetsZero;
    self.scrollIndicatorInsets = UIEdgeInsetsZero;

    _featurePills = [NSMutableArray array];
    _tailPills = [NSMutableArray array];
    _themeNight = 0.0;
    _dialogNight = NO;

    __weak typeof(self) weakSelf = self;

    // 功能项顺序沿用素材目录，保留素材与现有布局不变
    NSArray<NSArray<NSString *> *> *featureSpecs = @[
        @[@"停止所有音效", @"settings_sfxoff"],
        @[@"双人游戏",     @"settings_twoplayer"],
        @[@"屏幕镜像",     @"settings_mirror"],
        @[@"帧率显示",     @"settings_fps"],
        @[@"暂停其他音频", @"settings_audiopause"],
        @[@"自动存档",     @"settings_autosave"],
        @[@"确认提示",     @"settings_restart"],
        @[@"震动开关",     @"settings_vibrate"],
    ];
    for (NSArray<NSString *> *spec in featureSpecs) {
        NESSettingsTileView *tile = [[NESSettingsTileView alloc] initWithTitle:spec[0]
                                                                          icon:spec[1]
                                                                      tappable:YES];
        [self addSubview:tile];
        [_featurePills addObject:tile];
    }

    // 自动存档：读写 nespad.autosave 并广播给游戏内面板；
    // 批次58 起点击不再直接翻转，改为弹自绘磨砂玻璃面板二次确认
    _autoSaveTile = (NESSettingsTileView *)_featurePills[5];
    _autoSaveTile.onTap = ^{ [weakSelf presentAutoSavePanel]; };
    [self refreshAutoSaveState];

    ((NESSettingsTileView *)_featurePills[0]).onTap = ^{ [weakSelf presentMenuSoundsPanel]; };
    ((NESSettingsTileView *)_featurePills[1]).onTap = ^{ [weakSelf presentLANPanel]; };
    ((NESSettingsTileView *)_featurePills[2]).onTap = ^{ [weakSelf presentMirrorPanel]; };
    ((NESSettingsTileView *)_featurePills[3]).onTap = ^{ [weakSelf presentFPSPanel]; };
    ((NESSettingsTileView *)_featurePills[4]).onTap = ^{ [weakSelf presentInterruptAudioPanel]; };
    ((NESSettingsTileView *)_featurePills[6]).onTap = ^{ [weakSelf presentConfirmationsPanel]; };
    ((NESSettingsTileView *)_featurePills[7]).onTap = ^{ [weakSelf presentHapticsPanel]; };

    // v1.6.9：主题切换/按键皮肤图标已删，只保留下方左右滑动卡片选择

    // 第二排 3 枚尾部项，保持原先「导出日志 → 日志位置 → 版本信息」的连续性
    NESSettingsTileView *exportTile = [[NESSettingsTileView alloc] initWithTitle:@"导出日志"
                                                                            icon:@"settings_exportlog"
                                                                        tappable:YES];
    exportTile.onTap = ^{
        if (weakSelf.onExportLog) weakSelf.onExportLog();
    };
    [self addSubview:exportTile];
    [_tailPills addObject:exportTile];

    NESSettingsTileView *pathTile = [[NESSettingsTileView alloc] initWithTitle:@"日志位置"
                                                                          icon:@"settings_logpath"
                                                                      tappable:YES];
    pathTile.onTap = ^{
        if (weakSelf.onShowLogPath) weakSelf.onShowLogPath();
    };
    [self addSubview:pathTile];
    [_tailPills addObject:pathTile];

    // 批次五十九：图块不再显示版本号小字，改由点开的弹层读取（此处无需再取 Info.plist）
    NESSettingsTileView *versionTile = [[NESSettingsTileView alloc] initWithTitle:@"版本信息"
                                                                             icon:@"settings_version"
                                                                         tappable:YES];
    // 卡片放不下整句「版本 x.x.x（Build xx）」，把版本号降为副标题
    // 批次五十九：按要求去掉图标下方小字（版本号改到点开后的弹层里看）
    [versionTile setSubtitle:@"" highlighted:NO];
    // 批次58：点击弹同款自绘磨砂玻璃面板，展示版本、皮肤包版本与项目说明
    versionTile.onTap = ^{ [weakSelf presentVersionPanel]; };
    [self addSubview:versionTile];
    [_tailPills addObject:versionTile];

    // v1.6.8：主题选择 + 按键皮肤选择改横向滑动卡片栏（预览图+名称），
    // 不再弹纵向列表（旧列表在横屏下下方选项够不着）。选择持久化与即时生效保持不变。
    _themeCards = [NSMutableArray array];
    _skinCards = [NSMutableArray array];
    _themeRailTitle = [self makeRailTitle:@"主题切换（横向滑动选择）"];
    _skinRailTitle = [self makeRailTitle:@"按键皮肤（横向滑动选择）"];
    _themeRail = [self makeRail];
    _skinRail = [self makeRail];
    NSArray<NSString *> *themeNames = NESThemeNames();
    for (NSInteger i = 0; i < (NSInteger)themeNames.count; i++) {
        UIImage *preview = [self previewImageNamed:NESThemeBackgroundName(i, NO)];
        NESSettingsChoiceCard *card = [[NESSettingsChoiceCard alloc] initWithTitle:themeNames[(NSUInteger)i]
                                                                             image:preview];
        NSInteger idx = i;
        card.onTap = ^{ [weakSelf selectThemeIndex:idx]; };
        [_themeRail addSubview:card];
        [_themeCards addObject:card];
    }
    NSArray<NSString *> *skinKeys = [PadSkin allKeys];
    for (NSString *key in skinKeys) {
        UIImage *preview = [self previewImageNamed:[NSString stringWithFormat:@"skin_%@_btn_a", key]];
        NESSettingsChoiceCard *card = [[NESSettingsChoiceCard alloc]
            initWithTitle:[PadSkin displayNameForKey:key] image:preview];
        NSString *skinKey = key;
        card.onTap = ^{ [weakSelf applySkinKey:skinKey]; [weakSelf refreshChoiceSelection]; };
        [_skinRail addSubview:card];
        [_skinCards addObject:card];
    }
    _openingCards = [NSMutableArray array];
    _openingRailTitle = [self makeRailTitle:@"开场动画（横向滑动选择）"];
    _openingRail = [self makeRail];
    NSArray<NSString *> *openingPreviews = @[@"theme_space", @"theme_arcade", @"card_shell",
                                             @"menu_bg_day", @"skin_macaron_btn_a", @"logo_pad_red_front"];
    NSArray<NSString *> *openingNames = [NESOpeningStyle names];
    for (NSInteger i = 0; i < (NSInteger)openingNames.count; i++) {
        UIImage *preview = [self previewImageNamed:openingPreviews[(NSUInteger)i]];
        NESSettingsChoiceCard *card = [[NESSettingsChoiceCard alloc] initWithTitle:openingNames[(NSUInteger)i]
                                                                             image:preview];
        NSInteger idx = i;
        card.onTap = ^{
            [NESOpeningStyle setCurrentIndex:idx];
            [weakSelf refreshChoiceSelection];
            if (idx != 3) {
                [NESOpeningOverlayView playStyle:idx inView:[weakSelf panelHostView] completion:^{}];
            } else {
                [NESOpeningOverlayView playSoundForStyle:3];
            }
        };
        [_openingRail addSubview:card];
        [_openingCards addObject:card];
    }
    [self refreshChoiceSelection];

    return self;
}

- (UILabel *)makeRailTitle:(NSString *)text {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
    label.textColor = MenuThemeInk(0.0);
    label.backgroundColor = [UIColor clearColor];
    [self addSubview:label];
    return label;
}

- (UIScrollView *)makeRail {
    UIScrollView *rail = [[UIScrollView alloc] initWithFrame:CGRectZero];
    rail.showsHorizontalScrollIndicator = NO;
    rail.showsVerticalScrollIndicator = NO;
    rail.alwaysBounceHorizontal = YES;
    rail.alwaysBounceVertical = NO;
    rail.backgroundColor = [UIColor clearColor];
    rail.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self addSubview:rail];
    return rail;
}

- (UIImage *)previewImageNamed:(NSString *)name {
    UIImage *img = [UIImage imageNamed:name];
    if (img) return img;
    for (NSString *ext in @[@"png", @"jpg", @"jpeg"]) {
        NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
        if (path) {
            img = [UIImage imageWithContentsOfFile:path];
            if (img) return img;
        }
    }
    return nil;
}

- (void)refreshChoiceSelection {
    NSInteger curTheme = NESCurrentThemeIndex();
    for (NSInteger i = 0; i < (NSInteger)_themeCards.count; i++) {
        _themeCards[(NSUInteger)i].selectedState = (i == curTheme);
    }
    NSArray<NSString *> *keys = [PadSkin allKeys];
    NSString *current = [PadSkin currentKey];
    for (NSInteger i = 0; i < (NSInteger)_skinCards.count && i < (NSInteger)keys.count; i++) {
        _skinCards[(NSUInteger)i].selectedState = [keys[(NSUInteger)i] isEqualToString:current];
    }
    NSInteger curOpening = [NESOpeningStyle currentIndex];
    for (NSInteger i = 0; i < (NSInteger)_openingCards.count; i++) {
        _openingCards[(NSUInteger)i].selectedState = (i == curOpening);
    }
}

- (void)selectThemeIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)NESThemeNames().count) return;
    [[NSUserDefaults standardUserDefaults] setInteger:index forKey:kNESThemeStyleDefaultsKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:kNESThemeStyleDidChangeNotification object:nil];
    [self refreshChoiceSelection];
    NESHapticImpact(UIImpactFeedbackStyleLight);
}

// 缺省视为已开启，与 PlayViewController 里「键不存在即 YES」保持一致
- (BOOL)autoSaveEnabled {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kSettingsAutoSaveKey] == nil) return YES;
    return [defaults boolForKey:kSettingsAutoSaveKey];
}

- (void)refreshAutoSaveState {
    BOOL on = [self autoSaveEnabled];
    (void)on;   // 批次五十九：小字已去掉，状态改在弹层里读
    // 批次五十九：去掉图标下方小字，状态读在弹层里
    [_autoSaveTile setSubtitle:@"" highlighted:NO];
}

- (void)toggleAutoSave {
    [self applyAutoSaveEnabled:![self autoSaveEnabled]];
}

/// 落库 + 刷新卡片 + 广播给游戏内面板；面板上确认「开启/关闭」后走这里
- (void)applyAutoSaveEnabled:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kSettingsAutoSaveKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self refreshAutoSaveState];
    [[NSNotificationCenter defaultCenter] postNotificationName:kNESPrefAutoSaveDidChangeNotification object:nil];

    NESHapticImpact(UIImpactFeedbackStyleLight);
}

/// 面板宿主：设置页是 UIScrollView 的子视图，弹层一律挂到承载它的控制器视图上，
/// 免得跟着滚动、被滚动区裁切
- (UIView *)panelHostView {
    UIViewController *host = [self padSkinPresenter];
    UIView *hostView = host.view ?: self.window;
    return hostView ?: self;
}

/// 批次58：自动存档改弹自绘磨砂玻璃面板（显示当前状态 + 开启/关闭/取消）
- (void)presentThemePicker {
    // v1.6.8：不再弹纵向列表，滚动设置页到主题横向卡片栏
    [self refreshChoiceSelection];
    [self scrollRectToVisible:CGRectInset(_themeRailTitle.frame, 0.0, -8.0) animated:YES];
}

- (void)presentAutoSavePanel {
    BOOL on = [self autoSaveEnabled];
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentOptionsInView:[self panelHostView]
                                        title:@"自动存档"
                                         note:(on ? @"当前状态：已开启" : @"当前状态：已关闭")
                                        night:(_dialogNight ? 1.0 : 0.0)
                                      options:@[@"开启", @"关闭"]
                                     selected:(on ? 0 : 1)
                                     onSelect:^(NSInteger index) {
        [weakSelf applyAutoSaveEnabled:(index == 0)];
    }];
}

- (void)presentMenuSoundsPanel {
    BOOL on = NESMenuSoundsEnabled();
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentOptionsInView:[self panelHostView]
                                        title:@"停止所有音效"
                                         note:@"菜单动效音效开关，游戏声音不受影响"
                                        night:(_dialogNight ? 1.0 : 0.0)
                                      options:@[@"打开", @"关闭"]
                                     selected:(on ? 0 : 1)
                                     onSelect:^(NSInteger index) {
        BOOL enabled = (index == 0);
        NESSetMenuSoundsEnabled(enabled);
        if (!enabled) [MenuSoundPlayer stopAll];
        (void)weakSelf;
    }];
}

- (void)presentMirrorPanel {
    [NESActionLog logAction:@"设置" identifier:nil title:@"屏幕镜像" detail:@"打开系统控制中心选择屏幕镜像设备"]; 
    [NESGlassConfirmView presentNoticeInView:[self panelHostView]
                                       title:@"屏幕镜像"
                                        note:@"打开控制中心，选择屏幕镜像设备"
                                       night:(_dialogNight ? 1.0 : 0.0)
                                 buttonTitle:@"知道了"];
}

- (void)presentFPSPanel {
    BOOL on = NESFPSVisible();
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentOptionsInView:[self panelHostView]
                                        title:@"帧率显示"
                                         note:@"游戏右上角显示实时帧率"
                                        night:(_dialogNight ? 1.0 : 0.0)
                                      options:@[@"打开", @"关闭"]
                                     selected:(on ? 0 : 1)
                                     onSelect:^(NSInteger index) {
        NESSetFPSVisible(index == 0);
        (void)weakSelf;
    }];
}

- (void)presentInterruptAudioPanel {
    BOOL on = NESInterruptsOtherAudio();
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentOptionsInView:[self panelHostView]
                                        title:@"暂停其他音频"
                                         note:@"打开 App 时暂停其他音乐"
                                        night:(_dialogNight ? 1.0 : 0.0)
                                      options:@[@"打开", @"关闭"]
                                     selected:(on ? 0 : 1)
                                     onSelect:^(NSInteger index) {
        NESSetInterruptsOtherAudio(index == 0);
        (void)weakSelf;
    }];
}

- (void)presentConfirmationsPanel {
    BOOL on = NESConfirmationsEnabled();
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentOptionsInView:[self panelHostView]
                                        title:@"确认提示"
                                         note:@"删除和清除操作是否二次确认"
                                        night:(_dialogNight ? 1.0 : 0.0)
                                      options:@[@"打开", @"关闭"]
                                     selected:(on ? 0 : 1)
                                     onSelect:^(NSInteger index) {
        NESSetConfirmationsEnabled(index == 0);
        (void)weakSelf;
    }];
}

- (void)presentHapticsPanel {
    BOOL on = NESHapticsEnabled();
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentOptionsInView:[self panelHostView]
                                        title:@"震动开关"
                                         note:@"页面和虚拟按键反馈，摇杆不震动"
                                        night:(_dialogNight ? 1.0 : 0.0)
                                      options:@[@"打开", @"关闭"]
                                     selected:(on ? 0 : 1)
                                     onSelect:^(NSInteger index) {
        NESSetHapticsEnabled(index == 0);
        (void)weakSelf;
    }];
}

- (void)presentLANPanel {
    [NESLANPanelView presentInView:[self panelHostView] night:(_dialogNight ? 1.0 : 0.0)];
}

/// 批次58：版本信息弹同款面板：版本号 + 皮肤包版本 + 一行项目说明
- (void)presentVersionPanel {
    NSString *version = [[NSBundle mainBundle] infoDictionary][@"CFBundleShortVersionString"];
    NSString *build = [[NSBundle mainBundle] infoDictionary][@"CFBundleVersion"];
    if (![version isKindOfClass:[NSString class]] || version.length == 0) version = @"-";
    if (![build isKindOfClass:[NSString class]] || build.length == 0) build = @"-";

    NSArray<NSString *> *lines = @[
        [NSString stringWithFormat:@"v%@ (Build %@)", version, build],
        @"皮肤包 v2：塑料 / 糖果 / 玻璃 / 金属",
        @"红白机游戏合集 · iOS 内购皮肤包",
    ];
    [NESGlassConfirmView presentNoticeInView:[self panelHostView]
                                       title:@"版本信息"
                                        note:[lines componentsJoinedByString:@"\n"]
                                       night:(_dialogNight ? 1.0 : 0.0)
                                 buttonTitle:@"好"];
}

#pragma mark 批次57 按键皮肤

/// 设置页是 UIView，沿响应链找承载它的控制器来弹选择器
- (nullable UIViewController *)padSkinPresenter {
    UIResponder *responder = self;
    while (responder && ![responder isKindOfClass:[UIViewController class]]) {
        responder = [responder nextResponder];
    }
    if ([responder isKindOfClass:[UIViewController class]]) return (UIViewController *)responder;
    return self.window.rootViewController;
}

- (void)refreshSkinState {
    // 批次五十九：去掉图标下方小字，当前皮肤在弹层里以 ✓ 标出
    [_skinTile setSubtitle:@"" highlighted:NO];
}

- (void)presentSkinPicker {
    // v1.6.8：不再弹纵向列表，滚动设置页到皮肤横向卡片栏（八套全部可达可选）
    [self refreshChoiceSelection];
    [self scrollRectToVisible:CGRectInset(_skinRailTitle.frame, 0.0, -8.0) animated:YES];
}

- (void)applySkinKey:(NSString *)key {
    // 内部写 nespad.skin.key 并广播 PadSkinDidChangeNotification，游戏内手柄随即重绘
    [PadSkin setCurrentKey:key];
    [self refreshSkinState];

    NESHapticImpact(UIImpactFeedbackStyleLight);
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (W <= 0.0) return;

    // 内容列沿用其它页的 860pt 上限并居中铺满
    CGFloat sideInset = (W >= 700.0) ? 52.0 : 26.0;
    CGFloat contentW = MIN(W - sideInset * 2.0, 860.0);
    if (contentW <= 0.0) contentW = MAX(W - 24.0, 1.0);
    CGFloat leftEdge = (W - contentW) * 0.5;

    NSMutableArray<UIView *> *all = [NSMutableArray array];
    [all addObjectsFromArray:_featurePills];
    [all addObjectsFromArray:_tailPills];

    // 每排格数：内容列 ≥700（iPad）走 10 格，iPhone 横屏 8 格；
    // 格宽不足 62pt 时降到 6 格重排，防窄屏把标题压成一条
    NSInteger cols = (contentW >= 700.0) ? 10 : 8;
    CGFloat cellW = (contentW - kSettingsTileGapX * (cols - 1)) / cols;
    if (cellW < 62.0 && cols > 6) {
        cols = 6;
        cellW = (contentW - kSettingsTileGapX * (cols - 1)) / cols;
    }
    if (cellW < 1.0) cellW = 1.0;

    for (NSUInteger i = 0; i < all.count; i++) {
        NSInteger col = (NSInteger)(i % (NSUInteger)cols);
        NSInteger row = (NSInteger)(i / (NSUInteger)cols);
        CGFloat x = leftEdge + col * (cellW + kSettingsTileGapX);
        CGFloat y = kSettingsTilePadY + row * (kSettingsTileHeight + kSettingsTileGapY);
        all[i].frame = CGRectMake(round(x), round(y), round(cellW), kSettingsTileHeight);
    }

    NSInteger rows = (NSInteger)((all.count + (NSUInteger)cols - 1) / (NSUInteger)cols);
    CGFloat tilesBottom = kSettingsTilePadY + rows * kSettingsTileHeight
                        + MAX(rows - 1, 0) * kSettingsTileGapY;
    // v1.6.8：主题/皮肤横向卡片栏排在图块网格下方，设置页整体纵向滚动
    const CGFloat railTitleH = 22.0, railH = 118.0, cardW = 132.0, cardGap = 12.0;
    CGFloat y = tilesBottom + 18.0;
    _themeRailTitle.frame = CGRectMake(leftEdge + 2.0, y, contentW - 4.0, railTitleH);
    y += railTitleH + 6.0;
    _themeRail.frame = CGRectMake(leftEdge, y, contentW, railH);
    for (NSUInteger i = 0; i < _themeCards.count; i++) {
        _themeCards[i].frame = CGRectMake(i * (cardW + cardGap), 3.0, cardW, railH - 6.0);
    }
    _themeRail.contentSize = CGSizeMake(MAX(contentW, _themeCards.count * (cardW + cardGap) - cardGap), railH);
    y += railH + 18.0;
    _skinRailTitle.frame = CGRectMake(leftEdge + 2.0, y, contentW - 4.0, railTitleH);
    y += railTitleH + 6.0;
    _skinRail.frame = CGRectMake(leftEdge, y, contentW, railH);
    for (NSUInteger i = 0; i < _skinCards.count; i++) {
        _skinCards[i].frame = CGRectMake(i * (cardW + cardGap), 3.0, cardW, railH - 6.0);
    }
    _skinRail.contentSize = CGSizeMake(MAX(contentW, _skinCards.count * (cardW + cardGap) - cardGap), railH);
    y += railH + 18.0;
    _openingRailTitle.frame = CGRectMake(leftEdge + 2.0, y, contentW - 4.0, railTitleH);
    y += railTitleH + 6.0;
    _openingRail.frame = CGRectMake(leftEdge, y, contentW, railH);
    for (NSUInteger i = 0; i < _openingCards.count; i++) {
        _openingCards[i].frame = CGRectMake(i * (cardW + cardGap), 3.0, cardW, railH - 6.0);
    }
    _openingRail.contentSize = CGSizeMake(MAX(contentW, _openingCards.count * (cardW + cardGap) - cardGap), railH);
    y += railH + 20.0;
    CGFloat needed = MAX(y, H);

    CGSize target = CGSizeMake(W, needed);
    if (!CGSizeEqualToSize(self.contentSize, target)) {
        self.contentSize = target;
    }
}

- (void)applyThemeNight:(CGFloat)night {
    // v1.6.9 太空舱日间也是黑底:设置页图标文字强制按夜间亮色,否则黑字压黑底看不清
    if (NESCurrentThemeIndex() == 4) night = 1.0;
    _themeNight = night;
    for (UIView *tile in _featurePills) {
        if ([tile isKindOfClass:[NESSettingsTileView class]]) {
            [(NESSettingsTileView *)tile applyThemeNight:night];
        }
    }
    for (UIView *tile in _tailPills) {
        if ([tile isKindOfClass:[NESSettingsTileView class]]) {
            [(NESSettingsTileView *)tile applyThemeNight:night];
        }
    }
    _themeRailTitle.textColor = MenuThemeInk(night);
    _skinRailTitle.textColor = MenuThemeInk(night);
    _openingRailTitle.textColor = MenuThemeInk(night);
    for (NESSettingsChoiceCard *card in _themeCards) [card applyThemeNight:night];
    for (NESSettingsChoiceCard *card in _skinCards) [card applyThemeNight:night];
    for (NESSettingsChoiceCard *card in _openingCards) [card applyThemeNight:night];
    [self refreshChoiceSelection];
}

- (void)setDialogThemeNight:(BOOL)night {
    _dialogNight = night;
}

@end

#pragma mark - NESCategoryChip（P2 分类页：品类胶囊）

// 分类页 P2 落骨架（胶囊 + 复用卡片网格），P3 在这一版上统一接动效：
// 两端渐隐遮罩、选中自动居中、换类逐张淡入、胶囊按压回弹、真帧时基并入全库唯一 displaylink。
// 动效参数全部集中在下面这组常量里，日后调手感只动这里。
static const CGFloat kCategoryBarHeight      = 56.0;   // 顶部胶囊条整高（P3：52 → 56，胶囊上下各留 11）
static const CGFloat kCategoryChipHeight     = 34.0;   // 胶囊净高（圆角取一半）
static const CGFloat kCategoryChipGap        = 10.0;   // 胶囊间距
static const CGFloat kCategoryChipInset      = 14.0;   // 胶囊内左右留白
static const CGFloat kCategoryChipTitleSize  = 13.0;   // 品类名字号
static const CGFloat kCategoryChipCountSize  = 11.0;   // 款数小字字号
static const CGFloat kCategoryGridBottomGap  = 28.0;   // 网格底部留白（末行搁板不贴底）
static const CGFloat kCategoryChipFadeWidth  = 26.0;   // 胶囊条两端渐隐宽度（内容不溢出时自动收起）
static const CGFloat kCategoryChipPressScale = 0.94;   // 胶囊按压缩放
static const NSTimeInterval kCategoryChipPressDown = 0.10;  // 按下（走向 0.94）
static const NSTimeInterval kCategoryChipPressUp   = 0.28;  // 回弹（spring 收）
static const NSTimeInterval kCategoryCenteringDuration = 0.30; // 换类自动居中
static const NSTimeInterval kCategoryEntranceStep  = 0.022; // 逐张淡入的相邻卡延迟
static const NSTimeInterval kCategoryEntranceDuration = 0.26; // 单卡淡入时长
static const NSUInteger    kCategoryEntranceMaxCount = 14;    // 首屏最多参与淡入的卡数（其后直接就位）
static const CGFloat       kCategoryEntranceRise = 8.0;       // 淡入时向上浮起的位移

/// 品类胶囊：自绘圆角底 + 一条富文本（品类名 + 款数），选中走红色药丸。
/// 不用 UIButton：iOS 15 起 contentEdgeInsets / titleEdgeInsets 已废弃，
/// 自绘 UIControl 才能把 13 颗胶囊的内边距、字号、描边一次咬死，也不会出废弃告警。
@interface NESCategoryChip : UIControl
- (void)setCategoryName:(NSString *)name
                  count:(NSUInteger)count
               selected:(BOOL)selected
                  night:(CGFloat)night;
- (CGSize)fittingSize;
@end

@implementation NESCategoryChip {
    UILabel *_label;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];

    _label = [[UILabel alloc] initWithFrame:CGRectZero];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.numberOfLines = 1;
    _label.userInteractionEnabled = NO;
    _label.backgroundColor = [UIColor clearColor];
    [self addSubview:_label];

    self.layer.cornerRadius = kCategoryChipHeight * 0.5;
    self.layer.borderWidth = 1.0;
    self.layer.masksToBounds = YES;

    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];

    // P3：按下缩到 0.94 并压不透明度，松手走 spring 回弹。
    // BeginFromCurrentState 保证横向滚动途中手指划过胶囊时不会排队一串动画；
    // 缩放用 transform 而不是改 frame，布局里那套 x/宽度计算完全不受影响
    [UIView animateWithDuration:(highlighted ? kCategoryChipPressDown : kCategoryChipPressUp)
                          delay:0.0
         usingSpringWithDamping:(highlighted ? 1.0 : 0.55)
          initialSpringVelocity:(highlighted ? 0.0 : 0.6)
                        options:(UIViewAnimationOptionBeginFromCurrentState |
                                 UIViewAnimationOptionAllowUserInteraction |
                                 UIViewAnimationOptionCurveEaseOut)
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(kCategoryChipPressScale,
                                                                  kCategoryChipPressScale)
                                     : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.90 : 1.0;
    } completion:nil];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = CGRectGetHeight(self.bounds) * 0.5;
    _label.frame = CGRectInset(self.bounds, kCategoryChipInset, 0.0);
}

- (void)setCategoryName:(NSString *)name
                  count:(NSUInteger)count
               selected:(BOOL)selected
                  night:(CGFloat)night {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;

    UIColor *nameColor  = selected ? [UIColor colorWithWhite:1.0 alpha:0.98] : MenuThemeInk(night);
    UIColor *countColor = selected ? [UIColor colorWithWhite:1.0 alpha:0.70]
                                   : [MenuThemeSubInk(night) colorWithAlphaComponent:0.88];

    NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
        initWithString:(name ?: @"")
            attributes:@{NSForegroundColorAttributeName: nameColor,
                         NSFontAttributeName: [UIFont systemFontOfSize:kCategoryChipTitleSize
                                                                weight:UIFontWeightSemibold]}];
    // 款数用等宽数字单独降一档，13 颗胶囊的右内边距看起来才是齐的
    [text appendAttributedString:[[NSAttributedString alloc]
        initWithString:[NSString stringWithFormat:@" %lu", (unsigned long)count]
            attributes:@{NSForegroundColorAttributeName: countColor,
                         NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:kCategoryChipCountSize
                                                                               weight:UIFontWeightSemibold]}]];
    _label.attributedText = text;

    self.backgroundColor = selected
        ? [MenuAccentRed() colorWithAlphaComponent:0.94]
        : MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.60],
                        [UIColor colorWithWhite:0.06 alpha:0.46], night);
    self.layer.borderColor = (selected
        ? [UIColor colorWithWhite:1.0 alpha:0.52]
        : MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.82],
                        [UIColor colorWithWhite:1.0 alpha:0.16], night)).CGColor;

    self.accessibilityLabel = [NSString stringWithFormat:@"%@，%lu 款", name ?: @"", (unsigned long)count];
    self.accessibilityTraits = UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);

    [self setNeedsLayout];
}

- (CGSize)fittingSize {
    CGSize text = [_label sizeThatFits:CGSizeMake(CGFLOAT_MAX, kCategoryChipHeight)];
    return CGSizeMake(ceil(text.width) + kCategoryChipInset * 2.0, kCategoryChipHeight);
}

@end

@interface NESChipScrollView : UIScrollView @end
@implementation NESChipScrollView
- (BOOL)touchesShouldCancelInContentView:(UIView *)view { return YES; } // Build97 胶囊上起手也能左右拖
@end
#pragma mark - NESCategoryPageView（P2 分类页：品类胶囊 + 卡片网格）

/// 分类页骨架。三件事：
/// 1. 顶部一排品类胶囊，横向滚动，按该品类款数降序；款数为 0 的品类不上屏（不摆空胶囊）；
/// 2. 下方展开区不另起一套卡片，直接复用库页的 GameCell 与 5 列网格口径，
///    点卡片进游戏、长按出同一套玻璃菜单（快速读档 / 收藏），行为与库页一致；
/// 3. 页面实例常驻 _pageViews，切页与进出游戏后选中品类、该品类内的滚动位置都原样保持。
/// 规格里明确「不保留全部胶囊」，所以选中态一定落在某一个具体品类上。
@interface NESCategoryPageView : UIView <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout>

@property (nonatomic, copy) void (^onOpenIdentifier)(NSString *identifier);
@property (nonatomic, copy) void (^onLongPressIdentifier)(NSString *identifier);
/// P3：分类页网格自己的滚动节奏要喂回菜单页那唯一的 CADisplayLink 时基——
/// 滚动中停播、停稳 150 ms 后再开播，与库页同一套手感，免得两页一个动一个不动
@property (nonatomic, copy) void (^onGridScrollBegan)(void);
@property (nonatomic, copy) void (^onGridScrollSettled)(void);

- (void)reloadWithGames:(NSArray<NSDictionary *> *)games
              favorites:(NSSet<NSString *> *)favorites
                  night:(CGFloat)night;

- (void)applyThemeNight:(CGFloat)night;
- (void)refreshFavoriteMarksWithFavorites:(NSSet<NSString *> *)favorites;

/// 真帧动效：由菜单页共享时基按帧喂时间进来（t 为共享时间轴秒数）；
/// stop 用于切页 / 进游戏 / 开始拖动时立刻停住静态帧
- (void)updateFrameEffectsAtTime:(CFTimeInterval)t;
- (void)stopFrameEffects;

/// 收藏动效起飞点：按 id 取当前可见格子，取不到返回 nil
- (GameCell *)visibleCellForIdentifier:(NSString *)identifier;

@end

@interface NESCategoryPageView ()
- (NSArray<NSDictionary *> *)sectionsFromGames:(NSArray<NSDictionary *> *)games;
- (BOOL)sections:(NSArray<NSDictionary *> *)lhs isSameAsSections:(NSArray<NSDictionary *> *)rhs;
- (void)rebuildChips;
- (void)applyChipStyles;
- (void)applyGamesForSelectedCategory;
- (void)layoutChipsWithinWidth:(CGFloat)width;
- (void)layoutGridItemSize;
- (NSString *)identifierAtIndexPath:(NSIndexPath *)indexPath;
- (void)handleChipTap:(NESCategoryChip *)sender;
- (void)handleGridLongPress:(UILongPressGestureRecognizer *)gesture;
- (NSUInteger)indexOfSelectedCategory;
- (void)scrollSelectedChipToCenterAnimated:(BOOL)animated;
- (void)setChipFadeMaskFullyOpaque;
- (void)updateChipFadeMask;
- (void)playGridEntranceAnimation;
@end

@implementation NESCategoryPageView {
    UIScrollView *_chipScroll;
    UICollectionView *_grid;
    NSMutableArray<NESCategoryChip *> *_chips;
    NSArray<NSDictionary *> *_sections;      // 每项 @{@"name": 品类名, @"games": 该品类全部游戏}，已按款数降序
    NSArray<NSDictionary *> *_visibleGames;  // 当前选中品类下的游戏（网格的唯一数据源）
    NSSet<NSString *> *_favorites;
    NSString *_selectedName;
    CGFloat _night;
    CAGradientLayer *_chipFadeMask;          // P3：胶囊条两端渐隐（挂在 _chipScroll.layer.mask）
    BOOL _frameEffectsActive;                // 当前这屏卡片是否已开播真帧
    BOOL _needsEntranceAnimation;            // 下一屏卡片是否要重放逐张淡入
    BOOL _needsChipCentering;                // 胶囊刚重建过，下一次布局要把选中那颗滚回中间
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.clipsToBounds = YES;

    _night = 0.0;
    _chips = [NSMutableArray array];
    _sections = @[];
    _visibleGames = @[];
    _favorites = [NSSet set];
    _selectedName = nil;
    _frameEffectsActive = NO;
    _needsEntranceAnimation = NO;

    _chipScroll = [[NESChipScrollView alloc] initWithFrame:CGRectZero]; _chipScroll.canCancelContentTouches = YES;
    _chipScroll.backgroundColor = [UIColor clearColor];
    _chipScroll.showsHorizontalScrollIndicator = NO;
    _chipScroll.showsVerticalScrollIndicator = NO;
    _chipScroll.alwaysBounceHorizontal = YES;
    // 胶囊点下去要立刻响应，别被 scroll 的点击延迟吃掉（与收藏页标题行同一处理）
    _chipScroll.delaysContentTouches = NO;
    // P3：自己当 delegate，只为了拿 scrollViewDidScroll 收放两端渐隐
    _chipScroll.delegate = self;
    [self addSubview:_chipScroll];

    // P3：两端渐隐遮罩。放在 mask 上而不是盖一层底色，胶囊滚到端口时是「淡出」而不是被一块色块切掉，
    // 日间夜间都不用换遮罩颜色，也不会在日夜插值过程中露出色差
    _chipFadeMask = [CAGradientLayer layer];
    _chipFadeMask.startPoint = CGPointMake(0.0, 0.5);
    _chipFadeMask.endPoint = CGPointMake(1.0, 0.5);
    _chipFadeMask.colors = @[(id)[UIColor clearColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor clearColor].CGColor];
    _chipFadeMask.locations = @[@0.0, @0.0, @1.0, @1.0];
        _chipFadeMask.hidden = NO;   // 批次三十：mask 一旦 hidden，整条胶囊会被裁空（iPad 横屏就踩这个坑），初始必须可见
    _chipScroll.layer.mask = _chipFadeMask;

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.scrollDirection = UICollectionViewScrollDirectionVertical;
    layout.minimumInteritemSpacing = kGridColumnGap;
    layout.minimumLineSpacing = kGridRowGap;
    layout.sectionInset = UIEdgeInsetsMake(0.0, 0.0, kCategoryGridBottomGap, 0.0);

    _grid = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    _grid.backgroundColor = [UIColor clearColor];
    _grid.alwaysBounceVertical = YES;
    _grid.showsVerticalScrollIndicator = YES;
    _grid.dataSource = self;
    _grid.delegate = self;
    _grid.delaysContentTouches = NO;
    [_grid registerClass:[GameCell class] forCellWithReuseIdentifier:@"GameCell"];
    [self addSubview:_grid];


    return self;
}

#pragma mark 数据

- (void)reloadWithGames:(NSArray<NSDictionary *> *)games
              favorites:(NSSet<NSString *> *)favorites
                  night:(CGFloat)night {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;
    _night = night;
    _favorites = favorites ? [favorites copy] : [NSSet set];

    NSArray<NSDictionary *> *sections = [self sectionsFromGames:games];

    // 品类名单与款数都没变就只刷样式与网格，不重建胶囊：
    // 进游戏回来、来回切标签都会走 reload，反复拆装胶囊会把横向滚动位置吃掉
    BOOL sectionsChanged = ![self sections:sections isSameAsSections:_sections];
    if (!sectionsChanged) {
        [self applyChipStyles];
    } else {
        _sections = sections;

        // 选中品类还在就留着（规格：切页与进出游戏后筛选状态保持），
        // 只有在库里不再存在时才回落到款数最多的一类
        BOOL stillThere = NO;
        for (NSDictionary *section in _sections) {
            if (_selectedName.length > 0 && [section[@"name"] isEqual:_selectedName]) {
                stillThere = YES;
                break;
            }
        }
        if (!stillThere) {
            _selectedName = (_sections.count > 0) ? [_sections.firstObject[@"name"] copy] : nil;
        }
        [self rebuildChips];
    }

    [self applyGamesForSelectedCategory];

    // P3：只有「换了一屏内容」才重放逐张淡入。切页回来、收藏变动这类 reload 保持原样，
    // 否则每切一次标签整屏卡片就再飘一遍，反而像卡顿
    if (sectionsChanged) _needsEntranceAnimation = YES;

    [_grid reloadData];
    [self setNeedsLayout];
}

/// 按 roms.json 的 type 字段聚合（该字段就是总表「游戏类型」列的中文品类名）。
/// id 为空或不是字典的条目直接跳过——与 loadGameIndex 建 _gameIndexById 的那道过滤同一条口径，
/// 脏数据不进修分类页；type 缺失的老数据兜到「未分类」，不会把游戏吞掉
- (NSArray<NSDictionary *> *)sectionsFromGames:(NSArray<NSDictionary *> *)games {
    NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *bucket = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *firstSeen = [NSMutableArray array];

    for (NSDictionary *game in games) {
        if (![game isKindOfClass:[NSDictionary class]]) continue;
        id ident = game[@"id"];
        if (![ident isKindOfClass:[NSString class]] || ((NSString *)ident).length == 0) continue;

        id rawType = game[@"type"];
        NSString *name = ([rawType isKindOfClass:[NSString class]] && ((NSString *)rawType).length > 0)
            ? (NSString *)rawType
            : @"未分类";

        NSMutableArray<NSDictionary *> *list = bucket[name];
        if (!list) {
            list = [NSMutableArray array];
            bucket[name] = list;
            [firstSeen addObject:name];
        }
        [list addObject:game];
    }

    NSMutableArray<NSDictionary *> *sections = [NSMutableArray arrayWithCapacity:firstSeen.count];
    for (NSString *name in firstSeen) {
        [sections addObject:@{@"name": [name copy], @"games": [bucket[name] copy]}];
    }

    // 规格：品类胶囊按款数降序。同款数的按品类名升序，
    // 保证两次进入分类页看到的胶囊顺序完全一致（不依赖字典遍历顺序）
    [sections sortUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
        NSUInteger lc = [(NSArray *)lhs[@"games"] count];
        NSUInteger rc = [(NSArray *)rhs[@"games"] count];
        if (lc != rc) return (lc > rc) ? NSOrderedAscending : NSOrderedDescending;
        return [(NSString *)lhs[@"name"] compare:(NSString *)rhs[@"name"] options:NSLiteralSearch];
    }];

    return sections;
}

- (BOOL)sections:(NSArray<NSDictionary *> *)lhs isSameAsSections:(NSArray<NSDictionary *> *)rhs {
    if (lhs.count != rhs.count) return NO;
    for (NSUInteger i = 0; i < lhs.count; i++) {
        if (![lhs[i][@"name"] isEqual:rhs[i][@"name"]]) return NO;
        if ([(NSArray *)lhs[i][@"games"] count] != [(NSArray *)rhs[i][@"games"] count]) return NO;
    }
    return YES;
}

- (void)applyGamesForSelectedCategory {
    NSArray<NSDictionary *> *list = @[];
    for (NSDictionary *section in _sections) {
        if ([section[@"name"] isEqual:_selectedName]) {
            list = section[@"games"];
            break;
        }
    }
    _visibleGames = list;
}

#pragma mark 胶囊

- (void)rebuildChips {
    for (NESCategoryChip *chip in _chips) {
        [chip removeFromSuperview];
    }
    [_chips removeAllObjects];

    for (NSUInteger i = 0; i < _sections.count; i++) {
        NESCategoryChip *chip = [[NESCategoryChip alloc] initWithFrame:CGRectZero];
        chip.tag = (NSInteger)i;
        [chip addTarget:self action:@selector(handleChipTap:) forControlEvents:UIControlEventTouchUpInside];
        [_chipScroll addSubview:chip];
        [_chips addObject:chip];
    }

    [self applyChipStyles];
    // 胶囊重排过，宽高都是新的：下一次布局把选中那颗滚到中间（首次进页、库变动都走这条）
    _needsChipCentering = YES;
    [self setNeedsLayout];
}

- (void)applyChipStyles {
    for (NSUInteger i = 0; i < _chips.count; i++) {
        NSDictionary *section = (i < _sections.count) ? _sections[i] : nil;
        NSString *name = [section[@"name"] isKindOfClass:[NSString class]] ? section[@"name"] : @"未分类";
        BOOL selected = (name.length > 0 && [_selectedName isEqualToString:name]);
        [(NESCategoryChip *)_chips[i] setCategoryName:name
                                               count:[(NSArray *)section[@"games"] count]
                                            selected:selected
                                               night:_night];
    }
}

- (void)handleChipTap:(NESCategoryChip *)sender {
    NSUInteger index = (NSUInteger)sender.tag;
    if (index >= _sections.count) return;

    NSString *name = _sections[index][@"name"];
    if ([name isEqual:_selectedName]) {
        // 点同一类不重排，保住当前滚动位置；只把误滚走的胶囊滚回中间
        [self scrollSelectedChipToCenterAnimated:YES];
        return;
    }

    _selectedName = [name copy];
    [self applyChipStyles];

    // P3：换类先停住旧屏真帧，新屏淡入完再交给共享时基重启——
    // 否则新旧两屏会在淡入的 0.26 s 里各跑各的帧，观感上是「两批卡片一起动」
    [self stopFrameEffects];

    [self applyGamesForSelectedCategory];
    // 换品类是新的一屏，回顶部；下次再进来看到的还是这一屏的顶部
    [_grid setContentOffset:CGPointMake(0.0, -_grid.contentInset.top) animated:NO];
    _needsEntranceAnimation = YES;
    [_grid reloadData];
    [self setNeedsLayout];

    // 立刻布局一次再播淡入：reloadData 之后不强制 layout，visibleCells 还是上一屏的，
    // 会把动画错挂到被复用的格子上
    [_grid layoutIfNeeded];
    [self playGridEntranceAnimation];

    [self scrollSelectedChipToCenterAnimated:YES];
}

#pragma mark 布局

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect bounds = self.bounds;
    if (CGRectIsEmpty(bounds)) return;

    CGFloat barHeight = MIN(kCategoryBarHeight, bounds.size.height);

    _chipScroll.frame = CGRectMake(0.0, 0.0, bounds.size.width, barHeight);
    [self layoutChipsWithinWidth:bounds.size.width];

    _grid.frame = CGRectMake(0.0, barHeight, bounds.size.width,
                             MAX(0.0, bounds.size.height - barHeight));
    [self layoutGridItemSize];

    // 遮罩层不吃 autoresizing 也不吃约束，跟着胶囊条的 frame 手动摆
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _chipFadeMask.frame = CGRectMake(0.0, 0.0, CGRectGetWidth(_chipScroll.bounds), CGRectGetHeight(_chipScroll.bounds));
    [CATransaction commit];

    // 淡入必须等这一轮布局把格子摆完再播：摆之前 visibleCells 还是上一屏的坐标
    if (_needsEntranceAnimation) {
        _needsEntranceAnimation = NO;
        [self playGridEntranceAnimation];
    }
}

/// 胶囊从左往右排，首尾各留一个内容区内距；内容超宽就交给 _chipScroll 横滚
- (void)layoutChipsWithinWidth:(CGFloat)width {
    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.safeAreaInsets;
    }

    CGFloat startX = safe.left + kContentSideInset;
    CGFloat y = floor((kCategoryBarHeight - kCategoryChipHeight) * 0.5);
    CGFloat x = startX;

    for (NESCategoryChip *chip in _chips) {
        CGSize fit = [chip fittingSize];
        chip.frame = CGRectMake(x, y, fit.width, kCategoryChipHeight);
        x += fit.width + kCategoryChipGap;
    }

    CGFloat contentWidth = (_chips.count > 0) ? (x - kCategoryChipGap + safe.right + kContentSideInset) : 0.0;
    _chipScroll.contentSize = CGSizeMake(MAX(contentWidth, width), kCategoryBarHeight);

    // 胶囊刚重建：contentSize 现在是准的，把选中那颗滚到中间（首次进页不该把「动作」藏在屏幕外）
    if (_needsChipCentering) {
        _needsChipCentering = NO;
        [self scrollSelectedChipToCenterAnimated:NO];
    }

    [self updateChipFadeMask];
}

#pragma mark P3 动效

- (NSUInteger)indexOfSelectedCategory {
    if (_selectedName.length == 0) return NSNotFound;
    for (NSUInteger i = 0; i < _sections.count; i++) {
        NSString *name = _sections[i][@"name"];
        if ([name isKindOfClass:[NSString class]] && [name isEqualToString:_selectedName]) return i;
    }
    return NSNotFound;
}

/// 选中胶囊滚到正中：目标偏移 = 胶囊中心 - 可视宽一半，再夹到 [0, 最大偏移]。
/// 夹取这一步是关键——首尾两颗滚到头就停，不会出现「点了第一个胶囊整条还往回弹一下」的假回弹
- (void)scrollSelectedChipToCenterAnimated:(BOOL)animated {
    NSUInteger index = [self indexOfSelectedCategory];
    if (index == NSNotFound || index >= _chips.count) return;

    CGFloat visibleWidth = CGRectGetWidth(_chipScroll.bounds);
    if (visibleWidth <= 0.0) return;

    NESCategoryChip *chip = _chips[index];
    CGFloat maxOffset = MAX(0.0, _chipScroll.contentSize.width - visibleWidth);
    CGFloat target = CGRectGetMidX(chip.frame) - visibleWidth * 0.5;
    if (target < 0.0) target = 0.0;
    if (target > maxOffset) target = maxOffset;
    if (fabs(target - _chipScroll.contentOffset.x) < 0.5) return;

    if (!animated) {
        _chipScroll.contentOffset = CGPointMake(target, 0.0);
        return;
    }

    // 时长自己定（0.30 s ease-out）而不是用 setContentOffset:animated:——
    // 系统那条曲线偏慢，连着点两个品类时会追不上手
    [UIView animateWithDuration:kCategoryCenteringDuration
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseOut |
                                 UIViewAnimationOptionBeginFromCurrentState |
                                 UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self->_chipScroll.contentOffset = CGPointMake(target, 0.0);
    } completion:nil];
}

/// 两端渐隐跟着滚动位置收放：滚到最左就收掉左侧渐隐，滚到最右收掉右侧，中间两端都留。
/// 内容没溢出（一屏放得下 10 来个品类时）整块遮罩直接隐藏，首尾胶囊保持完整可读
/// 批次三十：不隐藏 mask，改为「全不透明」——mask.hidden 会把整条滚动内容（含所有胶囊）裁成空，
/// iPad 横屏一屏放得下全部品类时会走到无渐隐分支，于是胶囊全部不可见却仍可点。
- (void)setChipFadeMaskFullyOpaque {
    _chipFadeMask.hidden = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _chipFadeMask.frame = CGRectMake(0.0, 0.0, CGRectGetWidth(_chipScroll.bounds), CGRectGetHeight(_chipScroll.bounds));
    _chipFadeMask.colors = @[(id)[UIColor blackColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor blackColor].CGColor,
                             (id)[UIColor blackColor].CGColor];
    _chipFadeMask.locations = @[@0.0, @0.0, @1.0, @1.0];
    [CATransaction commit];
}

- (void)updateChipFadeMask {
    CGFloat width = CGRectGetWidth(_chipScroll.bounds);
    if (width <= 1.0) return;

    CGFloat maxOffset = _chipScroll.contentSize.width - width;
    if (maxOffset <= 1.0) {
        [self setChipFadeMaskFullyOpaque];
        return;
    }

    CGFloat offsetX = _chipScroll.contentOffset.x;
    CGFloat left = (offsetX > 0.5) ? MIN(kCategoryChipFadeWidth, width * 0.5) : 0.0;
    CGFloat right = (offsetX < maxOffset - 0.5) ? MIN(kCategoryChipFadeWidth, width * 0.5) : 0.0;
    if (left <= 0.0 && right <= 0.0) {
        [self setChipFadeMaskFullyOpaque];
        return;
    }

    _chipFadeMask.hidden = NO;
    // 恢复两端渐隐色（辅助方法里被改成过全不透明黑）
    _chipFadeMask.colors = @[(id)[UIColor clearColor].CGColor,
                           (id)[UIColor blackColor].CGColor,
                           (id)[UIColor blackColor].CGColor,
                           (id)[UIColor clearColor].CGColor];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _chipFadeMask.frame = CGRectMake(0.0, 0.0, CGRectGetWidth(_chipScroll.bounds), CGRectGetHeight(_chipScroll.bounds));
    _chipFadeMask.locations = @[@0.0,
                                @(left / width),
                                @(1.0 - right / width),
                                @1.0];
    [CATransaction commit];
}

/// 换品类后逐张淡入：按屏上顺序，每张延后 22 ms 起，浮 8 pt 就位。
/// 只覆盖首屏可见的那批（上限 kCategoryEntranceMaxCount 张），
/// 免得品类里有 400 款时排出一条几十秒的入场队列
- (void)playGridEntranceAnimation {
    NSMutableArray<NSIndexPath *> *paths = [[_grid indexPathsForVisibleItems] mutableCopy];
    if (paths.count == 0) return;

    [paths sortUsingComparator:^NSComparisonResult(NSIndexPath *lhs, NSIndexPath *rhs) {
        if (lhs.item == rhs.item) return NSOrderedSame;
        return (lhs.item < rhs.item) ? NSOrderedAscending : NSOrderedDescending;
    }];

    NSUInteger limit = MIN(paths.count, kCategoryEntranceMaxCount);
    for (NSUInteger i = 0; i < paths.count; i++) {
        UICollectionViewCell *cell = [_grid cellForItemAtIndexPath:paths[i]];
        if (!cell) continue;

        // 超出上限的卡直接就位，不参与入场（滑到它们时不该再补动画）
        if (i >= limit) {
            cell.alpha = 1.0;
            cell.transform = CGAffineTransformIdentity;
            continue;
        }

        cell.alpha = 0.0;
        cell.transform = CGAffineTransformMakeTranslation(0.0, kCategoryEntranceRise);

        [UIView animateWithDuration:kCategoryEntranceDuration
                              delay:kCategoryEntranceStep * (NSTimeInterval)i
                            options:(UIViewAnimationOptionCurveEaseOut |
                                     UIViewAnimationOptionAllowUserInteraction |
                                     UIViewAnimationOptionBeginFromCurrentState)
                         animations:^{
            cell.alpha = 1.0;
            cell.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)updateFrameEffectsAtTime:(CFTimeInterval)t {
    _frameEffectsActive = YES;
    for (UICollectionViewCell *cell in _grid.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;
        GameCell *gameCell = (GameCell *)cell;
        if (!gameCell.frameEffectsActive) [gameCell setFrameEffectsActive:YES];
        [gameCell updateFrameEffectsAtTime:t];
    }
}

- (void)stopFrameEffects {
    _frameEffectsActive = NO;
    for (UICollectionViewCell *cell in _grid.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;
        [(GameCell *)cell setFrameEffectsActive:NO];
    }
}

#pragma mark 滚动（P3：胶囊渐隐 + 网格滚动透传给共享时基）

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == _chipScroll) [self updateChipFadeMask];
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    // 只有网格的拖动才影响真帧；胶囊条横滚与卡片画面无关，不打断
    if (scrollView != _grid) return;
    [self stopFrameEffects];
    if (self.onGridScrollBegan) self.onGridScrollBegan();
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (scrollView != _grid) return;
    if (decelerate) return;
    if (self.onGridScrollSettled) self.onGridScrollSettled();
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView != _grid) return;
    if (self.onGridScrollSettled) self.onGridScrollSettled();
}

/// 网格与库页同一套口径：横屏固定 kGridColumns 列，列距 / 行距 / 卡高 / 搁板高度全部复用库页常量，
/// 左右内距同样吃 safeAreaInsets + kContentSideInset，保证切页时格子不会横向跳一下
- (void)layoutGridItemSize {
    UICollectionViewFlowLayout *layout = (UICollectionViewFlowLayout *)_grid.collectionViewLayout;
    if (![layout isKindOfClass:[UICollectionViewFlowLayout class]]) return;

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.safeAreaInsets;
    }

    UIEdgeInsets inset = UIEdgeInsetsMake(0.0,
                                          safe.left + kContentSideInset,
                                          kCategoryGridBottomGap,
                                          safe.right + kContentSideInset);
    if (!UIEdgeInsetsEqualToEdgeInsets(layout.sectionInset, inset)) {
        layout.sectionInset = inset;
    }

    CGFloat available = CGRectGetWidth(_grid.bounds) - inset.left - inset.right;
    if (available <= 0.0) return;

    CGFloat columns = (CGFloat)kGridColumns;
    CGFloat cellWidth = floor((available - layout.minimumInteritemSpacing * (columns - 1.0)) / columns);
    CGFloat availH = _grid.bounds.size.height - kGridRowGap - kCategoryGridBottomGap;
    CGFloat itemH = MIN(kGridCardHeight + kGridShelfSpace, MAX(96.0, floor(availH/2.0)));
    CGSize target = CGSizeMake(cellWidth, itemH);
    if (CGSizeEqualToSize(layout.itemSize, target)) return;

    layout.itemSize = target;
    [layout invalidateLayout];
}

#pragma mark 网格数据源

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)_visibleGames.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    GameCell *cell = (GameCell *)[collectionView dequeueReusableCellWithReuseIdentifier:@"GameCell"
                                                                          forIndexPath:indexPath];
    if (![cell isKindOfClass:[GameCell class]]) return cell;

    NSString *ident = [self identifierAtIndexPath:indexPath];
    if (ident.length == 0) return cell;

    NSDictionary *game = _visibleGames[(NSUInteger)indexPath.item];
    // 序号在分类页内从 1 重数（不是全库四位编号）：这一页只回答「本类里的第几个」
    [cell configureWithGame:game ordinal:(NSUInteger)indexPath.item hasSave:HasSaveForIdentifier(ident)];
    [cell setFavoriteMarked:[_favorites containsObject:ident]];
    [cell applyThemeNight:_night animated:NO];
    // P3：复用池里捞出来的格子可能带着上一轮入场动画的残留（alpha 0 / 位移），先抹平再谈真帧
    cell.transform = CGAffineTransformIdentity;
    if (cell.alpha < 1.0) cell.alpha = 1.0;
    // P3：真帧不再按「静态帧按住」处理，跟库页共用同一个时基——
    // 时基还没轮到这一屏时先按住静态帧，轮到后由 updateFrameEffectsAtTime: 逐帧喂时间
    [cell setFrameEffectsActive:_frameEffectsActive];
    return cell;
}

/// 离屏即释放：划出可视区的卡立刻停播，与库页同一条口径
- (void)collectionView:(UICollectionView *)collectionView
  didEndDisplayingCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    if ([cell isKindOfClass:[GameCell class]]) {
        [(GameCell *)cell setFrameEffectsActive:NO];
    }
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];

    // 长按弹层刚收起的那一秒内，抬手不算选中（与库页同一条口径，防误进游戏）
    if (CACurrentMediaTime() < gMenuSuppressSelectionUntil) return;

    NSString *ident = [self identifierAtIndexPath:indexPath];
    if (ident.length == 0) return;
    if (self.onOpenIdentifier) self.onOpenIdentifier(ident);
}

- (NSString *)identifierAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.item < 0 || (NSUInteger)indexPath.item >= _visibleGames.count) return nil;
    NSDictionary *game = _visibleGames[(NSUInteger)indexPath.item];
    id ident = [game isKindOfClass:[NSDictionary class]] ? game[@"id"] : nil;
    return [ident isKindOfClass:[NSString class]] ? (NSString *)ident : nil;
}

- (void)handleGridLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;

    CGPoint point = [gesture locationInView:_grid];
    NSIndexPath *indexPath = [_grid indexPathForItemAtPoint:point];
    NSString *ident = [self identifierAtIndexPath:indexPath];
    if (ident.length == 0) return;

    // 弹层出现后的一小段时间内不认「抬手」，与库页共用同一枚抑制标记
    gMenuSuppressSelectionUntil = CACurrentMediaTime() + 1.0;
    if (self.onLongPressIdentifier) self.onLongPressIdentifier(ident);
}

#pragma mark 收藏

/// 只刷可见卡片的星标，屏幕外的由 cellForItem 自己补——与库页 refreshFavoriteMarks 同一套做法。
/// 分类页是独立网格，库页那套遍历碰不到它，所以收藏 / 取消收藏后要单独喂一口最近的收藏集合
- (void)refreshFavoriteMarksWithFavorites:(NSSet<NSString *> *)favorites {
    _favorites = favorites ? [favorites copy] : [NSSet set];

    for (UICollectionViewCell *cell in _grid.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;

        NSIndexPath *indexPath = [_grid indexPathForCell:cell];
        NSString *ident = [self identifierAtIndexPath:indexPath];
        if (ident.length == 0) continue;

        [(GameCell *)cell setFavoriteMarked:[_favorites containsObject:ident]];
    }
}

/// 收藏动效起飞点：按 id 找当前可见格子
- (GameCell *)visibleCellForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return nil;

    for (UICollectionViewCell *cell in _grid.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;

        NSIndexPath *indexPath = [_grid indexPathForCell:cell];
        NSString *ident = [self identifierAtIndexPath:indexPath];
        if (ident.length == 0) continue;
        if ([ident isEqualToString:identifier]) return (GameCell *)cell;
    }
    return nil;
}

#pragma mark 主题

- (void)applyThemeNight:(CGFloat)night {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;
    _night = night;

    [self applyChipStyles];
    _grid.indicatorStyle = (night > 0.5) ? UIScrollViewIndicatorStyleWhite
                                         : UIScrollViewIndicatorStyleBlack;
    for (UICollectionViewCell *cell in _grid.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;
        [(GameCell *)cell applyThemeNight:night animated:YES];
    }
}

@end

#pragma mark - MenuLampControl（批次三：灯本身就是开关）

/// 日夜开关就是画面里那盏灯本身，不加任何额外按钮。
/// 命中区直接盖在底图灯架（3840×1600 原图上的长方形灯管架）位置，控件本身全透明，
/// 只有一圈极淡描边作可点提示：常态隐形，按下提亮，切换后呼吸两次即消失。
@interface MenuLampControl : UIControl
@property (nonatomic, strong) UIView *hintView;
@property (nonatomic, assign) CGFloat themeNight;
- (void)applyThemeNight:(CGFloat)night;
- (void)playHint;
@end

@implementation MenuLampControl

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    self.accessibilityLabel = @"电灯";
    self.accessibilityHint = @"点一下切换夜间与日间主题";
    self.accessibilityTraits = UIAccessibilityTraitButton;

    _hintView = [[UIView alloc] initWithFrame:CGRectZero];
    _hintView.userInteractionEnabled = NO;
    _hintView.backgroundColor = [UIColor clearColor];
    _hintView.layer.cornerRadius = 10.0;
    _hintView.layer.borderWidth = 1.0;
    _hintView.layer.borderColor = [UIColor colorWithWhite:0.85 alpha:0.20].CGColor;
    _hintView.layer.opacity = 0.0;   // 常态隐形，避免画面上多出一个框
    [self addSubview:_hintView];

    [self applyThemeNight:0.0];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // 批次三十：提示框往外让 6pt 并跟着控件高度收圆角，避免边框压到灯管上变成一圈黄线
    _hintView.frame = CGRectInset(self.bounds, 6.0, 6.0);
    _hintView.layer.cornerRadius = MIN(10.0, CGRectGetHeight(_hintView.bounds) * 0.35);
}

/// 描边颜色：日间深灰淡描、夜间中性白淡描（不再用暖金，否则灯管外圈会出现一圈黄框）
- (void)applyThemeNight:(CGFloat)night {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;
    _themeNight = night;
    // 批次三十：夜间描边不再用暖金（iPad 上灯管外围会出现一圈黄框），统一中性白淡描边
    _hintView.layer.borderColor = MenuLerpColor([UIColor colorWithWhite:0.28 alpha:0.18],
                                                 [UIColor colorWithWhite:1.0 alpha:0.26],
                                                 night).CGColor;
}

/// 切换后呼吸两次，告诉用户"这里能点"，然后自己淡回去，不常驻
- (void)playHint {
    _hintView.layer.opacity = 0.0;
    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    anim.fromValue = @0.0;
    anim.toValue = @1.0;
    anim.duration = 0.85;
    anim.autoreverses = YES;
    anim.repeatCount = 2;
    anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [_hintView.layer addAnimation:anim forKey:@"nes.lamp.hint"];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    _hintView.layer.opacity = highlighted ? 0.45 : 0.0;
}

@end

#pragma mark - MenuGlassDoorView（S4 单扇玻璃门板）

typedef NS_ENUM(NSInteger, MenuDoorSide) {
    MenuDoorSideLeft = 0,
    MenuDoorSideRight
};

#pragma mark - 批次五：液态玻璃折射核心（SDF 位移 + 边缘高光）

/// 圆角矩形有符号距离：p 为相对矩形中心的偏移，half 为半宽高，r 为圆角半径。
/// p 在矩形内部时返回负值（越小越靠中心），外部返回正值。与仓库 refractionMap.ts 里的 sdBox 同构。
static CGFloat MenuSdRoundedBox(CGPoint p, CGSize half, CGFloat r) {
    CGFloat qx = fabs(p.x) - MAX(half.width  - r, 0.0);
    CGFloat qy = fabs(p.y) - MAX(half.height - r, 0.0);
    CGFloat ax = MAX(qx, 0.0);
    CGFloat ay = MAX(qy, 0.0);
    return sqrt(ax * ax + ay * ay) + MIN(MAX(qx, qy), 0.0) - r;
}

static inline CGFloat MenuSmooth01(CGFloat x) {
    if (x <= 0.0) return 0.0;
    if (x >= 1.0) return 1.0;
    return x * x * (3.0 - 2.0 * x);
}

static inline BOOL MenuRectNearlyEqual(CGRect a, CGRect b) {
    return fabs(a.origin.x - b.origin.x) < 0.5 &&
           fabs(a.origin.y - b.origin.y) < 0.5 &&
           fabs(a.size.width - b.size.width) < 0.5 &&
           fabs(a.size.height - b.size.height) < 0.5;
}

/// contentMode = scaleAspectFill 时，图像在 viewSize 内的实际绘制矩形。
/// 必须和 _backgroundView2 的摆放完全一致，否则折出来的像跟底图错位。
static CGRect MenuAspectFillRect(CGSize imageSize, CGSize viewSize) {
    if (imageSize.width <= 1.0 || imageSize.height <= 1.0 ||
        viewSize.width <= 1.0 || viewSize.height <= 1.0) {
        return CGRectMake(0.0, 0.0, viewSize.width, viewSize.height);
    }
    CGFloat k = MAX(viewSize.width / imageSize.width, viewSize.height / imageSize.height);
    CGFloat w = imageSize.width * k;
    CGFloat h = imageSize.height * k;
    return CGRectMake((viewSize.width - w) * 0.5, (viewSize.height - h) * 0.5, w, h);
}

static void MenuReleasePixelBuffer(void *info, const void *data, size_t size) {
    if (data) free((void *)data);
}

/// 把「日底图 + 夜底图按当前日夜值叠化 + 白/黑两层遮罩」合成到一块 RGBA 缓冲里。
/// 只渲染 (originX, originY) 起始的那一小块，不重画整屏——胶囊只有 210×30pt。
static void MenuRenderBackdrop(uint8_t *dst, size_t w, size_t h, CGFloat scale,
                               UIImage *day, UIImage *night, CGFloat nightT,
                               CGSize viewSize, CGFloat originX, CGFloat originY) {
    if (!dst || w == 0 || h == 0) return;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(dst, w, h, 8, w * 4, cs,
                                             kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    if (!ctx) {
        CGColorSpaceRelease(cs);
        return;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);

    // 翻成「y 向下、左上为原点」的 UIKit 坐标，缓冲第 0 行就是视觉顶部
    CGContextTranslateCTM(ctx, 0.0, (CGFloat)h);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGContextScaleCTM(ctx, scale, scale);
    CGContextTranslateCTM(ctx, -originX, -originY);

    CGRect region = CGRectMake(originX, originY, (CGFloat)w / scale, (CGFloat)h / scale);

    // 底图万一没打进包，背景实际呈现的是 backgroundView2 的米色底；这里先铺同色，
    // 否则 calloc 出来的透明/黑色缓冲会被折进边缘，胶囊边上挂一圈脏边
    CGContextSetRGBFillColor(ctx, 0.949, 0.937, 0.933, 1.0);
    CGContextFillRect(ctx, region);

    if (day && day.CGImage) {
        CGContextDrawImage(ctx, MenuAspectFillRect(day.size, viewSize), day.CGImage);
    }
    if (night && night.CGImage && nightT > 0.002) {
        CGContextSetAlpha(ctx, nightT);
        CGContextDrawImage(ctx, MenuAspectFillRect(night.size, viewSize), night.CGImage);
        CGContextSetAlpha(ctx, 1.0);
    }

    // 两层遮罩按 applyThemeNightFraction 的相位算（前 52% 只退白，后 52% 才压黑）
    CGFloat dayPhase = MenuSmooth01(1.0 - MIN(1.0, nightT / 0.52));
    CGFloat nightPhase = MenuSmooth01(MAX(0.0, (nightT - 0.48) / 0.52));
    if (dayPhase > 0.001) {
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, kDayShadeAlpha * dayPhase);
        CGContextFillRect(ctx, region);
    }
    if (nightPhase > 0.001) {
        CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, kNightShadeAlpha * nightPhase);
        CGContextFillRect(ctx, region);
    }

    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
}

/// 双线性采样，NEAREST 会把像素风的底图折出一堆硬锯齿
static inline void MenuSampleRGBA(const uint8_t *d, size_t w, size_t h,
                                  CGFloat x, CGFloat y, CGFloat out[3]) {
    if (w == 0 || h == 0) {
        out[0] = out[1] = out[2] = 0.0;
        return;
    }
    if (x < 0.0) x = 0.0;
    if (y < 0.0) y = 0.0;
    if (x > (CGFloat)(w - 1)) x = (CGFloat)(w - 1);
    if (y > (CGFloat)(h - 1)) y = (CGFloat)(h - 1);

    size_t x0 = (size_t)floor(x);
    size_t y0 = (size_t)floor(y);
    size_t x1 = MIN(x0 + 1, w - 1);
    size_t y1 = MIN(y0 + 1, h - 1);
    CGFloat fx = x - (CGFloat)x0;
    CGFloat fy = y - (CGFloat)y0;

    for (int c = 0; c < 3; c++) {
        CGFloat v00 = d[(y0 * w + x0) * 4 + c];
        CGFloat v10 = d[(y0 * w + x1) * 4 + c];
        CGFloat v01 = d[(y1 * w + x0) * 4 + c];
        CGFloat v11 = d[(y1 * w + x1) * 4 + c];
        CGFloat topv = v00 + (v10 - v00) * fx;
        CGFloat botv = v01 + (v11 - v01) * fx;
        out[c] = topv + (botv - topv) * fy;
    }
}

/// 烘焙一块「液态玻璃」：圆形/圆角矩形边缘的 SDF 位移折射 + 内部轻微放大 + 边缘冷高光。
/// rect 为控件在 view 坐标系里的矩形（pt）；返回图的 size 与 rect.size 一致。
static UIImage *MenuBakeRefractionImage(UIImage *day, UIImage *night, CGFloat nightT,
                                        CGSize viewSize, CGRect rect,
                                        CGFloat cornerRadius, CGFloat edgeBand,
                                        CGFloat displace, CGFloat zoom,
                                        UIColor *tint, CGFloat tintAlpha,
                                        CGFloat edgeAlphaMax, CGFloat interiorAlpha) {
    if (rect.size.width < 4.0 || rect.size.height < 4.0) return nil;

    const CGFloat s = kRefractionBakeScale;
    const CGFloat padPt = edgeBand + displace + 2.0;

    size_t bw = (size_t)ceil((rect.size.width  + padPt * 2.0) * s);
    size_t bh = (size_t)ceil((rect.size.height + padPt * 2.0) * s);
    size_t ow = (size_t)ceil(rect.size.width  * s);
    size_t oh = (size_t)ceil(rect.size.height * s);
    if (bw < 2 || bh < 2 || ow < 2 || oh < 2) return nil;

    uint8_t *backdrop = (uint8_t *)calloc(bw * bh * 4, 1);
    uint8_t *outBuf = (uint8_t *)calloc(ow * oh * 4, 1);
    if (!backdrop || !outBuf) {
        if (backdrop) free(backdrop);
        if (outBuf) free(outBuf);
        return nil;
    }

    CGFloat srcOriginX = rect.origin.x - padPt;
    CGFloat srcOriginY = rect.origin.y - padPt;
    MenuRenderBackdrop(backdrop, bw, bh, s, day, night, nightT, viewSize, srcOriginX, srcOriginY);

    CGFloat tr = 1.0, tg = 1.0, tb = 1.0, ta = 0.0;
    if (tint) {
        CGFloat cr = 1.0, cg = 1.0, cb = 1.0, ca = 1.0;
        if ([tint getRed:&cr green:&cg blue:&cb alpha:&ca]) {
            tr = cr; tg = cg; tb = cb; ta = ca;
        }
    }
    ta *= tintAlpha;

    CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    CGSize half = CGSizeMake(rect.size.width * 0.5, rect.size.height * 0.5);
    CGFloat r = MIN(cornerRadius, MIN(half.width, half.height));
    const CGFloat eps = 0.4;

    for (size_t oy = 0; oy < oh; oy++) {
        for (size_t ox = 0; ox < ow; ox++) {
            CGFloat vx = rect.origin.x + ((CGFloat)ox + 0.5) / s;
            CGFloat vy = rect.origin.y + ((CGFloat)oy + 0.5) / s;
            CGPoint p = CGPointMake(vx - center.x, vy - center.y);

            CGFloat sd = MenuSdRoundedBox(p, half, r);
            CGFloat inside = -sd;          // 距边缘的"向内深度"，>0 表示落在玻璃内部

            // 圆角外直接透明；轮廓上留 1.4 个像素做抗锯齿（1px 在 @2x 光栅上会露出台阶）
            CGFloat edgeAlpha = 1.0;
            if (sd > 0.0) continue;
            if (sd > -1.4) edgeAlpha = 1.0 + sd / 1.4;

            // 指向内部的法线：取 sd 的数值梯度再反向
            CGFloat gx = MenuSdRoundedBox(CGPointMake(p.x + eps, p.y), half, r)
                       - MenuSdRoundedBox(CGPointMake(p.x - eps, p.y), half, r);
            CGFloat gy = MenuSdRoundedBox(CGPointMake(p.x, p.y + eps), half, r)
                       - MenuSdRoundedBox(CGPointMake(p.x, p.y - eps), half, r);
            CGFloat gl = sqrt(gx * gx + gy * gy);
            CGFloat nx = 0.0, ny = 0.0;
            if (gl > 1e-5) {
                nx = -gx / gl;
                ny = -gy / gl;
            }

            // 边缘带内二次衰减：位移集中在最外圈，往里迅速归零，
            // 于是边缘像被"压"进去、内部保持原样，正是液态玻璃那股张力
            CGFloat fall = 1.0 - MIN(1.0, MAX(0.0, inside) / edgeBand);
            fall *= fall;
            CGFloat disp = displace * fall;

            // 采样点 = 内部轻微放大后的点 + 沿法线朝内拉出的位移
            CGFloat sx = center.x + p.x / zoom + nx * disp;
            CGFloat sy = center.y + p.y / zoom + ny * disp;

            CGFloat c[3];
            MenuSampleRGBA(backdrop, bw, bh,
                           (sx - srcOriginX) * s - 0.5,
                           (sy - srcOriginY) * s - 0.5, c);

            // 边缘 1.6pt 内补一道冷高光，玻璃才有厚度
            CGFloat hl = 0.0;
            if (inside < 1.6) {
                hl = 0.20 * (1.0 - MAX(0.0, inside) / 1.6);
            }

            CGFloat glass[3];
            CGFloat tintComp[3] = {tr, tg, tb};
            for (int k = 0; k < 3; k++) {
                CGFloat base = c[k] / 255.0;
                CGFloat v = base + (tintComp[k] - base) * ta + hl;
                if (v < 0.0) v = 0.0;
                if (v > 1.0) v = 1.0;
                glass[k] = v;
            }

            // 内部可调透明：药丸要它接近全透明（红色底子透出来，只留边缘那一圈折射），
            // 搜索框要它半透（毛玻璃材质还压在上面，不能被整块盖死）
            CGFloat bodyAlpha = interiorAlpha + (1.0 - interiorAlpha) * fall;
            CGFloat a = edgeAlphaMax * edgeAlpha * bodyAlpha;
            if (a < 0.0) a = 0.0;
            if (a > 1.0) a = 1.0;

            // 输出预乘 alpha，CGImage 直接吃，省得再转一次
            size_t idx = (oy * ow + ox) * 4;
            outBuf[idx + 0] = (uint8_t)lround(glass[0] * 255.0 * a);
            outBuf[idx + 1] = (uint8_t)lround(glass[1] * 255.0 * a);
            outBuf[idx + 2] = (uint8_t)lround(glass[2] * 255.0 * a);
            outBuf[idx + 3] = (uint8_t)lround(a * 255.0);
        }
    }
    free(backdrop);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, outBuf, ow * oh * 4,
                                                             MenuReleasePixelBuffer);
    CGImageRef cg = NULL;
    if (provider) {
        cg = CGImageCreate(ow, oh, 8, 32, ow * 4, cs,
                           kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big,
                           provider, NULL, false, kCGRenderingIntentDefault);
    }
    UIImage *image = nil;
    if (cg) {
        image = [UIImage imageWithCGImage:cg scale:s orientation:UIImageOrientationUp];
        CGImageRelease(cg);
    }
    if (provider) CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);
    // outBuf 的释放责任已经交给 provider 的 release 回调；只有 provider 创建失败时才在这兜底，
    // 否则会 double free（CGImageCreate 失败时 release 回调照样会触发）
    if (!provider && outBuf) free(outBuf);
    return image;
}

/// S5 磨砂颗粒贴图：88×88 平铺，随机亮点/暗点，给门板表面加一层细颗粒（只算一次）
static UIImage *MenuNoiseTile(void) {
    static UIImage *tile = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const CGFloat s = 88.0;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(s, s)];
        tile = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextRef c = ctx.CGContext;
            for (NSInteger i = 0; i < 1500; i++) {
                CGFloat x = (CGFloat)arc4random_uniform((uint32_t)s);
                CGFloat y = (CGFloat)arc4random_uniform((uint32_t)s);
                BOOL light = (arc4random_uniform(2) == 0);
                CGFloat a = 0.018 + (CGFloat)arc4random_uniform(100) / 100.0 * 0.042;
                CGContextSetFillColorWithColor(c,
                    [UIColor colorWithWhite:(light ? 1.0 : 0.0) alpha:a].CGColor);
                CGContextFillRect(c, CGRectMake(x, y, 1.2, 1.2));
            }
        }];
    });
    return tile;
}

/// 批次八：给快照做一次高斯模糊，得到门板毛玻璃的底图。
/// 为什么不用 UIVisualEffectView：门板是逐帧移动的全屏视图，实时光模糊会每帧重算、必掉帧；
/// 而开门期间触摸被 _doorHost 拦死、真帧动效也已停，画面完全静止，
/// 因此静态烘焙的模糊与原位实时模糊在观感上等价，且零逐帧开销。
static UIImage *MenuBakeBlurredImage(UIImage *snapshot, CGFloat radius) {
    if (!snapshot || !snapshot.CGImage) return nil;

    CIImage *input = [CIImage imageWithCGImage:snapshot.CGImage];
    if (!input) return nil;
    CGRect extent = input.extent;

    // 先 clamp 再模糊：不 clamp 的话高斯会把边缘往外吸成透明，门板四周会挂一圈白边
    CIFilter *clamp = [CIFilter filterWithName:@"CIAffineClamp"];
    if (!clamp) return nil;
    [clamp setValue:input forKey:kCIInputImageKey];
    [clamp setValue:[NSValue valueWithCGAffineTransform:CGAffineTransformIdentity]
             forKey:@"inputTransform"];

    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    if (!blur) return nil;
    [blur setValue:clamp.outputImage forKey:kCIInputImageKey];
    [blur setValue:@(radius) forKey:kCIInputRadiusKey];

    CIImage *output = [blur.outputImage imageByCroppingToRect:extent];
    if (!output) return nil;

    // CIContext 建一次就够（每次新建要几十毫秒，开门瞬间会明显卡一下）
    static CIContext *context = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:nil];
    });
    if (!context) return nil;

    CGImageRef cg = [context createCGImage:output fromRect:extent];
    if (!cg) return nil;
    UIImage *image = [UIImage imageWithCGImage:cg scale:snapshot.scale
                                    orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return image;
}

@interface MenuGlassDoorView : UIView
@property (nonatomic, assign) MenuDoorSide side;
@property (nonatomic, strong) CAGradientLayer *baseLayer;
@property (nonatomic, strong) CAGradientLayer *sheenLayer;
@property (nonatomic, strong) CAGradientLayer *seamShadeLayer;
@property (nonatomic, strong) CAGradientLayer *tintLayer;      // S5 底部深红压色
@property (nonatomic, strong) CAGradientLayer *scrimLayer;     // S5 整面轻微暗角，压住底图透色
@property (nonatomic, strong) UIImageView *noiseView;          // S5 磨砂颗粒
@property (nonatomic, strong) UIView *accentBar;               // S5 NES 红色装饰条
@property (nonatomic, strong) UIView *edgeLine;                // S5 门板内高光边
@property (nonatomic, strong) UIView *handleView;
@property (nonatomic, strong) UIView *decorView; // v1.7.2 v6装饰
/// 批次八：毛玻璃底层——门后场景的烘焙模糊图。
/// 图按「世界坐标」贴：门板在屏幕上滑到哪，就从整屏模糊图里裁出对应那一块，
/// 于是透过门看到的背景是固定不动的，只有门在动，正是真玻璃的手感。
@property (nonatomic, strong) UIImageView *blurView;
- (instancetype)initWithSide:(MenuDoorSide)side;
/// 开门前把烘焙好的整屏模糊图交给门板；hostSize 是全屏（_doorHost）尺寸
- (void)applyBackdropImage:(UIImage *)image hostSize:(CGSize)hostSize;
/// 门板 frame 变化后必须手动同步（只改 origin 不会触发 layoutSubviews）
- (void)syncBackdropLayout;
@end

@implementation MenuGlassDoorView {
    CGSize _backdropHostSize;     // 全屏尺寸，用于把模糊图铺成「世界坐标」
}

- (instancetype)initWithSide:(MenuDoorSide)side {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;

    _side = side;
    // 批次八：上面那次「压满」过头了——门板变成完全不透明的实心白板，用户要求必须恢复毛玻璃。
    // 改回半透明体系：底色只留一层乳白薄雾，真正的模糊交给 blurView 的烘焙底图，
    // 透过门能看见门后游戏库被模糊掉的轮廓，同时门板整体仍是一块完整的玻璃。
    self.backgroundColor = [UIColor colorWithWhite:0.945 alpha:0.24];
    self.clipsToBounds = YES;

    // 批次八：毛玻璃底层最先加，保证它压在所有装饰层之下（subview 顺序即绘制顺序）
    _blurView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _blurView.contentMode = UIViewContentModeScaleAspectFill;
    _blurView.clipsToBounds = YES;
    _blurView.userInteractionEnabled = NO;
    _blurView.backgroundColor = [UIColor clearColor];
    [self addSubview:_blurView];


    // 竖向渐变：上更亮下略沉，模拟厚玻璃受光（批次八：三层全部降到半透明，才透得出后面的模糊底图）
    _baseLayer = [CAGradientLayer layer];
    _baseLayer.colors = @[(__bridge id)[UIColor colorWithWhite:0.995 alpha:0.38].CGColor,
                          (__bridge id)[UIColor colorWithWhite:0.925 alpha:0.26].CGColor,
                          (__bridge id)[UIColor colorWithWhite:0.968 alpha:0.34].CGColor];
    _baseLayer.locations = @[@0.0, @0.58, @1.0];
    _baseLayer.startPoint = CGPointMake(0.0, 0.0);
    _baseLayer.endPoint = CGPointMake(0.0, 1.0);
    [self.layer addSublayer:_baseLayer];

    // 斜向反光：弱化，只留一道掠过面
    _sheenLayer = [CAGradientLayer layer];
    _sheenLayer.colors = @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.34].CGColor,
                           (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
    _sheenLayer.startPoint = CGPointMake(0.0, 0.0);
    _sheenLayer.endPoint = CGPointMake(0.65, 1.0);
    [self.layer addSublayer:_sheenLayer];

    // S5 底部深红压色：让门板有 NES 主题体积感，不是一张白纸
    _tintLayer = [CAGradientLayer layer];
    _tintLayer.colors = @[(__bridge id)[MenuAccentRed() colorWithAlphaComponent:0.0].CGColor,
                          (__bridge id)[MenuDeepRed() colorWithAlphaComponent:0.12].CGColor];
    _tintLayer.locations = @[@0.52, @1.0];
    _tintLayer.startPoint = CGPointMake(0.0, 0.0);
    _tintLayer.endPoint = CGPointMake(0.0, 1.0);
    [self.layer addSublayer:_tintLayer];

    // S5 磨砂颗粒
    _noiseView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _noiseView.image = MenuNoiseTile();
    _noiseView.contentMode = UIViewContentModeScaleAspectFill;
    _noiseView.alpha = 0.45;   // 批次八：0.85 会把下面的模糊底图整个糊死，降到 0.45 只留表面质感
    _noiseView.userInteractionEnabled = NO;
    [self addSubview:_noiseView];

    // 中缝侧阴影
    _seamShadeLayer = [CAGradientLayer layer];
    _seamShadeLayer.colors = @[(__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
                               (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.12].CGColor];
    _seamShadeLayer.startPoint = CGPointMake(0.0, 0.0);
    _seamShadeLayer.endPoint = CGPointMake(1.0, 0.0);
    [self.layer addSublayer:_seamShadeLayer];

    // S5 NES 红色装饰条：贴中缝竖通到底，开关门时能看到一道路径
    _accentBar = [[UIView alloc] initWithFrame:CGRectZero];
    _accentBar.backgroundColor = MenuAccentRed();
    _accentBar.userInteractionEnabled = NO;
    [self addSubview:_accentBar];

    // S5 门板内高光边：勾出厚度
    _edgeLine = [[UIView alloc] initWithFrame:CGRectZero];
    _edgeLine.backgroundColor = [UIColor clearColor];
    _edgeLine.layer.borderWidth = 1.0;
    _edgeLine.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.92].CGColor;
    _edgeLine.userInteractionEnabled = NO;
    [self addSubview:_edgeLine];

    // 门把手：竖向圆角条，靠中缝一侧
    _handleView = [[UIView alloc] initWithFrame:CGRectZero];
    _handleView.backgroundColor = [UIColor colorWithWhite:0.78 alpha:0.95];
    _handleView.layer.cornerRadius = 5.0;
    _handleView.layer.shadowColor = [UIColor blackColor].CGColor;
    _handleView.layer.shadowOpacity = 0.35;
    _handleView.layer.shadowRadius = 4.0;
    _handleView.layer.shadowOffset = CGSizeMake(0, 2);
    _handleView.layer.borderWidth = 1.0;
    _handleView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.60].CGColor;
    _handleView.userInteractionEnabled = NO;
    [self addSubview:_handleView];

    // v1.7.2 玻璃门 v6 装饰：左门红白机贴纸 + 两门彩色小贴纸（随门滑开）
    _decorView = [[UIView alloc] initWithFrame:CGRectZero];
    _decorView.userInteractionEnabled = NO;
    [self addSubview:_decorView];
    if (_side == MenuDoorSideLeft) {
        UIView *console = [[UIView alloc] initWithFrame:CGRectZero];
        console.backgroundColor = [UIColor colorWithWhite:0.92 alpha:0.96];
        console.layer.cornerRadius = 10;
        console.layer.borderWidth = 2;
        console.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.9].CGColor;
        console.layer.shadowColor = [UIColor blackColor].CGColor;
        console.layer.shadowOpacity = 0.3; console.layer.shadowRadius = 6;
        console.layer.shadowOffset = CGSizeMake(0, 3);
        console.tag = 9001;
        UIView *stripe = [[UIView alloc] initWithFrame:CGRectZero];
        stripe.backgroundColor = MenuAccentRed(); stripe.tag = 9002;
        [console addSubview:stripe];
        UILabel *cl = [[UILabel alloc] initWithFrame:CGRectZero];
        cl.text = @"NES"; cl.textAlignment = NSTextAlignmentCenter;
        cl.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBlack];
        cl.textColor = [UIColor colorWithWhite:0.15 alpha:1];
        cl.tag = 9003;
        [console addSubview:cl];
        [_decorView addSubview:console];
    }
    NSArray *glyphs = @[@"●", @"★", @"♥", @"🍄", @"◆", @"✦", @"●", @"★", @"♥", @"◆"];
    NSArray *cols = @[[UIColor yellowColor], [UIColor orangeColor],
                      [UIColor colorWithRed:1 green:0.35 blue:0.55 alpha:1],
                      [UIColor whiteColor], [UIColor cyanColor], [UIColor greenColor],
                      [UIColor purpleColor], [UIColor redColor],
                      [UIColor colorWithRed:1 green:0.6 blue:0.2 alpha:1], [UIColor blueColor]];
    for (NSUInteger i = 0; i < glyphs.count; i++) {
        UILabel *st = [[UILabel alloc] initWithFrame:CGRectZero];
        st.text = glyphs[i];
        st.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBlack];
        st.textColor = cols[i];
        st.textAlignment = NSTextAlignmentCenter;
        st.layer.shadowColor = [UIColor whiteColor].CGColor;
        st.layer.shadowOpacity = 0.9; st.layer.shadowRadius = 2;
        st.layer.shadowOffset = CGSizeZero;
        st.tag = 9100 + (NSInteger)i;
        [_decorView addSubview:st];
    }

    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _baseLayer.frame = self.bounds;
    _tintLayer.frame = self.bounds;
    _sheenLayer.frame = CGRectMake(-floor(W * 0.10), 0.0, floor(W * 1.20), H);
    CGFloat seamW = MIN(46.0, W * 0.34);
    if (_side == MenuDoorSideLeft) {
        _seamShadeLayer.frame = CGRectMake(W - seamW, 0.0, seamW, H);
        _seamShadeLayer.startPoint = CGPointMake(0.0, 0.0);
        _seamShadeLayer.endPoint = CGPointMake(1.0, 0.0);
    } else {
        _seamShadeLayer.frame = CGRectMake(0.0, 0.0, seamW, H);
        _seamShadeLayer.startPoint = CGPointMake(1.0, 0.0);
        _seamShadeLayer.endPoint = CGPointMake(0.0, 0.0);
    }
    [CATransaction commit];

    _noiseView.frame = self.bounds;
    _edgeLine.frame = self.bounds;
    [self syncBackdropLayout];

    CGFloat accentH = floor(H * 0.64);
    CGFloat accentY = floor((H - accentH) * 0.5);
    if (_side == MenuDoorSideLeft) {
        _accentBar.frame = CGRectMake(W - 12.0, accentY, 3.0, accentH);
    } else {
        _accentBar.frame = CGRectMake(9.0, accentY, 3.0, accentH);
    }

    CGFloat handleH = MIN(150.0, H * 0.42); // v1.7.2 金属长把手
    CGFloat handleY = floor((H - handleH) * 0.5);
    if (_side == MenuDoorSideLeft) {
        _handleView.frame = CGRectMake(W - 34.0, handleY, 10.0, handleH);
    } else {
        _handleView.frame = CGRectMake(24.0, handleY, 10.0, handleH);
    }
    _decorView.frame = self.bounds;
    UIView *console = [_decorView viewWithTag:9001];
    if (console) {
        console.frame = CGRectMake(W * 0.22, H * 0.36, MIN(190.0, W * 0.52), 92);
        [console viewWithTag:9002].frame = CGRectMake(0, 20, CGRectGetWidth(console.frame), 18);
        [console viewWithTag:9003].frame = CGRectMake(0, 44, CGRectGetWidth(console.frame), 34);
    }
    // 小贴纸错落分布（固定种子位置，不乱）
    static const CGFloat pos[10][2] = {{0.12,0.16},{0.72,0.12},{0.30,0.68},{0.78,0.62},{0.16,0.84},
                                       {0.62,0.82},{0.45,0.24},{0.86,0.38},{0.08,0.48},{0.55,0.52}};
    for (NSInteger i = 0; i < 10; i++) {
        UIView *st = [_decorView viewWithTag:9100 + i];
        if (st) st.frame = CGRectMake(W * pos[i][0], H * pos[i][1], 30, 30);
    }
}

#pragma mark - 批次八：毛玻璃底图

- (void)applyBackdropImage:(UIImage *)image hostSize:(CGSize)hostSize {
    _backdropHostSize = hostSize;
    _blurView.image = image;
    [self syncBackdropLayout];
}

/// 让模糊图在「全屏坐标系」里固定：门板自己的原点在屏幕 (x, y)，
/// 那张全屏大小的图就得往反方向挪 (-x, -y)，再被 clipsToBounds 裁出本门覆盖的那一块。
/// 只改 frame.origin 不会触发 layoutSubviews，所以每次移动门板都要手动调这里。
- (void)syncBackdropLayout {
    if (!_blurView) return;

    CGFloat hostW = _backdropHostSize.width  > 1.0 ? _backdropHostSize.width  : CGRectGetWidth(self.bounds);
    CGFloat hostH = _backdropHostSize.height > 1.0 ? _backdropHostSize.height : CGRectGetHeight(self.bounds);
    CGRect f = self.frame;
    CGRect target = CGRectMake(-f.origin.x, -f.origin.y, hostW, hostH);
    if (!CGRectEqualToRect(_blurView.frame, target)) {
        _blurView.frame = target;
    }
}

@end

#pragma mark - MenuViewController

@interface MenuViewController () <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
                                  PlayViewControllerDelegate, UITextFieldDelegate>

@property (nonatomic, strong) UIImageView *backgroundView2;
@property (nonatomic, strong) UIView *themeBackdropView;   // 批次三十三：底图外空隙垫底
// 批次三十八：iPad 竖屏洞洞板平铺层。横屏完全不参与，竖屏时替代被横向放大 2.3 倍的整图
@property (nonatomic, strong) UIImageView *pegPortraitView;
@property (nonatomic, strong) UIView *pegFadeView;             // 平铺纹理到底色的渐变过渡
@property (nonatomic, strong) CAGradientLayer *pegFadeLayer;
@property (nonatomic, strong) UIColor *pegPatternColor;        // 按屏宽烘焙的平铺图案（带宽度缓存）
@property (nonatomic, assign) CGFloat pegPatternWidth;
// 批次四十：竖屏专属两层。暖黄散射光晕负责「夜间灯下方的暖光」，夜间压暗罩负责把平铺纹理压到深灰。
// 横屏完全不参与，竖屏才 hidden = NO。
@property (nonatomic, strong) UIView *portraitGlowView;
@property (nonatomic, strong) CAGradientLayer *portraitGlowLayer;
@property (nonatomic, strong) UIView *portraitDimmerView;
- (CALayer *)lampBandMaskForBottom:(CGFloat)bottom layerFrame:(CGRect)layerFrame;
- (UIColor *)pegboardPatternColorForWidth:(CGFloat)width;
@property (nonatomic, strong) UIView *topBar;
// v1.6.1：左上角原来那个空的标题占位（UILabel）作废，换成两枚 3D 翻页手柄。
// rowView 只负责横向摆放，stage 提供 m34 透视，spinner 才是真正旋转的层，
// front / back 是贴在 spinner 正反两面的两张图。
@property (nonatomic, strong) UIView *logoRowView;
@property (nonatomic, strong) UIView *logoRedStage;
@property (nonatomic, strong) UIView *logoBlueStage;
@property (nonatomic, strong) UIView *logoRedSpinner;
@property (nonatomic, strong) UIView *logoBlueSpinner;
@property (nonatomic, strong) UIImageView *logoRedFront;
@property (nonatomic, strong) UIImageView *logoRedBack;
@property (nonatomic, strong) UIImageView *logoBlueFront;
@property (nonatomic, strong) UIImageView *logoBlueBack;
@property (nonatomic, copy) NSArray *logoRedSides;      // 侧壁：左、右两片窄条
@property (nonatomic, copy) NSArray *logoBlueSides;
@property (nonatomic, strong) UIImageView *logoTitleView;   // 「NES 经典合集」艺术字
@property (nonatomic, copy) NSArray *logoTitleFrames;       // 8 帧循环
@property (nonatomic, assign) CGFloat logoScale;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *logoCountLabel;   // v1.6.16「共 N 款」动态胶囊

- (void)setupHeaderLogo;
- (void)setupHeaderLogoTitle;
- (UIView *)logoStageWithFrontName:(NSString *)frontName
                          backName:(NSString *)backName
                          sideName:(NSString *)sideName
                           spinner:(UIView **)spinnerOut
                             front:(UIImageView **)frontOut
                              back:(UIImageView **)backOut
                             sides:(NSArray **)sidesOut;
- (UIImageView *)logoPadImageViewNamed:(NSString *)name;
- (void)layoutHeaderLogoWithMaxWidth:(CGFloat)maxWidth;
- (void)applyLogoBoxGeometryToSpinner:(UIView *)spinner
                                front:(UIImageView *)front
                                 back:(UIImageView *)back
                                sides:(NSArray *)sides
                             padWidth:(CGFloat)padW
                            padHeight:(CGFloat)padH
                                depth:(CGFloat)depth;
- (BOOL)headerLogoMotionAllowed;
- (void)handleHeaderLogoMotionSettingChanged:(NSNotification *)note;
- (void)refreshHeaderLogoMotion;
- (void)startHeaderLogoAnimation;
- (void)addLogoFlipToSpinner:(UIView *)spinner
                       front:(UIImageView *)front
                        back:(UIImageView *)back
                   clockwise:(BOOL)clockwise
                   beginTime:(CFTimeInterval)beginTime;
- (void)startLogoTitleAnimationWithBeginTime:(CFTimeInterval)beginTime;
- (void)stopHeaderLogoAnimation;

@property (nonatomic, strong) UIVisualEffectView *searchFieldHost;
@property (nonatomic, strong) UIImageView *searchIconView;
@property (nonatomic, strong) UITextField *searchField;
@property (nonatomic, strong) CAGradientLayer *searchSheenLayer;   // 液面高光
@property (nonatomic, strong) CAShapeLayer *searchRimLayer;        // 胶囊描边

@property (nonatomic, strong) UIView *pageContainer;
@property (nonatomic, strong) NSMutableArray *pageViews;          // 四页，未创建时为 NSNull
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) MenuEmptyStateView *searchEmptyView;

// 收藏框架：id -> 下标索引（收藏页反查游戏用），随 loadGameIndex 一起重建
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *gameIndexById;
// 批次三十七：导出日志后「打开文件位置」用，需要强引用到交互结束
@property (nonatomic, strong) UIDocumentInteractionController *logDocController;

- (void)handleLibraryLongPress:(UILongPressGestureRecognizer *)gesture;
- (void)presentLogLocationAlert;   // 批次三十八：设置页「日志位置」胶囊弹路径
- (void)refreshFavoritesPageAnimated:(BOOL)animated;
- (void)handleBulkUnfavoriteWithIdentifiers:(NSArray<NSString *> *)idents;
- (void)presentClearVisitsConfirmForIdentifiers:(NSArray<NSString *> *)identifiers totalCount:(NSInteger)totalCount;
- (void)commitClearVisitRecords:(NSArray<NSString *> *)identifiers clearAll:(BOOL)clearAll;
- (void)refreshFavoriteMarks;
- (void)quickLoadStateForIdentifier:(NSString *)identifier;
- (void)toggleFavoriteForIdentifier:(NSString *)identifier sourceCell:(GameCell *)cell;
- (void)flyCardToFavoritesTabFromCell:(GameCell *)cell;
- (GameCell *)visibleGameCellForIdentifier:(NSString *)identifier;
- (void)openGameWithIdentifier:(NSString *)identifier;
- (void)handleUnfavoriteRequest:(NSString *)identifier;
- (NSDictionary *)favoriteItemForIdentifier:(NSString *)identifier;
- (void)launchGameAtIndex:(NSUInteger)gameIndex pendingStatePath:(NSString *)statePath;
- (void)handleRemoteGameWithIdentifier:(NSString *)identifier;
// 批次五十六：联机控制事件（回大厅 / 房间解散 / 对方缺游戏）与安全弹窗
- (void)handleLANControlEvent:(NSNotification *)note;
- (void)dismissPresentedPlayerForLANWithCompletion:(void (^)(void))completion;
- (void)showLANAlertWithTitle:(NSString *)title
                      message:(NSString *)message
    afterDismissingPresented:(BOOL)dismissFirst;
- (void)showLANAlertWithTitle:(NSString *)title
                      message:(NSString *)message
    afterDismissingPresented:(BOOL)dismissFirst
                      attempt:(NSUInteger)attempt;

// 批次三十六：长按菜单的置顶 / 删除
- (void)handlePinToggleForIdentifier:(NSString *)identifier title:(NSString *)title sourceCell:(GameCell *)sourceCell;
- (void)presentDeleteConfirmForIdentifier:(NSString *)identifier title:(NSString *)title;
- (void)commitHideGameWithIdentifier:(NSString *)identifier title:(NSString *)title;
- (void)applyPinnedOrderingToGames;
- (void)refreshLibraryAfterMutation;
- (NSUInteger)removeStateFilesForIdentifier:(NSString *)identifier;
- (void)presentExportLogConfirm;
- (void)commitExportLogToDocuments;
- (void)revealExportedLogAtPath:(NSString *)path;
- (void)logFavoriteActionWithIdentifier:(NSString *)identifier favorited:(BOOL)favorited;

@property (nonatomic, strong) UIView *tabBarHost;
@property (nonatomic, strong) UIVisualEffectView *tabBar;
@property (nonatomic, strong) UIView *tabVeil;
@property (nonatomic, strong) NSMutableArray<MenuTabItem *> *tabItems;

@property (nonatomic, assign) MenuTabIndex selectedTab;

@property (nonatomic, strong) NSArray<NSDictionary *> *games;
@property (nonatomic, strong) NSString *romDirectory;

// S3b 搜索
@property (nonatomic, strong) NESSearchIndex *searchIndex;
@property (nonatomic, strong) NSArray<NSNumber *> *displayGames;   // nil 表示展示全量
@property (nonatomic, assign) BOOL searching;

// S4 玻璃门
@property (nonatomic, strong) UIView *doorHost;
@property (nonatomic, strong) MenuGlassDoorView *doorLeft;
@property (nonatomic, strong) MenuGlassDoorView *doorRight;
@property (nonatomic, strong) CADisplayLink *doorLink;
@property (nonatomic, assign) CFTimeInterval doorStartTime;
@property (nonatomic, assign) CGFloat doorProgress;
// S5：不再用 NSUserDefaults 持久标记，改成「本次进入前台是否已播」的会话内标记。
// 冷启动播一次、后台切回再播一次，菜单内部（进游戏返回、切标签）不播。
@property (nonatomic, assign) BOOL doorPlayedInForeground;
@property (nonatomic, strong) NSTimer *doorWatchdog;

// 批次三：日夜主题（灯）
@property (nonatomic, strong) UIImageView *nightImageView;   // 夜间整屏底图，叠在日间底图之上做交叉淡化
@property (nonatomic, strong) UIView *dayShadeView;          // 日间白 55% 遮罩
@property (nonatomic, strong) UIView *nightShadeView;        // 夜间黑 45% 遮罩
@property (nonatomic, strong) MenuLampControl *lampControl;  // 灯 = 开关，无额外按钮
@property (nonatomic, strong) UIView *sunOverlayView;        // 日间阳光斜洒（主题 1-4）
@property (nonatomic, strong) UIView *lampGlowOverlayView;   // 夜间灯光扇形散光（主题 1-4）
@property (nonatomic, strong) UIImageView *lampDayImageView;    // v1.6.8 独立高清灯层（日间态）
@property (nonatomic, strong) UIImageView *lampNightImageView;  // v1.6.8 独立高清灯层（夜间态，交叉淡入）
@property (nonatomic, strong) UIView *themeFxView;           // 主题动效层（扫光/呼吸/脉冲）
@property (nonatomic, strong) NESPegboardDecorView *pegDecorView; // v1.7.2 洞洞板两侧装饰
@property (nonatomic, assign) CGFloat themeNight;            // 0 日间 … 1 夜间（过渡中取中间值）
@property (nonatomic, assign) BOOL themeIsNight;             // 目标状态（用户意图）
@property (nonatomic, assign) BOOL themeAnimating;           // 渐变进行中，期间点灯直接丢弃
@property (nonatomic, strong) CADisplayLink *themeLink;
@property (nonatomic, assign) CFTimeInterval themeAnimStart;
@property (nonatomic, assign) CGFloat themeAnimFrom;
@property (nonatomic, assign) CGFloat themeTarget;
@property (nonatomic, assign) CFTimeInterval lastLampTapTime;
@property (nonatomic, assign) BOOL themeMaterialNight;       // 当前毛玻璃材质是深色还是浅色
@property (nonatomic, assign) BOOL themeCardNight;           // 卡片配色已落到夜间态

// 批次四：搜索胶囊避让灯架
@property (nonatomic, assign) BOOL searchStacked;            // YES = 灯架横跨太宽，胶囊整体下移到灯架下方

// 批次五：液态玻璃折射（路线 B 最小验证）。只给搜索胶囊与标签栏药丸两处，灯不做
@property (nonatomic, strong) UIImageView *searchRefractionView;  // 搜索胶囊的折射层（压在模糊之上、白纱之下）
@property (nonatomic, assign) CGRect searchBakedRect;             // 上次烘焙用的胶囊矩形（view 坐标）
@property (nonatomic, assign) CGFloat searchBakedNight;           // 上次烘焙用的日夜值

// 批次六（C 方案）：全库唯一的动效时基。所有可见卡片共用同一个 CADisplayLink，
// 相位都从同一 t 算出来；绝不每卡起 NSTimer（24 张卡各跑计时器会互相错位还烧 CPU）
@property (nonatomic, strong) CADisplayLink *frameLink;
@property (nonatomic, assign) CFTimeInterval frameEpoch;
@property (nonatomic, assign) CFTimeInterval frameSettleAt;   // >0 = 正在等停稳 150ms
@property (nonatomic, assign) BOOL frameScrolling;            // 滚动/惯性中一律不起播
@property (nonatomic, assign) BOOL frameEffectsAllowed;       // 门动画、进游戏、后台时关掉

// 私有方法前置声明（调用点多在定义之前）
- (void)setupBackground;
- (UIImage *)loadBackgroundImage;
- (UIImage *)loadThemeImageNamed:(NSString *)name;
- (void)loadGameIndex;
- (void)setupTopBar;
- (void)refreshSubtitleText;
- (void)setupSearchBar;
// 批次五：折射烘焙入口（几何或日夜变了才真的重算，其余情况直接返回）
- (void)refreshGlassRefractionForce:(BOOL)force;
- (void)refreshSearchRefractionForce:(BOOL)force;
- (void)refreshTabRefractionForce:(BOOL)force;
- (UIImage *)glassDayImage;
- (UIImage *)glassNightImage;
- (void)searchFieldEditingChanged:(UITextField *)field;
- (void)handleSearchActionTap:(UIButton *)sender;
- (void)performSearchWithKeyword:(NSString *)keyword;
- (void)applySearchingState:(BOOL)searching;
- (void)endSearchingAndRestoreTabs;
- (void)setupPageContainer;
- (UIView *)pageViewForTab:(MenuTabIndex)tab;
- (void)setupCollectionView;
- (void)setupSearchEmptyState;
- (void)layoutGridItemSize;
- (void)setupTabBar;
- (void)presentSeriesActionForName:(NSString *)name identifiers:(NSArray<NSString *> *)idents isFavorite:(BOOL)isFavorite;
- (void)commitHideGameWithIdentifier:(NSString *)identifier title:(NSString *)title;
- (void)handleTabItemTap:(MenuTabItem *)sender;
- (void)selectTab:(MenuTabIndex)tab;
- (void)playGlassDoorIfNeeded;
- (void)playGlassDoorForForegroundEntry;
- (void)handleAppDidBecomeActive:(NSNotification *)note;
- (void)handleDoorWatchdog:(NSTimer *)timer;
- (void)startGlassDoorAnimation;
- (void)handleGlassDoorTick:(CADisplayLink *)link;
- (void)layoutGlassDoorsWithProgress:(CGFloat)p;
- (void)finishGlassDoorAnimation;
- (void)stopGlassDoorAnimation;
- (UIImage *)bakeGlassDoorBackdrop;   // 批次八：烘毛玻璃底图
// 批次三：日夜主题
- (void)setupThemeSystem;
- (void)applyThemeStyle;
- (void)restoreThemeAnimationsIfNeeded;
- (void)handleAppWillEnterForeground:(NSNotification *)note;
- (void)addWoodSwingToLayer:(CALayer *)layer beginTime:(CFTimeInterval)begin;
- (void)rebuildThemeGradingForIndex:(NSInteger)idx;
- (void)handleThemeStyleChanged:(NSNotification *)note;
- (void)layoutThemeLayers;
- (CGRect)lampRectInView;
- (CGRect)rawLampRectInBounds:(CGRect)bounds;
- (void)handleLampTouch;
- (void)startThemeTransitionToNight:(BOOL)night;
- (void)handleThemeTick:(CADisplayLink *)link;
- (void)finishThemeTransition;
- (void)applyThemeNightFraction:(CGFloat)night;
- (void)applyChromeThemeNight:(CGFloat)night;
- (void)syncThemeMaterialsIfNeeded;
// 批次六：真帧动效驱动
- (void)startFrameEffectsDriver;
- (void)stopFrameEffectsDriver;
- (void)scheduleFrameResume;
- (void)pauseFrameEffects;
- (void)resumeFrameEffects;
- (void)holdAllFrameEffects;
- (void)handleFrameTick:(CADisplayLink *)link;
- (void)refreshVisibleCellsThemeAnimated:(BOOL)animated;
- (void)applyThemeToAllPageViews;
// 批次四十：置顶区横向流式（行高/格宽按屏宽动态算）
- (CGSize)pinnedCardExtentSize;
- (NSInteger)pinnedColumnsForWidth:(CGFloat)avail;
- (CGFloat)pinnedCellWidthForWidth:(CGFloat)avail;
- (CGFloat)pinnedRowHeightForWidth:(CGFloat)avail;
- (CGRect)pinnedRowCardRectAtIndex:(NSUInteger)index inView:(UIView *)host;

// P2 分类页
- (NSSet<NSString *> *)favoriteIdentifierSet;
- (void)refreshCategoryPage;

@end


@implementation MenuViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    _selectedTab = MenuTabIndexLibrary;
    _pageViews = [NSMutableArray arrayWithCapacity:MenuTabIndexCount];
    for (NSUInteger i = 0; i < (NSUInteger)MenuTabIndexCount; i++) {
        [_pageViews addObject:[NSNull null]];
    }

    [self setupBackground];
    [self loadGameIndex];
    [self setupTopBar];
    [self setupSearchBar];
    [self setupPageContainer];
    [self setupCollectionView];
    [self setupSearchEmptyState];
    [self setupTabBar];
    [self selectTab:MenuTabIndexLibrary];
    // 批次三：日夜主题最后装。遮罩在背景之上、UI 之下，灯压在最上层，
    // 这样四页共用同一套背景与灯，换页不重建、不会出现某一页还是旧主题。
    [self setupThemeSystem];

    NESLANSession *lan = [NESLANSession sharedSession];
    lan.onStateChanged = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [sNESLANPanel refresh];
        });
    };
    __weak typeof(self) weakSelf = self;
    lan.onRemoteGame = ^(NSString *identifier, NSString *title) {
        (void)title;
        [weakSelf handleRemoteGameWithIdentifier:identifier];
    };
    // 批次五十六：联机控制事件统一走通知（back_to_lobby / room_closed / game_missing 等），
    // 菜单层负责回菜单、弹窗与房间面板刷新；dealloc 时注销。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleLANControlEvent:)
                                                 name:NESLANControlEventNotification
                                               object:nil];

    // 批次二十九：菜单音效预加载。冷启动就把 AVAudioSession 与 AVAudioPlayer 实例建好，
    // 避免第一次点灯/收藏时才开始解码，出现「点了没声」或明显延迟
    [MenuSoundPlayer preload];

    // S5：监听「回到活跃」。冷启动与后台切回都会走这里，菜单内部跳转不会，
    // 正好承担「每次都播、但只在真正重新进入时播」的判定。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAppDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleAppWillEnterForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];

    // 在首帧显示前就盖上开门门板，避免先露出一帧游戏库再开始动效。
    [self playGlassDoorIfNeeded];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self startFrameEffectsDriver];
    // 若冷启动时视图尺寸尚未下发，首帧之后补一次；正常启动不会重复播放。
    [self playGlassDoorIfNeeded];
    // v1.6.1：上屏后再起手柄翻转（在渲染树里动画才有意义）
    [self refreshHeaderLogoMotion];
    [self restoreThemeAnimationsIfNeeded]; // Build97 退出游戏恢复主题动效
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopGlassDoorAnimation];
    [self stopFrameEffectsDriver];
    // 进游戏 / 离屏时把翻转停掉，回来由 viewDidAppear 重新接上
    [self stopHeaderLogoAnimation];
}

- (void)dealloc {
    // 批次五十六：注销联机控制事件观察者（下一行全量注销兜底其余观察者）
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:NESLANControlEventNotification
                                                  object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_frameLink invalidate];
    _frameLink = nil;
    [_doorWatchdog invalidate];
    _doorWatchdog = nil;
    [_doorLink invalidate];
    _doorLink = nil;
    [_themeLink invalidate];
    _themeLink = nil;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
// 批次50（P3）：只允许横屏的前提下放开自动旋转。写死 NO 会让系统既不主动转、也不把
// iOS16 的窗口几何偏好真正落到控制器上，首帧/回前台容易停在竖屏比例上。
- (BOOL)shouldAutorotate { return YES; }

#pragma mark - 背景

- (void)setupBackground {
    // 批次三十三：竖屏时底图按「整盏灯放得下」的比例摆放，图外会留出空隙。
    // 垫一层随主题渐变的中性底色，空隙不再是硬白块。
    _themeBackdropView = [[UIView alloc] initWithFrame:self.view.bounds];
    _themeBackdropView.backgroundColor = [UIColor colorWithRed:0.949 green:0.937 blue:0.933 alpha:1.0];
    _themeBackdropView.userInteractionEnabled = NO;
    _themeBackdropView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_themeBackdropView];

    _backgroundView2 = [[UIImageView alloc] initWithFrame:self.view.bounds];
    _backgroundView2.contentMode = UIViewContentModeScaleAspectFill;
    _backgroundView2.clipsToBounds = YES;
    _backgroundView2.backgroundColor = [UIColor colorWithRed:0.949 green:0.937 blue:0.933 alpha:1.0];
    _backgroundView2.image = [self loadBackgroundImage];
    _backgroundView2.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_backgroundView2];

    // 批次三：夜间整屏底图叠在日间之上，靠 alpha 做交叉淡化；两张都是 3840×1600，
    // 用同一套 ScaleAspectFill 规则裁切，灯的位置天然对齐，不需要单独摆放灯具。
    UIImage *nightImage = [self loadThemeImageNamed:@"menu_bg_night"];
    if (nightImage) {
        _nightImageView = [[UIImageView alloc] initWithFrame:self.view.bounds];
        _nightImageView.contentMode = UIViewContentModeScaleAspectFill;
        _nightImageView.clipsToBounds = YES;
        _nightImageView.image = nightImage;
        _nightImageView.alpha = 0.0;
        _nightImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:_nightImageView];
    }

    // 遮罩：日间白 55% 把孔洞压亮，夜间黑 45% 把孔洞压暗，文字都落在玻璃卡片上。
    // 两层分开建，过渡时错开相位（白先退、黑后进），中间不会糊成一片灰。
    _dayShadeView = [[UIView alloc] initWithFrame:self.view.bounds];
    _dayShadeView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:1.0];
    _dayShadeView.userInteractionEnabled = NO;
    _dayShadeView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_dayShadeView];

    _nightShadeView = [[UIView alloc] initWithFrame:self.view.bounds];
    _nightShadeView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:1.0];
    _nightShadeView.userInteractionEnabled = NO;
    _nightShadeView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_nightShadeView];

    // 批次三十八：竖屏洞洞板平铺层。压在整图底下，只在竖屏布局时启用；
    // 图案本身按屏宽等比缩放后平铺，洞孔大小与横屏底图保持一致。
    _pegPortraitView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    _pegPortraitView.contentMode = UIViewContentModeScaleToFill;
    _pegPortraitView.clipsToBounds = YES;
    _pegPortraitView.userInteractionEnabled = NO;
    _pegPortraitView.hidden = YES;
    _pegPortraitView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:_pegPortraitView belowSubview:_backgroundView2];

    // 平铺纹理到屏幕下半屏要淡出成底色：卡片区背后是一整片重复花纹时文字压不住，
    // 这层渐变就是「平铺 → 纯色」的过渡带，夜间同样由黑遮罩叠加，不需要另建一套。
    _pegFadeView = [[UIView alloc] initWithFrame:self.view.bounds];
    _pegFadeView.userInteractionEnabled = NO;
    _pegFadeView.hidden = YES;
    _pegFadeView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _pegFadeLayer = [CAGradientLayer layer];
    // 批次四十：原先从屏高 46% 就开始褪成米白，把底图最下面那段红棕整段盖掉了。
    // 现在把起点后推到 72%，末端混入红棕色，底部那段渐变红重新露出来。
    _pegFadeLayer.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                             (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                             (id)[UIColor colorWithRed:0.949 green:0.937 blue:0.933 alpha:0.94].CGColor,
                             (id)[UIColor colorWithRed:0.45 green:0.10 blue:0.10 alpha:0.96].CGColor];
    _pegFadeLayer.locations = @[@0.0, @0.72, @0.88, @1.0];
    _pegFadeLayer.startPoint = CGPointMake(0.5, 0.0);
    _pegFadeLayer.endPoint = CGPointMake(0.5, 1.0);
    [_pegFadeView.layer addSublayer:_pegFadeLayer];
    [self.view insertSubview:_pegFadeView belowSubview:_dayShadeView];

    // 批次四十：竖屏暖黄散射光晕。夜景图在竖屏被裁成灯带后，灯下方的暖黄扩散也没了，
    // 这层径向渐变把它补回来：中心锚在灯带下沿，向下向外淡出，只在夜间显形（opacity 随 night 走）。
    _portraitGlowView = [[UIView alloc] initWithFrame:self.view.bounds];
    _portraitGlowView.userInteractionEnabled = NO;
    _portraitGlowView.hidden = YES;
    _portraitGlowView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _portraitGlowLayer = [CAGradientLayer layer];
    _portraitGlowLayer.type = kCAGradientLayerRadial;
    _portraitGlowLayer.colors = @[(id)[UIColor colorWithRed:1.00 green:0.85 blue:0.48 alpha:0.32].CGColor,
                                  (id)[UIColor colorWithRed:1.00 green:0.80 blue:0.42 alpha:0.15].CGColor,
                                  (id)[UIColor colorWithRed:1.00 green:0.76 blue:0.38 alpha:0.0].CGColor];
    _portraitGlowLayer.locations = @[@0.0, @0.40, @1.0];
    _portraitGlowLayer.startPoint = CGPointMake(0.5, 0.16);
    _portraitGlowLayer.endPoint = CGPointMake(1.0, 0.86);
    _portraitGlowLayer.opacity = 0.0f;
    [_portraitGlowView.layer addSublayer:_portraitGlowLayer];
    [self.view insertSubview:_portraitGlowView belowSubview:_pegFadeView];

    // 批次四十：竖屏夜间压暗罩。横屏 nightShade 0.45 就够，竖屏底下还压着一层平铺纹理和米白渐变，
    // 0.45 只到 139 灰。这里补一层 0.46 的暖调黑，252 的白孔落到约 75 灰（目标 72~78）。
    _portraitDimmerView = [[UIView alloc] initWithFrame:self.view.bounds];
    _portraitDimmerView.userInteractionEnabled = NO;
    _portraitDimmerView.hidden = YES;
    _portraitDimmerView.backgroundColor = [UIColor colorWithRed:0.10 green:0.09 blue:0.07 alpha:1.0];
    _portraitDimmerView.alpha = 0.0;
    _portraitDimmerView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:_portraitDimmerView aboveSubview:_pegFadeView];

    // v1.6.16 五套主题光线层：同一张背景，日夜靠阳光/灯光渐变（约随 2 秒过渡走）
    _sunOverlayView = [[UIView alloc] initWithFrame:self.view.bounds];
    _sunOverlayView.userInteractionEnabled = NO;
    _sunOverlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    CAGradientLayer *sun = [CAGradientLayer layer];
    sun.colors = @[(id)[UIColor colorWithRed:1.0 green:0.88 blue:0.60 alpha:0.42].CGColor,
                   (id)[UIColor colorWithRed:1.0 green:0.88 blue:0.60 alpha:0.0].CGColor];
    sun.startPoint = CGPointMake(0.05, 0.0);
    sun.endPoint = CGPointMake(0.85, 1.0);
    [_sunOverlayView.layer addSublayer:sun];
    [self.view insertSubview:_sunOverlayView aboveSubview:_nightShadeView];

    _lampGlowOverlayView = [[UIView alloc] initWithFrame:self.view.bounds];
    _lampGlowOverlayView.userInteractionEnabled = NO;
    _lampGlowOverlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    CAGradientLayer *glow = [CAGradientLayer layer];
    glow.type = kCAGradientLayerRadial;
    glow.colors = @[(id)[UIColor colorWithRed:1.0 green:0.84 blue:0.50 alpha:0.50].CGColor,
                    (id)[UIColor colorWithRed:1.0 green:0.80 blue:0.42 alpha:0.18].CGColor,
                    (id)[UIColor colorWithRed:1.0 green:0.76 blue:0.38 alpha:0.0].CGColor];
    glow.locations = @[@0.0, @0.45, @1.0];
    glow.startPoint = CGPointMake(0.5, 0.10);
    glow.endPoint = CGPointMake(1.05, 0.95);
    [_lampGlowOverlayView.layer addSublayer:glow];
    [self.view insertSubview:_lampGlowOverlayView aboveSubview:_sunOverlayView];

    _themeFxView = [[UIView alloc] initWithFrame:self.view.bounds];
    _themeFxView.userInteractionEnabled = NO;
    _themeFxView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:_themeFxView aboveSubview:_lampGlowOverlayView];
    // v1.7.2 洞洞板两侧装饰
    _pegDecorView = [[NESPegboardDecorView alloc] initWithFrame:self.view.bounds];
    _pegDecorView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:_pegDecorView aboveSubview:_themeFxView];

    // v1.6.8 独立高清灯层：压在光效之上、内容之下由 layoutThemeLayers 提到卡片之上，
    // 保证完整露出不被卡带遮挡；点按仍走透明 lampControl。
    for (int i = 0; i < 2; i++) {
        UIImageView *lampView = [[UIImageView alloc] initWithFrame:CGRectZero];
        lampView.userInteractionEnabled = NO;
        lampView.contentMode = UIViewContentModeScaleAspectFit;
        lampView.layer.shadowColor = [UIColor blackColor].CGColor;
        lampView.layer.shadowOpacity = 0.35;
        lampView.layer.shadowRadius = 6.0;
        lampView.layer.shadowOffset = CGSizeMake(0.0, 3.0);
        [self.view insertSubview:lampView aboveSubview:_themeFxView];
        if (i == 0) _lampDayImageView = lampView; else _lampNightImageView = lampView;
    }

}

/// 主题专用底图读取：先查 asset catalog，再查 bundle 根目录（png / jpg 双口径，
/// 图上屏后按 @3x 2532×1170 呈现，3072 宽的 JPEG 足够且比 PNG 省约 5MB 包体）
- (UIImage *)loadThemeImageNamed:(NSString *)name {
    UIImage *img = [UIImage imageNamed:name];
    if (img) return img;
    NSArray<NSString *> *exts = @[@"png", @"jpg", @"jpeg"];
    for (NSString *ext in exts) {
        NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
        if (!path) continue;
        img = [UIImage imageWithContentsOfFile:path];
        if (img) return img;
    }
    NSLog(@"[菜单] 未找到主题底图 %@（已试 png/jpg/jpeg）", name);
    return nil;
}

/// 新底图优先，缺失时逐级回退，保证任何一张资源在包内都能用
- (UIImage *)loadBackgroundImage {
    NSArray<NSString *> *names = @[@"menu_bg_day", @"menu_bg_pegboard", @"menu_bg", @"menu_bg_raw"];
    NSArray<NSString *> *exts = @[@"png", @"jpg", @"jpeg"];
    for (NSString *name in names) {
        UIImage *img = [UIImage imageNamed:name];
        if (img) return img;
        for (NSString *ext in exts) {
            NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
            if (!path) continue;
            img = [UIImage imageWithContentsOfFile:path];
            if (img) return img;
        }
    }
    NSLog(@"[菜单] 未找到任何背景图资源");
    return nil;
}

#pragma mark - 索引

- (void)loadGameIndex {
    NSString *jsonPath = [[NSBundle mainBundle] pathForResource:@"roms" ofType:@"json" inDirectory:@"roms"];
    if (!jsonPath) {
        jsonPath = [[NSBundle mainBundle] pathForResource:@"roms" ofType:@"json"];
    }
    if (!jsonPath) {
        NSLog(@"[菜单] 未找到 roms.json");
        _games = @[];
        _romDirectory = @"";
        _searchIndex = [[NESSearchIndex alloc] initWithGames:@[]];
        return;
    }

    _romDirectory = [jsonPath stringByDeletingLastPathComponent];

    NSData *data = [NSData dataWithContentsOfFile:jsonPath];
    NSDictionary *root = nil;
    if (data) {
        root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    }
    NSArray *list = [root isKindOfClass:[NSDictionary class]] ? root[@"games"] : nil;
    if (![list isKindOfClass:[NSArray class]]) list = @[];

    // 批次三十六：先过滤逻辑删除（隐藏），再按置顶时间把置顶项提前。
    // 顺序改动必须发生在建搜索索引与 _gameIndexById 之前，否则快速读档与收藏页反查会错位。
    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    // v1.6.9 一次性重置旧删除记录：包内 100 款却显示 99，是旧版隐藏记录残留；
    // 重置后回到 100，之后删除照常同步减少（只跑一次）
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"nesmenu.hiddenReset.v169"]) {
        for (NSString *hid in [store hiddenIdentifiers]) [store setHidden:NO forIdentifier:hid];
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"nesmenu.hiddenReset.v169"];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
    NSSet<NSString *> *hiddenSet = [NSSet setWithArray:[store hiddenIdentifiers]];
    NSArray<NSString *> *pinnedOrder = [store pinnedIdentifiersByLatest];

    NSMutableDictionary<NSString *, NSDictionary *> *gameById = [NSMutableDictionary dictionary];
    NSMutableArray<NSDictionary *> *physicalOrder = [NSMutableArray arrayWithCapacity:list.count];
    for (id item in list) {
        if (![item isKindOfClass:[NSDictionary class]]) {
            [physicalOrder addObject:item];
            continue;
        }
        id ident = ((NSDictionary *)item)[@"id"];
        if ([ident isKindOfClass:[NSString class]] && ((NSString *)ident).length > 0) {
            gameById[(NSString *)ident] = (NSDictionary *)item;
            if ([hiddenSet containsObject:(NSString *)ident]) continue;   // 逻辑删除：不进库
        }
        [physicalOrder addObject:item];
    }

    NSMutableArray<NSDictionary *> *ordered = [NSMutableArray arrayWithCapacity:physicalOrder.count];
    NSMutableSet<NSString *> *placedIdentifiers = [NSMutableSet setWithCapacity:pinnedOrder.count];
    for (NSString *ident in pinnedOrder) {
        NSDictionary *game = gameById[ident];
        if (!game) continue;                          // 置顶记录里残留的无效 id 直接跳过
        if ([hiddenSet containsObject:ident]) continue;
        [ordered addObject:game];
        [placedIdentifiers addObject:ident];
    }
    for (NSDictionary *game in physicalOrder) {
        id ident = game[@"id"];
        if ([ident isKindOfClass:[NSString class]] && [placedIdentifiers containsObject:(NSString *)ident]) continue;
        [ordered addObject:game];
    }
    _games = ordered;

    // S3b：一次建索引，搜索时不再碰磁盘（索引同样只含可见游戏）
    _searchIndex = [[NESSearchIndex alloc] initWithGames:_games];

    // 收藏 / 访问记录都按 id 存，这里建一张 id -> 下标 的表，收藏页 O(1) 反查
    _gameIndexById = [NSMutableDictionary dictionaryWithCapacity:_games.count];
    NSMutableSet *validIdentifiers = [NSMutableSet setWithCapacity:gameById.count];
    for (NSUInteger i = 0; i < _games.count; i++) {
        NSDictionary *g = _games[i];
        if (![g isKindOfClass:[NSDictionary class]]) continue;
        id ident = g[@"id"];
        if (![ident isKindOfClass:[NSString class]] || ((NSString *)ident).length == 0) continue;
        _gameIndexById[(NSString *)ident] = @(i);
    }
    // validIdentifiers 用包体全量 id（含被隐藏的），隐藏集合刻意不参与 prune：
    // 否则被删游戏一旦从库中消失，隐藏记录会被当成脏数据清掉，游戏就会复活。
    [validIdentifiers addObjectsFromArray:gameById.allKeys];
    [[NESGameArchiveStore sharedStore] pruneWithValidIdentifiers:validIdentifiers];
    NSLog(@"[菜单] 载入 %lu 款游戏（隐藏 %lu，置顶 %lu），搜索索引 %lu 条",
          (unsigned long)_games.count,
          (unsigned long)hiddenSet.count,
          (unsigned long)placedIdentifiers.count,
          (unsigned long)_searchIndex.count);
}

#pragma mark - 顶栏

- (void)setupTopBar {
    _topBar = [[UIView alloc] initWithFrame:CGRectZero];
    _topBar.backgroundColor = [UIColor clearColor];
    [self.view addSubview:_topBar];

    // v1.6.1：左上角那枚空的标题占位（_titleLabel）已作废，
    // 原位换成两枚 3D 翻转手柄（红左蓝右），副标题仍在 _subtitleLabel。
    [self setupHeaderLogo];

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.textColor = [MenuAccentRed() colorWithAlphaComponent:0.88];
    _subtitleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    _subtitleLabel.backgroundColor = [UIColor clearColor];
    [_topBar addSubview:_subtitleLabel];

    [self refreshSubtitleText];
}

- (void)refreshSubtitleText {
    // v1.6.8：常态下这行小字由「NES 经典合集」艺术字接管，副标题留空；
    // 只有搜索态才让副标题回来显示命中数，两者共用同一行位置，绝不重叠。
    if (_searching) {
        // S5：搜索态不再显示「输入关键词开始搜索」这类引导小字，
        // 未输入时副标题直接留空，画面中间更干净。
        if (!_displayGames) {
            _subtitleLabel.text = @"";
        } else if (_displayGames.count == 0) {
            _subtitleLabel.text = @"没有匹配的游戏";
        } else {
            _subtitleLabel.text = [NSString stringWithFormat:@"命中 %lu 款 · 共 %lu 款",
                                   (unsigned long)_displayGames.count, (unsigned long)_games.count];
        }
    } else if (_logoTitleFrames.count > 0) {
        _subtitleLabel.text = @"";
    } else {
        // 艺术字没进包时的兜底：文字照旧，界面不会因此空一块
        _subtitleLabel.text = [NSString stringWithFormat:@"NES 经典合集 · 共 %lu 款", (unsigned long)_games.count];
    }

    BOOL showArtTitle = (!_searching && _logoTitleFrames.count > 0 && _logoTitleView.image != nil);
    _logoTitleView.hidden = !showArtTitle;
    _subtitleLabel.hidden = showArtTitle;
    _logoCountLabel.text = [NSString stringWithFormat:@"共 %lu 款", (unsigned long)_games.count];
    _logoCountLabel.hidden = !showArtTitle;
}

#pragma mark - v1.6.8 顶栏双手柄 logo + 「NES 经典合集」艺术字

// 单枚 52×24pt、厚 10pt、两枚间隔 9pt：底图已按 52 / 104 / 156 三档出好（1x / @2x / @3x）
static const CGFloat kLogoPadWidth = 40.0;  // v1.6.8 logo 缩到左上角小块，艺术字≤屏宽1/4
static const CGFloat kLogoPadHeight = 19.6;  // v1.6.8 logo 缩到左上角小块，艺术字≤屏宽1/4
static const CGFloat kLogoPadDepth = 8.0;  // v1.6.8 logo 缩到左上角小块，艺术字≤屏宽1/4
static const CGFloat kLogoPadGap = 7.0;  // v1.6.8 logo 缩到左上角小块，艺术字≤屏宽1/4
// 艺术字原图 113×18pt，正好和两枚手柄加起来同宽，天然左右对齐
static const CGFloat kLogoTitleWidth = 108.0;  // v1.6.8 logo 缩到左上角小块，艺术字≤屏宽1/4
static const CGFloat kLogoTitleHeight = 25.6;  // v1.6.8 logo 缩到左上角小块，艺术字≤屏宽1/4
static const CGFloat kLogoTitleGap = 1.0;  // v1.6.8 logo 缩到左上角小块，艺术字≤屏宽1/4
// 手柄一圈 4 秒、匀速；艺术字 8 帧 2.4 秒一循环
static const CFTimeInterval kLogoFlipPeriod  = 4.0;
static const CFTimeInterval kLogoTitlePeriod = 2.4;
static const NSUInteger kLogoTitleFrameCount = 8;
static const CGFloat kLogoPerspective     = -1.0 / 500.0;

- (void)setupHeaderLogo {
    _logoRowView = [[UIView alloc] initWithFrame:CGRectZero];
    _logoRowView.backgroundColor = [UIColor clearColor];
    _logoRowView.userInteractionEnabled = NO;
    [_topBar addSubview:_logoRowView];

    UIView *spinner = nil;
    UIImageView *front = nil;
    UIImageView *back = nil;
    NSArray *sides = nil;

    // 红左
    _logoRedStage = [self logoStageWithFrontName:@"logo_pad_red_front"
                                        backName:@"logo_pad_red_back"
                                        sideName:@"logo_pad_red_side"
                                         spinner:&spinner
                                           front:&front
                                            back:&back
                                           sides:&sides];
    _logoRedSpinner = spinner;
    _logoRedFront = front;
    _logoRedBack = back;
    _logoRedSides = sides;
    [_logoRowView addSubview:_logoRedStage];

    // 蓝右
    _logoBlueStage = [self logoStageWithFrontName:@"logo_pad_blue_front"
                                         backName:@"logo_pad_blue_back"
                                         sideName:@"logo_pad_blue_side"
                                          spinner:&spinner
                                            front:&front
                                             back:&back
                                            sides:&sides];
    _logoBlueSpinner = spinner;
    _logoBlueFront = front;
    _logoBlueBack = back;
    _logoBlueSides = sides;
    [_logoRowView addSubview:_logoBlueStage];

    // 手柄下方那行「NES 经典合集」艺术字（透明贴字，8 帧循环）
    [self setupHeaderLogoTitle];

    // 低电量切换、「减弱动态效果」切换都要立刻生效，不改动画以外的任何东西
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self
           selector:@selector(handleHeaderLogoMotionSettingChanged:)
               name:UIAccessibilityReduceMotionStatusDidChangeNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(handleHeaderLogoMotionSettingChanged:)
               name:NSProcessInfoPowerStateDidChangeNotification
             object:nil];
}

/// 「NES 经典合集」艺术字：只负责贴字，背景、opaque、遮罩一律不要，
/// 否则预览图里那种纯黑底就会跟着进包 —— 这是硬性红线。
- (void)setupHeaderLogoTitle {
    // v1.6.16 新艺术字单图（无数字），旧 8 帧循环下线
    UIImage *titleImg = [UIImage imageNamed:@"logo_title_ne_still"];
    _logoTitleFrames = titleImg ? @[titleImg] : @[];

    UIImage *still = [UIImage imageNamed:@"logo_title_ne_still"];
    if (!still && _logoTitleFrames.count > 0) {
        still = _logoTitleFrames.firstObject;
    }

    _logoTitleView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _logoTitleView.backgroundColor = [UIColor clearColor];   // 绝不留底色
    _logoTitleView.opaque = NO;                             // 绝不画背板
    _logoTitleView.contentMode = UIViewContentModeScaleAspectFit;
    _logoTitleView.layer.contentsGravity = kCAGravityResize;
    _logoTitleView.userInteractionEnabled = NO;
    _logoTitleView.image = still;                           // 00 帧静态兜底
    _logoTitleView.hidden = (still == nil);
    [_topBar addSubview:_logoTitleView];

    // v1.6.16 数量胶囊：数字读 _games.count，删除/恢复后 refreshSubtitleText 实时更新
    _logoCountLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _logoCountLabel.textAlignment = NSTextAlignmentCenter;
    _logoCountLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    _logoCountLabel.textColor = [UIColor colorWithRed:0.35 green:0.27 blue:0.15 alpha:1.0];
    _logoCountLabel.backgroundColor = [UIColor colorWithRed:0.98 green:0.94 blue:0.84 alpha:0.92];
    _logoCountLabel.layer.cornerRadius = 9.0;
    _logoCountLabel.layer.masksToBounds = YES;
    _logoCountLabel.layer.borderWidth = 1.0;
    _logoCountLabel.layer.borderColor = [UIColor colorWithRed:0.75 green:0.59 blue:0.31 alpha:0.9].CGColor;
    _logoCountLabel.userInteractionEnabled = NO;
    [_topBar addSubview:_logoCountLabel];
}

/// 一枚手柄的完整层结构：stage（管透视）→ spinner（管旋转）→ front / back / 左右侧壁
- (UIView *)logoStageWithFrontName:(NSString *)frontName
                          backName:(NSString *)backName
                          sideName:(NSString *)sideName
                           spinner:(UIView **)spinnerOut
                             front:(UIImageView **)frontOut
                              back:(UIImageView **)backOut
                             sides:(NSArray **)sidesOut {
    UIView *stage = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, kLogoPadWidth, kLogoPadHeight)];
    stage.backgroundColor = [UIColor clearColor];
    stage.userInteractionEnabled = NO;

    // 透视只能设在父层的 sublayerTransform 上：旋转动画改的是子层自己的 rotate.y，
    // 如果把 m34 塞进子层的 transform，会被每一帧的动画值直接覆盖掉，画面就没有纵深了。
    CATransform3D perspective = CATransform3DIdentity;
    perspective.m34 = kLogoPerspective;
    stage.layer.sublayerTransform = perspective;
    stage.layer.allowsEdgeAntialiasing = YES;

    UIView *spinner = [[UIView alloc] initWithFrame:stage.bounds];
    spinner.backgroundColor = [UIColor clearColor];
    spinner.userInteractionEnabled = NO;
    // 注意：这里绝不能开 masksToBounds，3D 旋转时伸出来的部分会被方框裁掉
    [stage addSubview:spinner];

    UIImageView *front = [self logoPadImageViewNamed:frontName];
    front.frame = spinner.bounds;
    [spinner addSubview:front];

    UIImageView *back = [self logoPadImageViewNamed:backName];
    back.frame = spinner.bounds;
    back.alpha = 0.0;
    [spinner addSubview:back];

    // 左右侧壁：10×24pt 的窄条，各自绕 Y 轴立 90° 贴在盒子两端。
    // 转到 90° / 270° 时看到的是这块真侧面，而不是两张图硬对翻。
    NSMutableArray *sideViews = [NSMutableArray array];
    for (NSInteger k = 0; k < 2; k++) {
        UIImageView *side = [self logoPadImageViewNamed:sideName];
        side.frame = CGRectMake(0.0, 0.0, kLogoPadDepth, kLogoPadHeight);
        [spinner addSubview:side];
        [sideViews addObject:side];
    }

    if (spinnerOut) *spinnerOut = spinner;
    if (frontOut) *frontOut = front;
    if (backOut) *backOut = back;
    if (sidesOut) *sidesOut = [sideViews copy];
    return stage;
}

- (UIImageView *)logoPadImageViewNamed:(NSString *)name {
    UIImageView *view = [[UIImageView alloc] initWithFrame:CGRectZero];
    view.backgroundColor = [UIColor clearColor];
    view.contentMode = UIViewContentModeScaleAspectFit;
    view.userInteractionEnabled = NO;
    view.opaque = NO;
    view.image = [UIImage imageNamed:name];
    // 图没进包时不要留一块空框，直接不显示（不影响其他任何 UI）
    view.hidden = (view.image == nil);
    return view;
}

/// 把一张张平面图拼成一块真有厚度的盒子：正面推 +Z 半个厚度、背面反过来贴、两侧壁立起来
- (void)applyLogoBoxGeometryToSpinner:(UIView *)spinner
                                front:(UIImageView *)front
                                 back:(UIImageView *)back
                                sides:(NSArray *)sides
                             padWidth:(CGFloat)padW
                            padHeight:(CGFloat)padH
                                depth:(CGFloat)depth {
    if (!spinner) return;

    CGRect box = CGRectMake(0.0, 0.0, padW, padH);
    CGFloat halfD = depth * 0.5;

    // 改 frame 前先把 transform 归位，否则 frame 会按旧 transform 反推，越改越歪
    if (front) {
        front.layer.transform = CATransform3DIdentity;
        front.frame = box;
        front.layer.transform = CATransform3DMakeTranslation(0.0, 0.0, halfD);
    }
    if (back) {
        back.layer.transform = CATransform3DIdentity;
        back.frame = box;
        // 先绕 Y 转 180°，等于把它贴在纸板背面；再推 +Z 半个厚度，落到盒子的最后面
        back.layer.transform = CATransform3DConcat(CATransform3DMakeRotation(M_PI, 0.0, 1.0, 0.0),
                                                   CATransform3DMakeTranslation(0.0, 0.0, halfD));
    }
    for (NSUInteger i = 0; i < sides.count; i++) {
        UIImageView *side = sides[i];
        side.layer.transform = CATransform3DIdentity;
        // 侧壁自身宽度就是厚度，先摆到盒子中心，转起来后再平移到左右两端
        side.frame = CGRectMake((padW - depth) * 0.5, 0.0, depth, padH);
        CATransform3D rot = CATransform3DMakeRotation((i == 0 ? -M_PI_2 : M_PI_2), 0.0, 1.0, 0.0);
        side.layer.transform = CATransform3DTranslate(rot, (i == 0 ? -padW : padW) * 0.5, 0.0, 0.0);
    }
}

/// 顶栏左上角这块的布局：两枚手柄等比缩放塞进可用宽度，艺术字顺到下一行
- (void)layoutHeaderLogoWithMaxWidth:(CGFloat)maxWidth {
    if (!_logoRowView) return;

    // v1.6.8：logo 整体缩到左上角小块（手柄行+艺术字+数量胶囊总宽约164pt），右端远离顶部中央的灯
    CGFloat naturalW = kLogoTitleWidth + 6.0 + 54.0;
    CGFloat scale = 1.0;
    if (maxWidth > 1.0 && maxWidth < naturalW) {
        scale = MAX(0.55, maxWidth / naturalW);
    } else if (maxWidth > 430.0) {
        scale = 1.15;   // iPad 略放大，艺术字仍远小于屏宽 1/4
    }
    _logoScale = scale;

    CGFloat padW = kLogoPadWidth * scale;
    CGFloat padH = kLogoPadHeight * scale;
    CGFloat gap = kLogoPadGap * scale;
    CGFloat depth = kLogoPadDepth * scale;
    CGFloat titleH = kLogoTitleHeight * scale;
    // v1.6.8：艺术字定宽不再向右伸展（108pt ≤ 屏宽 1/4），右侧数量胶囊，整体远离灯
    CGFloat countW = 54.0 * scale;
    CGFloat titleW = kLogoTitleWidth * scale;
    CGFloat rowW = padW * 2.0 + gap;

    // 两行合起来在 48pt 顶栏里垂直居中：手柄在上，艺术字在下
    CGFloat totalH = padH + kLogoTitleGap + titleH;
    CGFloat top = floor((kTopBarHeight - totalH) * 0.5);
    if (top < 0.0) top = 0.0;

    _logoRowView.frame = CGRectMake(0.0, top, rowW, padH);
    _logoRedStage.frame = CGRectMake(0.0, 0.0, padW, padH);
    _logoBlueStage.frame = CGRectMake(padW + gap, 0.0, padW, padH);
    _logoRedSpinner.frame = _logoRedStage.bounds;
    _logoBlueSpinner.frame = _logoBlueStage.bounds;

    [self applyLogoBoxGeometryToSpinner:_logoRedSpinner
                                  front:_logoRedFront
                                   back:_logoRedBack
                                  sides:_logoRedSides
                               padWidth:padW
                              padHeight:padH
                                  depth:depth];
    [self applyLogoBoxGeometryToSpinner:_logoBlueSpinner
                                  front:_logoBlueFront
                                   back:_logoBlueBack
                                  sides:_logoBlueSides
                               padWidth:padW
                              padHeight:padH
                                  depth:depth];

    // 艺术字紧跟手柄正下方，宽度跟手柄一起缩，绝不越到右边搜索胶囊上
    CGFloat titleY = CGRectGetMaxY(_logoRowView.frame) + kLogoTitleGap;
    _logoTitleView.frame = CGRectMake(0.0, titleY, titleW, titleH);
    _logoCountLabel.frame = CGRectMake(titleW + 6.0, titleY + floor((titleH - 18.0 * scale) * 0.5),
                                       countW, 18.0 * scale);

    // 副标题（搜索态的命中数）与艺术字共用同一行位置：宽度不够时只轻微缩字号
    CGFloat availableW = MAX(40.0, maxWidth > 1.0 ? maxWidth : rowW);
    UIFont *baseFont = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    _subtitleLabel.font = baseFont;
    // 按「最长可能文本」量一次最坏宽度来定档：搜索框里每敲一个字都不会让字号来回抖，
    // 也不用为了副标题重排去触发整屏布局。
    CGFloat worstW = 0.0;
    NSArray *samples = @[@"NES 经典合集 · 共 9999 款", @"命中 9999 款 · 共 9999 款"];
    for (NSString *sample in samples) {
        worstW = MAX(worstW, [sample sizeWithAttributes:@{ NSFontAttributeName : baseFont }].width);
    }
    if (worstW > availableW && worstW > 1.0) {
        CGFloat shrunk = floor(12.0 * availableW / worstW * 10.0) / 10.0;
        shrunk = MAX(9.0, MIN(12.0, shrunk));
        _subtitleLabel.font = [UIFont systemFontOfSize:shrunk weight:UIFontWeightRegular];
    }
    _subtitleLabel.frame = CGRectMake(0.0, titleY, availableW, titleH);
}

/// 低电量 / 减弱动态效果 —— 两者任一开启就静止显示正面图与 00 帧艺术字
- (BOOL)headerLogoMotionAllowed {
    if (UIAccessibilityIsReduceMotionEnabled()) return NO;
    if (@available(iOS 9.0, *)) {
        if ([NSProcessInfo processInfo].isLowPowerModeEnabled) return NO;
    }
    return YES;
}

- (void)handleHeaderLogoMotionSettingChanged:(NSNotification *)note {
    [self refreshHeaderLogoMotion];
}

/// 全局唯一的开关：该动就重建动画，不该动就停成正面静帧
- (void)refreshHeaderLogoMotion {
    if (!_logoRedSpinner || !_logoBlueSpinner) return;

    if (![self headerLogoMotionAllowed]) {
        [self stopHeaderLogoAnimation];
        return;
    }
    [self startHeaderLogoAnimation];
}

- (void)startHeaderLogoAnimation {
    // 还没上屏不启（present 游戏、切后台时 layer 不在渲染树里，动画加了也白加）
    if (!self.isViewLoaded || self.view.window == nil) return;
    // 已经在跑就别重建，回前台重复调用也安全
    if ([_logoRedStage.layer animationForKey:@"logoFloat"] &&
        [_logoBlueStage.layer animationForKey:@"logoFloat"]) {
        return;
    }

    CFTimeInterval begin = CACurrentMediaTime();
    // v1.6.16 双手柄浮动摇摆（不旋转）：上下浮动 + 小角度摇摆，交错节奏
    NSArray<UIView *> *stages = @[_logoRedStage, _logoBlueStage];
    for (NSUInteger i = 0; i < stages.count; i++) {
        UIView *stage = stages[i];
        CABasicAnimation *floatAnim = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        floatAnim.fromValue = @(-2.5);
        floatAnim.toValue = @(2.5);
        floatAnim.duration = 2.2;
        floatAnim.autoreverses = YES;
        floatAnim.repeatCount = HUGE_VALF;
        floatAnim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        floatAnim.beginTime = begin - (CFTimeInterval)i * 1.1;
        [stage.layer addAnimation:floatAnim forKey:@"logoFloat"];
        CABasicAnimation *tilt = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        tilt.fromValue = @(-3.0 * M_PI / 180.0);
        tilt.toValue = @(3.0 * M_PI / 180.0);
        tilt.duration = 2.2;
        tilt.autoreverses = YES;
        tilt.repeatCount = HUGE_VALF;
        tilt.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        tilt.beginTime = begin - (CFTimeInterval)i * 1.1;
        [stage.layer addAnimation:tilt forKey:@"logoTilt"];
    }
}

/// 艺术字 8 帧逐帧循环：2.4 秒一轮，回前台/低电量恢复时统一按同一个时间基准起跑
- (void)startLogoTitleAnimationWithBeginTime:(CFTimeInterval)beginTime {
    if (!_logoTitleView || _logoTitleFrames.count < 2) return;
    if ([_logoTitleView.layer animationForKey:@"logoTitleCycle"]) return;

    NSMutableArray *images = [NSMutableArray arrayWithCapacity:_logoTitleFrames.count];
    for (UIImage *img in _logoTitleFrames) {
        if (img.CGImage) [images addObject:(id)img.CGImage];
    }
    if (images.count < 2) return;

    CAKeyframeAnimation *anim = [CAKeyframeAnimation animationWithKeyPath:@"contents"];
    anim.values = images;
    anim.calculationMode = kCAAnimationDiscrete;   // 逐帧硬切，不做渐变叠影
    anim.duration = kLogoTitlePeriod;
    anim.repeatCount = HUGE_VALF;
    anim.beginTime = beginTime;
    anim.fillMode = kCAFillModeBoth;
    anim.removedOnCompletion = NO;
    anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    [_logoTitleView.layer addAnimation:anim forKey:@"logoTitleCycle"];
}

- (void)addLogoFlipToSpinner:(UIView *)spinner
                       front:(UIImageView *)front
                        back:(UIImageView *)back
                   clockwise:(BOOL)clockwise
                   beginTime:(CFTimeInterval)beginTime {
    if (!spinner) return;

    // 绕 Y 轴匀速一整圈；正转 / 反转只差一个符号
    CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.y"];
    spin.fromValue = @(0.0);
    spin.toValue = @(clockwise ? (2.0 * M_PI) : (-2.0 * M_PI));
    spin.duration = kLogoFlipPeriod;
    spin.repeatCount = HUGE_VALF;
    spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    spin.beginTime = beginTime;
    spin.fillMode = kCAFillModeBoth;
    spin.removedOnCompletion = NO;
    [spinner.layer addAnimation:spin forKey:@"logoFlip"];

    // 正 / 背面换图时机：90° 在 0.25、270° 在 0.75。留 ±2ms 硬切，
    // 避免两面同时半透明互相透色。
    CAKeyframeAnimation *frontFade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    frontFade.values = @[ @1.0, @1.0, @0.0, @0.0, @1.0, @1.0 ];
    frontFade.keyTimes = @[ @0.0, @0.2495, @0.2505, @0.7495, @0.7505, @1.0 ];
    frontFade.duration = kLogoFlipPeriod;
    frontFade.repeatCount = HUGE_VALF;
    frontFade.beginTime = beginTime;
    frontFade.fillMode = kCAFillModeBoth;
    frontFade.removedOnCompletion = NO;
    frontFade.calculationMode = kCAAnimationDiscrete;
    [front.layer addAnimation:frontFade forKey:@"logoFlipFade"];

    CAKeyframeAnimation *backFade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    backFade.values = @[ @0.0, @0.0, @1.0, @1.0, @0.0, @0.0 ];
    backFade.keyTimes = @[ @0.0, @0.2495, @0.2505, @0.7495, @0.7505, @1.0 ];
    backFade.duration = kLogoFlipPeriod;
    backFade.repeatCount = HUGE_VALF;
    backFade.beginTime = beginTime;
    backFade.fillMode = kCAFillModeBoth;
    backFade.removedOnCompletion = NO;
    backFade.calculationMode = kCAAnimationDiscrete;
    [back.layer addAnimation:backFade forKey:@"logoFlipFade"];
}

- (void)stopHeaderLogoAnimation {
    // 停就停在「正面 + 00 帧」这一个完全静态的画面，不动别的任何东西
    [_logoRedStage.layer removeAnimationForKey:@"logoFloat"];
    [_logoBlueStage.layer removeAnimationForKey:@"logoFloat"];
    [_logoRedStage.layer removeAnimationForKey:@"logoTilt"];
    [_logoBlueStage.layer removeAnimationForKey:@"logoTilt"];
    _logoRedSpinner.layer.transform = CATransform3DIdentity;
    _logoBlueSpinner.layer.transform = CATransform3DIdentity;

    [_logoRedFront.layer removeAnimationForKey:@"logoFlipFade"];
    [_logoRedBack.layer removeAnimationForKey:@"logoFlipFade"];
    [_logoBlueFront.layer removeAnimationForKey:@"logoFlipFade"];
    [_logoBlueBack.layer removeAnimationForKey:@"logoFlipFade"];

    _logoRedFront.layer.opacity = 1.0;
    _logoRedBack.layer.opacity = 0.0;
    _logoBlueFront.layer.opacity = 1.0;
    _logoBlueBack.layer.opacity = 0.0;

    [_logoTitleView.layer removeAnimationForKey:@"logoTitleCycle"];
    if (_logoTitleFrames.count > 0) {
        _logoTitleView.image = _logoTitleFrames.firstObject;   // 00 帧静帧兜底
    }
}


#pragma mark - 搜索栏（真玻璃）

- (void)setupSearchBar {
    UIBlurEffect *effect = nil;
    if (@available(iOS 13.0, *)) {
        // S5：UltraThin 比 Thin 更薄，透出更多底图，才是液态玻璃的透感
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];
    } else {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleLight];
    }

    _searchFieldHost = [[UIVisualEffectView alloc] initWithEffect:effect];
    _searchFieldHost.layer.masksToBounds = YES;
    _searchFieldHost.layer.borderWidth = 0.0;   // 描边交给 rimLayer，才能做出上亮下暗的厚边
    [_topBar addSubview:_searchFieldHost];

    // S5：iOS 26 的 Liquid Glass 是系统材质，iOS 18 无对应 API，这里自绘逼近：
    // 极淡底衬 + 超薄毛玻璃 + 顶亮底暗的液面高光 + 1pt 半透描边 + 胶囊圆角。
    UIView *veil = [[UIView alloc] initWithFrame:CGRectZero];
    veil.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    veil.userInteractionEnabled = NO;
    veil.tag = 9101;
    [_searchFieldHost.contentView addSubview:veil];

    _searchSheenLayer = [CAGradientLayer layer];
    _searchSheenLayer.colors = @[(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
                                 (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.04].CGColor,
                                 (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
                                 (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.13].CGColor];
    _searchSheenLayer.locations = @[@0.0, @0.30, @0.74, @1.0];
    _searchSheenLayer.startPoint = CGPointMake(0.0, 0.0);
    _searchSheenLayer.endPoint = CGPointMake(0.0, 1.0);
    [_searchFieldHost.contentView.layer addSublayer:_searchSheenLayer];

    _searchRimLayer = [CAShapeLayer layer];
    _searchRimLayer.fillColor = [UIColor clearColor].CGColor;
    _searchRimLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.58].CGColor;
    _searchRimLayer.lineWidth = 1.0;
    [_searchFieldHost.contentView.layer addSublayer:_searchRimLayer];

    _searchIconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _searchIconView.image = [MenuMagnifierImage(12.0, MenuDeepRed())
                             imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    _searchIconView.contentMode = UIViewContentModeCenter;
    _searchIconView.userInteractionEnabled = NO;
    [_searchFieldHost.contentView addSubview:_searchIconView];

    _searchField = [[UITextField alloc] initWithFrame:CGRectZero];
    _searchField.delegate = self;
    _searchField.backgroundColor = [UIColor clearColor];
    _searchField.borderStyle = UITextBorderStyleNone;
    _searchField.returnKeyType = UIReturnKeySearch;
    _searchField.autocorrectionType = UITextAutocorrectionTypeNo;
    _searchField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _searchField.textColor = MenuDeepRed();
    _searchField.tintColor = MenuAccentRed();
    _searchField.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    _searchField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:@"找游戏"
            attributes:@{NSForegroundColorAttributeName: [MenuDeepRed() colorWithAlphaComponent:0.55],
                         NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular]}];
    [_searchField addTarget:self action:@selector(searchFieldEditingChanged:)
           forControlEvents:UIControlEventEditingChanged];
    [_searchFieldHost.contentView addSubview:_searchField];

    // 批次五：折射层压到 contentView 最底层——模糊之上、白纱与胶囊描边之下，
    // 这样它只负责"透过玻璃看底图"，不会盖掉白纱提亮和 rim 边线
    _searchRefractionView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _searchRefractionView.contentMode = UIViewContentModeScaleToFill;
    _searchRefractionView.userInteractionEnabled = NO;
    _searchRefractionView.hidden = YES;
    [_searchFieldHost.contentView insertSubview:_searchRefractionView atIndex:0];

    // S5：右侧红色圆形按钮按反馈删除，取消搜索改由输入框清除按钮与键盘回车承担
}

- (void)searchFieldEditingChanged:(UITextField *)field {
    if (!_searching) {
        [self applySearchingState:YES];
    }
    [self performSearchWithKeyword:field.text];
}

- (void)handleSearchActionTap:(UIButton *)sender {
    // S5 起右侧红圆按钮已删除，此方法不再有控件入口，仅作兼容保留：
    // 搜索态下等价于「结束搜索」，非搜索态等价于「进入搜索」。
    if (_searching) {
        [_searchField resignFirstResponder];
        [self endSearchingAndRestoreTabs];
        return;
    }
    [_searchField becomeFirstResponder];
    [self applySearchingState:YES];
}

/// 批次二修复：结束搜索的唯一出口。
/// S5 删掉右侧红按钮后，旧的退出分支（handleSearchActionTap:）成了死代码，
/// 回车与清除按钮都只做了各自的小动作，从不调 applySearchingState:NO，
/// 于是 _searching 卡在 YES、_tabBarHost 停在 alpha 0 且 hidden，
/// 游戏库/存档/收藏/设置这排标签就再也唤不起来了。所有退出路径统一走这里。
- (void)endSearchingAndRestoreTabs {
    _searchField.text = @"";
    _displayGames = nil;
    _searchEmptyView.hidden = YES;

    if (_searching) {
        [self applySearchingState:NO];
        return;
    }

    // 标记已是 NO 的情况：仍要重申一次标签栏可见，修复可能已存在的隐藏残留
    _tabBarHost.hidden = NO;
    _tabBarHost.alpha = 1.0;
    [self refreshSubtitleText];
    [_collectionView reloadData];
    [self.view setNeedsLayout];
}

#pragma mark - 搜索执行

- (void)performSearchWithKeyword:(NSString *)keyword {
    NSString *q = [keyword stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (q.length == 0) {
        _displayGames = nil;
        _searchEmptyView.hidden = YES;
    } else {
        NSArray<NSNumber *> *hits = [_searchIndex searchGameIndicesWithKeyword:q];
        _displayGames = hits;
        _searchEmptyView.hidden = (hits.count > 0);
    }

    [self refreshSubtitleText];
    [_collectionView reloadData];
    if (_collectionView.contentOffset.y > 0.0) {
        [_collectionView setContentOffset:CGPointZero animated:NO];
    }
}

/// 搜索态：隐藏底部标签栏，列表区向下延伸；退出后完整恢复
- (void)applySearchingState:(BOOL)searching {
    if (_searching == searching) return;
    _searching = searching;

    // S5：按钮已删除，聚焦态只靠描边和底衬提亮表达，避免玻璃片上出现硬色块。
    // 批次三：具体色值统一交给 applyChromeThemeNight: —— 聚焦提亮与日夜配色只留一个来源，
    // 否则夜间搜索一次就会被这里的日间硬编码白刷回去，玻璃片上突然亮一块。
    [self applyChromeThemeNight:_themeNight];

    if (searching) {
        _tabBarHost.hidden = NO;
        [UIView animateWithDuration:0.20 animations:^{
            self->_tabBarHost.alpha = 0.0;
        } completion:^(BOOL finished) {
            if (self->_searching) {
                self->_tabBarHost.hidden = YES;
            }
        }];
    } else {
        // 批次二修复：先复位 hidden 再拉 alpha，并在 completion 里兜一次，
        // 防止搜索态那次「淡出后 hidden」的动画完成回调残留，把标签栏永久藏死。
        _tabBarHost.hidden = NO;
        [UIView animateWithDuration:0.20 animations:^{
            self->_tabBarHost.alpha = 1.0;
        } completion:^(BOOL finished) {
            if (!self->_searching) {
                self->_tabBarHost.hidden = NO;
                self->_tabBarHost.alpha = 1.0;
            }
        }];
        _displayGames = nil;
        _searchEmptyView.hidden = YES;
        [_collectionView reloadData];
    }

    [self refreshSubtitleText];
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.20 animations:^{
        [self.view layoutIfNeeded];
    }];
}

#pragma mark - 页面容器

- (void)setupPageContainer {
    _pageContainer = [[UIView alloc] initWithFrame:CGRectZero];
    _pageContainer.backgroundColor = [UIColor clearColor];
    _pageContainer.clipsToBounds = YES;
    [self.view addSubview:_pageContainer];
}

/// 取页面视图，首次访问时创建后常驻，避免切页重建导致滚动位置丢失
- (UIView *)pageViewForTab:(MenuTabIndex)tab {
    if (tab < 0 || tab >= MenuTabIndexCount) return nil;

    id cached = _pageViews[(NSUInteger)tab];
    if ([cached isKindOfClass:[UIView class]]) {
        return (UIView *)cached;
    }

    UIView *page = nil;
    switch (tab) {
        case MenuTabIndexLibrary:
            page = [[UIView alloc] initWithFrame:CGRectZero];
            page.backgroundColor = [UIColor clearColor];
            [_pageContainer addSubview:page];
            // 游戏库页承载网格，实例由 setupCollectionView 创建后挂入
            if (_collectionView) {
                [_collectionView removeFromSuperview];
                _collectionView.frame = page.bounds;
                [page addSubview:_collectionView];
            }
            break;
        case MenuTabIndexSaves: {
            // P2 分类页：品类胶囊 + 复用卡片网格，替掉原来那块「暂无分类」空态。
            // 旧空态的 detail「游戏内保存进度后，这里会集中显示」本身就是误配文案，随空态一并删除。
            NESCategoryPageView *category = [[NESCategoryPageView alloc] initWithFrame:CGRectZero];
            __weak typeof(self) weakSelf = self;
            category.onOpenIdentifier = ^(NSString *ident) {
                [weakSelf presentFavoritesLongPressMenuForIdentifier:ident];
            };
            category.onLongPressIdentifier = ^(NSString *ident) {
                [weakSelf presentFavoritesLongPressMenuForIdentifier:ident];
            };
            // P3：分类页网格的拖动节奏并进菜单页这唯一的时基——
            // 拖动即停帧、停稳 150 ms 后再开播，和库页同一条手感，也保证全工程只有一个 displaylink
            category.onGridScrollBegan = ^{
                [weakSelf pauseFrameEffects];
            };
            category.onGridScrollSettled = ^{
                [weakSelf resumeFrameEffects];
            };
            // 出生那一刻就喂好数据与日夜配色，深夜第一次切过来不会闪一帧日间胶囊
            [category reloadWithGames:_games favorites:[self favoriteIdentifierSet] night:_themeNight];
            page = category;
            [_pageContainer addSubview:page];
            break;
        }
        case MenuTabIndexFavorites: {
            NESFavoritesPageView *fav = [[NESFavoritesPageView alloc] initWithFrame:CGRectZero];
            __weak typeof(self) weakSelf = self;
            fav.onOpenIdentifier = ^(NSString *ident) {
                [weakSelf presentFavoritesLongPressMenuForIdentifier:ident];
            };
            fav.onLongPressIdentifier = ^(NSString *ident) {
                [weakSelf presentFavoritesLongPressMenuForIdentifier:ident];
            };
            // 批量取消：一次落库 + 一次刷新，避免逐款播动效把页面拖成幻灯片
            fav.onBulkUnfavorite = ^(NSArray<NSString *> *idents) {
                [weakSelf handleBulkUnfavoriteWithIdentifiers:idents];
            };
            // 批量清除：先弹玻璃确认，确认后按勾选快照动存储
            fav.onClearVisitsRequest = ^(NSArray<NSString *> *identifiers, NSInteger totalCount) {
                [weakSelf presentClearVisitsConfirmForIdentifiers:identifiers totalCount:totalCount];
            };
            [fav applyThemeNight:_themeNight];
            page = fav;
            [_pageContainer addSubview:page];
            break;
        }
        case MenuTabIndexSeries: {
            NESSeriesPageView *series = [[NESSeriesPageView alloc] initWithFrame:CGRectZero];
            __weak typeof(self) weakSelf = self;
            series.onOpenIdentifier = ^(NSString *ident) {
                [weakSelf presentFavoritesLongPressMenuForIdentifier:ident];
            };
            series.onLongPressIdentifier = ^(NSString *ident) {
                [weakSelf presentFavoritesLongPressMenuForIdentifier:ident];
            };
            series.onSeriesAction = ^(NSString *name, NSArray<NSString *> *idents, BOOL isFavorite) {
                [weakSelf presentSeriesActionForName:name identifiers:idents isFavorite:isFavorite];
            };
            [series reloadWithGames:_games night:_themeNight];
            page = series;
            [_pageContainer addSubview:page];
            break;
        }
        case MenuTabIndexSettings: {
            // 批次三十六：设置页替掉「即将开放」空态，左右两栏竖排，当前只有「导出日志」一个入口
            NESSettingsPageView *settings = [[NESSettingsPageView alloc] initWithFrame:CGRectZero];
            __weak typeof(self) weakSelf = self;
            settings.onExportLog = ^{
                [weakSelf presentExportLogConfirm];
            };
            settings.onShowLogPath = ^{ [weakSelf presentLogLocationAlert]; };
            [settings applyThemeNight:_themeNight];
            [settings setDialogThemeNight:_themeIsNight];
            page = settings;
            [_pageContainer addSubview:page];
            break;
        }
        default:
            break;
    }

    if (!page) return nil;

    page.clipsToBounds = YES;
    page.hidden = YES;
    // 批次三：页面是懒建的，出生那一刻就得穿上当前的日夜配色，
    // 否则深夜第一次切到存档页会闪一下日间白字
    if ([page isKindOfClass:[MenuEmptyStateView class]]) {
        [(MenuEmptyStateView *)page applyThemeNight:_themeNight];
    }
    _pageViews[(NSUInteger)tab] = page;
    return page;
}

#pragma mark - 网格

- (void)setupCollectionView {
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.minimumInteritemSpacing = kGridColumnGap;
    layout.minimumLineSpacing = kGridRowGap;
    layout.sectionInset = UIEdgeInsetsMake(10.0, 0.0, 28.0, 0.0);

    _collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    _collectionView.backgroundColor = [UIColor clearColor];
    _collectionView.dataSource = self;
    _collectionView.delegate = self;
    _collectionView.alwaysBounceVertical = YES;
    _collectionView.showsVerticalScrollIndicator = YES;
    _collectionView.indicatorStyle = UIScrollViewIndicatorStyleBlack;
    _collectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    // 搁板会外扩到卡片边界外，关闭裁剪避免首末列被切
    _collectionView.clipsToBounds = NO;
    [_collectionView registerClass:[GameCell class] forCellWithReuseIdentifier:@"GameCell"];

    // 收藏框架：卡带长按出「快速读档 / 收藏」，短按仍然是进游戏

    // 触发游戏库页创建，把网格挂到容器内的库页上
    [self pageViewForTab:MenuTabIndexLibrary];
}

- (void)setupSearchEmptyState {
    _searchEmptyView = [[MenuEmptyStateView alloc] initWithHeadline:@"没有找到相关游戏"
                                                             detail:@"换个关键词，或试试拼音首字母"];
    UIView *libraryPage = [self pageViewForTab:MenuTabIndexLibrary];
    _searchEmptyView.frame = libraryPage.bounds;
    _searchEmptyView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _searchEmptyView.hidden = YES;
    [libraryPage addSubview:_searchEmptyView];
}

- (void)layoutGridItemSize {
    UICollectionViewFlowLayout *layout = (UICollectionViewFlowLayout *)_collectionView.collectionViewLayout;
    if (![layout isKindOfClass:[UICollectionViewFlowLayout class]]) return;

    CGFloat avail = _collectionView.bounds.size.width - layout.sectionInset.left - layout.sectionInset.right;
    if (avail <= 0.0) return;

    CGFloat gap = layout.minimumInteritemSpacing;
    CGFloat cellW = floor((avail - gap * (CGFloat)(kGridColumns - 1)) / (CGFloat)kGridColumns);
    CGFloat availH = _collectionView.bounds.size.height - 10.0 - kGridRowGap;
    CGFloat itemH = MIN(kGridCardHeight + kGridShelfSpace, MAX(96.0, floor(availH/2.0)));
    CGSize target = CGSizeMake(cellW, itemH);
    if (!CGSizeEqualToSize(layout.itemSize, target)) {
        layout.itemSize = target;
        [layout invalidateLayout];
    }
}

#pragma mark - 标签栏

- (void)setupTabBar {
    _tabBarHost = [[UIView alloc] initWithFrame:CGRectZero];
    _tabBarHost.backgroundColor = [UIColor clearColor];
    _tabBarHost.layer.shadowColor = [UIColor blackColor].CGColor;
    _tabBarHost.layer.shadowOpacity = 0.16;
    _tabBarHost.layer.shadowRadius = 14.0;
    _tabBarHost.layer.shadowOffset = CGSizeMake(0.0, 4.0);
    [self.view addSubview:_tabBarHost];

    UIBlurEffect *effect = nil;
    if (@available(iOS 13.0, *)) {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialLight];
    } else {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleLight];
    }

    _tabBar = [[UIVisualEffectView alloc] initWithEffect:effect];
    // v1.7.2 主人定：底部长条胶囊去掉，只放五个图标
    _tabBar.layer.cornerRadius = 0;
    _tabBar.layer.masksToBounds = NO;
    _tabBar.layer.borderWidth = 0;
    _tabBar.backgroundColor = [UIColor clearColor];
    _tabBarHost.layer.shadowOpacity = 0;
    [_tabBarHost addSubview:_tabBar];

    // 白纱提亮，让白底图上的玻璃更干净
    _tabVeil = [[UIView alloc] initWithFrame:CGRectZero];
    // 批次三十四：标签栏白纱 0.16 → 0.096（原值 0.6 倍）
    _tabVeil.backgroundColor = [UIColor clearColor]; // v1.7.2 去胶囊白纱
    _tabVeil.userInteractionEnabled = NO;
    [_tabBar.contentView addSubview:_tabVeil];

    // 批次八：第二项由「存档」改名为「分类」（枚举 MenuTabIndexSaves 与页面逻辑保持不变）
    NSArray<NSString *> *titles = @[@"游戏库", @"分类", @"收藏", @"系列", @"设置"];
    _tabItems = [NSMutableArray arrayWithCapacity:titles.count];
    for (NSUInteger i = 0; i < titles.count; i++) {
        MenuTabItem *item = [[MenuTabItem alloc] initWithTitle:titles[i] tabIndex:(MenuTabIndex)i];
        [item addTarget:self action:@selector(handleTabItemTap:) forControlEvents:UIControlEventTouchUpInside];
        [_tabBar.contentView addSubview:item];
        [_tabItems addObject:item];
    }
}

- (void)handleTabItemTap:(MenuTabItem *)sender {
    if (!sender) return;
    // 批次二十九：长按菜单（快速读档 / 收藏）刚收起来的那一下触摸，不能顺带把页切成收藏页
    if (gTabSuppressUntil > 0.0 && CACurrentMediaTime() < gTabSuppressUntil) return;
    [self selectTab:sender.tabIndex];
}

/// 切页：只做显隐，页面实例与滚动位置保持不变
- (void)selectTab:(MenuTabIndex)tab {
    if (tab < 0 || tab >= MenuTabIndexCount) return;

    _selectedTab = tab;

    // 长按弹层不跨页存活
    [NESCardActionMenu dismissFromView:self.view animated:NO];

    // 离开收藏页就把展开 / 勾选态复位，下次进来回到双区基线
    if (tab != MenuTabIndexFavorites) {
        id favObj = _pageViews[(NSUInteger)MenuTabIndexFavorites];
        if ([favObj isKindOfClass:[NESFavoritesPageView class]]) {
            [(NESFavoritesPageView *)favObj resetTransientState];
        }
        [NESGlassConfirmView dismissAllFromView:self.view animated:NO];
    }

    // 每次进收藏页都按最新数据重建，收藏 / 访问记录随时是准的
    if (tab == MenuTabIndexFavorites) {
        [self refreshFavoritesPageAnimated:YES];
    }

    // 分类页同理：款数、星标、存档点都可能刚变过，进页面先按最新库与收藏态刷一遍
    // （胶囊名单没变时只刷样式，不会把选中品类和滚动位置刷掉）
    // 批次四十一：进设置页先按最新默认值刷一遍自动存档卡片（游戏内面板可能刚改过）
    if (tab == MenuTabIndexSettings) {
        id settingsObj = _pageViews[(NSUInteger)MenuTabIndexSettings];
        if ([settingsObj isKindOfClass:[NESSettingsPageView class]]) {
            [(NESSettingsPageView *)settingsObj refreshAutoSaveState];
        }
    }
    if (tab == MenuTabIndexSeries) {
        id seriesObj = _pageViews[(NSUInteger)MenuTabIndexSeries];
        if ([seriesObj isKindOfClass:[NESSeriesPageView class]]) {
            [(NESSeriesPageView *)seriesObj reloadWithGames:_games night:_themeNight];
        }
    }
    if (tab == MenuTabIndexSaves) {
        [self refreshCategoryPage];
    } else {
        // P3：离开分类页就把它那屏卡片按住，别让隐藏页继续跑帧
        id pageObj = _pageViews[(NSUInteger)MenuTabIndexSaves];
        if ([pageObj isKindOfClass:[NESCategoryPageView class]]) {
            [(NESCategoryPageView *)pageObj stopFrameEffects];
        }
    }

    for (NSUInteger i = 0; i < (NSUInteger)MenuTabIndexCount; i++) {
        if (i == (NSUInteger)tab) continue;
        id page = _pageViews[i];
        if ([page isKindOfClass:[UIView class]]) {
            ((UIView *)page).hidden = YES;
        }
    }

    UIView *current = [self pageViewForTab:tab];
    if (current) {
        current.frame = _pageContainer.bounds;
        [_pageContainer bringSubviewToFront:current];
        current.hidden = NO;
    }

    for (MenuTabItem *item in _tabItems) {
        [item applySelectedState:(item.tabIndex == tab)];
    }

    // 批次五：选中药丸换了位置，折射图必须跟着重烘（旧图还压在上一个选中的那颗上）
    [self refreshTabRefractionForce:YES];
}

#pragma mark - 布局

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    UIEdgeInsets inset = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        inset = self.view.safeAreaInsets;
    }

    CGRect bounds = self.view.bounds;
    _backgroundView2.frame = bounds;

    CGFloat W = bounds.size.width;
    CGFloat H = bounds.size.height;

    CGFloat contentLeft = inset.left + kContentSideInset;
    CGFloat contentWidth = W - inset.left - inset.right - kContentSideInset * 2.0;

    _topBar.frame = CGRectMake(contentLeft,
                               inset.top + kTopBarTopGap,
                               contentWidth,
                               kTopBarHeight);

    // 批次四：搜索胶囊必须让开底图灯架——同一水平线上两者原来会压在一起。
    // 先算灯架原始外框（不含任何避让，纯底图换算），再按剩余空间定胶囊宽度。
    CGRect rawLamp = [self rawLampRectInBounds:bounds];
    CGFloat lampRight = CGRectGetMaxX(rawLamp);

    CGFloat searchH = 30.0;
    CGFloat searchW = kSearchMaxWidth;
    CGFloat searchY = floor((kTopBarHeight - searchH) * 0.5);
    BOOL stacked = NO;

    CGFloat availableW = (contentLeft + contentWidth) - lampRight - kSearchLampGap;
    if (availableW >= kSearchMinWidth) {
        // 灯架右侧还有地方：胶囊右对齐顶栏右沿，宽度吃到剩余空间为止，绝不越线
        searchW = MIN(kSearchMaxWidth, availableW);
    } else {
        // 灯架几乎横到屏幕右边（iPad 4:3）：横向再怎么收也会压灯，整条胶囊下移到灯架下方
        stacked = YES;
        searchW = MIN(kSearchMaxWidth, contentWidth);
        CGFloat lampBottomInBar = CGRectGetMaxY(rawLamp) + kSearchLampGap - (inset.top + kTopBarTopGap);
        searchY = MAX(searchY, lampBottomInBar);
    }
    self.searchStacked = stacked;

    CGFloat searchX = contentWidth - searchW;
    _searchFieldHost.frame = CGRectMake(MAX(0.0, searchX), searchY, searchW, searchH);
    _searchFieldHost.layer.cornerRadius = searchH * 0.5;

    // 批次四：胶囊下移后会伸出 48pt 的顶栏，UIView 只在自己的 bounds 内分发触摸，
    // 不把顶栏一起加高，下移后的胶囊看着在，手指却点不到（iPhone SE / iPad 走这条路）。
    if (stacked) {
        CGFloat stackedBarH = MAX(kTopBarHeight, searchY + searchH);
        _topBar.frame = CGRectMake(contentLeft,
                                   inset.top + kTopBarTopGap,
                                   contentWidth,
                                   stackedBarH);
    }

    UIView *veil = [_searchFieldHost.contentView viewWithTag:9101];
    veil.frame = _searchFieldHost.bounds;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _searchSheenLayer.frame = _searchFieldHost.bounds;
    // 描边路径贴边内缩 0.5pt，1pt 线宽才不会溢到圆角外面
    CGRect rimRect = CGRectInset(_searchFieldHost.bounds, 0.5, 0.5);
    _searchRimLayer.path = [UIBezierPath bezierPathWithRoundedRect:rimRect
                                                      cornerRadius:(searchH * 0.5 - 0.5)].CGPath;
    [CATransaction commit];

    // 批次四：胶囊收窄后内边距同步收紧，窄屏（13/15 窄机、iPad）才不会把输入区挤没
    BOOL narrow = (searchW < 140.0);
    CGFloat searchIconX = narrow ? 6.0 : 10.0;
    CGFloat searchLeftPad = narrow ? 22.0 : 26.0;
    CGFloat searchRightPad = narrow ? 14.0 : 26.0;
    _searchIconView.frame = CGRectMake(searchIconX, floor((searchH - 14.0) * 0.5), 14.0, 14.0);
    _searchField.frame = CGRectMake(searchLeftPad, 0.0,
                                    MAX(40.0, searchW - searchLeftPad - searchRightPad), searchH);

    CGFloat titleMaxW = MAX(60.0, MIN(contentWidth * 0.5, _searchFieldHost.frame.origin.x - 12.0));
    // v1.6.1：左上角这块地整块交给两枚手柄 logo，副标题顺势下移到 logo 下面一行。
    // 可用宽度就是 titleMaxW —— 右边界始终离搜索胶囊 12pt，永远不会压上去。
    [self layoutHeaderLogoWithMaxWidth:titleMaxW];

    // 标签栏：横向居中，底部让开 Home 指示条
    CGFloat barW = MAX(280.0, W - inset.left - inset.right - kSideMargin * 2.0);
    CGFloat barX = inset.left + kSideMargin + floor((W - inset.left - inset.right - kSideMargin * 2.0 - barW) * 0.5);
    CGFloat barY = H - inset.bottom - kTabBarBottomGap - kTabBarHeight;

    _tabBarHost.frame = CGRectMake(barX, barY, barW, kTabBarHeight);
    _tabBarHost.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_tabBarHost.bounds
                                                              cornerRadius:kTabBarCorner].CGPath;
    _tabBar.frame = _tabBarHost.bounds;
    _tabVeil.frame = _tabBar.bounds;

    CGFloat itemW = floor(_tabBarHost.bounds.size.width / (CGFloat)MenuTabIndexCount);
    for (NSUInteger i = 0; i < _tabItems.count; i++) {
        _tabItems[i].frame = CGRectMake(itemW * (CGFloat)i, 0.0, itemW, kTabBarHeight);
    }

    // 内容区：顶栏下沿到标签栏上沿；搜索态标签栏隐藏，内容区顺势下探
    // 批次50（P3）：内容顶改为单一真源 —— 顶栏常量与「灯架真实下沿 + 8」取大者。
    // iPad 4:3 横屏下同一盏灯换算出的下沿约 149pt，远低于原来固定的 88pt，卡片从 88pt 起排
    // 就会压住灯；这里让首页 / 收藏 / 分类 / 设置四页的内容区统一让到灯下面。
    CGFloat contentTop = inset.top + kContentTopGap;
    CGRect lampRaw = [self rawLampRectInBounds:self.view.bounds];
    if (CGRectGetHeight(lampRaw) > 0.0) {
        contentTop = MAX(contentTop, CGRectGetMaxY(lampRaw) + 8.0);
    }
    if (stacked && _searchFieldHost.superview) {
        // 胶囊下移到灯架下方时，内容区跟着让出这一行，卡片不会被胶囊压住
        CGRect searchInView = [_searchFieldHost convertRect:_searchFieldHost.bounds toView:self.view];
        contentTop = MAX(contentTop, CGRectGetMaxY(searchInView) + 12.0);
    }
    // 兜底：灯架再离谱也不能把内容区吃掉，最多占掉 42% 屏高
    contentTop = MIN(contentTop, H * 0.42);
    CGFloat contentBottom = _searching ? (H - inset.bottom - kContentBottomGap)
                                       : (barY - kContentBottomGap);
    _pageContainer.frame = CGRectMake(contentLeft,
                                      contentTop,
                                      contentWidth,
                                      MAX(0.0, contentBottom - contentTop));

    for (NSUInteger i = 0; i < (NSUInteger)MenuTabIndexCount; i++) {
        id page = _pageViews[i];
        if ([page isKindOfClass:[UIView class]]) {
            ((UIView *)page).frame = _pageContainer.bounds;
        }
    }

    // 布局变化后重申一次可见性，保证当前选中页处于可见态
    id active = _pageViews[(NSUInteger)_selectedTab];
    if ([active isKindOfClass:[UIView class]]) {
        [(UIView *)active setHidden:NO];
    }

    _collectionView.frame = _collectionView.superview ? _collectionView.superview.bounds : CGRectZero;
    if (_searchEmptyView.superview) {
        _searchEmptyView.frame = _searchEmptyView.superview.bounds;
    }
    [self layoutGridItemSize];

    if (_doorHost) {
        [self layoutGlassDoorsWithProgress:_doorProgress];
    }

    // 批次三：日夜图层与灯命中区跟随布局（旋转、分屏、安全区变化都要重新摆）
    [self layoutThemeLayers];

    // 批次五：旋转/分屏/灯架避让都会改胶囊位置，几何一变就得重烘。
    // refresh 内部按"矩形 + 日夜值"去重，没变就直接返回，不会每次布局都算
    [self refreshGlassRefractionForce:NO];
}

#pragma mark - 批次六：真帧动效驱动（全库共用一个 CADisplayLink）

- (void)startFrameEffectsDriver {
    if (_frameLink != nil) return;
    if (_frameEpoch <= 0.0) _frameEpoch = CACurrentMediaTime();
    _frameEffectsAllowed = YES;
    _frameLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleFrameTick:)];
    [_frameLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    [self scheduleFrameResume];
}

- (void)stopFrameEffectsDriver {
    [_frameLink invalidate];
    _frameLink = nil;
    _frameSettleAt = 0.0;
    _frameScrolling = NO;
    [self holdAllFrameEffects];
}

/// 停稳 150ms 后才统一开播：滚动中不动画面，停下来再动，避免边滑边抖的廉价感
- (void)scheduleFrameResume {
    if (!_frameEffectsAllowed) return;
    _frameSettleAt = CACurrentMediaTime();
}

- (void)pauseFrameEffects {
    _frameEffectsAllowed = NO;
    _frameSettleAt = 0.0;
    [self holdAllFrameEffects];
}

- (void)resumeFrameEffects {
    _frameEffectsAllowed = YES;
    [self scheduleFrameResume];
}

- (void)handleFrameTick:(CADisplayLink *)link {
    if (!_frameEffectsAllowed) return;
    CFTimeInterval now = link.timestamp;

    if (_frameScrolling) return;

    if (_frameSettleAt > 0.0) {
        if (now - _frameSettleAt < kFrameStartDelay) return;
        _frameSettleAt = 0.0;
    }

    CFTimeInterval t = now - _frameEpoch;
    for (GameCell *cell in [_collectionView visibleCells]) {
        if (!cell.frameEffectsActive) [cell setFrameEffectsActive:YES];
        [cell updateFrameEffectsAtTime:t];
    }

    // P3：同一个时基把时间喂给分类页那屏卡片。库页与分类页互斥可见，
    // 只在分类页当前选中时才遍历它的格子——隐藏页不参与逐帧，也就不会多出一个定时器
    if (_selectedTab == MenuTabIndexSaves) {
        id pageObj = _pageViews[(NSUInteger)MenuTabIndexSaves];
        if ([pageObj isKindOfClass:[NESCategoryPageView class]]) {
            [(NESCategoryPageView *)pageObj updateFrameEffectsAtTime:t];
        }
    }
}

/// 把当前所有在播的卡片（库页网格 + 分类页网格）一起按住。
/// 停帧的四处触发共用它：停驱动、暂停（进游戏 / 设置页）、开始拖动
- (void)holdAllFrameEffects {
    for (GameCell *cell in [_collectionView visibleCells]) {
        [cell setFrameEffectsActive:NO];
    }
    id pageObj = _pageViews[(NSUInteger)MenuTabIndexSaves];
    if ([pageObj isKindOfClass:[NESCategoryPageView class]]) {
        [(NESCategoryPageView *)pageObj stopFrameEffects];
    }
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    _frameScrolling = YES;
    _frameSettleAt = 0.0;
    [self holdAllFrameEffects];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) {
        _frameScrolling = NO;
        [self scheduleFrameResume];
    }
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    _frameScrolling = NO;
    [self scheduleFrameResume];
}

/// 离屏即释放：cell 划出可视区立刻停播，不在后台空转
- (void)collectionView:(UICollectionView *)collectionView
  didEndDisplayingCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)indexPath {
    if ([cell isKindOfClass:[GameCell class]]) {
        [(GameCell *)cell setFrameEffectsActive:NO];
    }
}

#pragma mark - 数据源

/// 批次三十八：当前该露出几枚置顶卡（搜索态一律为 0，搜索结果的语义是「命中顺序」，
/// 不该被置顶打断）。applyPinnedOrderingToGames 已把置顶项按置顶时间倒序排在最前，
/// 这里只数「开头连续属于置顶集合」的个数，作为分区边界。
- (NSUInteger)pinnedDisplayCount {
    if (_displayGames || _games.count == 0) return 0;
    NSArray<NSString *> *pinnedOrder = [[NESGameArchiveStore sharedStore] pinnedIdentifiersByLatest];
    if (pinnedOrder.count == 0) return 0;
    NSSet<NSString *> *pinnedSet = [NSSet setWithArray:pinnedOrder];

    NSUInteger count = 0;
    for (NSDictionary *game in _games) {
        if (![game isKindOfClass:[NSDictionary class]]) break;
        id rawIdent = game[@"id"];
        NSString *ident = [rawIdent isKindOfClass:[NSString class]] ? (NSString *)rawIdent : nil;
        if (ident.length == 0 || ![pinnedSet containsObject:ident]) break;
        count++;
    }
    return count;
}

/// 普通网格单格尺寸（与 layoutGridItemSize 同一口径，供 sizeForItem 使用）
- (CGSize)gridItemSizeForCollectionView:(UICollectionView *)collectionView {
    UICollectionViewFlowLayout *layout = (UICollectionViewFlowLayout *)collectionView.collectionViewLayout;
    CGFloat gap = kGridColumnGap;
    if ([layout isKindOfClass:[UICollectionViewFlowLayout class]] && layout.minimumInteritemSpacing > 0.0) {
        gap = layout.minimumInteritemSpacing;
    }
    CGFloat avail = collectionView.bounds.size.width;
    // 布局尚未跑完时 bounds 可能还是 0，这里按 iPhone 竖屏宽度兜底，
    // 否则会算出 1pt 宽的卡片（置顶卡会缩成一条线）
    if (avail <= 0.0) avail = 390.0;
    CGFloat cellW = floor((avail - gap * (CGFloat)(kGridColumns - 1)) / (CGFloat)kGridColumns);
    CGFloat availH = collectionView.bounds.size.height - 10.0 - kGridRowGap;
    CGFloat itemH = (availH>0)? MIN(kGridCardHeight+kGridShelfSpace, MAX(96.0,floor(availH/2.0))) : kGridCardHeight+kGridShelfSpace;
    return CGSizeMake(MAX(1.0, cellW), itemH); // Build97 一页两排
}

/// 批次三十八：把 indexPath 解析成 _games 下标。置顶分区（section 0，一格一行）
/// 与搜索态、普通网格三种情形都走这里，选中 / 长按 / 反查三处口径一致。
- (BOOL)resolveLibraryGameIndex:(NSUInteger *)outIndex forIndexPath:(NSIndexPath *)indexPath {
    if (!outIndex || !indexPath) return NO;

    NSUInteger pinned = [self pinnedDisplayCount];
    NSUInteger gameIndex = NSNotFound;
    if (pinned > 0) {
        if (indexPath.section == 0) {
            if ((NSUInteger)indexPath.item >= pinned) return NO;
            gameIndex = (NSUInteger)indexPath.item;
        } else {
            gameIndex = pinned + (NSUInteger)indexPath.item;
            if (gameIndex >= _games.count) return NO;
        }
    } else if (_displayGames) {
        if ((NSUInteger)indexPath.item >= _displayGames.count) return NO;
        gameIndex = _displayGames[(NSUInteger)indexPath.item].unsignedIntegerValue;
    } else {
        gameIndex = (NSUInteger)indexPath.item;
    }

    if (gameIndex == NSNotFound || gameIndex >= _games.count) return NO;
    *outIndex = gameIndex;
    return YES;
}

- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)collectionView {
    if (collectionView == _collectionView) {
        return ([self pinnedDisplayCount] > 0) ? 2 : 1;
    }
    return 1;
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    if (collectionView == _collectionView) {
        NSUInteger pinned = [self pinnedDisplayCount];
        if (pinned > 0) {
            if (section == 0) return (NSInteger)pinned;
            return (NSInteger)(_games.count > pinned ? _games.count - pinned : 0);
        }
    }
    return _displayGames ? (NSInteger)_displayGames.count : (NSInteger)_games.count;
}

/// 批次四十：顶部灯带遮罩。屏幕坐标 [0, bottom] 保留一条，其余透明。
/// 传入底图在屏幕上的 frame，是为了把屏幕 Y 换算成图层内部 Y（竖屏 origin.y = 0）。
- (CALayer *)lampBandMaskForBottom:(CGFloat)bottom layerFrame:(CGRect)layerFrame {
    CAShapeLayer *mask = [CAShapeLayer layer];
    CGFloat w = MAX(1.0, CGRectGetWidth(layerFrame));
    CGFloat h = MAX(1.0, bottom - CGRectGetMinY(layerFrame));
    mask.frame = CGRectMake(0.0, 0.0, w, CGRectGetHeight(layerFrame));
    mask.path = [UIBezierPath bezierPathWithRect:CGRectMake(0.0, 0.0, w, h)].CGPath;
    return mask;
}

/// 批次四十：置顶卡在当前缩放 + 倾斜下的外接框尺寸
- (CGSize)pinnedCardExtentSize {
    CGFloat colW = [self gridItemSizeForCollectionView:_collectionView].width;
    if (colW <= 0.0) colW = 68.4;
    CGFloat cw = colW * kPinnedCardScale;
    CGFloat ch = kGridCardHeight * kPinnedCardScale;
    CGFloat r = (CGFloat)(kPinnedTiltDegrees * M_PI / 180.0);
    return CGSizeMake(cw * cos(r) + ch * sin(r), cw * sin(r) + ch * cos(r));
}

/// 一行能放几枚：以「外接框宽 + 列距」为最小格宽向下取整，至少 1 枚
- (NSInteger)pinnedColumnsForWidth:(CGFloat)avail {
    if (avail <= 1.0) return 1;
    CGFloat cellMin = [self pinnedCardExtentSize].width + kGridColumnGap;
    if (cellMin < kPinnedCellMinWidth) cellMin = kPinnedCellMinWidth;
    NSInteger n = (NSInteger)floor((avail + kGridColumnGap) / cellMin);
    return MAX(1, n);
}

/// 格宽：整行减去列距后均分，向下取整免得最后一格被挤出屏幕
- (CGFloat)pinnedCellWidthForWidth:(CGFloat)avail {
    NSInteger n = [self pinnedColumnsForWidth:avail];
    CGFloat w = (avail - kGridColumnGap * (CGFloat)(n - 1)) / (CGFloat)n;
    return MAX(1.0, floor(w));
}

/// 行高：外接框高 + 上下各留一点，倾斜后的角不会顶到上一行
- (CGFloat)pinnedRowHeightForWidth:(CGFloat)avail {
    return MAX(1.0, ceil([self pinnedCardExtentSize].height + kPinnedRowBottomPad * 2.0));
}

/// 置顶区第 index 枚卡片的落位矩形（卡面尺寸，不含外接框；倾斜按中心转，中心点不受影响）
- (CGRect)pinnedRowCardRectAtIndex:(NSUInteger)index inView:(UIView *)host {
    if (!host || !_collectionView) return CGRectNull;
    CGFloat colW = [self gridItemSizeForCollectionView:_collectionView].width;
    if (colW <= 0.0) colW = 68.4;
    CGFloat cardW = colW * kPinnedCardScale;
    CGFloat cardH = kGridCardHeight * kPinnedCardScale;
    CGFloat avail = _collectionView.bounds.size.width;
    NSInteger cols = [self pinnedColumnsForWidth:avail];
    CGFloat cellW = [self pinnedCellWidthForWidth:avail];
    CGFloat rowH = [self pinnedRowHeightForWidth:avail];
    NSUInteger nCols = (NSUInteger)MAX(1, cols);
    NSUInteger col = index % nCols;
    NSUInteger row = index / nCols;
    CGFloat centerX = cellW * ((CGFloat)col + 0.5);
    // 内容坐标 → 可视坐标要减掉滚动偏移；再交给 convertRect 换到 host
    CGFloat centerY = kPinnedRowTopInset + rowH * ((CGFloat)row + 0.5) - _collectionView.contentOffset.y;
    CGRect rectInBounds = CGRectMake(centerX - cardW * 0.5,
                                     centerY - cardH * 0.5,
                                     cardW, cardH);
    return [_collectionView convertRect:rectInBounds toView:host];
}

/// 兼容旧调用点：新置顶永远落第一行最左（第 0 格）
- (CGRect)pinnedRowCardRectInView:(UIView *)host {
    return [self pinnedRowCardRectAtIndex:0 inView:host];
}

// 批次三十八：置顶卡落位（批次四十改为横向流式）
- (CGSize)collectionView:(UICollectionView *)collectionView
                  layout:(UICollectionViewLayout *)collectionViewLayout
  sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    // 批次四十：置顶卡改横向排列，一行排满自动换行。
    // 最新置顶由数据层排在索引 0，落在第一行最左，其余依次顺延，不再压在已有置顶正上方。
    if (collectionView == _collectionView
        && [self pinnedDisplayCount] > 0
        && indexPath.section == 0) {
        CGFloat avail = MAX(1.0, collectionView.bounds.size.width);
        return CGSizeMake([self pinnedCellWidthForWidth:avail],
                          [self pinnedRowHeightForWidth:avail]);
    }
    if (collectionView == _collectionView) {
        return [self gridItemSizeForCollectionView:collectionView];
    }
    if ([collectionViewLayout isKindOfClass:[UICollectionViewFlowLayout class]]) {
        return ((UICollectionViewFlowLayout *)collectionViewLayout).itemSize;
    }
    return CGSizeMake(1.0, 1.0);
}

- (UIEdgeInsets)collectionView:(UICollectionView *)collectionView
                        layout:(UICollectionViewLayout *)collectionViewLayout
        insetForSectionAtIndex:(NSInteger)section {
    if (collectionView == _collectionView
        && section == 0
        && [self pinnedDisplayCount] > 0) {
        // 顶部多留一截：倾斜后的上角需要呼吸空间
        return UIEdgeInsetsMake(kPinnedRowTopInset, 0.0, 8.0, 0.0);
    }
    return UIEdgeInsetsMake(10.0, 0.0, 28.0, 0.0);
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    GameCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"GameCell" forIndexPath:indexPath];

    NSUInteger gameIndex = (NSUInteger)indexPath.item;
    BOOL pinnedStyle = NO;
    if (collectionView == _collectionView) {
        NSUInteger pinned = [self pinnedDisplayCount];
        if (pinned > 0) {
            if (indexPath.section == 0) {
                gameIndex = (NSUInteger)indexPath.item;
                pinnedStyle = YES;
            } else {
                gameIndex = pinned + (NSUInteger)indexPath.item;
            }
        } else if (_displayGames) {
            if ((NSUInteger)indexPath.item >= _displayGames.count) return cell;
            gameIndex = _displayGames[(NSUInteger)indexPath.item].unsignedIntegerValue;
        }
    } else if (_displayGames) {
        if ((NSUInteger)indexPath.item >= _displayGames.count) return cell;
        gameIndex = _displayGames[(NSUInteger)indexPath.item].unsignedIntegerValue;
    }
    if (gameIndex >= _games.count) return cell;

    NSDictionary *g = _games[gameIndex];
    id rawId = [g isKindOfClass:[NSDictionary class]] ? g[@"id"] : nil;
    NSString *ident = [rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : nil;
    [cell configureWithGame:g ordinal:(NSUInteger)indexPath.item hasSave:HasSaveForIdentifier(ident)];
    // 批次三：新出笼的 cell 立刻补上当前日夜配色，滚动时不会闪一下日间色
    [cell setFavoriteMarked:[[NESGameArchiveStore sharedStore] isFavorite:ident]];
    [cell applyThemeNight:_themeNight animated:NO];
    // 批次三十八：样式最后设。configure / 主题都会触发 setNeedsLayout，
    // 放在后面才能保证「倾斜 + 缩放」是这一格最终生效的变换
    [cell setPinnedPresentation:pinnedStyle
                      cardWidth:(pinnedStyle ? [self gridItemSizeForCollectionView:collectionView].width : 0.0)];
    return cell;
}

#pragma mark - 选中

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];

    if (gMenuSuppressSelectionUntil > 0.0 && CACurrentMediaTime() < gMenuSuppressSelectionUntil) {
        return;
    }

    NSUInteger gameIndex = 0;
    if (![self resolveLibraryGameIndex:&gameIndex forIndexPath:indexPath]) return;
    NSDictionary *g=_games[gameIndex]; id rid=g[@"id"]; if([rid isKindOfClass:[NSString class]]) [self presentFavoritesLongPressMenuForIdentifier:rid]; // v1.7.0 点击弹菜单,启动胶囊进游戏
}

#pragma mark - 启动游戏（库页 / 收藏页共用）

/// 批次三十八：把当前所在页翻译成一句人话，写进「启动游戏」日志的备注
- (NSString *)launchSourcePageText {
    switch (_selectedTab) {
        case MenuTabIndexLibrary:   return @"游戏库";
        case MenuTabIndexSaves:     return @"分类页";
        case MenuTabIndexFavorites: return @"收藏页";
        case MenuTabIndexSettings:  return @"设置页";
        default:                    return @"游戏库";
    }
}

- (void)launchGameAtIndex:(NSUInteger)gameIndex pendingStatePath:(NSString *)statePath {
    if (gameIndex >= _games.count) return;
    // 批次三十八：来源页面必须在 endSearchingAndRestoreTabs 把页签拉回库页之前取，
    // 否则从收藏页 / 分类页点进来的都会记成「游戏库」。
    NSString *launchSourcePage = [self launchSourcePageText];
    NSDictionary *g = _games[gameIndex];
    if (![g isKindOfClass:[NSDictionary class]]) return;

    id rawId = g[@"id"];
    NSString *ident = [rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : nil;

    NSString *file = g[@"file"];
    if (![file isKindOfClass:[NSString class]] || file.length == 0) return;

    NSString *romPath = [_romDirectory stringByAppendingPathComponent:file];
    if (![[NSFileManager defaultManager] fileExistsAtPath:romPath]) {
        NSLog(@"[菜单] ROM 不存在: %@", romPath);
        return;
    }

    // 批次三十七：逻辑删除兜底。隐藏项即便被搜索、置顶、收藏等路径反查到下标，
    // 也一律拦在启动之前，保证「删除后无法再打开」。
    if (ident.length > 0 && [[NESGameArchiveStore sharedStore] isHidden:ident]) {
        NSLog(@"[菜单] 已删除条目，拒绝启动: %@", ident);
        return;
    }

    // 访问计数：每天开一次都算一次，收藏页「经常访问」按它排序
    if (ident.length > 0) {
        [[NESGameArchiveStore sharedStore] recordOpenForIdentifier:ident];
    }

    [NESCardActionMenu dismissFromView:self.view animated:NO];
    [_searchField resignFirstResponder];
    // 批次二修复：选中游戏即视为「搜完了」，退出搜索态，返回菜单时标签栏已经回来，
    // 不会出现「进了游戏再退出来才见到四页」的错觉。
    [self endSearchingAndRestoreTabs];

    PlayViewController *vc = [[PlayViewController alloc] init];
    vc.romPath = romPath;
    vc.romIdentifier = ident;
    vc.pendingStatePath = (statePath.length > 0) ? statePath : nil;
    id rawTitle = g[@"title"];
    vc.romTitle = [rawTitle isKindOfClass:[NSString class]] ? (NSString *)rawTitle : nil;
    vc.delegate = self;
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    // 批次五十六：新一局已经成功启动，上一局的联机暂存提示（缺游戏 / 等房主选游戏）
    // 就此失效，清掉并刷新面板，免得回菜单后还挂着旧状态。
    if (sNESLANPanelStatusOverride.length > 0) {
        sNESLANPanelStatusOverride = nil;
        [sNESLANPanel refresh];
    }
    // 批次三十八：进入播放器之后补一条「启动游戏」，带上来源页面
    NSString *launchTitle = vc.romTitle;
    NSString *launchIdentifier = ident;
    [self presentViewController:vc animated:YES completion:^{
        NSString *detail = [NSString stringWithFormat:@"来源：%@", launchSourcePage];
        [NESActionLog logAction:@"启动游戏"
                     identifier:launchIdentifier
                          title:launchTitle
                         detail:detail];
    }];
}

- (void)handleRemoteGameWithIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return;
    // 批次五十六：下面要弹窗 / dismiss 播放器，一律切主线程再处理
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf handleRemoteGameWithIdentifier:identifier];
        });
        return;
    }
    NSNumber *index = _gameIndexById[identifier];
    if (!index) {
        // 批次五十六：本机没有房主选的游戏时不再只打日志——先回告协议层
        // （房主那边会收到 game_missing），再把暂存提示写进房间面板并弹窗说明。
        // 当时可能还停在上一局的播放器里，弹窗走安全呈现：先 dismiss 播放器回菜单再弹。
        NSLog(@"[双人] 本机游戏库没有玩家1选择的游戏: %@", identifier);
        [[NESLANSession sharedSession] reportGameMissing:identifier];
        sNESLANPanelStatusOverride = @"本机游戏库没有房主选择的游戏，请更新到相同版本";
        [sNESLANPanel refresh];
        [self showLANAlertWithTitle:@"游戏缺失"
                            message:@"本机游戏库没有房主选择的游戏，请更新到相同版本"
          afterDismissingPresented:YES];
        return;
    }

    __weak typeof(self) weakSelf = self;
    void (^launch)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSNumber *current = strongSelf->_gameIndexById[identifier];
        if (!current) return;
        [strongSelf launchGameAtIndex:current.unsignedIntegerValue pendingStatePath:nil];
    };

    UIViewController *presented = self.presentedViewController;
    if ([presented isKindOfClass:[PlayViewController class]]) {
        [presented dismissViewControllerAnimated:NO completion:launch];
        return;
    }
    if (presented && !presented.isBeingDismissed) {
        [presented dismissViewControllerAnimated:NO completion:launch];
        return;
    }
    launch();
}

#pragma mark - 批次五十六：联机控制事件与安全弹窗

/// 批次五十六：播放器在场时先 dismiss 回菜单再回调；不在场直接回调。
/// 播放器层收到同一事件时也会自行 dismiss，这里用 presentedViewController +
/// isBeingDismissed 判断防重复 dismiss：正在退场就等它退完，不再发第二次。
- (void)dismissPresentedPlayerForLANWithCompletion:(void (^)(void))completion {
    UIViewController *presented = self.presentedViewController;
    if (![presented isKindOfClass:[PlayViewController class]]) {
        if (completion) completion();
        return;
    }
    if (presented.isBeingDismissed) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf dismissPresentedPlayerForLANWithCompletion:completion];
        });
        return;
    }
    [presented dismissViewControllerAnimated:NO completion:^{
        // 与 playViewControllerDidRequestExit 回菜单时一致：刷新游戏库与收藏页
        [self.collectionView reloadData];
        [self refreshFavoritesPageAnimated:NO];
        if (completion) completion();
    }];
}

/// 批次五十六：联机提示弹窗的安全呈现入口。dismissFirst 时先退播放器回菜单再弹；
/// 已有其他弹窗在场、呈现者正在进退场或还没上屏时延后重试（有上限），
/// 避免 present 失败被系统吞掉；同文案弹窗已在场时直接跳过，防事件重发叠弹窗。
- (void)showLANAlertWithTitle:(NSString *)title
                      message:(NSString *)message
    afterDismissingPresented:(BOOL)dismissFirst {
    [self showLANAlertWithTitle:title
                        message:message
      afterDismissingPresented:dismissFirst
                        attempt:0];
}

- (void)showLANAlertWithTitle:(NSString *)title
                      message:(NSString *)message
    afterDismissingPresented:(BOOL)dismissFirst
                      attempt:(NSUInteger)attempt {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf showLANAlertWithTitle:title
                                    message:message
                  afterDismissingPresented:dismissFirst
                                    attempt:attempt];
        });
        return;
    }
    if (dismissFirst) {
        __weak typeof(self) weakSelf = self;
        [self dismissPresentedPlayerForLANWithCompletion:^{
            [weakSelf showLANAlertWithTitle:title
                                    message:message
                  afterDismissingPresented:NO
                                    attempt:attempt];
        }];
        return;
    }
    // 沿 presented 链走到最顶层再弹，避免在已呈现了别的控制器的层上 present 失败
    UIViewController *presenter = self;
    while (presenter.presentedViewController) {
        presenter = presenter.presentedViewController;
    }
    if ([presenter isKindOfClass:[UIAlertController class]]) {
        UIAlertController *showing = (UIAlertController *)presenter;
        if ([showing.title isEqualToString:title] &&
            [showing.message isEqualToString:message]) {
            return;
        }
        if (attempt >= 20) {
            NSLog(@"[双人] 弹窗等待超时，放弃呈现: %@", title);
            return;
        }
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf showLANAlertWithTitle:title
                                    message:message
                  afterDismissingPresented:NO
                                    attempt:attempt + 1];
        });
        return;
    }
    if (presenter.isBeingDismissed || presenter.isBeingPresented ||
        presenter.view.window == nil) {
        if (attempt >= 20) {
            NSLog(@"[双人] 弹窗等待超时，放弃呈现: %@", title);
            return;
        }
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf showLANAlertWithTitle:title
                                    message:message
                  afterDismissingPresented:NO
                                    attempt:attempt + 1];
        });
        return;
    }
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

/// 批次五十六：协议层控制事件（userInfo: event / payload）。
/// 菜单层只处理回大厅、房间解散、对方缺游戏三类；pause_state / background /
/// foreground 等局内事件由播放器层处理，这里只顺带刷新房间面板状态。
- (void)handleLANControlEvent:(NSNotification *)note {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf handleLANControlEvent:note];
        });
        return;
    }
    id rawEvent = note.userInfo[@"event"];
    NSString *event = [rawEvent isKindOfClass:[NSString class]] ? (NSString *)rawEvent : nil;
    if (event.length == 0) return;
    id rawPayload = note.userInfo[@"payload"];
    NSDictionary *payload = [rawPayload isKindOfClass:[NSDictionary class]]
        ? (NSDictionary *)rawPayload : nil;

    if ([event isEqualToString:@"back_to_lobby"]) {
        // 回房间大厅：播放器在场先退回菜单（播放器层也会处理，防重复见助手注释），
        // 面板状态明确显示等待语义，不再停在上一局的旧状态上。
        BOOL isHost = [NESLANSession sharedSession].role == NESLANRoleHost;
        sNESLANPanelStatusOverride = isHost ? @"已返回房间大厅，请选择游戏"
                                            : @"等待房主选游戏";
        [self dismissPresentedPlayerForLANWithCompletion:^{
            [sNESLANPanel refresh];
        }];
        [sNESLANPanel refresh];
    } else if ([event isEqualToString:@"room_closed"]) {
        // 房主解散房间：退播放器、清暂存提示、弹窗说明，再刷新面板
        sNESLANPanelStatusOverride = nil;
        [sNESLANPanel refresh];
        [self showLANAlertWithTitle:@"房间已解散"
                            message:@"房主已解散房间"
          afterDismissingPresented:YES];
    } else if ([event isEqualToString:@"game_missing"]) {
        // 房主侧：玩家2 没有这款游戏。退回菜单方便换一款，弹窗 + 面板暂存提示
        // 双写，避免无限等 ready 又没有任何界面说明。
        id rawIdentifier = payload[@"identifier"];
        NSString *identifier = [rawIdentifier isKindOfClass:[NSString class]]
            ? (NSString *)rawIdentifier : nil;
        NSLog(@"[双人] 玩家2的游戏库没有这款游戏: %@", identifier ?: @"(未知)");
        sNESLANPanelStatusOverride = @"玩家2的游戏库没有这款游戏，请换一款或让对方更新版本";
        [sNESLANPanel refresh];
        [self showLANAlertWithTitle:@"游戏缺失"
                            message:@"玩家2的游戏库没有这款游戏，请换一款或让对方更新版本"
          afterDismissingPresented:YES];
    } else {
        // pause_state / background / foreground 等：播放器层处理，菜单层只刷新面板
        [sNESLANPanel refresh];
    }
}

#pragma mark - PlayViewControllerDelegate

- (void)playViewControllerDidRequestExit:(PlayViewController *)controller {
    [controller dismissViewControllerAnimated:YES completion:^{
        [self.collectionView reloadData];
        [self refreshFavoritesPageAnimated:NO];
    }];
}

#pragma mark - UITextFieldDelegate

- (BOOL)textFieldShouldBeginEditing:(UITextField *)textField {
    if (!_searching) {
        [self applySearchingState:YES];
    }
    return YES;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    // 批次二修复：S5 删掉右侧红按钮后，回车就是「搜完了」的主路径，
    // 必须在这里结束搜索，否则标签栏留在隐藏态，四页再也唤不起来。
    [self endSearchingAndRestoreTabs];
    return YES;
}

- (BOOL)textFieldShouldClear:(UITextField *)textField {
    // 点清除按钮同样算结束搜索：清空关键字并把标签栏与完整列表恢复回来
    [self performSearchWithKeyword:@""];
    [self endSearchingAndRestoreTabs];
    return YES;
}

/// 兜底：键盘因任何原因收起、且框里已经没字时，不要继续把标签栏留在隐藏态
- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (textField.text.length == 0) {
        [self endSearchingAndRestoreTabs];
    }
}

#pragma mark - S4 玻璃门开启动效

- (void)playGlassDoorIfNeeded {
    [self playGlassDoorForForegroundEntry];
}

/// 冷启动：didBecomeActive 早于 viewDidAppear，此时 window 还是 nil，只复位标记；
/// 后台切回：控制器一直在层级里，viewDidAppear 不会再触发，由这里直接播。
- (void)handleAppWillEnterForeground:(NSNotification *)note {
    if (self.isViewLoaded && self.view.window != nil && self.presentedViewController == nil) _doorPlayedInForeground = NO;
}
- (void)handleAppDidBecomeActive:(NSNotification *)note {
    if (!self.isViewLoaded || self.view.window == nil) return; // Build97 进游戏切后台回来退出不再开门卡住
    [self playGlassDoorForForegroundEntry];
    [self refreshHeaderLogoMotion];
    [self restoreThemeAnimationsIfNeeded];
}

/// 本次前台唯一播放闸门：进游戏返回、切标签都不会把标记复位，所以不重播
- (void)playGlassDoorForForegroundEntry {
    if (_doorPlayedInForeground) return;
    CGSize size = self.view.bounds.size;
    if (size.width < 8.0 || size.height < 8.0) return;
    _doorPlayedInForeground = YES;
    [self startGlassDoorAnimation];
}

#pragma mark - 批次八：门板毛玻璃底图

/// 抓当前菜单画面（此时门板还没上屏，拍到的就是门后真实内容）→ 降采样到 1pt=1px → 高斯模糊。
/// 降采样是为省时间：1pt=1px 足够喂高斯，模糊半径 14 等效屏幕半径 40 以上，
/// 这一步从上百毫秒压到十几毫秒，开门第一帧不会卡。
- (UIImage *)bakeGlassDoorBackdrop {
    CGSize size = self.view.bounds.size;
    if (size.width < 8.0 || size.height < 8.0) return nil;

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];

    CGRect rect = CGRectMake(0.0, 0.0, size.width, size.height);
    // afterScreenUpdates:NO 不阻塞；万一抓到空图再退一步用 YES 强制同步渲染
    UIImage *snapshot = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [self.view drawViewHierarchyInRect:rect afterScreenUpdates:NO];
    }];
    if (!snapshot) {
        snapshot = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [self.view drawViewHierarchyInRect:rect afterScreenUpdates:YES];
        }];
    }
    if (!snapshot) return nil;

    UIImage *blurred = MenuBakeBlurredImage(snapshot, kGlassDoorBlurRadius);
    // CI 万一不可用就退回未模糊的快照：宁可清晰，也不要门后一片空
    return blurred ?: snapshot;
}


- (void)startGlassDoorAnimation {
    // v1.7.2 开场动画 6 种：非玻璃门走覆盖层（配对应音效），玻璃门走原门板
    NSInteger openingStyle = [NESOpeningStyle currentIndex];
    if (openingStyle != 3) {
        [self pauseFrameEffects];
        __weak typeof(self) weakSelf = self;
        [NESOpeningOverlayView playStyle:openingStyle inView:self.view completion:^{
            [weakSelf resumeFrameEffects];
            [weakSelf restoreThemeAnimationsIfNeeded];
        }];
        return;
    }
    if (_doorHost) [self finishGlassDoorAnimation]; // Build97 清残留防卡住
    // 门板压在最上层且全屏拦截触摸，这 3 秒里没有任何卡片是真能被看到的，动效直接停掉
    [self pauseFrameEffects];

    // 开门音效：与玻璃门开启动画同起点，素材已填满 4 秒，不做起播延迟
    [NESOpeningOverlayView playSoundForStyle:3]; // v1.7.2 玻璃门配新音效时长匹配

    // 批次八：门板改毛玻璃后得知道门后面是什么。这里在门板上屏之前把当前菜单画面
    // 抓成快照再高斯模糊，作为两扇门的底图（必须赶在 addSubview:_doorHost 之前）。
    UIImage *backdrop = [self bakeGlassDoorBackdrop];

    _doorHost = [[UIView alloc] initWithFrame:self.view.bounds];
    _doorHost.backgroundColor = [UIColor clearColor];
    _doorHost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _doorHost.userInteractionEnabled = YES;   // 播放期间拦截触摸，避免误触卡片
    [self.view addSubview:_doorHost];

    _doorLeft = [[MenuGlassDoorView alloc] initWithSide:MenuDoorSideLeft];
    _doorRight = [[MenuGlassDoorView alloc] initWithSide:MenuDoorSideRight];
    [_doorHost addSubview:_doorLeft];
    [_doorHost addSubview:_doorRight];

    // 批次八：把整屏模糊图按世界坐标铺到两扇门下（图跟着屏幕固定，只有门在动）
    if (backdrop) {
        CGSize hostSize = self.view.bounds.size;
        [_doorLeft applyBackdropImage:backdrop hostSize:hostSize];
        [_doorRight applyBackdropImage:backdrop hostSize:hostSize];
    }

    _doorProgress = 0.0;
    _doorStartTime = 0.0;
    [self layoutGlassDoorsWithProgress:0.0];

    // S5 兜底：万一 displaylink 回调没送达（来电、强制旋转、被系统抢帧），
    // 也必须在整段时长后把全屏拦截拆掉，否则整个界面永远点不动。
    [_doorWatchdog invalidate];
    _doorWatchdog = [[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:kGlassDoorWatchdog] interval:0 target:self selector:@selector(handleDoorWatchdog:) userInfo:nil repeats:NO];
    [[NSRunLoop mainRunLoop] addTimer:_doorWatchdog forMode:NSRunLoopCommonModes];
    { UIView *host=_doorHost; __weak typeof(self) ws=self;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)((kGlassDoorWatchdog+0.3)*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ if(ws.doorHost==host)[ws finishGlassDoorAnimation]; });
      [_doorHost addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(finishGlassDoorAnimation)]]; }

    _doorLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleGlassDoorTick:)];
    [_doorLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)handleDoorWatchdog:(NSTimer *)timer {
    _doorWatchdog = nil;
    if (!_doorHost) return;
    [self finishGlassDoorAnimation];
}

- (void)handleGlassDoorTick:(CADisplayLink *)link {
    if (_doorStartTime <= 0.0) {
        _doorStartTime = link.timestamp;
    }
    CGFloat t = (CGFloat)((link.timestamp - _doorStartTime) / kGlassDoorDuration);
    if (t < 0.0) t = 0.0;
    if (t > 1.0) t = 1.0;

    // 时间线：前 3200ms 把门滑开，后 800ms 保持全开定格，整段 4 秒后才解除拦截
    CGFloat moveT = t / kGlassDoorSlidePhase;
    if (moveT > 1.0) moveT = 1.0;

    // ease-out cubic：p = 1 - (1 - t)^3
    CGFloat p = 1.0 - pow(1.0 - moveT, 3.0);
    _doorProgress = p;
    [self layoutGlassDoorsWithProgress:p];

    if (t >= 1.0) {
        [self finishGlassDoorAnimation];
    }
}

/// 连续进度 p∈[0,1] 直接驱动门缝宽度：p=0 双门闭合，p=1 完全滑出屏幕
- (void)layoutGlassDoorsWithProgress:(CGFloat)p {
    if (!_doorLeft || !_doorRight) return;

    CGRect bounds = self.view.bounds;
    CGFloat W = bounds.size.width;
    CGFloat H = bounds.size.height;
    CGFloat half = floor(W * 0.5);

    _doorHost.frame = bounds;
    _doorLeft.frame = CGRectMake(-p * half, 0.0, half + 1.0, H);
    _doorRight.frame = CGRectMake(half - 1.0 + p * half, 0.0, half + 1.0, H);

    // 批次八：门板位置变了，毛玻璃底图要跟着重新对齐（只改 frame.origin 不会触发 layoutSubviews）
    [_doorLeft syncBackdropLayout];
    [_doorRight syncBackdropLayout];

    // 门板全程保持毛玻璃（半透明 + 模糊底图），只在最后 14% 行程里整体收掉。
    // 原实现一开始就按 1-0.88p 整体淡出，滑到一半门就变半透，正是「看不清」的主因。
    CGFloat fade = 1.0;
    if (p > kGlassDoorFadeStart) {
        CGFloat k = (p - kGlassDoorFadeStart) / (1.0 - kGlassDoorFadeStart);
        fade = 1.0 - k * k;
    }
    _doorLeft.alpha = fade;
    _doorRight.alpha = fade;
}

- (void)finishGlassDoorAnimation {
    [_doorLink invalidate];
    _doorLink = nil;
    [_doorWatchdog invalidate];
    _doorWatchdog = nil;
    _doorStartTime = 0.0;
    _doorProgress = 0.0;

    _doorLeft.hidden = YES;
    _doorRight.hidden = YES;

    UIView *host = _doorHost;
    _doorHost = nil;
    _doorLeft = nil;
    _doorRight = nil;

    // 整段动画结束，解除全屏拦截，界面恢复可交互
    host.userInteractionEnabled = NO;
    [host removeFromSuperview];

    // 门开完再等 150ms 起播，第一帧动效不会和门缝收口撞在一起
    [self resumeFrameEffects];
}

/// 中途退出（弹游戏 / 切后台）时立即拆除门板，不留残影
- (void)stopGlassDoorAnimation {
    if (!_doorHost && !_doorLink) return;
    [_doorLink invalidate];
    _doorLink = nil;
    [_doorWatchdog invalidate];
    _doorWatchdog = nil;
    _doorStartTime = 0.0;
    _doorProgress = 0.0;
    [_doorHost removeFromSuperview];
    _doorHost = nil;
    _doorLeft = nil;
    _doorRight = nil;
    if (self.view.window) { [self resumeFrameEffects]; [self restoreThemeAnimationsIfNeeded]; }
}

#pragma mark - 日夜主题（批次三：灯本身就是开关）

/// v1.6.16 五套主题切换：换背景图 + 动效层 + 灯命中区 + 卡片依托，即时生效
- (void)handleThemeStyleChanged:(NSNotification *)note {
    [self applyThemeStyle];
    [self applyThemeNightFraction:_themeNight];
    [self layoutThemeLayers];
    [self.view setNeedsLayout];
    if (_collectionView) [_collectionView reloadData];
    [self applyThemeToAllPageViews];
}

- (void)addWoodSwingToLayer:(CALayer *)layer beginTime:(CFTimeInterval)begin {
    // v1.6.10 木质摆动唯一时基：灯体/光扇/夜间光晕共用同一 beginTime/时长/幅度，同相位
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    a.fromValue = @(-0.065); a.toValue = @(0.065);   // ±3.7° 吊灯摆动
    a.duration = 3.2; a.autoreverses = YES; a.repeatCount = HUGE_VALF;
    a.beginTime = begin;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [layer addAnimation:a forKey:@"woodSwing"];
}

- (void)restoreThemeAnimationsIfNeeded {
    if (!self.isViewLoaded || self.view.window == nil) return;
    BOOL alive = NO;
    for (UIView *host in @[_sunOverlayView, _lampGlowOverlayView, _themeFxView]) {
        if (!host) continue;
        for (CALayer *l in host.layer.sublayers) if (l.animationKeys.count > 0) { alive = YES; break; }
        if (alive) break;
    }
    if (!alive && [_lampDayImageView.layer animationForKey:@"woodSwing"]) alive = YES;
    if (alive) return;
    [self applyThemeStyle];
    [self applyThemeNightFraction:_themeNight];
    [self layoutThemeLayers];
    for (UICollectionViewCell *c in _collectionView.visibleCells)
        if ([c isKindOfClass:[GameCell class]]) [(GameCell *)c applyCardTransform];
}
- (void)applyThemeStyle {
    NSInteger idx = NESCurrentThemeIndex();
    UIImage *day = [self loadThemeImageNamed:NESThemeBackgroundName(idx, NO)];
    if (day) _backgroundView2.image = day;
    UIImage *nightImg = [self loadThemeImageNamed:NESThemeBackgroundName(idx, YES)];
    if (nightImg) _nightImageView.image = nightImg;
    { UIImage *lampOn = [self loadThemeImageNamed:NESThemeLampName(idx, YES)];
      UIImage *lampOff = [self loadThemeImageNamed:NESThemeLampName(idx, NO)];
      if (idx != 0 && lampOn) { // Build97 同造型亮/灭两素材:灭态由亮图压暗去色烘焙,造型一致平滑交叉
        UIGraphicsBeginImageContextWithOptions(lampOn.size, NO, lampOn.scale);
        [lampOn drawAtPoint:CGPointZero];
        [[UIColor colorWithWhite:0.08 alpha:0.62] setFill];
        UIRectFillUsingBlendMode(CGRectMake(0,0,lampOn.size.width,lampOn.size.height), kCGBlendModeSourceAtop);
        lampOff = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
      }
      _lampDayImageView.image = lampOff ?: lampOn;
      _lampNightImageView.image = lampOn ?: lampOff; }
    [self rebuildThemeGradingForIndex:idx];
    _pegDecorView.hidden = (idx != 0); // v1.7.2 只洞洞板两侧装饰

    // 动效层重建
    for (CALayer *l in [_themeFxView.layer.sublayers copy]) [l removeFromSuperlayer];
    if (idx != 1) {
        [_lampDayImageView.layer removeAnimationForKey:@"woodSwing"];
        [_lampNightImageView.layer removeAnimationForKey:@"woodSwing"];
    }
    CGRect b = self.view.bounds;
    CGFloat W = CGRectGetWidth(b), H = CGRectGetHeight(b);
    // 径向光晕层工厂（frame=bounds，layout 时统一跟随；name=fxFull）
    CAGradientLayer * (^radialFx)(UIColor *, CGFloat, CGPoint, CGPoint) =
        ^CAGradientLayer *(UIColor *c, CGFloat a0, CGPoint p0, CGPoint p1) {
        CGFloat r = 1, gg = 1, bb = 1, aa = 1;
        [c getRed:&r green:&gg blue:&bb alpha:&aa];
        CAGradientLayer *g = [CAGradientLayer layer];
        g.name = @"fxFull"; g.frame = b; g.type = kCAGradientLayerRadial;
        g.colors = @[(id)[UIColor colorWithRed:r green:gg blue:bb alpha:a0].CGColor,
                     (id)[UIColor colorWithRed:r green:gg blue:bb alpha:a0 * 0.45].CGColor,
                     (id)[UIColor colorWithRed:r green:gg blue:bb alpha:0.0].CGColor];
        g.locations = @[@0.0, @0.5, @1.0];
        g.startPoint = p0; g.endPoint = p1;
        return g;
    };
    CABasicAnimation * (^breath)(CGFloat, CGFloat, CFTimeInterval, CFTimeInterval) =
        ^CABasicAnimation *(CGFloat lo, CGFloat hi, CFTimeInterval dur, CFTimeInterval phase) {
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
        a.fromValue = @(lo); a.toValue = @(hi);
        a.duration = dur; a.autoreverses = YES; a.repeatCount = HUGE_VALF;
        a.beginTime = CACurrentMediaTime() - phase;
        a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        return a;
    };
    UIColor * (^rgb)(CGFloat, CGFloat, CGFloat) =
        ^UIColor *(CGFloat r, CGFloat g, CGFloat bb) {
        return [UIColor colorWithRed:r green:g blue:bb alpha:1.0];
    };

    if (idx == 0) {
        // 洞洞板：阳光斜射光斑缓慢漂移
        CAGradientLayer *fx = [CAGradientLayer layer];
        fx.name = @"fxFull"; fx.frame = b;
        fx.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                      (id)[UIColor colorWithRed:1.0 green:0.92 blue:0.72 alpha:0.16].CGColor,
                      (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
        fx.locations = @[@0.30, @0.5, @0.70];
        fx.startPoint = CGPointMake(0.0, 0.0);
        fx.endPoint = CGPointMake(1.0, 0.55);
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        a.fromValue = @(-W * 0.18); a.toValue = @(W * 0.18);
        a.duration = 5.0; a.autoreverses = YES; a.repeatCount = HUGE_VALF;
        a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [fx addAnimation:a forKey:@"fx"];
        [_themeFxView.layer addSublayer:fx];
        return;
    }
    if (idx == 1) {
        // v1.6.9 木柜重做:光锥在夜间层(灯罩下方发散,见grading),日间阳光洒落在日间层;
        // 这里只给灯体+光锥同相位摆动,光锥绕灯罩下口摆,绝不整屏晃动
        CFTimeInterval begin = CACurrentMediaTime() + 0.02;
        [self addWoodSwingToLayer:_lampDayImageView.layer beginTime:begin];
        [self addWoodSwingToLayer:_lampNightImageView.layer beginTime:begin];
        for (CALayer *l in _lampGlowOverlayView.layer.sublayers) {
            if ([l.name isEqualToString:@"woodCone"]) {
                [self addWoodSwingToLayer:l beginTime:begin];
            }
        }
        return;
    }
    if (idx == 2) {
        // 玻璃：射灯光束横扫（v1.6.10 提亮，夜间配合 grading 强光晕）
        CAGradientLayer *fx = [CAGradientLayer layer];
        fx.name = @"fxFull"; fx.frame = b;
        fx.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                      (id)[UIColor colorWithRed:0.72 green:0.88 blue:1.0 alpha:0.34].CGColor,
                      (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
        fx.locations = @[@0.32, @0.5, @0.68];
        fx.startPoint = CGPointMake(0.0, 0.0);
        fx.endPoint = CGPointMake(1.0, 0.35);
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        a.fromValue = @(-W * 0.45); a.toValue = @(W * 0.45);
        a.duration = 4.2; a.autoreverses = YES; a.repeatCount = HUGE_VALF;
        a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [fx addAnimation:a forKey:@"fx"];
        [_themeFxView.layer addSublayer:fx];
        return;
    }
    if (idx == 3) {
        // v1.6.9 街机重做:霓虹分日夜两套放grading的sun(青绿蓝冷色)/lamp(粉紫红暖色)层,
        // 随2秒交叉淡入切换感明显,呼吸幅度大;fx层不用
        return;
    }
    // v1.6.10 太空舱动效：舱内环形灯青光 + 暖光双脉冲（fx 透明度日弱夜强，见 applyThemeNightFraction；
    // 日间星光闪烁/地球边缘光在 sunOverlay 里，随日间层淡出）
    CAGradientLayer *ring = radialFx(rgb(0.35, 0.85, 1.0), 0.52,
                                     CGPointMake(0.5, 0.10), CGPointMake(0.88, 0.78));
    [ring addAnimation:breath(0.45, 1.0, 2.3, 0.0) forKey:@"fx"];
    [_themeFxView.layer addSublayer:ring];
    CAGradientLayer *cabin = radialFx(rgb(1.0, 0.80, 0.52), 0.36,
                                      CGPointMake(0.5, 0.16), CGPointMake(0.82, 0.72));
    [cabin addAnimation:breath(1.0, 0.50, 2.3, 0.0) forKey:@"fx"];
    [_themeFxView.layer addSublayer:cabin];
    (void)H;
}

/// v1.6.8 日夜色彩分级：同一张背景不动，日间层（sunOverlay）与夜间层（lampGlowOverlay）
/// 各按主题配色，applyThemeNightFraction 做交叉淡入+色温渐变。不再用全屏白/黑罩。
- (void)rebuildThemeGradingForIndex:(NSInteger)idx {
    for (CALayer *l in [_sunOverlayView.layer.sublayers copy]) [l removeFromSuperlayer];
    for (CALayer *l in [_lampGlowOverlayView.layer.sublayers copy]) [l removeFromSuperlayer];
    CGRect b = self.view.bounds;
    // 辅助：竖向渐变层 / 径向光晕层
    CAGradientLayer * (^linear)(UIColor *, UIColor *, CGPoint, CGPoint) =
        ^CAGradientLayer *(UIColor *c0, UIColor *c1, CGPoint p0, CGPoint p1) {
        CAGradientLayer *g = [CAGradientLayer layer];
        g.frame = b; g.colors = @[(id)c0.CGColor, (id)c1.CGColor];
        g.startPoint = p0; g.endPoint = p1;
        return g;
    };
    CAGradientLayer * (^radial)(UIColor *, CGFloat, CGPoint, CGPoint) =
        ^CAGradientLayer *(UIColor *c, CGFloat a0, CGPoint p0, CGPoint p1) {
        CGFloat r = 1, gg = 1, bb = 1, aa = 1;
        [c getRed:&r green:&gg blue:&bb alpha:&aa];
        CAGradientLayer *g = [CAGradientLayer layer];
        g.frame = b; g.type = kCAGradientLayerRadial;
        g.colors = @[(id)[UIColor colorWithRed:r green:gg blue:bb alpha:a0].CGColor,
                     (id)[UIColor colorWithRed:r green:gg blue:bb alpha:a0 * 0.45].CGColor,
                     (id)[UIColor colorWithRed:r green:gg blue:bb alpha:0.0].CGColor];
        g.locations = @[@0.0, @0.55, @1.0];
        g.startPoint = p0; g.endPoint = p1;
        return g;
    };
    UIColor * (^rgb)(CGFloat, CGFloat, CGFloat, CGFloat) =
        ^UIColor *(CGFloat r, CGFloat g, CGFloat bb, CGFloat a) {
        return [UIColor colorWithRed:r green:g blue:bb alpha:a];
    };
    CABasicAnimation * (^breathA)(CGFloat, CGFloat, CFTimeInterval, CFTimeInterval) =
        ^CABasicAnimation *(CGFloat lo, CGFloat hi, CFTimeInterval dur, CFTimeInterval phase) {
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"];
        a.fromValue = @(lo); a.toValue = @(hi);
        a.duration = dur; a.autoreverses = YES; a.repeatCount = HUGE_VALF;
        a.beginTime = CACurrentMediaTime() - phase;
        a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        return a;
    };
    switch (idx) {
        case 1: {  // 木质柜子 v1.6.9重做:日间背景亮+阳光洒落动效(黄光晕消失);夜间光从灯罩下方扇形发散随灯摆
            [_sunOverlayView.layer addSublayer:linear(rgb(1.0,0.84,0.58,0.40), rgb(1.0,0.72,0.42,0.16),
                                                      CGPointMake(0.5,0.0), CGPointMake(0.5,1.0))];
            {
                CGFloat bw = CGRectGetWidth(b) > 1.0 ? CGRectGetWidth(b) : 844.0;
                CGFloat bh = CGRectGetHeight(b) > 1.0 ? CGRectGetHeight(b) : 390.0;
                // 阳光洒落:三道斜射光带缓慢漂移+呼吸,日间层淡出即消失
                for (NSInteger i = 0; i < 3; i++) {
                    CAGradientLayer *ray = [CAGradientLayer layer];
                    ray.name = @"fxKeep";
                    ray.frame = CGRectMake(bw * (0.08 + 0.26 * i), -bh * 0.2, bw * 0.16, bh * 1.4);
                    ray.colors = @[(id)rgb(1.0,0.90,0.66,0.0).CGColor,
                                   (id)rgb(1.0,0.88,0.60,0.34).CGColor,
                                   (id)rgb(1.0,0.90,0.66,0.0).CGColor];
                    ray.locations = @[@0.0, @0.5, @1.0];
                    ray.startPoint = CGPointMake(0.0, 0.5); ray.endPoint = CGPointMake(1.0, 0.5);
                    ray.transform = CATransform3DMakeRotation(0.42, 0, 0, 1);
                    CABasicAnimation *drift = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
                    drift.fromValue = @(-bw * 0.05); drift.toValue = @(bw * 0.07);
                    drift.duration = 4.5 + i * 1.3; drift.autoreverses = YES; drift.repeatCount = HUGE_VALF;
                    drift.beginTime = CACurrentMediaTime() - i * 1.7;
                    drift.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                    [ray addAnimation:drift forKey:@"sunRay"];
                    [ray addAnimation:breathA(0.45, 1.0, 3.4 + i, i * 1.1) forKey:@"sunBreath"];
                    [_sunOverlayView.layer addSublayer:ray];
                }
            }
            {
                // 夜间光锥:源点在灯罩下口(屏宽中央、约屏高15%),扇形向下发散;
                // 锚点钉在源点,摆动只转光锥本身,不带动整屏
                CGFloat bw = CGRectGetWidth(b) > 1.0 ? CGRectGetWidth(b) : 844.0;
                CGFloat bh = CGRectGetHeight(b) > 1.0 ? CGRectGetHeight(b) : 390.0;
                CGFloat srcY = bh * 0.15;
                // v1.7.1 木柜灯光自灯罩扇形柔和扩散:三层嵌套扇形(总张角约100度,非180平角),外层最淡=柔边
                CGFloat halfWidths[3] = {0.50, 0.42, 0.33};
                CGFloat fanAlphas[3] = {0.16, 0.30, 0.50};
                for (NSInteger pass = 0; pass < 3; pass++) {
                    CGFloat hw = bw * halfWidths[pass];
                    CAGradientLayer *cone = [CAGradientLayer layer];
                    cone.name = @"woodCone";
                    cone.frame = CGRectMake(0, srcY, bw, bh-srcY);
                    cone.anchorPoint = CGPointMake(0.5, 0.0);
                    cone.position = CGPointMake(bw * 0.5, srcY);
                    cone.type = kCAGradientLayerRadial;
                    CGFloat a = fanAlphas[pass];
                    cone.colors = @[(id)rgb(1.0,0.80,0.44,a).CGColor,(id)rgb(1.0,0.74,0.38,a*0.62).CGColor,(id)rgb(1.0,0.70,0.34,a*0.25).CGColor,(id)rgb(1.0,0.68,0.32,0.0).CGColor];
                    cone.locations = @[@0.0, @0.35, @0.70, @1.0];
                    cone.startPoint = CGPointMake(0.5, 0.0);
                    cone.endPoint = CGPointMake(0.5 + hw/bw, 1.0);
                    CAShapeLayer *fanMask = [CAShapeLayer layer];
                    fanMask.frame = CGRectMake(0, 0, bw, bh-srcY);
                    UIBezierPath *fan = [UIBezierPath bezierPath];
                    [fan moveToPoint:CGPointMake(bw * 0.5 - bw * 0.035, 0)];
                    [fan addLineToPoint:CGPointMake(bw * 0.5 + bw * 0.035, 0)];
                    [fan addLineToPoint:CGPointMake(bw * 0.5 + hw, (bh-srcY) * 1.02)];
                    [fan addQuadCurveToPoint:CGPointMake(bw * 0.5 - hw, (bh-srcY) * 1.02)
                                controlPoint:CGPointMake(bw * 0.5, (bh-srcY) * 1.16)];
                    [fan closePath];
                    fanMask.path = fan.CGPath;
                    fanMask.fillColor = [UIColor whiteColor].CGColor;
                    cone.mask = fanMask;
                    [_lampGlowOverlayView.layer addSublayer:cone];
                }
            }
            [_lampGlowOverlayView.layer addSublayer:linear(rgb(0.16,0.07,0.03,0.08), rgb(0.08,0.03,0.02,0.26),
                                                           CGPointMake(0.5,0.0), CGPointMake(0.5,1.0))];
            break;
        }
        case 2: { // Build97 玻璃:日间关灯冷白天光撒背景 / 夜间开灯暖光撒背景
            [_sunOverlayView.layer addSublayer:linear(rgb(0.78,0.86,1.0,0.20), rgb(0.90,0.94,1.0,0.08),
                                                      CGPointMake(0.5,0.0), CGPointMake(0.5,1.0))];
            for (NSNumber *fx in @[@0.30,@0.50,@0.70]) { CGFloat cx=fx.doubleValue;
              [_lampGlowOverlayView.layer addSublayer:radial(rgb(0.72,0.88,1.0,1.0),0.34,CGPointMake(cx,0.10),CGPointMake(cx+0.34,0.98))]; }
            // v1.6.10 夜间灯亮度加强：主光晕 0.32->0.60 并收紧到射灯下方，再加一层亮核，压暗罩减弱
            [_lampGlowOverlayView.layer addSublayer:radial(rgb(0.62,0.84,1.0,1.0), 0.60,
                                                           CGPointMake(0.5,0.08), CGPointMake(0.94,0.88))];
            [_lampGlowOverlayView.layer addSublayer:radial(rgb(0.88,0.96,1.0,1.0), 0.42,
                                                           CGPointMake(0.5,0.08), CGPointMake(0.72,0.52))];
            [_lampGlowOverlayView.layer addSublayer:linear(rgb(0.03,0.03,0.04,0.12), rgb(0.0,0.0,0.0,0.24),
                                                           CGPointMake(0.5,0.0), CGPointMake(0.5,1.0))];
            break; }
        case 3: {  // 街机 v1.6.9重做:白天青绿蓝冷色(无紫) / 晚上粉紫红暖色,呼吸幅度大,日夜切换感明显
            // 日间冷色霓虹(在sun层,夜间淡出)
            CAGradientLayer *dayWash = linear(rgb(0.10,0.85,0.55,0.62), rgb(0.05,0.65,0.85,0.55), // Build98 日间青绿亮色
                                              CGPointMake(0.0,0.0), CGPointMake(1.0,1.0));
            [dayWash addAnimation:breathA(0.80, 1.0, 1.5, 0.0) forKey:@"neonDay"]; // Build97 背景整色切换常驻
            [_sunOverlayView.layer addSublayer:dayWash];
            CAGradientLayer *dayCyan = radial(rgb(0.15,0.95,0.85,1.0), 0.65,
                                              CGPointMake(0.5,0.10), CGPointMake(0.94,0.85));
            [dayCyan addAnimation:breathA(0.15, 1.0, 1.5, 0.0) forKey:@"neonDay"];
            [_sunOverlayView.layer addSublayer:dayCyan];
            CAGradientLayer *dayBlue = radial(rgb(0.15,0.55,1.0,1.0), 0.58,
                                              CGPointMake(0.5,0.12), CGPointMake(0.06,0.88));
            [dayBlue addAnimation:breathA(1.0, 0.15, 1.5, 0.0) forKey:@"neonDay"];
            [_sunOverlayView.layer addSublayer:dayBlue];
            CAGradientLayer *dayGreen = radial(rgb(0.20,1.0,0.40,1.0), 0.68, // Build98 绿色增强
                                               CGPointMake(0.12,0.85), CGPointMake(0.55,0.30));
            [dayGreen addAnimation:breathA(0.20, 0.95, 1.9, 0.6) forKey:@"neonDay"];
            [_sunOverlayView.layer addSublayer:dayGreen];
            // Build98 日间绿色元素增多+整体提亮:左右双绿光+顶部亮青
            CAGradientLayer *dayGreen2 = radial(rgb(0.15,0.95,0.50,1.0), 0.55, CGPointMake(0.88,0.80), CGPointMake(0.45,0.25));
            [dayGreen2 addAnimation:breathA(0.95, 0.25, 1.9, 0.6) forKey:@"neonDay"];
            [_sunOverlayView.layer addSublayer:dayGreen2];
            CAGradientLayer *dayBright = linear(rgb(0.55,1.0,0.80,0.28), rgb(0.30,0.95,0.85,0.10), CGPointMake(0.5,0.0), CGPointMake(0.5,1.0));
            [_sunOverlayView.layer addSublayer:dayBright];
            // 夜间暖色霓虹(在lamp层,日间淡出)
            CAGradientLayer *nightWash = linear(rgb(0.50,0.10,0.55,0.60), rgb(0.90,0.28,0.12,0.52),
                                                CGPointMake(0.0,0.0), CGPointMake(1.0,1.0));
            [nightWash addAnimation:breathA(0.80, 1.0, 1.5, 0.0) forKey:@"neonNight"];
            [_lampGlowOverlayView.layer addSublayer:nightWash];
            CAGradientLayer *nightPink = radial(rgb(1.0,0.28,0.72,1.0), 0.72,
                                                CGPointMake(0.5,0.10), CGPointMake(0.94,0.88));
            [nightPink addAnimation:breathA(0.15, 1.0, 1.5, 0.0) forKey:@"neonNight"];
            [_lampGlowOverlayView.layer addSublayer:nightPink];
            CAGradientLayer *nightPurple = radial(rgb(0.62,0.25,1.0,1.0), 0.62,
                                                  CGPointMake(0.5,0.12), CGPointMake(0.06,0.88));
            [nightPurple addAnimation:breathA(1.0, 0.15, 1.5, 0.0) forKey:@"neonNight"];
            [_lampGlowOverlayView.layer addSublayer:nightPurple];
            CAGradientLayer *nightRed = radial(rgb(1.0,0.22,0.25,1.0), 0.45,
                                               CGPointMake(0.88,0.85), CGPointMake(0.45,0.30));
            [nightRed addAnimation:breathA(0.20, 0.95, 1.9, 0.6) forKey:@"neonNight"];
            [_lampGlowOverlayView.layer addSublayer:nightRed];
            break;
        }
        case 4: {  // 太空舱 v1.6.10：日间深黑太空+星光闪烁+地球边缘发亮；夜间星球暗淡、舱内灯强光
            // 日间：先深黑蓝压暗去泛白（旧版浅蓝洗色 0.31 是泛白主因），再叠地球辉光/星点/边缘光
            [_sunOverlayView.layer addSublayer:linear(rgb(0.0,0.01,0.045,0.60), rgb(0.0,0.02,0.07,0.44),
                                                      CGPointMake(0.5,0.0), CGPointMake(0.5,1.0))];
            [_sunOverlayView.layer addSublayer:radial(rgb(0.30,0.75,1.0,1.0), 0.30,
                                                      CGPointMake(0.84,0.52), CGPointMake(1.08,0.88))];
            {
                CGFloat bw = CGRectGetWidth(b) > 1.0 ? CGRectGetWidth(b) : 844.0;
                CGFloat bh = CGRectGetHeight(b) > 1.0 ? CGRectGetHeight(b) : 390.0;
                // 地球边缘发亮：沿背景图右下地球弧线（约 (0.56,0.70)->(0.94,0.50)）描双层青光弧并呼吸
                for (NSInteger pass = 0; pass < 2; pass++) {
                    CAShapeLayer *rim = [CAShapeLayer layer];
                    rim.name = @"fxKeep"; rim.frame = b;
                    UIBezierPath *arc = [UIBezierPath bezierPath];
                    [arc moveToPoint:CGPointMake(bw * 0.55, bh * 0.71)];
                    [arc addQuadCurveToPoint:CGPointMake(bw * 0.95, bh * 0.495)
                                controlPoint:CGPointMake(bw * 0.78, bh * 0.50)];
                    rim.path = arc.CGPath;
                    rim.fillColor = [UIColor clearColor].CGColor;
                    rim.strokeColor = [UIColor colorWithRed:0.45 green:0.88 blue:1.0
                                                      alpha:(pass == 0 ? 0.28 : 0.95)].CGColor;
                    rim.lineWidth = (pass == 0 ? 9.0 : 2.6);
                    rim.lineCap = kCALineCapRound;
                    rim.shadowColor = [UIColor colorWithRed:0.30 green:0.80 blue:1.0 alpha:1.0].CGColor;
                    rim.shadowOpacity = (pass==0?0.0:0.6); rim.shadowRadius = 6.0; rim.shadowOffset = CGSizeZero;
                    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
                    pulse.fromValue = @0.55; pulse.toValue = @1.0;
                    pulse.duration = 2.6; pulse.autoreverses = YES; pulse.repeatCount = HUGE_VALF;
                    pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                    [rim addAnimation:pulse forKey:@"earthRim"];
                    [_sunOverlayView.layer addSublayer:rim];
                }
                // 星光闪烁：窗外星空带内 80 颗确定性星点，各自相位/周期闪烁（日间层，夜间随 sun 淡出而暗淡）
                for (NSInteger i = 0; i < 48; i++) { // Build97 太空性能:星140->48
                    uint32_t seed = (uint32_t)(i + 1) * 2654435761u;
                    CGFloat fx1 = (CGFloat)((seed >> 8) & 0xFFFF) / 65535.0;
                    CGFloat fx2 = (CGFloat)((seed >> 20) & 0xFFF) / 4095.0;
                    CGFloat sz = 2.4 + (CGFloat)(seed % 4) * 1.2;
                    CALayer *star = [CALayer layer];
                    star.name = @"fxKeep";
                    star.frame = CGRectMake(bw * (0.07 + 0.86 * fx1), bh * (0.35 + 0.34 * fx2), sz, sz);
                    star.cornerRadius = sz * 0.5;
                    star.backgroundColor = ((i % 3 == 0)
                        ? [UIColor colorWithRed:0.65 green:0.90 blue:1.0 alpha:1.0]
                        : [UIColor whiteColor]).CGColor;
                    star.shadowColor = [UIColor whiteColor].CGColor;
                    star.shadowOpacity = 0.0; star.shadowRadius = 0.0; // Build97 去阴影防卡 star.shadowOffset = CGSizeZero;
                    CABasicAnimation *tw = [CABasicAnimation animationWithKeyPath:@"opacity"];
                    tw.fromValue = @0.03; tw.toValue = @1.0;  // v1.6.9 闪烁幅度拉满
                    tw.duration = 0.55 + (CFTimeInterval)(seed % 13) * 0.09;
                    tw.autoreverses = YES; tw.repeatCount = HUGE_VALF;
                    tw.beginTime = CACurrentMediaTime() - (CFTimeInterval)(seed % 29) * 0.13;
                    tw.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                    [star addAnimation:tw forKey:@"twinkle"];
                    [_sunOverlayView.layer addSublayer:star];
                }
            }
            // 夜间：窗外压暗（星光/地球随日间层淡出），舱内青光+暖光双强光晕（旧版只有一层 0.32 太暗）
            [_lampGlowOverlayView.layer addSublayer:linear(rgb(0.01,0.02,0.06,0.30), rgb(0.0,0.01,0.04,0.42),
                                                           CGPointMake(0.5,0.0), CGPointMake(0.5,1.0))];
            [_lampGlowOverlayView.layer addSublayer:radial(rgb(0.35,0.82,1.0,1.0), 0.58,
                                                           CGPointMake(0.5,0.08), CGPointMake(0.90,0.80))];
            [_lampGlowOverlayView.layer addSublayer:radial(rgb(1.0,0.80,0.52,1.0), 0.40,
                                                           CGPointMake(0.5,0.15), CGPointMake(0.82,0.72))];
            {
                // v1.6.9 夜间流星:三道流星周期划过窗外星空带,幅度大(长尾+亮头)
                CGFloat bw = CGRectGetWidth(b) > 1.0 ? CGRectGetWidth(b) : 844.0;
                CGFloat bh = CGRectGetHeight(b) > 1.0 ? CGRectGetHeight(b) : 390.0;
                for (NSInteger i = 0; i < 3; i++) {
                    CAGradientLayer *meteor = [CAGradientLayer layer];
                    meteor.name = @"fxKeep";
                    CGFloat len = bw * (0.20 + 0.05 * i);
                    meteor.frame = CGRectMake(0, 0, len, 3.2);
                    meteor.cornerRadius = 1.6;
                    meteor.colors = @[(id)rgb(0.65,0.90,1.0,0.0).CGColor,
                                      (id)rgb(0.85,0.95,1.0,0.55).CGColor,
                                      (id)rgb(1.0,1.0,1.0,1.0).CGColor];
                    meteor.locations = @[@0.0, @0.72, @1.0];
                    meteor.startPoint = CGPointMake(0.0, 0.5);
                    meteor.endPoint = CGPointMake(1.0, 0.5);
                    meteor.shadowColor = [UIColor colorWithRed:0.6 green:0.88 blue:1.0 alpha:1.0].CGColor;
                    meteor.shadowOpacity = 0.0; meteor.shadowRadius = 0.0; meteor.shadowOffset = CGSizeZero;
                    CGFloat sx = bw * (0.62 + 0.10 * i), sy = bh * (0.30 + 0.09 * i);
                    CGFloat ex = sx - bw * 0.42, ey = sy + bh * 0.30;
                    meteor.position = CGPointMake(sx, sy);
                    meteor.transform = CATransform3DMakeRotation(atan2(ey - sy, ex - sx) + M_PI, 0, 0, 1);
                    CAKeyframeAnimation *fly = [CAKeyframeAnimation animationWithKeyPath:@"position"];
                    fly.values = @[[NSValue valueWithCGPoint:CGPointMake(sx, sy)],
                                   [NSValue valueWithCGPoint:CGPointMake(ex, ey)],
                                   [NSValue valueWithCGPoint:CGPointMake(ex, ey)]];
                    fly.keyTimes = @[@0.0, @0.16, @1.0];
                    fly.duration = 6.5 + i * 2.7;
                    fly.repeatCount = HUGE_VALF;
                    fly.beginTime = CACurrentMediaTime() + 1.2 + i * 2.9;
                    fly.timingFunctions = @[[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn],
                                            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear]];
                    [meteor addAnimation:fly forKey:@"meteorFly"];
                    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
                    fade.values = @[@0.0, @1.0, @1.0, @0.0, @0.0];
                    fade.keyTimes = @[@0.0, @0.03, @0.13, @0.16, @1.0];
                    fade.duration = fly.duration;
                    fade.repeatCount = HUGE_VALF;
                    fade.beginTime = fly.beginTime;
                    [meteor addAnimation:fade forKey:@"meteorFade"];
                    meteor.opacity = 0.0;
                    [_lampGlowOverlayView.layer addSublayer:meteor];
                }
            }
            break;
        }
        default:  // 洞洞板：日间阳光斜射光斑 / 夜间双管灯扇形散光（底图本身已有日夜两张，只补光效）
            [_sunOverlayView.layer addSublayer:radial(rgb(1.0,0.84,0.59,1.0), 0.20,
                                                      CGPointMake(0.22,0.08), CGPointMake(0.85,0.95))];
            [_lampGlowOverlayView.layer addSublayer:radial(rgb(1.0,0.75,0.43,1.0), 0.22,
                                                           CGPointMake(0.5,0.05), CGPointMake(0.95,0.90))];
            break;
    }
}

/// 装主题：夜间底图 + 两层遮罩 + 灯命中区，最后把持久化的状态直接落到终态。
- (void)setupThemeSystem {
    // 灯：命中区直接盖在底图灯架位置，控件全透明，画面上不多出任何按钮
    _lampControl = [[MenuLampControl alloc] initWithFrame:CGRectZero];
    [_lampControl addTarget:self
                     action:@selector(handleLampTouch)
           forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_lampControl];

    // 冷启动直接落到上次的状态，不跑 2 秒过渡。
    // 过渡是「人按了灯」的反馈，开机自己渐一遍会让人以为动画没播完就进来了。
    BOOL savedNight = [[NSUserDefaults standardUserDefaults] boolForKey:kThemeNightDefaultsKey];
    _themeIsNight = savedNight;
    _themeNight = savedNight ? 1.0 : 0.0;
    _themeAnimFrom = _themeNight;
    _themeTarget = _themeNight;
    _themeAnimating = NO;
    _themeCardNight = savedNight;
    _themeMaterialNight = !savedNight;   // 反向初值，逼首帧把材质/文字/图标落一次
    _lastLampTapTime = 0.0;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleThemeStyleChanged:)
                                                 name:kNESThemeStyleDidChangeNotification
                                               object:nil];
    [self applyThemeStyle];
    [self applyThemeNightFraction:_themeNight];
    [self refreshVisibleCellsThemeAnimated:NO];
    [self applyThemeToAllPageViews];
    [self layoutThemeLayers];
}

/// 日夜图层与灯命中区跟随布局：旋转、分屏、安全区变化都要重新摆一遍
- (void)layoutThemeLayers {
    CGRect bounds = self.view.bounds;
    if (CGRectIsEmpty(bounds)) return;

    // 批次三十三：底图帧位由 themeImageMappingForBounds 统一给出。
    // 横屏时 (shownW/offsetX) 与 1.3.10 的 ScaleAspectFill 完全等价（负 origin + 超出屏宽 = 两侧裁切）；
    // 竖屏时底图缩到整盏灯放得下并顶对齐，灯架不再被屏边切掉。
    CGFloat shownW = 0.0, shownH = 0.0, offsetX = 0.0, offsetY = 0.0;
    [self themeImageMappingForBounds:bounds
                              shownW:&shownW shownH:&shownH
                             offsetX:&offsetX offsetY:&offsetY];
    CGRect themeImageRect = CGRectMake(-offsetX, -offsetY, shownW, shownH);
    _themeBackdropView.frame = bounds;
    _backgroundView2.frame = themeImageRect;
    _nightImageView.frame = themeImageRect;
    _dayShadeView.frame = bounds;
    _nightShadeView.frame = bounds;
    _sunOverlayView.frame = bounds;
    _lampGlowOverlayView.frame = bounds;
    _themeFxView.frame = bounds;
    _pegDecorView.frame = bounds; [_pegDecorView setNeedsDisplay];
    // fxKeep 层（星点/地球弧）自带几何，不随 bounds 拉伸；其余全屏层跟随 bounds
    for (CALayer *l in _sunOverlayView.layer.sublayers) if (![l.name isEqualToString:@"fxKeep"]) l.frame = bounds;
    for (CALayer *l in _lampGlowOverlayView.layer.sublayers) if (![l.name isEqualToString:@"fxKeep"] && ![l.name isEqualToString:@"woodCone"]) l.frame = bounds;
    for (CALayer *l in _themeFxView.layer.sublayers) if (![l.name isEqualToString:@"fxKeep"]) l.frame = bounds;

    // 批次三十八：竖屏改走「洞洞板原图纵向平铺」。原先竖屏把 2.4:1 的整图按整盏灯收进屏宽，
    // 下方三成屏幕就只剩底色，纹理断掉。现在换成整幅宽纹理条带按周期重复，铺满整屏，
    // 灯架继续由 _lampControl 叠在最上层，底部用渐变过渡到底色。横屏一字不动。
    BOOL pegPortrait = CGRectGetHeight(bounds) > CGRectGetWidth(bounds) + 1.0;
    if (pegPortrait) {
        _pegPortraitView.hidden = NO;
        _pegPortraitView.frame = bounds;
        _pegPortraitView.backgroundColor = [self pegboardPatternColorForWidth:CGRectGetWidth(bounds)];
        // 批次四十（方案 A）：不再整图隐藏，只保留顶部灯带。
        // 底图与夜景图用 mask 裁到灯区下沿，其余区域交给平铺层，灯罩/灯管/反光原样回来。
        // 必须用 mask 而不是改 frame：frame 一变 ScaleAspectFill 会重算缩放，整盏灯会被拉变形。
        CGRect bandRaw = [self rawLampRectInBounds:bounds];
        CGFloat bandBottom = CGRectIsEmpty(bandRaw) ? CGRectGetHeight(bounds) * 0.12
                                                    : CGRectGetMaxY(bandRaw) + 14.0;
        bandBottom = MIN(MAX(bandBottom, 80.0), CGRectGetHeight(bounds));
        _backgroundView2.hidden = NO;
        _nightImageView.hidden = NO;
        _backgroundView2.layer.mask = [self lampBandMaskForBottom:bandBottom layerFrame:themeImageRect];
        _nightImageView.layer.mask = [self lampBandMaskForBottom:bandBottom layerFrame:themeImageRect];
        _pegFadeView.hidden = NO;
        _pegFadeView.frame = bounds;
        _pegFadeLayer.frame = _pegFadeView.bounds;
        _portraitGlowView.hidden = NO;
        _portraitGlowView.frame = bounds;
        _portraitGlowLayer.frame = bounds;
        _portraitDimmerView.hidden = NO;
        _portraitDimmerView.frame = bounds;
    } else {
        _pegPortraitView.hidden = YES;
        _pegFadeView.hidden = YES;
        _backgroundView2.hidden = NO;
        _nightImageView.hidden = NO;
        // 横屏回到整图，mask 必须摘掉，否则灯带以上的部分仍然是空的
        _backgroundView2.layer.mask = nil;
        _nightImageView.layer.mask = nil;
        _portraitGlowView.hidden = YES;
        _portraitDimmerView.hidden = YES;
    }

    // v1.6.8 独立灯层摆位：顶部中央完整露出，压在卡片之上不被遮挡（门动画时不抢层级）
    CGRect lampDisplay = [self rawLampRectInBounds:bounds];
    if (NESCurrentThemeIndex() == 1) {
        // v1.6.10 木质吊灯绕顶部吊点摆动：锚点 (0.5,0)，与光扇/光晕同锚点
        for (UIImageView *lampView in @[_lampDayImageView, _lampNightImageView]) {
            lampView.layer.anchorPoint = CGPointMake(0.5, 0.0);
            lampView.bounds = CGRectMake(0.0, 0.0, CGRectGetWidth(lampDisplay), CGRectGetHeight(lampDisplay));
            lampView.center = CGPointMake(CGRectGetMidX(lampDisplay), CGRectGetMinY(lampDisplay));
        }
    } else {
        for (UIImageView *lampView in @[_lampDayImageView, _lampNightImageView]) {
            lampView.layer.anchorPoint = CGPointMake(0.5, 0.5);
            lampView.frame = lampDisplay;
        }
    }
    CGRect lampRect = [self lampRectInView];
    if (CGRectIsEmpty(lampRect)) {
        _lampControl.hidden = YES;
        return;
    }
    _lampControl.hidden = NO;
    _lampControl.frame = lampRect;
    // 灯必须留在最上层：顶栏、卡片区、标签栏都是透明容器，压在灯上面会把点击吃掉。
    // 但门在播时绝不能提到门上，否则双扇门会被从里面戳穿。
    if (!_doorHost) {
        [self.view bringSubviewToFront:_lampDayImageView];
        [self.view bringSubviewToFront:_lampNightImageView];
        [self.view bringSubviewToFront:_lampControl];
    }
}




/// 批次三十八：洞洞板平铺图案。资源 menu_peg_tile.png 是从原图按「整幅宽 × 一个纵向周期」
/// 裁出的条带（1920×110，实测洞孔阵列周期 64×110px，横纵都取整数倍，平铺无缝）。
/// 条带按屏宽等比缩放后做 pattern：横向正好铺满一次，纵向按同一比例不断重复，
/// 屏幕上的洞孔尺寸因此和横屏底图完全一致，不会因为平铺被放大。
- (UIColor *)pegboardPatternColorForWidth:(CGFloat)width {
    if (width <= 0.0) return nil;
    if (_pegPatternColor && fabs(_pegPatternWidth - width) < 0.5) return _pegPatternColor;

    UIImage *raw = [self loadThemeImageNamed:@"menu_peg_tile"];
    if (!raw || !raw.CGImage) {
        // 资源缺失时退回中性底色，宁可整屏纯色也不要露白块
        return [UIColor colorWithRed:0.949 green:0.937 blue:0.933 alpha:1.0];
    }
    CGFloat scale = raw.size.width / width;   // 1920 / 屏宽
    if (scale < 1.0) scale = 1.0;
    UIImage *tile = [UIImage imageWithCGImage:raw.CGImage
                                        scale:scale
                                  orientation:UIImageOrientationUp];
    UIColor *color = [UIColor colorWithPatternImage:tile];
    _pegPatternColor = color;
    _pegPatternWidth = width;
    return color;
}

/// 批次三十三：底图映射。横屏沿用 1.3.10 的 ScaleAspectFill 等价换算（两侧裁切），
/// 竖屏改用「灯架完整优先」——先把整盏灯收进屏宽 94%，再顶对齐铺开，底部空出的部分
/// 交给背景底色与遮罩，不做任何裁切，横竖屏互不影响。
- (void)themeImageMappingForBounds:(CGRect)bounds
                            shownW:(CGFloat *)outShownW
                            shownH:(CGFloat *)outShownH
                           offsetX:(CGFloat *)outOffsetX
                           offsetY:(CGFloat *)outOffsetY {
    CGFloat W = CGRectGetWidth(bounds);
    CGFloat H = CGRectGetHeight(bounds);
    // v1.6.8：按各主题底图真实宽高比（旧 2.4 误算把灯裁出屏外、画面发糊）
    const CGFloat kImageAspect = NESThemeBackgroundAspect(NESCurrentThemeIndex());
    if (W <= 0.0 || H <= 0.0) {
        *outShownW = 0.0; *outShownH = 0.0; *outOffsetX = 0.0; *outOffsetY = 0.0;
        return;
    }

    CGFloat shownW = MAX(W, H * kImageAspect);
    CGFloat shownH = MAX(H, W / kImageAspect);
    CGFloat offsetX = (shownW - W) * 0.5;
    CGFloat offsetY = (shownH - H) * 0.5;

    if (H > W) {   // 竖屏画布：底图按屏宽铺满、顶对齐，灯由独立灯层完整呈现
        shownW = W;
        shownH = shownW / kImageAspect;
        offsetX = 0.0;
        offsetY = 0.0;
    }

    *outShownW = shownW; *outShownH = shownH;
    *outOffsetX = offsetX; *outOffsetY = offsetY;
}

/// 灯架在底图上是固定位置，这里把归一化框换算成屏幕坐标（纯换算，不含任何避让）。
/// 底图 3072×1280（2.4:1），映射规则见 themeImageMappingForBounds:。
- (CGRect)rawLampRectInBounds:(CGRect)bounds {
    // v1.6.8：灯是独立高清素材层，显示矩形直接按屏宽比例算（顶部中央、完整露出），
    // 不再从背景图归一化坐标换算（旧换算把灯裁出屏外）。搜索避让/内容顶都以此为准。
    CGFloat W = CGRectGetWidth(bounds);
    CGFloat H = CGRectGetHeight(bounds);
    if (W <= 0.0 || H <= 0.0) return CGRectZero;
    NSInteger idx = NESCurrentThemeIndex();
    UIImage *lamp = _lampDayImageView.image ?: _lampNightImageView.image;
    CGFloat aspect = (lamp && lamp.size.height > 1.0) ? lamp.size.width / lamp.size.height : 3.0;
    CGFloat w = W * NESThemeLampWidthFraction(idx);
    if (H > W) w = MIN(W * 0.88, w * 1.9);          // 竖屏放大一点，仍完整露出
    w = MIN(w, W * 0.88);
    CGFloat h = w / MAX(aspect, 0.2);
    CGFloat maxH = H * 0.20;                         // 高度封顶，不挤卡带两排
    if (h > maxH) { h = maxH; w = h * aspect; }
    return CGRectMake((W - w) * 0.5, 3.0, w, h);
}

- (CGRect)lampRectInView {
    CGRect bounds = self.view.bounds;
    CGFloat W = CGRectGetWidth(bounds);
    CGFloat H = CGRectGetHeight(bounds);
    if (W <= 0.0 || H <= 0.0) return CGRectZero;

    CGRect raw = [self rawLampRectInBounds:bounds];
    CGFloat x0 = CGRectGetMinX(raw);
    CGFloat x1 = CGRectGetMaxX(raw);
    CGFloat y0 = CGRectGetMinY(raw);
    CGFloat y1 = CGRectGetMaxY(raw);

    // 与搜索胶囊错开，别把输入框的点击吃掉
    CGFloat searchLeft = W;
    CGFloat searchTop = H;
    BOOL searchOnSameRow = NO;
    if (_searchFieldHost.superview) {
        CGRect f = [_searchFieldHost convertRect:_searchFieldHost.bounds toView:self.view];
        if (CGRectGetWidth(f) > 0.0) {
            searchLeft = CGRectGetMinX(f) - 8.0;
            searchTop = CGRectGetMinY(f) - 8.0;
            // 只有胶囊与灯在同一水平带上才需要横向让位；错开一整行时不必裁灯
            searchOnSameRow = (CGRectGetMinY(f) < y1) && (CGRectGetMaxY(f) > y0);
        }
    }

    // iPad 横屏是 4:3，同一盏灯换算出来会横跨近乎整屏；夹一个上限并保持居中，
    // 免得命中区顺带把左半屏的卡片一起遮住。
    CGFloat maxWidth = (H > W) ? W : W * 0.52;   // 批次三十三：竖屏灯具按整盏摆放，不再横裁
    CGFloat centerX = (x0 + x1) * 0.5;
    if (x1 - x0 > maxWidth) {
        x0 = centerX - maxWidth * 0.5;
        x1 = centerX + maxWidth * 0.5;
    }
    if (searchOnSameRow) {
        x1 = MIN(x1, searchLeft);
    }
    if (_searchStacked) {
        // 胶囊整条落在灯架下方：横向保留整盏灯，只把下沿收在胶囊上沿之上
        y1 = MIN(y1, searchTop);
    }
    x0 = MAX(0.0, x0);
    x1 = MIN(W, x1);

    // 下沿绝不越过内容区顶部——批次50（P3）：内容顶已经统一让到灯下沿 + 8，
    // 这里不再按 _collectionView 上沿二次强裁灯，否则 iPad 上灯只剩一窄条，
    // 既显示不全、又点不准。
    y0 = MAX(0.0, y0);
    y1 = MIN(H, y1);

    // 触摸目标不低于 44pt：窄屏上灯罩只有 40pt 出头，太细点不住
    if (y1 - y0 < 44.0) y0 = MAX(0.0, y1 - 44.0);
    if (x1 - x0 < 44.0 || y1 - y0 < 44.0) return CGRectZero;

    return CGRectMake(x0, y0, x1 - x0, y1 - y0);
}

- (void)handleLampTouch {
    // 渐变进行中：按无响应处理，不排队、不反向，用户连点只认第一下
    if (_themeAnimating) return;
    // 开门期间不做主题动画，门开完再进正确主题态（门本身拦触摸，这里再兜一层）
    if (_doorHost) return;

    CFTimeInterval now = CACurrentMediaTime();
    if (_lastLampTapTime > 0.0 && (now - _lastLampTapTime) < kLampTapCooldown) return;
    _lastLampTapTime = now;

    [_lampControl playHint];
    [self startThemeTransitionToNight:!_themeIsNight];
}

- (void)startThemeTransitionToNight:(BOOL)night {
    if (_themeAnimating) return;

    CGFloat target = night ? 1.0 : 0.0;
    if (fabs(_themeNight - target) < 0.001) {
        _themeIsNight = night;
        _themeTarget = target;
        return;
    }

    _themeIsNight = night;
    _themeAnimFrom = _themeNight;
    _themeTarget = target;
    _themeAnimStart = CACurrentMediaTime();
    _themeAnimating = YES;

    // 设置页弹层的日/夜配色跟随开关灯动作立即切换，不读取灯光动画的中间值。
    for (id page in _pageViews) {
        if ([page isKindOfClass:[NESSettingsPageView class]]) {
            [(NESSettingsPageView *)page setDialogThemeNight:night];
        }
    }

    // 开关灯音效：状态已翻转，night==YES 表示画面变暗（熄灯）走原段、NO 走倒放段；
    // 落点在翻转之后、过渡动效之前，且自带最小间隔去重，连点只响一次
    [MenuSoundPlayer playLampSwitchingToNight:night];

    // 一次轻震，只在这一下给；中途和收尾都不再补，避免连震
    NESHapticImpact(UIImpactFeedbackStyleLight);

    // 状态先落盘：过渡到一半被切后台或强杀，下次进来仍是用户点出来的那个状态
    [[NSUserDefaults standardUserDefaults] setBool:night forKey:kThemeNightDefaultsKey];

    if (_themeLink) {
        [_themeLink invalidate];
        _themeLink = nil;
    }
    _themeLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleThemeTick:)];
    if (@available(iOS 15.0, *)) {
        _themeLink.preferredFrameRateRange = CAFrameRateRangeMake(30.0, 60.0, 60.0);
    }
    [_themeLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

#pragma mark - 批次五：液态玻璃折射（路线 B 最小验证）

/// 折射采样用的日间底图：直接用屏幕上那张，保证折出来的像跟背景严丝合缝
- (UIImage *)glassDayImage {
    if (_backgroundView2.image) return _backgroundView2.image;
    return [self loadBackgroundImage];
}

/// 折射采样用的夜间底图：日夜叠化时夜色是按 alpha 压上去的，这里也照同一路径复算
- (UIImage *)glassNightImage {
    if (_nightImageView.image) return _nightImageView.image;
    return [self loadThemeImageNamed:@"menu_bg_night"];
}

- (void)refreshGlassRefractionForce:(BOOL)force {
    [self refreshSearchRefractionForce:force];
    [self refreshTabRefractionForce:force];
}

/// 搜索胶囊折射。矩形/日夜都没变就直接返回，所以挂在 viewDidLayoutSubviews 上也不怕
- (void)refreshSearchRefractionForce:(BOOL)force {
    if (!_searchRefractionView || !_searchFieldHost || !_searchFieldHost.superview) return;

    CGRect hostRect = [_searchFieldHost convertRect:_searchFieldHost.bounds toView:self.view];
    if (hostRect.size.width < 8.0 || hostRect.size.height < 8.0) {
        _searchRefractionView.hidden = YES;
        return;
    }

    BOOL sameRect = MenuRectNearlyEqual(hostRect, _searchBakedRect);
    BOOL sameNight = (fabs(_themeNight - _searchBakedNight) < kRefractionRebakeDelta);
    if (!force && sameRect && sameNight && _searchRefractionView.image) return;

    UIImage *image = MenuBakeRefractionImage([self glassDayImage], [self glassNightImage],
                                             _themeNight, self.view.bounds.size, hostRect,
                                             hostRect.size.height * 0.5,
                                             kSearchRefractionEdge, kSearchRefractionDisp,
                                             kRefractionZoom,
                                             [UIColor whiteColor], 0.06,
                                             0.94,   // 边缘那圈给足，折射才看得见
                                             0.72);  // 内部留三分透明，毛玻璃与白纱仍压在上面
    if (!image) {
        _searchRefractionView.hidden = YES;
        return;
    }

    _searchBakedRect = hostRect;
    _searchBakedNight = _themeNight;
    _searchRefractionView.image = image;
    _searchRefractionView.frame = _searchFieldHost.bounds;
    _searchRefractionView.hidden = NO;
}

/// 标签栏药丸折射。只烘当前选中的那一颗——四颗全烘没必要，未选中的药丸本来就被 hidden
- (void)refreshTabRefractionForce:(BOOL)force {
    if (!_tabItems.count || !self.view) return;

    UIImage *day = [self glassDayImage];
    UIImage *night = [self glassNightImage];
    CGSize viewSize = self.view.bounds.size;

    for (MenuTabItem *item in _tabItems) {
        if (![item isKindOfClass:[MenuTabItem class]]) continue;
        if (!item.selectedState || item.superview == nil) {
            [item applyRefractionImage:nil];
            continue;
        }
        [item layoutIfNeeded];
        // 用 item 而非 pillView 换算：弹簧期间 pillView 带 transform，换算出来的矩形会缩水
        CGRect pillRect = [item convertRect:CGRectInset(item.bounds, kTabItemInset, kTabItemInset)
                                     toView:self.view];
        if (pillRect.size.width < 8.0 || pillRect.size.height < 8.0) {
            [item applyRefractionImage:nil];
            continue;
        }

        BOOL sameRect = MenuRectNearlyEqual(pillRect, item.bakedRect);
        BOOL sameNight = (fabs(_themeNight - item.bakedNight) < kRefractionRebakeDelta);
        if (!force && sameRect && sameNight && item.refractionView.image) continue;

        UIImage *image = MenuBakeRefractionImage(day, night, _themeNight, viewSize, pillRect,
                                                 pillRect.size.height * 0.5,
                                                 kPillRefractionEdge, kPillRefractionDisp,
                                                 kRefractionZoom,
                                                 MenuAccentRed(), 0.20,
                                                 0.97,   // 边缘折射几乎实心
                                                 0.04);  // 内部近乎全透，红色药丸原样透出来
        item.bakedRect = pillRect;
        item.bakedNight = _themeNight;
        [item applyRefractionImage:image];
    }
}

- (void)handleThemeTick:(CADisplayLink *)link {
    CFTimeInterval elapsed = CACurrentMediaTime() - _themeAnimStart;
    CGFloat t = (CGFloat)(elapsed / kThemeFadeDuration);

    if (t >= 1.0) {
        _themeNight = _themeTarget;
        [self applyThemeNightFraction:_themeTarget];
        [self finishThemeTransition];
        return;
    }

    // smoothstep：起手和收尾都慢、中间快，像灯丝慢慢烧起来，不是线性拉帘
    CGFloat p = t * t * (3.0 - 2.0 * t);
    _themeNight = _themeAnimFrom + (_themeTarget - _themeAnimFrom) * p;
    [self applyThemeNightFraction:_themeNight];
}

- (void)finishThemeTransition {
    [_themeLink invalidate];
    _themeLink = nil;
    _themeAnimating = NO;
    _themeNight = _themeTarget;

    [self applyThemeNightFraction:_themeNight];
    [self refreshVisibleCellsThemeAnimated:YES];
    // 批次五：夜色定了才重烘一次折射图，过渡中间那 2 秒不做逐帧重算
    [self refreshGlassRefractionForce:YES];
}

/// 唯一的总入口：底图叠化 → 两层遮罩错相位 → 顶栏/搜索框/标签栏/灯 → 材质与卡片
- (void)applyThemeNightFraction:(CGFloat)night {
    if (night < 0.0) night = 0.0;
    if (night > 1.0) night = 1.0;
    _themeNight = night;

    _nightImageView.alpha = night;
    // 五套主题：洞洞板靠日夜两图叠化；其余同图靠阳光淡出 + 灯光淡入
    BOOL peg = (NESCurrentThemeIndex() == 0);
    // v1.6.8：五套主题统一局部光效交叉淡入（洞洞板也补阳光/散光），色温随 night 平滑渐变
    CGFloat smoothNight = MenuSmooth01(night);
    _sunOverlayView.alpha = 1.0 - smoothNight;
    _lampGlowOverlayView.alpha = smoothNight;
    // v1.6.10 fx 透明度按主题：街机日夜全开呼吸、木质日间也摆、太空日弱夜强（舱灯）、玻璃夜强
    switch (NESCurrentThemeIndex()) {
        case 1:  _themeFxView.alpha = 0.0; break;  // v1.6.9 木柜:日间阳光在sun层/夜间灯罩光锥在lamp层,fx不用
        case 2:  _themeFxView.alpha = smoothNight; break; // Build97 玻璃日间关灯无扫光
        case 3:  _themeFxView.alpha = 0.0; break;  // v1.6.9 街机霓虹分日(冷)/夜(暖)放sun/lamp层交叉淡入
        case 4:  _themeFxView.alpha = 0.30 + 0.70 * smoothNight; break;
        default: _themeFxView.alpha = 0.0; break;
    }
    // 独立灯层：洞洞板日灭/夜亮两张图交叉淡入；其余主题日间弱化、夜间提亮
    (void)peg; // Build97 四主题+洞洞板统一:日灭夜亮两态交叉淡入
    _lampDayImageView.alpha = 1.0 - smoothNight;
    _lampNightImageView.alpha = smoothNight;
    // v1.6.10 灯体彩色辉光（替代旧黑色投影）：玻璃/太空夜间强光、街机粉光日夜呼吸底光、木质暖光
    {
        UIColor *glowColor = [UIColor colorWithRed:1.0 green:0.80 blue:0.50 alpha:1.0];
        CGFloat glowOpacity = 0.30 * smoothNight, glowRadius = 14.0;
        switch (NESCurrentThemeIndex()) {
            case 1: glowOpacity = 0.20 + 0.55 * smoothNight; glowRadius = 24.0; break;
            case 2: glowColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.52 alpha:1.0];
                    glowOpacity = 0.95 * smoothNight; glowRadius = 22.0; break; // 日间辉光归零
            case 3: glowColor = [UIColor colorWithRed:1.0 green:0.35 blue:0.80 alpha:1.0];
                    glowOpacity = 0.60 + 0.35 * smoothNight; glowRadius = 20.0; break;
            case 4: glowColor = [UIColor colorWithRed:0.40 green:0.85 blue:1.0 alpha:1.0];
                    glowOpacity = 0.20 + 0.75 * smoothNight; glowRadius = 20.0; break;
            default: break;
        }
        for (UIImageView *lampView in @[_lampDayImageView, _lampNightImageView]) {
            lampView.layer.shadowColor = glowColor.CGColor;
            lampView.layer.shadowOpacity = (float)glowOpacity;
            lampView.layer.shadowRadius = glowRadius;
            lampView.layer.shadowOffset = CGSizeZero;
        }
    }
    // 批次三十三：垫底色随夜间进度渐变，竖屏空隙与底图同色系
    _themeBackdropView.backgroundColor = MenuLerpColor([UIColor colorWithRed:0.949 green:0.937 blue:0.933 alpha:1.0],
                                                        [UIColor colorWithRed:0.055 green:0.050 blue:0.055 alpha:1.0],
                                                        night);

    // 两层遮罩错开相位：前 52% 只退白，后 52% 才压黑，
    // 中间不会出现「白遮罩没退完黑遮罩又压上」那种整屏糊成一块灰的死色。
    CGFloat dayPhase = 1.0 - MIN(1.0, night / 0.52);
    CGFloat nightPhase = MAX(0.0, (night - 0.48) / 0.52);
    dayPhase = dayPhase * dayPhase * (3.0 - 2.0 * dayPhase);
    nightPhase = nightPhase * nightPhase * (3.0 - 2.0 * nightPhase);
    _dayShadeView.alpha = kDayShadeAlpha * dayPhase;
    _nightShadeView.alpha = kNightShadeAlpha * nightPhase;

    // 批次四十：竖屏专属两层随夜间进度走（只改不透明度，显隐由 layoutThemeLayers 管）
    _portraitGlowLayer.opacity = (float)(night * 0.92);
    _portraitDimmerView.alpha = (CGFloat)(kPortraitDimmerAlpha * night);

    [self applyChromeThemeNight:night];
    [self syncThemeMaterialsIfNeeded];
    [self applyThemeToAllPageViews];

    // 卡片开了 shouldRasterize，不逐帧改色；只在跨越中点时整体落一次
    BOOL nowNight = (night >= 0.5);
    if (_collectionView && nowNight != _themeCardNight) {
        _themeCardNight = nowNight;
        [self refreshVisibleCellsThemeAnimated:YES];
    }

    // 批次五：过渡这 2 秒里底图正在叠化，旧折射图必然偏色，索性把它压到几乎看不见；
    // 这比每帧重烘便宜几个数量级，过渡结束后 finishThemeTransition 重烘再淡回
    CGFloat refAlpha = _themeAnimating ? 0.20 : 1.0;
    _searchRefractionView.alpha = refAlpha;
    for (MenuTabItem *item in _tabItems) {
        item.refractionView.alpha = refAlpha;
    }
}

/// 顶栏文字、搜索框底衬与描边、标签栏描边与白纱、灯圈颜色：这些量少，跟 2 秒渐变逐帧走
- (void)applyChromeThemeNight:(CGFloat)night {
    _subtitleLabel.textColor = MenuThemeSubInk(night);

    // 搜索框：底衬、液面高光、描边、图标、正文
    BOOL focus = _searching;
    CGFloat veilBase = focus ? 0.20 : 0.10;
    UIView *veil = [_searchFieldHost.contentView viewWithTag:9101];
    veil.backgroundColor =
        MenuLerpColor([UIColor colorWithWhite:1.0 alpha:veilBase],
                      [UIColor colorWithWhite:1.0 alpha:veilBase * 0.55], night);

    UIColor *rimDay = [UIColor colorWithWhite:1.0 alpha:(focus ? 0.92 : 0.58)];
    UIColor *rimNight = [UIColor colorWithWhite:1.0 alpha:(focus ? 0.72 : 0.38)];
    UIColor *rim = MenuLerpColor(rimDay, rimNight, night);

    // CALayer 属性不走 UIView 隐式动画，逐帧设值也不会叠加一堆 0.25s 动画
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _searchRimLayer.strokeColor = rim.CGColor;
    _searchSheenLayer.opacity = (float)(1.0 - 0.45 * night);   // 夜间液面高光收一点，别抢灯的亮
    _tabBar.layer.borderColor =
        MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.55],
                      [UIColor colorWithWhite:1.0 alpha:0.22], night).CGColor;
    [CATransaction commit];

    _searchField.textColor = MenuThemeInk(night);
    _searchField.tintColor = MenuThemeSubInk(night);

    _tabVeil.backgroundColor =
        MenuLerpColor([UIColor colorWithWhite:1.0 alpha:0.096],
                      [UIColor colorWithWhite:1.0 alpha:0.03], night);
    _tabBarHost.layer.shadowOpacity = (float)(0.14 + 0.12 * night);

    for (MenuTabItem *item in _tabItems) {
        [item applyThemeNight:night];
    }

    _collectionView.indicatorStyle = (night > 0.5) ? UIScrollViewIndicatorStyleWhite
                                                   : UIScrollViewIndicatorStyleBlack;
    [_lampControl applyThemeNight:night];
}

/// 毛玻璃材质只有浅/深两档，跨中点时整体换一次（换材质不能插值，逐帧换会闪）
- (void)syncThemeMaterialsIfNeeded {
    BOOL wantNight = (_themeNight >= 0.5);
    if (wantNight == _themeMaterialNight) return;
    _themeMaterialNight = wantNight;

    if (@available(iOS 13.0, *)) {
        UIBlurEffectStyle style = wantNight ? UIBlurEffectStyleSystemUltraThinMaterialDark
                                            : UIBlurEffectStyleSystemUltraThinMaterialLight;
        UIBlurEffect *effect = [UIBlurEffect effectWithStyle:style];
        _searchFieldHost.effect = effect;
        _tabBar.effect = effect;
    }

    // 放大镜图标与占位文字跟着材质一起换，否则深色玻璃上会出现一枚看不见的深红图标
    UIColor *iconColor = wantNight ? [UIColor colorWithWhite:0.96 alpha:0.88] : MenuDeepRed();
    _searchIconView.image = [MenuMagnifierImage(12.0, iconColor)
                             imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];

    UIColor *placeholderColor = wantNight
        ? [UIColor colorWithWhite:0.95 alpha:0.55]
        : [MenuDeepRed() colorWithAlphaComponent:0.55];
    _searchField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:@"找游戏"
            attributes:@{NSForegroundColorAttributeName: placeholderColor,
                         NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular]}];

    // 材质换完 contentView 里的子视图要重新压一遍边界
    [self.view setNeedsLayout];
}

/// 可见卡片落地当前日夜配色（新出笼的 cell 在 cellForItem 里单独补，见数据源）
- (void)refreshVisibleCellsThemeAnimated:(BOOL)animated {
    if (!_collectionView) return;
    for (UICollectionViewCell *cell in _collectionView.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;
        [(GameCell *)cell applyThemeNight:_themeNight animated:animated];
    }
}

#pragma mark - 收藏框架：长按 / 收藏 / 快速读档

/// 收藏页长按：弹同一套玻璃菜单，只有点「取消收藏」才真的删，避免长按即消失

- (void)presentSeriesActionForName:(NSString *)name identifiers:(NSArray<NSString *> *)idents isFavorite:(BOOL)isFavorite {
    __weak typeof(self) weakSelf = self;
    // 对话框统一走原玻璃面板
    [NESGlassConfirmView presentOptionsInView:self.view
                                        title:[NSString stringWithFormat:@"%@系列", name]
                                         note:[NSString stringWithFormat:@"共 %lu 款", (unsigned long)idents.count]
                                        night:_themeNight
                                      options:@[isFavorite ? @"取消收藏置顶" : @"收藏置顶", @"删除整个系列"]
                                     selected:-1
                                     onSelect:^(NSInteger index) {
        id seriesObj = weakSelf.pageViews[(NSUInteger)MenuTabIndexSeries];
        if (index == 0) {
            if ([seriesObj isKindOfClass:[NESSeriesPageView class]]) {
                [(NESSeriesPageView *)seriesObj toggleFavoriteSeries:name];
            }
        } else if (index == 1) {
            [NESGlassConfirmView presentOptionsInView:weakSelf.view
                                                title:@"删除整个系列"
                                                 note:@"系列与游戏本体一起删除，确定吗？"
                                                night:weakSelf.themeNight
                                              options:@[@"确定删除", @"取消"]
                                             selected:-1
                                             onSelect:^(NSInteger idx2) {
                if (idx2 != 0) return;
                for (NSString *ident in idents) {
                    [weakSelf commitHideGameWithIdentifier:ident title:name];
                }
                id so = weakSelf.pageViews[(NSUInteger)MenuTabIndexSeries];
                if ([so isKindOfClass:[NESSeriesPageView class]]) {
                    [(NESSeriesPageView *)so removeSeriesLocally:name];
                    [(NESSeriesPageView *)so reloadWithGames:weakSelf.games night:weakSelf.themeNight];
                }
            }];
        }
    }];
}

- (void)presentFavoritesLongPressMenuForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    // 批次C：副标题标存档来源（自动存档/手动存档 + MM-dd HH:mm），无存档退原文案
    NSString *saveSourceDesc = [store latestSaveSourceDescriptionForIdentifier:identifier];
    NSString *saveDesc = (saveSourceDesc.length > 0)
        ? saveSourceDesc
        : [store latestSaveDescriptionForIdentifier:identifier];

    NSDictionary *item = [self favoriteItemForIdentifier:identifier];
    NSString *title = [item[@"title"] isKindOfClass:[NSString class]] ? item[@"title"] : @"未命名";
    BOOL favOn = [store isFavorite:identifier];
    // 批次三十六：收藏页与库页共用同一套三行菜单，状态口径必须一致
    BOOL pinned = [store isPinned:identifier];
    BOOL hiddenEntry = [store isHidden:identifier];

    gMenuSuppressSelectionUntil = CACurrentMediaTime() + 1.0;

    // 收藏动效的起飞点：取触发长按那一页的真实卡带。
    // 原先恒传 nil，分类页收藏时只能拿一枚 60×54 的纯色方块在屏幕中央转着飞走，
    // 快照抓不到卡面，观感与「红方块旋转」完全一致，这是本轮要修的根因。
    GameCell *sourceCell = [self visibleGameCellForIdentifier:identifier];

    __weak typeof(self) weakSelf = self;
    [NESCardActionMenu showInView:self.view title:title quickTitle:@"快速读档"
      quickEnabled:(saveDesc.length > 0) quickSubtitle:(saveDesc.length > 0 ? saveDesc : @"暂无即时存档")
      favIsOn:favOn pinned:pinned hidden:hiddenEntry night:_themeNight
      onQuick:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45; [weakSelf quickLoadStateForIdentifier:identifier]; }
      onFav:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45;
        if (favOn) { [weakSelf handleUnfavoriteRequest:identifier]; }
        else { GameCell *fresh = [weakSelf visibleGameCellForIdentifier:identifier];
               [weakSelf toggleFavoriteForIdentifier:identifier sourceCell:(fresh ? fresh : sourceCell)]; } }
      onPin:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45;
        GameCell *pinCell = [weakSelf visibleGameCellForIdentifier:identifier];
        [weakSelf handlePinToggleForIdentifier:identifier title:title sourceCell:(pinCell ? pinCell : sourceCell)]; }
      onDelete:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45;
        [weakSelf presentDeleteConfirmForIdentifier:identifier title:title]; }
      onLaunch:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45;
        [weakSelf openGameWithIdentifier:identifier]; }];
}

/// 长按库页卡带：弹「快速读档 + 收藏」，短按仍由 didSelect 负责进游戏
- (void)handleLibraryLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (!_collectionView) return;

    // 弹层一出现就把「选中」锁住，松手不会直接进游戏
    gMenuSuppressSelectionUntil = CACurrentMediaTime() + 1.0;

    CGPoint point = [gesture locationInView:_collectionView];
    NSIndexPath *indexPath = [_collectionView indexPathForItemAtPoint:point];
    if (!indexPath) return;

    NSUInteger gameIndex = 0;
    if (![self resolveLibraryGameIndex:&gameIndex forIndexPath:indexPath]) return;

    NSDictionary *g = _games[gameIndex];
    if (![g isKindOfClass:[NSDictionary class]]) return;

    id rawId = g[@"id"];
    NSString *ident = [rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : nil;
    if (ident.length == 0) return;

    GameCell *cell = (GameCell *)[_collectionView cellForItemAtIndexPath:indexPath];

    NESHapticImpact(UIImpactFeedbackStyleMedium);

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    // 批次C：副标题标存档来源（自动存档/手动存档 + MM-dd HH:mm），无存档退原文案
    NSString *saveSourceDesc = [store latestSaveSourceDescriptionForIdentifier:ident];
    NSString *saveDesc = (saveSourceDesc.length > 0)
        ? saveSourceDesc
        : [store latestSaveDescriptionForIdentifier:ident];
    id rawTitle = g[@"title"];
    NSString *title = [rawTitle isKindOfClass:[NSString class]] ? (NSString *)rawTitle : @"未命名";
    BOOL favOn = [store isFavorite:ident];
    // 批次三十六：三行菜单要按当前状态显示「置顶/取消置顶」与「删除/已删除」
    BOOL pinned = [store isPinned:ident];
    BOOL hiddenEntry = [store isHidden:ident];

    __weak typeof(self) weakSelf = self;
    [NESCardActionMenu showInView:self.view title:title quickTitle:@"快速读档"
      quickEnabled:(saveDesc.length > 0) quickSubtitle:(saveDesc.length > 0 ? saveDesc : @"暂无即时存档")
      favIsOn:favOn pinned:pinned hidden:hiddenEntry night:_themeNight
      onQuick:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45; [weakSelf quickLoadStateForIdentifier:ident]; }
      onFav:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45; [weakSelf toggleFavoriteForIdentifier:ident sourceCell:cell]; }
      onPin:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45; [weakSelf handlePinToggleForIdentifier:ident title:title sourceCell:cell]; }
      onDelete:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45; [weakSelf presentDeleteConfirmForIdentifier:ident title:title]; }
      onLaunch:^{ gTabSuppressUntil = CACurrentMediaTime() + 0.45; [weakSelf openGameWithIdentifier:ident]; }];
}

#pragma mark - 批次三十六：置顶 / 删除（逻辑移除）


/// 取消置顶后该游戏落在普通网格的哪一格（重排 + reload 之后调用）
- (CGRect)libraryCardRectForGameIndex:(NSUInteger)gameIndex inView:(UIView *)host {
    if (!host || !_collectionView) return CGRectNull;
    NSUInteger pinned = [self pinnedDisplayCount];
    NSInteger section = (pinned > 0) ? 1 : 0;
    NSUInteger item = (pinned > 0 && gameIndex >= pinned) ? gameIndex - pinned : gameIndex;
    NSIndexPath *indexPath = [NSIndexPath indexPathForItem:(NSInteger)item inSection:section];
    UICollectionViewLayoutAttributes *attributes =
        [_collectionView layoutAttributesForItemAtIndexPath:indexPath];
    if (!attributes) return CGRectNull;

    CGFloat colW = [self gridItemSizeForCollectionView:_collectionView].width;
    CGRect cellFrame = attributes.frame;
    // 普通 cell 里卡片贴顶、宽等于一列
    CGRect cardInContent = CGRectMake(CGRectGetMidX(cellFrame) - colW * 0.5,
                                      CGRectGetMinY(cellFrame),
                                      colW, kGridCardHeight);
    CGRect cardInBounds = CGRectOffset(cardInContent, 0.0, -_collectionView.contentOffset.y);
    return [_collectionView convertRect:cardInBounds toView:host];
}

/// 批次三十八：卡片副本从 startRect 飞到 targetRect，起点终点各带自己的倾斜角与缩放。
/// 「置顶 → 由大到小旋转飞向第一位」与「取消置顶 → 回正飞回原位」共用这一套。
- (void)flySnapshot:(UIView *)snapshot
            fromRect:(CGRect)startRect
              toRect:(CGRect)targetRect
           fromTilt:(CGFloat)fromTilt
          fromScale:(CGFloat)fromScale
             toTilt:(CGFloat)toTilt
            toScale:(CGFloat)toScale
           duration:(CFTimeInterval)duration
         completion:(void (^)(void))completion {
    UIView *host = self.view;
    if (!host || CGRectIsNull(startRect) || CGRectIsNull(targetRect)
        || CGRectIsEmpty(startRect) || CGRectIsEmpty(targetRect)
        || gPinnedFlightInFlight) {
        if (completion) completion();
        return;
    }

    UIView *flying = snapshot;
    if (!flying) {
        flying = [[UIView alloc] initWithFrame:startRect];
        flying.backgroundColor = MenuCoverColor(0);
        flying.layer.cornerRadius = 10.0;
    }
    gPinnedFlightInFlight = YES;

    CGFloat baseW = MAX(1.0, startRect.size.width / MAX(fromScale, 0.01));
    CGFloat baseH = MAX(1.0, startRect.size.height / MAX(fromScale, 0.01));
    flying.bounds = CGRectMake(0.0, 0.0, baseW, baseH);
    flying.center = CGPointMake(CGRectGetMidX(startRect), CGRectGetMidY(startRect));
    flying.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(fromScale, fromScale),
                                               CGAffineTransformMakeRotation(fromTilt));
    flying.userInteractionEnabled = NO;
    flying.alpha = 1.0;
    flying.layer.shadowColor = [UIColor blackColor].CGColor;
    flying.layer.shadowOpacity = 0.24;
    flying.layer.shadowRadius = 12.0;
    flying.layer.shadowOffset = CGSizeMake(0.0, 8.0);
    [host addSubview:flying];

    // 批次四十二：终点先亮起一枚占位光晕，飞行落点有承接感；与飞行同步淡入、落位前淡出
    UIView *slotGlow = [[UIView alloc] initWithFrame:targetRect];
    slotGlow.userInteractionEnabled = NO;
    slotGlow.backgroundColor = [MenuAccentRed() colorWithAlphaComponent:0.10];
    slotGlow.layer.cornerRadius = 12.0;
    slotGlow.layer.borderWidth = 1.5;
    slotGlow.layer.borderColor = [MenuAccentRed() colorWithAlphaComponent:0.70].CGColor;
    slotGlow.alpha = 0.0;
    [host insertSubview:slotGlow belowSubview:flying];
    [UIView animateWithDuration:MAX(0.12, duration * 0.42) delay:0.0
                         options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        slotGlow.alpha = 0.90;
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:MAX(0.10, duration * 0.30) delay:0.0
                             options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            slotGlow.alpha = 0.0;
        } completion:^(BOOL done) {
            [slotGlow removeFromSuperview];
        }];
    }];

    CGPoint startCenter = flying.center;
    CGPoint endCenter = CGPointMake(CGRectGetMidX(targetRect), CGRectGetMidY(targetRect));
    CGFloat endScaleX = targetRect.size.width / baseW;
    CGFloat endScaleY = targetRect.size.height / baseH;

    __weak typeof(self) weakSelf = self;
    [UIView animateKeyframesWithDuration:MAX(0.2, duration) delay:0.0
                                 options:UIViewKeyframeAnimationOptionCalculationModeCubic
                              animations:^{
        // 第一段：从手里拎起来，微微放大并先转出一点角度
        [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.32 animations:^{
            CGFloat midScale = fromScale * 1.06;
            CGPoint mid = CGPointMake(startCenter.x + (endCenter.x - startCenter.x) * 0.16,
                                      startCenter.y + (endCenter.y - startCenter.y) * 0.16 - 30.0);
            flying.center = mid;
            flying.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(midScale, midScale),
                                                       CGAffineTransformMakeRotation(fromTilt + (toTilt - fromTilt) * 0.42));
        }];
        // 第二段：落位，尺寸收到目标大小
        [UIView addKeyframeWithRelativeStartTime:0.32 relativeDuration:0.68 animations:^{
            flying.center = endCenter;
            flying.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(endScaleX, endScaleY),
                                                       CGAffineTransformMakeRotation(toTilt));
        }];
    } completion:^(BOOL finished) {
        [flying removeFromSuperview];
        gPinnedFlightInFlight = NO;
        if (completion) completion();
        (void)weakSelf;
    }];
}

/// 置顶 / 取消置顶：写 nesmenu.pinned.v1（id → 置顶时间戳），重排后四页一起刷新
- (void)handlePinToggleForIdentifier:(NSString *)identifier title:(NSString *)title sourceCell:(GameCell *)sourceCell {
    if (identifier.length == 0) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    BOOL wasPinned = [store isPinned:identifier];
    UIView *host = self.view;

    // 飞行用的快照必须在重排之前取：重排会立刻 reload，源 cell 那时已经被复用重配
    UIView *snapshot = nil;
    CGRect startRect = CGRectNull;
    if (sourceCell && sourceCell.cardView && sourceCell.cardView.window == host.window) {
        snapshot = [sourceCell.cardView snapshotViewAfterScreenUpdates:YES];
        startRect = [sourceCell.cardView convertRect:sourceCell.cardView.bounds toView:host];
    }
    if (CGRectIsNull(startRect) || CGRectIsEmpty(startRect)) {
        startRect = [self pinnedRowCardRectInView:host];
        snapshot = nil;
    }

    NESHapticImpact(UIImpactFeedbackStyleLight);
    // 批次四十二：起手音与起飞触感同点触发，置顶 / 取消置顶各一套；落位时再补一次落定触感
    if (wasPinned) {
        [MenuSoundPlayer playUnpin];
    } else {
        [MenuSoundPlayer playPin];
    }

    __weak typeof(self) weakSelf = self;
    if (!wasPinned) {
        // 置顶：先飞向第一位，落位后再重排，新卡片出现在终点，视觉上无缝接住
        CGRect targetRect = [self pinnedRowCardRectInView:host];
        // 收藏页的卡片不是 GameCell，取不到快照时起终点会重合：
        // 这时直接落库重排，不要原地缩圈抖一下
        CGFloat dx = CGRectGetMidX(targetRect) - CGRectGetMidX(startRect);
        CGFloat dy = CGRectGetMidY(targetRect) - CGRectGetMidY(startRect);
        BOOL needFlight = (snapshot != nil) || (dx * dx + dy * dy > 576.0);
        if (!needFlight) {
            [store setPinned:YES forIdentifier:identifier];
            [NESActionLog logAction:@"置顶" identifier:identifier title:title];
            [self applyPinnedOrderingToGames];
            [self refreshLibraryAfterMutation];
            NSLog(@"[菜单] 置顶 %@（原地，无飞行）", identifier);
            return;
        }
        [self flySnapshot:snapshot
                 fromRect:startRect
                   toRect:targetRect
                 fromTilt:0.0
                fromScale:1.0
                   toTilt:(CGFloat)(-kPinnedTiltDegrees * M_PI / 180.0)
                  toScale:kPinnedCardScale
                 duration:0.62
               completion:^{
            NESHapticImpact(UIImpactFeedbackStyleMedium);
            [store setPinned:YES forIdentifier:identifier];
            [NESActionLog logAction:@"置顶" identifier:identifier title:title];
            [weakSelf applyPinnedOrderingToGames];
            [weakSelf refreshLibraryAfterMutation];
        }];
    } else {
        // 取消置顶：先重排算出原位，再从置顶位回正飞回去
        [store setPinned:NO forIdentifier:identifier];
        [NESActionLog logAction:@"取消置顶" identifier:identifier title:title];
        [self applyPinnedOrderingToGames];
        [self refreshLibraryAfterMutation];
        [_collectionView layoutIfNeeded];

        NSNumber *indexNum = _gameIndexById[identifier];
        CGRect targetRect = CGRectNull;
        if (indexNum) {
            targetRect = [self libraryCardRectForGameIndex:indexNum.unsignedIntegerValue inView:host];
        }
        if (CGRectIsNull(targetRect) || CGRectIsEmpty(targetRect)) {
            targetRect = startRect;
        }
        [self flySnapshot:snapshot
                 fromRect:startRect
                   toRect:targetRect
                 fromTilt:(CGFloat)(-kPinnedTiltDegrees * M_PI / 180.0)
                fromScale:kPinnedCardScale
                   toTilt:0.0
                  toScale:1.0
                 duration:0.55
               completion:^{
            NESHapticImpact(UIImpactFeedbackStyleMedium);
        }];
    }

    NSLog(@"[菜单] %@ %@", (wasPinned ? @"取消置顶" : @"置顶"), identifier);
}

/// 删除（逻辑移除）确认：沿用「清除经常访问」的玻璃确认框，下排多一行小字说明
- (void)presentDeleteConfirmForIdentifier:(NSString *)identifier title:(NSString *)title {
    if (identifier.length == 0) return;

    NSString *safeTitle = (title.length > 0 ? title : @"这款游戏");
    if (!NESConfirmationsEnabled()) {
        [self commitHideGameWithIdentifier:identifier title:safeTitle];
        return;
    }
    // 批次三十七：确认框只保留一句结论。此前 note 写「本机不可恢复」、hint 又写
    // 「ROM 仍保留在包体内」，两句自相矛盾；列表层的语义就是「删除后无法再打开」。
    NSString *note = @"（删除后无法再打开）";
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentInView:self.view
                                 title:@"是否确认删除"
                                  note:note
                                  hint:nil
                                 night:_themeNight
                          confirmTitle:@"删除"
                             onConfirm:^{
        [weakSelf commitHideGameWithIdentifier:identifier title:safeTitle];
    }];
}

#pragma mark - 批次三十六：导出日志

/// 设置页「导出日志」：先弹确认，确认后落一份 txt 到 Documents
- (void)presentExportLogConfirm {
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentInView:self.view
                                 title:@"是否导出日志？"
                                  note:@"将生成一份 txt 存到「文件」App ›「我的 iPhone」›「红白机合集」"
                                 night:(_themeIsNight ? 1.0 : 0.0)
                          confirmTitle:@"导出"
                             onConfirm:^{
        [weakSelf commitExportLogToDocuments];
    }];
}

- (void)commitExportLogToDocuments {
    // v1.6.9 导出日志添加手柄大小和位置定位:十字键/摇杆/各按键尺寸倍率与归一化坐标(当前用户设置值),
    // 后续版本默认按键位置和大小按此日志设置。导出前先记一条,保证导出文件包含。
    {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSDictionary *layout = [d dictionaryForKey:@"nespad.layout"];
        NSDictionary *sizes = [d dictionaryForKey:@"nespad.keysize"];
        NSArray<NSString *> *names = @[@"stick(摇杆)", @"a", @"b", @"aturbo(A+)", @"bturbo(B+)",
                                       @"start", @"select", @"ab", @"dpad(十字键整体中心)",
                                       @"dpad_up", @"dpad_down", @"dpad_left", @"dpad_right"];
        NSArray<NSString *> *keys = @[@"stick", @"a", @"b", @"aturbo", @"bturbo",
                                      @"start", @"select", @"ab", @"dpad",
                                      @"dpad_up", @"dpad_down", @"dpad_left", @"dpad_right"];
        NSMutableString *detail = [NSMutableString stringWithFormat:
            @"屏幕 %.0fx%.0fpt; 整体缩放 padscale=%.3f; 透明度=%.3f; 预设=%@; 十字键模式=%@\n",
            CGRectGetWidth(self.view.bounds), CGRectGetHeight(self.view.bounds),
            [d doubleForKey:@"nespad.padscale"],
            [d objectForKey:@"nespad.padopacity"] ? [d doubleForKey:@"nespad.padopacity"] : 1.0,
            [d stringForKey:@"nespad.preset"] ?: @"(默认)",
            [d boolForKey:@"nespad.dpadmode"] ? @"十字键" : @"摇杆"];
        for (NSUInteger i = 0; i < keys.count; i++) {
            NSString *k = keys[i];
            double scale = sizes[k] ? [sizes[k] doubleValue] : 1.0;
            NSString *pos = layout[k] ?: @"(默认位置)";
            [detail appendFormat:@"%@: 尺寸倍率=%.3f 位置(归一化x,y[,摇杆半径])=%@\n", names[i], scale, pos];
        }
        [NESActionLog logAction:@"手柄布局" identifier:nil title:@"手柄大小和位置定位" detail:detail];
    }
    NSString *path = [NESActionLog exportLogToDocuments];

    if (path.length == 0) {
        UIAlertController *fail =
            [UIAlertController alertControllerWithTitle:@"导出失败"
                                                message:@"请稍后重试；若仍失败，请确认「文件」App ›「我的 iPhone」›「红白机合集」可用"
                                 preferredStyle:UIAlertControllerStyleAlert];
        [fail addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:fail animated:YES completion:nil];
        NSLog(@"[日志] 导出失败");
        return;
    }

    NSString *fileName = path.lastPathComponent;
    UIAlertController *done =
        [UIAlertController alertControllerWithTitle:@"日志已导出"
                                            message:[NSString stringWithFormat:@"%@\n已保存到「文件」App ›「我的 iPhone」›「红白机合集」", fileName]
                             preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    // 批次三十七：补「打开文件位置」。此前只报一个文件名，用户不知道该去哪找。
    [done addAction:[UIAlertAction actionWithTitle:@"打开文件位置"
                                            style:UIAlertActionStyleDefault
                                          handler:^(UIAlertAction *action) {
        [weakSelf revealExportedLogAtPath:path];
    }]];
    [done addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:done animated:YES completion:nil];
    NSLog(@"[日志] 导出 %@", path);
}

#pragma mark - 批次三十八：日志位置

/// 设置页「日志位置」：弹框显示完整路径（不给跳转按钮，只报路径，避免用户被预览界面绕晕）
- (void)presentLogLocationAlert {
    NSString *dir = [NESActionLog logDirectoryPath];
    if (dir.length == 0) dir = [NESActionLog actionLogPath].stringByDeletingLastPathComponent;
    if (dir.length == 0) dir = @"（路径拿不到）";

    NSString *display = dir;
    NSString *home = NSHomeDirectory();
    if (home.length > 0 && [dir hasPrefix:home]) {
        display = [@"~" stringByAppendingString:[dir substringFromIndex:home.length]];
    }

    NSString *message = [NSString stringWithFormat:@"%@\n\n（~ 即 App 沙盒根目录，在「文件」App ›「我的 iPhone」›「红白机合集」里能看到）", display];

    // 批次四十：与「导出日志」统一成同一套磨砂玻璃面板，不再走系统 Alert
    [NESGlassConfirmView presentNoticeInView:self.view
                                       title:@"日志位置"
                                        note:message
                                       night:(_themeIsNight ? 1.0 : 0.0)
                                 buttonTitle:@"好"];

    NSLog(@"[日志] 位置 %@", dir);
}

/// 直接跳到刚导出的那份日志：优先用文档交互控制器（能预览、能「用其他应用打开」），
/// 不可用时退回文件 URL 直开，「文件」App 会定位到该文件所在目录。
- (void)revealExportedLogAtPath:(NSString *)path {
    if (path.length == 0) return;

    NSURL *url = [NSURL fileURLWithPath:path];
    UIDocumentInteractionController *doc =
        [UIDocumentInteractionController interactionControllerWithURL:url];
    if (doc) {
        // 必须持有到弹窗结束，否则菜单会闪一下
        self.logDocController = doc;
        UIView *host = self.view;
        if (host) {
            CGRect anchor = CGRectMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds), 1.0, 1.0);
            if ([doc presentOptionsMenuFromRect:anchor inView:host animated:YES]) return;
            if ([doc presentPreviewAnimated:YES]) return;
        }
    }

    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (!success) NSLog(@"[日志] 打开文件位置失败: %@", path);
    }];
}
/// v1.6.9 删除粉碎动效：卡带快照切成碎片飞散旋转淡出 + 碎裂音效
- (void)playShatterForIdentifier:(NSString *)identifier {
    if (!NESMenuSoundsEnabled()) return;
    NSString *path = [[NSBundle mainBundle] pathForResource:@"sfx_shatter" ofType:@"m4a"];
    if (!path) return;
    static AVAudioPlayer *player = nil;
    player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil];
    [player prepareToPlay];
    [player play];
    (void)identifier;
}
- (void)shatterCardForIdentifier:(NSString *)identifier {
    NSNumber *idx = _gameIndexById[identifier];
    UIView *host = self.view;
    if (!idx || !host || !_collectionView) return;
    NSUInteger pinned = [self pinnedDisplayCount];
    NSInteger section = (pinned > 0) ? 1 : 0;
    NSUInteger item = (pinned > 0 && idx.unsignedIntegerValue >= pinned)
        ? idx.unsignedIntegerValue - pinned : idx.unsignedIntegerValue;
    NSIndexPath *ip = [NSIndexPath indexPathForItem:(NSInteger)item inSection:section];
    UICollectionViewCell *cell = [_collectionView cellForItemAtIndexPath:ip];
    if (!cell) return;
    UIView *snap = [cell snapshotViewAfterScreenUpdates:NO];
    if (!snap) return;
    CGRect rect = [cell convertRect:cell.bounds toView:host];
    snap.frame = rect;
    [host addSubview:snap];
    [self playShatterForIdentifier:identifier];
    NESHapticImpact(UIImpactFeedbackStyleHeavy);
    // 切 6x4 碎片
    NSInteger cols = 6, rows = 4;
    CGFloat tw = rect.size.width / cols, th = rect.size.height / rows;
    NSMutableArray<UIView *> *shards = [NSMutableArray array];
    for (NSInteger r = 0; r < rows; r++) {
        for (NSInteger c = 0; c < cols; c++) {
            UIView *shard = [[UIView alloc] initWithFrame:CGRectMake(rect.origin.x + c * tw, rect.origin.y + r * th, tw, th)];
            shard.backgroundColor = [UIColor colorWithRed:0.95 green:0.72 blue:0.18 alpha:0.95];
            shard.layer.cornerRadius = 2.0;
            [host addSubview:shard];
            [shards addObject:shard];
        }
    }
    [snap removeFromSuperview];
    for (UIView *shard in shards) {
        CGFloat dx = (CGFloat)(arc4random_uniform(161) - 80);
        CGFloat dy = (CGFloat)(arc4random_uniform(121) - 90);
        CGFloat rot = (CGFloat)(arc4random_uniform(240) - 120) * (CGFloat)M_PI / 180.0;
        [UIView animateWithDuration:0.65 delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            shard.center = CGPointMake(shard.center.x + dx, shard.center.y + dy + 70.0);
            shard.transform = CGAffineTransformConcat(CGAffineTransformMakeRotation(rot),
                                                      CGAffineTransformMakeScale(0.35, 0.35));
            shard.alpha = 0.0;
        } completion:^(BOOL finished) { [shard removeFromSuperview]; }];
    }
}
/// 删除落库：写隐藏集合，并级联清掉收藏标记、访问记录与六个存档槽位
- (void)commitHideGameWithIdentifier:(NSString *)identifier title:(NSString *)title {
    if (identifier.length == 0) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    if ([store isHidden:identifier]) return;

    // 批次三十七：顺序改为「先清附属数据、再落隐藏标记、最后重建索引」。
    // ① 补 setPinned:NO——此前删掉一条置顶项后置顶集合仍留着它，下次重排会把它顶回最前；
    // ② 清存档份数并入同一行流水，删除动作在导出的日志里可核对到底清了几个槽位。
    [store setFavorite:NO forIdentifier:identifier];
    [store setPinned:NO forIdentifier:identifier];
    [store removeVisitRecordsForIdentifiers:@[identifier]];
    NSUInteger removedStates = [self removeStateFilesForIdentifier:identifier];
    [store setHidden:YES forIdentifier:identifier];

    NSString *detail = [NSString stringWithFormat:@"清存档 %lu 份", (unsigned long)removedStates];
    [NESActionLog logAction:@"删除" identifier:identifier title:title detail:detail];
    [NESActionLog logDeletedGameWithIdentifier:identifier title:title detail:detail];

    [self shatterCardForIdentifier:identifier];
    [self refreshLibraryAfterMutation];

    NSLog(@"[菜单] 删除 %@（已清存档 %lu 份）", identifier, (unsigned long)removedStates);
}
/// 摘掉某个 id 的全部存档文件（Documents 下 `<id>.auto.sta` / `<id>.slotN.sta` / `<id>.quick.sta`）
- (NSUInteger)removeStateFilesForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return 0;

    NSString *docs = DocsDirectory();
    if (docs.length == 0) return 0;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:docs error:NULL];
    if (names.count == 0) return 0;

    NSString *prefix = [identifier stringByAppendingString:@"."];
    NSUInteger removed = 0;
    for (NSString *name in names) {
        if (![name hasPrefix:prefix]) continue;
        if (![name.lowercaseString hasSuffix:@".sta"]) continue;
        NSString *full = [docs stringByAppendingPathComponent:name];
        if ([fm removeItemAtPath:full error:NULL]) removed++;
    }
    return removed;
}

/// 按 nesmenu.pinned.v1 重排 _games：置顶按置顶时间倒序排最前，其余保持包体原序
- (void)applyPinnedOrderingToGames {
    if (_games.count == 0) return;

    NSArray<NSString *> *pinnedOrder = [[NESGameArchiveStore sharedStore] pinnedIdentifiersByLatest];
    NSSet<NSString *> *pinnedSet = (pinnedOrder.count > 0 ? [NSSet setWithArray:pinnedOrder] : [NSSet set]);

    NSMutableDictionary<NSString *, NSDictionary *> *pinnedEntries = [NSMutableDictionary dictionary];
    NSMutableArray<NSDictionary *> *rest = [NSMutableArray arrayWithCapacity:_games.count];
    for (NSDictionary *game in _games) {
        if (![game isKindOfClass:[NSDictionary class]]) continue;
        id rawIdent = game[@"id"];
        NSString *ident = [rawIdent isKindOfClass:[NSString class]] ? (NSString *)rawIdent : nil;
        if (ident.length > 0 && [pinnedSet containsObject:ident]) {
            pinnedEntries[ident] = game;
        } else {
            [rest addObject:game];
        }
    }

    NSMutableArray<NSDictionary *> *ordered = [NSMutableArray arrayWithCapacity:_games.count];
    for (NSString *ident in pinnedOrder) {
        NSDictionary *game = pinnedEntries[ident];
        if (game) [ordered addObject:game];
    }
    [ordered addObjectsFromArray:rest];

    _games = ordered;

    // 下标全变了：搜索索引与 id → 下标映射必须同步重建，
    // 否则快速读档与收藏页反查会指向别的游戏
    _searchIndex = [[NESSearchIndex alloc] initWithGames:_games];

    NSMutableDictionary<NSString *, NSNumber *> *map = [NSMutableDictionary dictionaryWithCapacity:_games.count];
    for (NSUInteger i = 0; i < _games.count; i++) {
        NSDictionary *game = _games[i];
        if (![game isKindOfClass:[NSDictionary class]]) continue;
        id rawIdent = game[@"id"];
        if (![rawIdent isKindOfClass:[NSString class]]) continue;
        NSString *ident = (NSString *)rawIdent;
        if (ident.length == 0 || map[ident]) continue;
        map[ident] = @(i);
    }
    _gameIndexById = map;
}

/// 库结构变化（置顶 / 删除）后统一刷新：主页、分类页、收藏页与搜索态
- (void)refreshLibraryAfterMutation {
    // 批次三十七：先重建索引，再刷 UI。
    // 隐藏 / 收藏 / 置顶都只落在持久层，_games、_searchIndex、_gameIndexById 必须由
    // loadGameIndex 重新算一遍；此前这里只 reloadData，删除后的条目仍留在内存快照里，
    // 所以列表不消失、还能点开。
    CGPoint previousOffset = _collectionView.contentOffset;
    [self loadGameIndex];

    if (_searching) {
        [self performSearchWithKeyword:_searchField.text];
    } else {
        _displayGames = nil;
        [_collectionView reloadData];
    }
    [_collectionView layoutIfNeeded];
    CGFloat minY = -_collectionView.adjustedContentInset.top;
    CGFloat maxY = MAX(minY,
                       _collectionView.contentSize.height
                       - _collectionView.bounds.size.height
                       + _collectionView.adjustedContentInset.bottom);
    previousOffset.y = MIN(MAX(previousOffset.y, minY), maxY);
    [_collectionView setContentOffset:previousOffset animated:NO];
    [self refreshCategoryPage];
    [self refreshFavoritesPageAnimated:YES];
    [self refreshFavoriteMarks];
    [self refreshSubtitleText];
}
/// 快速读档：取六个槽位里最新的那份存档，直接带着它进游戏
- (void)quickLoadStateForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return;

    NSString *statePath = [[NESGameArchiveStore sharedStore] latestSavePathForIdentifier:identifier];
    if (statePath.length == 0) {
        NSLog(@"[收藏] 快速读档放弃：没有找到即时存档 %@", identifier);
        return;
    }

    NSNumber *index = _gameIndexById[identifier];
    if (!index) return;

    NSLog(@"[收藏] 快速读档 %@ -> %@", identifier, statePath);
    [self launchGameAtIndex:index.unsignedIntegerValue pendingStatePath:statePath];
}

/// 收藏类动作统一记一条流水（游戏名走 _gameIndexById 反查，取不到就记 -）
- (void)logFavoriteActionWithIdentifier:(NSString *)identifier favorited:(BOOL)favorited {
    if (identifier.length == 0) return;
    NSDictionary *item = [self favoriteItemForIdentifier:identifier];
    NSString *title = [item[@"title"] isKindOfClass:[NSString class]] ? item[@"title"] : nil;
    [NESActionLog logAction:(favorited ? @"收藏" : @"取消收藏") identifier:identifier title:title];
}

/// 收藏 / 取消收藏：刷新星标，收藏时让卡带飞进底部标签，1 秒内震三下
- (void)toggleFavoriteForIdentifier:(NSString *)identifier sourceCell:(GameCell *)cell {
    if (identifier.length == 0) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    BOOL nowFavorite = [store toggleFavorite:identifier];
    NSLog(@"[收藏] %@ %@", identifier, nowFavorite ? @"已收藏" : @"已取消收藏");
    // 批次三十六：收藏 / 取消收藏都进操作流水
    [self logFavoriteActionWithIdentifier:identifier favorited:nowFavorite];

    [self refreshFavoriteMarks];

    if (nowFavorite) {
        // 收藏成功音效：落在「已收藏」分支，主页与分类页共用本函数，两处入口都覆盖
        [MenuSoundPlayer playFavorite];
        [self flyCardToFavoritesTabFromCell:cell];
    } else {
        [MenuSoundPlayer playUnfavorite];
    }

    if (_selectedTab == MenuTabIndexFavorites) {
        [self refreshFavoritesPageAnimated:YES];
    }
}

/// 只对可见卡片刷新星标，屏幕外的交给 cellForItem 自己补
- (void)refreshFavoriteMarks {
    // 分类页是独立网格，库页这套遍历碰不到它；先把它那一片星标同步掉，
    // 否则在分类页里长按收藏，卡片上的星会等到下次切页才亮
    id categoryPage = _pageViews[(NSUInteger)MenuTabIndexSaves];
    if ([categoryPage isKindOfClass:[NESCategoryPageView class]]) {
        [(NESCategoryPageView *)categoryPage refreshFavoriteMarksWithFavorites:[self favoriteIdentifierSet]];
    }

    if (!_collectionView) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    for (UICollectionViewCell *cell in _collectionView.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;

        NSIndexPath *indexPath = [_collectionView indexPathForCell:cell];
        if (!indexPath) continue;

        NSUInteger gameIndex = 0;
        if (![self resolveLibraryGameIndex:&gameIndex forIndexPath:indexPath]) continue;

        NSDictionary *g = _games[gameIndex];
        if (![g isKindOfClass:[NSDictionary class]]) continue;
        id rawId = g[@"id"];
        NSString *ident = [rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : nil;

        [(GameCell *)cell setFavoriteMarked:[store isFavorite:ident]];
    }
}

/// 收藏动效起飞点：先在分类页网格找，再回库页找，都没有才返回 nil（退化为占位块）
- (GameCell *)visibleGameCellForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return nil;

    id categoryPage = _pageViews[(NSUInteger)MenuTabIndexSaves];
    if ([categoryPage isKindOfClass:[NESCategoryPageView class]]) {
        GameCell *hit = [(NESCategoryPageView *)categoryPage visibleCellForIdentifier:identifier];
        if (hit) return hit;
    }

    if (!_collectionView) return nil;
    for (UICollectionViewCell *cell in _collectionView.visibleCells) {
        if (![cell isKindOfClass:[GameCell class]]) continue;

        NSIndexPath *indexPath = [_collectionView indexPathForCell:cell];
        if (!indexPath) continue;

        NSUInteger gameIndex = 0;
        if (![self resolveLibraryGameIndex:&gameIndex forIndexPath:indexPath]) continue;

        NSDictionary *g = _games[gameIndex];
        if (![g isKindOfClass:[NSDictionary class]]) continue;

        id rawId = g[@"id"];
        NSString *ident = [rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : nil;
        if (ident.length == 0) continue;
        if ([ident isEqualToString:identifier]) return (GameCell *)cell;
    }
    return nil;
}

/// 收藏动效：卡带副本整体旋转、慢慢缩小，最终飞进底部「收藏」页签（全程 1.788s，期间可继续操作）
/// 批次二十九：时长按 v4 规格由 1.15s 延长到 1.788s，角速度保持不变（角度按 1.788/1.15 等比放大）；
/// 另加叠飞守卫，连点多款时后一张直接跳过，不会两枚卡带叠成一团。
- (void)flyCardToFavoritesTabFromCell:(GameCell *)cell {
    UIView *host = self.view;
    if (!host) return;
    if (gFlyCardInFlight) return;
    gFlyCardInFlight = YES;

    CGRect startRect = CGRectMake(CGRectGetMidX(host.bounds) - 30.0,
                                  CGRectGetMidY(host.bounds) - 27.0, 60.0, 54.0);
    UIView *flying = nil;

    if (cell && cell.cardView && cell.cardView.window == host.window) {
        // 批次二十九：改 YES 强制先渲染再快照 —— 分类页刚 reload 完取 NO 会拿到空快照，
        // 飞到一半只剩底色方块，正是"红方块旋转"的来源
        flying = [cell.cardView snapshotViewAfterScreenUpdates:YES];
        startRect = [cell.cardView convertRect:cell.cardView.bounds toView:host];
    }
    if (!flying) {
        flying = [[UIView alloc] initWithFrame:startRect];
        flying.backgroundColor = MenuCoverColor(0);
    }

    flying.frame = startRect;
    flying.transform = CGAffineTransformIdentity;
    flying.userInteractionEnabled = NO;
    flying.alpha = 1.0;
    flying.layer.shadowColor = [UIColor blackColor].CGColor;
    flying.layer.shadowOpacity = 0.26;
    flying.layer.shadowRadius = 10.0;
    flying.layer.shadowOffset = CGSizeMake(0.0, 6.0);
    [host addSubview:flying];

    // 终点：底部「收藏」页签中心
    MenuTabItem *favItem = nil;
    for (MenuTabItem *item in _tabItems) {
        if (item.tabIndex == MenuTabIndexFavorites) { favItem = item; break; }
    }
    CGPoint target = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMaxY(host.bounds) - 40.0);
    if (favItem && favItem.superview) {
        target = [favItem.superview convertPoint:favItem.center toView:host];
    }

    CGPoint start = flying.center;
    const CFTimeInterval duration = 1.788;   // v4 规格：1.15s → 1.788s（动效至少一秒）

    // 位移：先轻轻抛起，再沿弧线俯冲进收藏页签
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, start.x, start.y);
    CGPoint lift = CGPointMake(start.x + (target.x - start.x) * 0.10, start.y - 86.0);
    CGPoint drift = CGPointMake(start.x + (target.x - start.x) * 0.52, start.y - 58.0);
    CGPathAddQuadCurveToPoint(path, NULL, lift.x, lift.y, drift.x, drift.y);
    CGPathAddQuadCurveToPoint(path, NULL, target.x, drift.y + 30.0, target.x, target.y);

    CAKeyframeAnimation *move = [CAKeyframeAnimation animationWithKeyPath:@"position"];
    move.path = path;
    move.duration = duration;
    move.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
    move.fillMode = kCAFillModeForwards;
    move.removedOnCompletion = NO;

    // 整体旋转 + 慢慢缩小：起飞就疯狂自转，整整 6 圈（约 5.2 圈/秒）同时把卡带收到页签那么大
    // 角速度与 1.15s 版保持一致：角度 = 原角度 × (1.788 / 1.15)，加长时长不减速
    const double spinScale = 1.788 / 1.15;
    NSArray *angles = @[@0.0,
                        @(5.00 * spinScale), @(10.60 * spinScale), @(16.20 * spinScale),
                        @(21.80 * spinScale), @(27.20 * spinScale), @(32.00 * spinScale),
                        @(35.40 * spinScale), @(M_PI * 12.0 * spinScale)];
    NSArray *scales = @[@1.0, @0.98, @0.92, @0.84, @0.74, @0.62, @0.48, @0.32, @0.14];
    NSMutableArray *transforms = [NSMutableArray arrayWithCapacity:angles.count];
    for (NSUInteger i = 0; i < angles.count; i++) {
        CATransform3D t = CATransform3DMakeRotation([angles[i] doubleValue], 0.0, 0.0, 1.0);
        CGFloat sc = [scales[i] doubleValue];
        t = CATransform3DScale(t, sc, sc, 1.0);
        [transforms addObject:[NSValue valueWithCATransform3D:t]];
    }
    CAKeyframeAnimation *spin = [CAKeyframeAnimation animationWithKeyPath:@"transform"];
    spin.values = transforms;
    spin.keyTimes = @[@0.0, @0.12, @0.24, @0.36, @0.48, @0.60, @0.72, @0.84, @1.0];
    spin.duration = duration;
    NSMutableArray *spinTimings = [NSMutableArray array];
    for (NSUInteger i = 0; i < 8; i++) {
        // 匀速线性：全程恒速狂转，不做缓入缓出，才够快够夸张
        [spinTimings addObject:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear]];
    }
    spin.timingFunctions = spinTimings;
    spin.fillMode = kCAFillModeForwards;
    spin.removedOnCompletion = NO;

    // 淡出：最后三成才化进页签，保证飞行过程看得清
    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    fade.values = @[@1.0, @1.0, @0.88, @0.38, @0.0];
    fade.keyTimes = @[@0.0, @0.64, @0.80, @0.93, @1.0];
    fade.duration = duration;
    fade.fillMode = kCAFillModeForwards;
    fade.removedOnCompletion = NO;

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        gFlyCardInFlight = NO;
        [flying removeFromSuperview];
        // 落袋后收藏页签轻轻一跳
        if (favItem) {
            [UIView animateWithDuration:0.10 animations:^{
                favItem.transform = CGAffineTransformMakeScale(1.08, 1.08);
            } completion:^(BOOL finished) {
                [UIView animateWithDuration:0.18 animations:^{
                    favItem.transform = CGAffineTransformIdentity;
                }];
            }];
        }
    }];
    [flying.layer addAnimation:move forKey:@"nesFlyPosition"];
    [flying.layer addAnimation:spin forKey:@"nesFlySpin"];
    [flying.layer addAnimation:fade forKey:@"nesFlyFade"];
    flying.layer.position = target;
    [CATransaction commit];
    CGPathRelease(path);

    // 一秒内三次轻震：起飞、途中、落袋
    NESHapticImpact(UIImpactFeedbackStyleMedium);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.42 * (double)NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NESHapticImpact(UIImpactFeedbackStyleLight);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * (double)NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NESHapticImpact(UIImpactFeedbackStyleLight);
    });
}

#pragma mark - 收藏页数据

/// 收藏页重建：上区收藏、下区经常访问（打开 ≥2 次，收藏过的游戏也照样出现在经常访问里）
- (void)refreshFavoritesPageAnimated:(BOOL)animated {
    id page = _pageViews[(NSUInteger)MenuTabIndexFavorites];
    if (![page isKindOfClass:[NESFavoritesPageView class]]) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];

    NSMutableArray<NSString *> *favIdents = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *favItems = [NSMutableArray array];
    for (NSString *ident in [store favoriteIdentifiers]) {
        NSDictionary *item = [self favoriteItemForIdentifier:ident];
        if (!item) continue;                 // 脏 id：静默忽略
        [favItems addObject:item];
        [favIdents addObject:ident];
    }

    // 经常访问独立统计：收藏过的游戏照样要出现，否则「玩两次」永远看不到它
    NSMutableArray<NSDictionary *> *visitItems = [NSMutableArray array];
    for (NSString *ident in [store frequentIdentifiersLimitedTo:40]) {
        NSDictionary *item = [self favoriteItemForIdentifier:ident];
        if (!item) continue;
        [visitItems addObject:item];
    }

    [(NESFavoritesPageView *)page reloadWithFavorites:favItems visits:visitItems night:_themeNight animated:animated];
}

/// 收藏 id 集合：分类页每张卡都要问一次「是否已收藏」，
/// 先拍成 set 一次性传下去，避免 cellForItem 里逐卡去敲 archive store
- (NSSet<NSString *> *)favoriteIdentifierSet {
    NSArray<NSString *> *idents = [[NESGameArchiveStore sharedStore] favoriteIdentifiers];
    if (idents.count == 0) return [NSSet set];
    return [NSSet setWithArray:idents];
}

/// 分类页重建：切进「分类」标签、收藏变更、主题切换后都走这里。
/// 只喂数据不重建胶囊——页面自己判断品类名单变没变，没变就只刷样式，
/// 选中品类与该品类下的滚动位置都不会丢
- (void)refreshCategoryPage {
    id page = _pageViews[(NSUInteger)MenuTabIndexSaves];
    if (![page isKindOfClass:[NESCategoryPageView class]]) return;

    [(NESCategoryPageView *)page reloadWithGames:_games
                                       favorites:[self favoriteIdentifierSet]
                                           night:_themeNight];
}

/// id 换成收藏页要的展示数据；库里查不到直接返回 nil，不造幽灵条目
- (NSDictionary *)favoriteItemForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return nil;

    NSNumber *index = _gameIndexById[identifier];
    if (!index) return nil;

    NSUInteger i = index.unsignedIntegerValue;
    if (i >= _games.count) return nil;

    NSDictionary *g = _games[i];
    if (![g isKindOfClass:[NSDictionary class]]) return nil;

    id rawTitle = g[@"title"];
    NSString *title = [rawTitle isKindOfClass:[NSString class]] ? (NSString *)rawTitle : @"未命名";
    return @{ @"id": identifier, @"title": title, @"cover": @(i) };
}

- (void)openGameWithIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return;
    NSNumber *index = _gameIndexById[identifier];
    if (!index) return;
    [self launchGameAtIndex:index.unsignedIntegerValue pendingStatePath:nil];
}

/// 收藏页长按取消收藏：先播「跳起后慢慢消失」动效，动效结束再刷新列表
- (void)handleUnfavoriteRequest:(NSString *)identifier {
    if (identifier.length == 0) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    if (![store isFavorite:identifier]) return;

    [store setFavorite:NO forIdentifier:identifier];
    NSLog(@"[收藏] %@ 已取消收藏（收藏页长按）", identifier);
    // 批次三十六：收藏页长按取消收藏同样进流水
    [self logFavoriteActionWithIdentifier:identifier favorited:NO];

    // 取消收藏音效：三处取消都发声，这是收藏页长按那一处
    [MenuSoundPlayer playUnfavorite];

    [self refreshFavoriteMarks];

    NESFavoritesPageView *favPage = nil;
    id favPageObj = _pageViews[(NSUInteger)MenuTabIndexFavorites];
    if ([favPageObj isKindOfClass:[NESFavoritesPageView class]]) {
        favPage = (NESFavoritesPageView *)favPageObj;
    }
    if (!favPage) {
        for (UIView *sub in self.view.subviews) {
            if ([sub isKindOfClass:[NESFavoritesPageView class]]) {
                favPage = (NESFavoritesPageView *)sub;
                break;
            }
        }
    }
    if (!favPage) {
        [self refreshFavoritesPageAnimated:YES];
        return;
    }

    __weak typeof(self) weakSelf = self;
    __block BOOL refreshed = NO;
    void (^refreshOnce)(void) = ^{
        if (refreshed) return;
        refreshed = YES;
        [weakSelf refreshFavoritesPageAnimated:NO];
    };
    [favPage playUnfavoriteAnimationForIdentifier:identifier completion:^{
        refreshOnce();
    }];
    // 兜底：动效若被打断，也要把列表刷掉
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.20 * (double)NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        refreshOnce();
    });
}

/// 批量取消收藏：勾选确认后统一落库，只刷一次页面（不逐款播跳跳动效）
- (void)handleBulkUnfavoriteWithIdentifiers:(NSArray<NSString *> *)idents {
    if (![idents isKindOfClass:[NSArray class]] || idents.count == 0) return;

    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    NSUInteger removed = 0;
    for (id ident in idents) {
        if (![ident isKindOfClass:[NSString class]] || ((NSString *)ident).length == 0) continue;
        if (![store isFavorite:(NSString *)ident]) continue;
        [store setFavorite:NO forIdentifier:(NSString *)ident];
        // 批次三十六：批量取消也逐款进流水
        [self logFavoriteActionWithIdentifier:(NSString *)ident favorited:NO];
        removed++;
    }
    if (removed == 0) return;

    NSLog(@"[收藏] 批量取消 %lu 款收藏", (unsigned long)removed);

    // 取消收藏音效：批量取消也响一次（只响一次，不逐款连响）
    [MenuSoundPlayer playUnfavorite];

    NESHapticNotification(UINotificationFeedbackTypeSuccess);

    [self refreshFavoriteMarks];
    [self refreshFavoritesPageAnimated:YES];
}

/// 批量清除经常访问记录：确认弹窗按勾选条数写清范围，并重申「不会删除游戏」
- (void)presentClearVisitsConfirmForIdentifiers:(NSArray<NSString *> *)identifiers totalCount:(NSInteger)totalCount {
    NSMutableArray<NSString *> *snapshot = [NSMutableArray array];
    for (id ident in identifiers) {
        if (![ident isKindOfClass:[NSString class]]) continue;
        if (((NSString *)ident).length == 0) continue;
        if ([snapshot containsObject:(NSString *)ident]) continue;
        [snapshot addObject:(NSString *)ident];
    }
    NSInteger selectedCount = (NSInteger)snapshot.count;
    if (selectedCount == 0) return;

    // 勾满当前全部访问卡（含「全选」）：走全清路径，文案也按「全部」写
    BOOL clearAll = (totalCount > 0 && selectedCount >= totalCount);
    NSString *note = clearAll
        ? [NSString stringWithFormat:@"将清除全部 %ld 条访问记录，不会删除游戏", (long)totalCount]
        : [NSString stringWithFormat:@"将清除选中的 %ld 条访问记录，不会删除游戏", (long)selectedCount];

    // 弹窗回调读的是这份冻结快照，异步期间页面再怎么刷也不会改到删除范围
    NSArray<NSString *> *frozen = [snapshot copy];
    if (!NESConfirmationsEnabled()) {
        [self commitClearVisitRecords:frozen clearAll:clearAll];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [NESGlassConfirmView presentInView:self.view
                                 title:@"清除经常访问记录？"
                                  note:note
                                 night:_themeNight
                          confirmTitle:(clearAll ? @"清除全部" : @"清除选中")
                             onConfirm:^{
        [weakSelf commitClearVisitRecords:frozen clearAll:clearAll];
    }];
}

/// 落地清除：全选走整表清空，否则只摘勾选的那几条，其余次数与打开时间原样保留
- (void)commitClearVisitRecords:(NSArray<NSString *> *)identifiers clearAll:(BOOL)clearAll {
    NESGameArchiveStore *store = [NESGameArchiveStore sharedStore];
    if (clearAll) {
        [store clearVisitRecords];
        [NESActionLog logAction:@"清除访问记录" identifier:nil title:nil detail:[NSString stringWithFormat:@"全部 %lu 条", (unsigned long)identifiers.count]];
        NSLog(@"[收藏] 已清空经常访问记录（全选清除 %lu 条）", (unsigned long)identifiers.count);
    } else {
        NSUInteger removed = [store removeVisitRecordsForIdentifiers:identifiers];
        if (removed == 0) return;
        [NESActionLog logAction:@"清除访问记录" identifier:nil title:nil detail:[NSString stringWithFormat:@"%lu 条", (unsigned long)removed]];
        NSLog(@"[收藏] 已清除 %lu 条经常访问记录", (unsigned long)removed);
    }

    [self refreshFavoritesPageAnimated:YES];
}

/// 四页统一：存档 / 收藏 / 设置的空态卡与搜索无结果卡都跟同一套日夜走
- (void)applyThemeToAllPageViews {
    for (id page in _pageViews) {
        if ([page isKindOfClass:[NESFavoritesPageView class]]) {
            [(NESFavoritesPageView *)page applyThemeNight:_themeNight];
            continue;
        }
        if ([page isKindOfClass:[NESCategoryPageView class]]) {
            [(NESCategoryPageView *)page applyThemeNight:_themeNight];
            continue;
        }
        if ([page isKindOfClass:[NESSettingsPageView class]]) {
            [(NESSettingsPageView *)page applyThemeNight:_themeNight];
            continue;
        }
        if (![page isKindOfClass:[MenuEmptyStateView class]]) continue;
        [(MenuEmptyStateView *)page applyThemeNight:_themeNight];
    }
    if (_searchEmptyView) {
        [_searchEmptyView applyThemeNight:_themeNight];
    }
}

@end
