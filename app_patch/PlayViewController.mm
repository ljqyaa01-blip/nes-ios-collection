//
//  PlayViewController.mm
//  红白机合集 - 主界面（横屏 + 360°摇杆 + A/B 连发 + 双通道冗余输入 + 自定义布局 + 即时存档）
//

#import "PlayViewController.h"

#import "NESCore.h"
#import "GameScreenView.h"
#import "PadButton.h"
#import "PadSkin.h"
#import "NESSettings.h"
#import "NESLANSession.h"

#import <math.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h> // v1.7.2 无声排查
// 批次五十六：存档快照哈希校验（SHA256）
#import <CommonCrypto/CommonDigest.h>

static NSString *const kROMFileName = @"game.nes";
static NSString *const kSaveFileName = @"tunshi2.sav";

/// 手柄缩放档位持久化键
static NSString *const kPrefPadScale = @"nespad.padscale";
/// 自动存档开关持久化键
static NSString *const kPrefAutoSave = @"nespad.autosave";
/// 批次四十三：方向输入方式持久化键（NO = 摇杆，缺省；YES = 十字方向键）
static NSString *const kPrefDpadMode = @"nespad.dpadmode";
/// 自定义布局（归一化中心点 "x,y"，摇杆为 "x,y,r"）持久化键
static NSString *const kPrefPadLayout = @"nespad.layout";

#pragma mark - NESDpadCrossView（批次54：连体十字键底板）

/// 批次54：四向键退成纯命中块之后，可见外形由这片连体十字统一承担，
/// 视觉上是一个整体方向键，而不是四个各自成块的方键。
static NSString *const kPadDpadCenterKey = @"dpad";   // 十字整体中心在布局偏好里的键名

/// 折线顶点按 d 收圆：凹凸角通吃，十字内外角一并圆化后整块才像一颗键
static void NESAddFilletedPolygon(CGMutablePathRef path, const CGPoint *pts, NSInteger count, CGFloat d) {
    if (count < 3) return;
    for (NSInteger i = 0; i < count; i++) {
        CGPoint prev = pts[(i + count - 1) % count];
        CGPoint cur = pts[i];
        CGPoint next = pts[(i + 1) % count];
        CGFloat l1 = hypot(cur.x - prev.x, cur.y - prev.y);
        CGFloat l2 = hypot(next.x - cur.x, next.y - cur.y);
        if (l1 < 0.01 || l2 < 0.01) continue;
        CGFloat d1 = MIN(d, l1 * 0.5);
        CGFloat d2 = MIN(d, l2 * 0.5);
        CGPoint p1 = CGPointMake(cur.x + (prev.x - cur.x) / l1 * d1, cur.y + (prev.y - cur.y) / l1 * d1);
        CGPoint p2 = CGPointMake(cur.x + (next.x - cur.x) / l2 * d2, cur.y + (next.y - cur.y) / l2 * d2);
        if (i == 0) CGPathMoveToPoint(path, NULL, p1.x, p1.y);
        else CGPathAddLineToPoint(path, NULL, p1.x, p1.y);
        CGPathAddQuadCurveToPoint(path, NULL, cur.x, cur.y, p2.x, p2.y);
    }
    CGPathCloseSubpath(path);
}

@interface NESDpadCrossView : UIView
@property (nonatomic, assign) NSInteger directionMask;   // 已按住的方向位（与摇杆掩码同构）
@property (nonatomic, assign) BOOL editingLayout;        // 批次55：编辑布局态由底板统一画虚线框
@property (nonatomic, assign) BOOL selectedInEditing;    // 批次55：选中时整块外框高亮
@end

@implementation NESDpadCrossView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    self.clearsContextBeforeDrawing = YES;
    self.layer.backgroundColor = [UIColor clearColor].CGColor;
    self.layer.opaque = NO;
    self.layer.shadowOpacity = 0.0;
    self.userInteractionEnabled = NO;   // 只负责画，触摸仍交给四向命中块
    return self;
}

- (void)setDirectionMask:(NSInteger)directionMask {
    if (_directionMask == directionMask) return;
    _directionMask = directionMask;
    // v1.6.9 十字键黑幕修复:彻底不用 layer 3D transform(旧版透视变换下 backing store
    // 在手指处露出旋转的黑块)。倾斜改在 drawRect 里用仿射压扁+偏移实现,无黑罩无阴影。
    self.layer.transform = CATransform3DIdentity;
    [self.layer removeAnimationForKey:@"dpadTilt"];
    self.layer.shadowOpacity = 0.0;
    self.layer.shadowColor = [UIColor clearColor].CGColor;
    self.layer.backgroundColor = [UIColor clearColor].CGColor;
    [self setNeedsDisplay];
}

- (void)setEditingLayout:(BOOL)editingLayout {
    if (_editingLayout == editingLayout) return;
    _editingLayout = editingLayout;
    [self setNeedsDisplay];
}

- (void)setSelectedInEditing:(BOOL)selectedInEditing {
    if (_selectedInEditing == selectedInEditing) return;
    _selectedInEditing = selectedInEditing;
    [self setNeedsDisplay];
}

/// 批次57：皮肤态十字键。素材画布 768、主体 602，五张图共用一个映射，
/// 臂区画布坐标（279,83 / 279,490 / 83,279 / 490,279 / 279,279）按 S/602 缩放后落位，
/// 完整保留素材真实比例，不再用矢量臂宽推算。
- (void)drawSkinCrossInBounds:(CGRect)bounds side:(CGFloat)S {
    CGFloat ox = (CGRectGetWidth(bounds) - S) * 0.5;
    CGFloat oy = (CGRectGetHeight(bounds) - S) * 0.5;
    CGFloat side = S * [PadSkin dpadImageRatio];       // 整幅图边长（主体 = S）
    CGFloat imgX = ox + (S - side) * 0.5;
    CGFloat imgY = oy + (S - side) * 0.5;
    CGFloat k = S / 602.0;                             // 素材 1px ↔ 视图尺寸

    // v1.6.10 暖金投影光晕：偏移到按下方向的反侧（相对臂抬起侧漏光），无黑色阴影/遮罩
    if (_directionMask != 0) {
        CGFloat gx = 0, gy = 0;
        if (_directionMask & 1) gy += 1;
        if (_directionMask & 2) gy -= 1;
        if (_directionMask & 4) gx += 1;
        if (_directionMask & 8) gx -= 1;
        CGContextRef gctx = UIGraphicsGetCurrentContext();
        if (gctx) {
            CGPoint gc = CGPointMake(CGRectGetMidX(bounds) + gx * S * 0.08,
                                     CGRectGetMidY(bounds) + gy * S * 0.08 + S * 0.04);
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGFloat comps[8] = {1.0f, 0.78f, 0.42f, 0.26f, 1.0f, 0.72f, 0.36f, 0.0f}; // Build98 柔化
            CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, NULL, 2);
            CGContextDrawRadialGradient(gctx, grad, gc, 0.0, gc, S * 0.55,
                                        kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(grad);
            CGColorSpaceRelease(cs);
        }
    }

    // v1.6.9 绘制期倾斜:沿按下方向压扁(按下侧压下)+整体微移,相对侧抬起感靠暖光;
    // 纯仿射无 layer 变换,不会露黑块
    CGContextRef tctx = UIGraphicsGetCurrentContext();
    BOOL tilted = (tctx && _directionMask != 0);
    CGFloat tx = 0, ty = 0;
    if (tilted) {
        if (_directionMask & 1) ty -= 1;
        if (_directionMask & 2) ty += 1;
        if (_directionMask & 4) tx -= 1;
        if (_directionMask & 8) tx += 1;
        CGFloat tl = MAX(1.0, hypot(tx, ty)); tx /= tl; ty /= tl;
        CGContextSaveGState(tctx);
        CGPoint cc = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
        // v1.7.1 刚体倾斜:原大小不变不拉伸,只向按下方向微移+极小转角,四方向一致
        CGContextTranslateCTM(tctx, tx * S * 0.030, ty * S * 0.030);
        CGContextTranslateCTM(tctx, cc.x, cc.y);
        CGContextRotateCTM(tctx, (tx * 0.035) - (ty * 0.0)); // 左右按轻微侧倾,上下不转
        CGContextTranslateCTM(tctx, -cc.x, -cc.y);
    }
    // v1.7.0 性能:五张768素材合成一张缓存图,滑动只画一张,解决十字键滑动卡顿
    static UIImage *cachedCross=nil; static NSString *cachedKey=nil;
    NSString *ck=[NSString stringWithFormat:@"%@-%.0f",[PadSkin currentKey],side];
    if(!cachedCross || ![cachedKey isEqualToString:ck]){
      UIGraphicsBeginImageContextWithOptions(CGSizeMake(side,side),NO,[UIScreen mainScreen].scale);
      for (NSString *part in @[@"dpad_center",@"dpad_up",@"dpad_down",@"dpad_left",@"dpad_right"]) { UIImage *img=[PadSkin imageForPart:part]; if(img)[img drawInRect:CGRectMake(0,0,side,side)]; }
      cachedCross=UIGraphicsGetImageFromCurrentImageContext(); UIGraphicsEndImageContext(); cachedKey=[ck copy];
    }
    if (tilted) { CGContextRef c2=UIGraphicsGetCurrentContext();
      for (NSInteger d=5; d>=1; d--) { CGContextSaveGState(c2); CGContextSetAlpha(c2, 0.10+0.07*d);
        [cachedCross drawInRect:CGRectMake(imgX-tx*d*1.2, imgY-ty*d*1.2+d*0.8, side, side)]; CGContextRestoreGState(c2); } }
    [cachedCross drawInRect:CGRectMake(imgX, imgY, side, side)];
    if (tilted) { // 顶面高光带
      CGContextRef c3=UIGraphicsGetCurrentContext(); CGContextSaveGState(c3);
      CGColorSpaceRef cs=CGColorSpaceCreateDeviceRGB();
      CGFloat comps[8]={1,1,1,0.20f,1,1,1,0.0f};
      CGGradientRef g=CGGradientCreateWithColorComponents(cs,comps,NULL,2);
      // Build98 圆形柔边高光,去掉矩形线性高光的方框光晕
      CGPoint hc=CGPointMake(CGRectGetMidX(bounds),CGRectGetMidY(bounds)-S*0.18);
      CGContextDrawRadialGradient(c3,g,hc,0.0,hc,S*0.42,kCGGradientDrawsAfterEndLocation);
      CGGradientRelease(g); CGColorSpaceRelease(cs); CGContextRestoreGState(c3); }
    if (tilted) CGContextRestoreGState(tctx);
    // 按下反馈只靠整体 3D 倾斜 + 上面的暖光投影：不叠白罩、不描框、不二次绘制，皮肤原色保留

    if (_editingLayout) {
        CGFloat pad = S * 0.03;
        CGRect boxFrame = CGRectMake(ox + pad, oy + pad, S - pad * 2.0, S - pad * 2.0);
        UIBezierPath *box = [UIBezierPath bezierPathWithRoundedRect:boxFrame cornerRadius:(S - pad * 2.0) * 0.16];
        box.lineWidth = _selectedInEditing ? 2.0 : 1.2;
        CGFloat dashes[2] = {4.0, 3.0};
        [box setLineDash:dashes count:2 phase:0.0];
        UIColor *boxColor = _selectedInEditing
            ? [UIColor colorWithRed:1.0 green:0.82 blue:0.2 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.30];
        [boxColor setStroke];
        [box stroke];
    }
}

/// 批次55 重绘：把十字收细收小——臂宽由 0.50S 收到 0.30S，整体内缩 3% 留白，
/// 底板 / 描边 / 高亮统一降一档透明度，中心枢轴点更小，不再是一整块粗十字。
- (void)drawRect:(CGRect)rect {
    CGFloat S = MIN(CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds));
    if (S < 12.0) return;

    // 批次57：皮肤态优先（有素材贴图），取不到图才走下面的原矢量十字
    if ([PadSkin imageForPart:@"dpad_up"]) {
        [self drawSkinCrossInBounds:self.bounds side:S];
        return;
    }
    CGFloat ox = (CGRectGetWidth(self.bounds) - S) * 0.5;
    CGFloat oy = (CGRectGetHeight(self.bounds) - S) * 0.5;

    CGFloat pad = S * 0.03;
    CGFloat Si = S - pad * 2.0;
    CGFloat x0 = ox + pad;
    CGFloat y0 = oy + pad;

    CGFloat arm = Si * 0.30;          // 臂宽：原 0.50S 过粗
    CGFloat q = (Si - arm) * 0.5;
    CGFloat tr = q + arm;

    CGPoint pts[12] = {
        {q, 0.0}, {tr, 0.0}, {tr, q}, {Si, q}, {Si, tr}, {tr, tr},
        {tr, Si}, {q, Si}, {q, tr}, {0.0, tr}, {0.0, q}, {q, q}
    };
    for (NSInteger i = 0; i < 12; i++) {
        pts[i].x += x0;
        pts[i].y += y0;
    }
    CGMutablePathRef path = CGPathCreateMutable();
    NESAddFilletedPolygon(path, pts, 12, MAX(2.0, Si * 0.075));
    UIBezierPath *cross = [UIBezierPath bezierPathWithCGPath:path];
    CGPathRelease(path);

    // 底板：浅色半透明 + 细亮边（v1.6.10 删除黑色压暗底板）
    [[UIColor colorWithWhite:1.0 alpha:0.14] setFill];
    [cross fill];
    cross.lineWidth = 1.0;
    [[UIColor colorWithWhite:1.0 alpha:0.28] setStroke];
    [cross stroke];

    // 四臂按住高亮：只在按下时点亮；不再常态铺白（原 0.09 会让整块发灰显粗）
    static const NSInteger kArmMasks[4] = {1, 2, 4, 8};
    CGFloat half = Si * 0.5;
    CGRect arms[4] = {
        CGRectMake(x0 + q, y0, arm, half),
        CGRectMake(x0 + q, y0 + half, arm, half),
        CGRectMake(x0, y0 + q, half, arm),
        CGRectMake(x0 + half, y0 + q, half, arm)
    };
    CGFloat armCorner = arm * 0.42;
    for (NSInteger i = 0; i < 4; i++) {
        if ((_directionMask & kArmMasks[i]) == 0) continue;
        UIBezierPath *armPath = [UIBezierPath bezierPathWithRoundedRect:arms[i] cornerRadius:armCorner];
        [[UIColor colorWithWhite:1.0 alpha:0.26] setFill];
        [armPath fill];
    }

    // 中心枢轴小圆点
    CGFloat dotR = Si * 0.045;
    CGRect dotRect = CGRectMake(x0 + Si * 0.5 - dotR, y0 + Si * 0.5 - dotR, dotR * 2.0, dotR * 2.0);
    [[UIColor colorWithWhite:1.0 alpha:(_directionMask != 0 ? 0.42 : 0.26)] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:dotRect] fill];

    // 批次55：编辑布局态由整块底板画一个居中的统一虚线方框。
    // 原先是四块各画各的虚线，黄虚线只框住其中一条臂，看起来就是"一条不在中心的黄线"。
    if (_editingLayout) {
        CGRect boxFrame = CGRectMake(x0, y0, Si, Si);
        UIBezierPath *box = [UIBezierPath bezierPathWithRoundedRect:boxFrame cornerRadius:Si * 0.16];
        box.lineWidth = _selectedInEditing ? 2.0 : 1.2;
        CGFloat dashes[2] = {4.0, 3.0};
        [box setLineDash:dashes count:2 phase:0.0];
        UIColor *boxColor = _selectedInEditing
            ? [UIColor colorWithRed:1.0 green:0.82 blue:0.2 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.30];
        [boxColor setStroke];
        [box stroke];
    }
}

@end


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

/// 快捷按钮数量
/// 批次45：底排七键工具条整体废弃，原七项全部并入浮层，浮层因此扩展到 7 颗
#define kQuickButtonCount 7

/// 快捷按钮标识（顺序与原底排完全一致：SELECT / 快进 / 声音 / 快速存档 / 快速读档 / START / 菜单）
/// 批次45：旧四键（快存 / 快读 / 加速 / 复位）作废，复位 reset 整条删除
static NSString *const kQuickButtonKeys[kQuickButtonCount] = {@"select", @"speedup", @"sound", @"qsave", @"qload", @"start", @"menu"};
/// 快捷按钮标题（浮层上仅 SELECT / START 用文字胶囊，其余为纯图标）
static NSString *const kQuickButtonTitles[kQuickButtonCount] = {@"SELECT", @"快进", @"声音", @"快存", @"快读", @"START", @"菜单"};
/// 快捷按钮图标（空串表示无素材，走文字胶囊：SELECT / START）
static NSString *const kQuickButtonIcons[kQuickButtonCount] = {@"", @"pad_speed", @"pad_sound", @"pad_save", @"pad_load", @"", @"pad_menu"};
/// 浮层中无图标、需画文字胶囊的两项下标（SELECT / START）
static const NSInteger kQuickSelectIndex = 0;
static const NSInteger kQuickStartIndex = 5;
/// 浮层菜单键下标：任何显隐开关都不得把它关掉
static const NSInteger kQuickMenuIndex = 6;

/// 批次46：浮层默认布局版本。版本提升后忽略旧的拖动位置存档，让新的三组锚定布局生效
static const NSInteger kQuickLayoutVersion = 2;
/// 批次46：浮层默认布局版本对应的偏好键
static NSString *const kPrefQuickLayoutVersion = @"nespad.quicklayoutver";

/// 批次51：浮层全部快捷按键都不随「整体透明度」调节变淡。
/// 批次46 曾按「锚点键」只豁免左上快进 / 静音、右上快速读档 / 快速存档、底排 SELECT / START 六颗，
/// 菜单键（kQuickMenuIndex，浮层左上组第三颗，实际显示在屏幕左上角）被漏在外面，
/// 于是滑轨一拉低菜单键就跟着变淡。菜单键是唯一常驻入口，必须始终完全不透明，故一并豁免。
static BOOL NESQuickIndexIgnoresPadOpacity(NSInteger index) {
    if (index < 0 || index >= kQuickButtonCount) return NO;
    return YES;
}

/// 面板内「一键隐藏全部按键」格子标识
/// 按键显隐表（name -> @(hidden)）
static NSString *const kPrefPadHideMap = @"nespad.hidemap";
/// 一键全隐前的显隐快照
static NSString *const kPrefPadHideSnapshot = @"nespad.hidesnapshot";

/// 存档面板「快速档位」行专用 tag（与 0=自动、1~5=槽位区分）
static const NSInteger kSaveQuickTag = 90;
// v1.6.16 存档槽拆行标签：单人自动/双人自动/单人快速/双人快速
static const NSInteger kSaveAuto1PTag = 10;
static const NSInteger kSaveAuto2PTag = 11;
static const NSInteger kSaveQuick1PTag = 12;
static const NSInteger kSaveQuick2PTag = 13;

/// 变速档位表：0.5 ~ 4.0 共 8 档，默认下标 1（1.0 倍速）
static const double kSpeedSteps[8] = {0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0};
static const NSInteger kSpeedDefaultIndex = 1;
/// 高清排布下的透明度下限
static const CGFloat kPadOpacityMin = 0.15;
/// 按键大小连续取值区间与步进
static const CGFloat kPadScaleMin = 0.45;
// 批次50（P1）：可调上限由 1.60 提到 2.50（这是滑块可达的最大值，默认仍是 1.0）
static const CGFloat kPadScaleMax = 2.50;
static const CGFloat kPadScaleStep = 0.05;

/// 批次50（P4）：单指覆盖 A、B 两键时合成 AB 的中带宽度（到两键中心距离的相对差阈值）。
/// 0.28 表示触点必须明显压在两键连线的中段才合成；偏在一侧仍只给那一键。
static const CGFloat kSingleFingerABComboRatio = 0.28;
/// 已合成 AB 后的保持阈值：略宽于进入阈值，避免在交叠带边缘轻微抖动时反复切换
static const CGFloat kSingleFingerABComboHoldRatio = 0.40;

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
/// 批次56：十字方向键的合成粘滞目标标识。
/// 与摇杆同一套判定——按下后按「十字圆心 + 手指偏移」持续算方向，手指滑出十字边界也不断开。
static NSString *const kPadDpadName = @"dpad_zone";
/// 全部可编辑控件标识（顺序与 padControls 一致）
static NSString *const kPadControlNames[12] = {@"stick", @"a", @"b", @"aturbo", @"bturbo", @"start", @"select", @"ab",
                                               @"dpad_up", @"dpad_down", @"dpad_left", @"dpad_right"};
/// 批次四十三：kPadControlNames / padControls 的总项数（摇杆 1 + 功能键 11），
/// 所有"下标越界"校验一律引用它，避免再写死 8。
static const NSInteger kPadControlCount = 12;
/// 批次四十三：kPadButtonNames 的实际项数（= padButtons 项数，不含摇杆），下标校验用它，不再写死 7
static const NSInteger kPadButtonNameCount = 11;
/// 批次44：手柄区旧「开始 / 选择」只隐藏不再显示，也不能再被选进「按键位置 / 按键大小」，
/// 因此面板里改用它这张白名单：下标是本面板顺序，值是该控件在 padControls 里的真实下标。
/// 不能直接把 start / select 从 kPadControlNames 删掉——padControls 是 8 项，删名字会让索引错位。
/// 批次四十三：十字方向键四枚一并纳入编辑体系（真实下标 8~11），面板项数 6 -> 10
static const NSInteger kPadEditableControlIndex[10] = {0, 1, 2, 3, 4, 7, 8, 9, 10, 11};
static const NSInteger kPadEditableControlCount = 10;
/// 面板顺序 -> 控件真实下标（越界回落到 0，调用方仍会再校验）
static NSInteger PadControlIndexForEditable(NSInteger editableIndex) {
    if (editableIndex < 0 || editableIndex >= kPadEditableControlCount) return NSNotFound;
    return kPadEditableControlIndex[editableIndex];
}
/// 按键标识（顺序与 padButtons 一致）
/// 批次四十三：末尾追加十字方向键四枚（索引 7~10），与摇杆二选一显示；
/// 索引必须固定不动，任何插入/删除都会让 tag、面板下标、布局默认位一起错位。
static NSString *const kPadButtonNames[11] = {@"a", @"b", @"aturbo", @"bturbo", @"start", @"select", @"ab",
                                              @"dpad_up", @"dpad_down", @"dpad_left", @"dpad_right"};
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
/// 批次四十三：十字方向键判定（前缀 dpad_）
static BOOL PadNameIsDpadKey(NSString *name) {
    return name.length > 5 && [name hasPrefix:@"dpad_"];
}
/// 十字方向键名称 -> 方向位
static NSInteger PadDirMaskForKey(NSString *name) {
    if ([name isEqualToString:@"dpad_up"]) return kNESDirUp;
    if ([name isEqualToString:@"dpad_down"]) return kNESDirDown;
    if ([name isEqualToString:@"dpad_left"]) return kNESDirLeft;
    if ([name isEqualToString:@"dpad_right"]) return kNESDirRight;
    return 0;
}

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
/// 批次45：危险描边开关（仅「自动存档」关闭态使用）。开启时画红色圆角胶囊描边 + 同色 12% 填充，图标保持素材原色
@property (nonatomic, assign) BOOL dangerStroke;
/// 危险描边图层
@property (nonatomic, strong, nullable) CAShapeLayer *dangerLayer;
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

/// 批次45：危险描边开关。只加一层红色胶囊（描边 0.85 + 12% 填充），不触碰图标与文字颜色
- (void)setDangerStroke:(BOOL)dangerStroke {
    _dangerStroke = dangerStroke;
    if (dangerStroke) {
        if (!_dangerLayer) {
            CAShapeLayer *layer = [CAShapeLayer layer];
            layer.fillColor = [UIColor colorWithRed:0.96 green:0.30 blue:0.34 alpha:0.12].CGColor;
            layer.strokeColor = [UIColor colorWithRed:0.96 green:0.30 blue:0.34 alpha:0.85].CGColor;
            layer.lineWidth = 1.0;
            [self.layer insertSublayer:layer atIndex:0];
            _dangerLayer = layer;
        }
    } else if (_dangerLayer) {
        [_dangerLayer removeFromSuperlayer];
        _dangerLayer = nil;
    }
    [self setNeedsLayout];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    // v1.6.8：按下缩小+下沉，不再压 alpha 变暗/变黑
    self.alpha = 1.0;
    [UIView animateWithDuration:0.12 delay:0.0
                        options:(UIViewAnimationOptionBeginFromCurrentState |
                                 UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self.transform = highlighted
            ? CGAffineTransformTranslate(CGAffineTransformMakeScale(0.94, 0.94), 0.0, 1.5)
            : CGAffineTransformIdentity;
    } completion:nil];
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
            // 批次46：五模块文案字号略增（0.20 → 0.22）并改为 Semibold，配合加深的字色一起提升可读性
            CGFloat fontSize = MAX(10.0, MIN(13.0, h * 0.22));
            self.captionLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];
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

    // 批次45：危险描边（自动存档关闭态）跟随按钮尺寸画圆角胶囊
    if (self.dangerLayer) {
        CGFloat radius = MIN((h - 1.0) * 0.5, (w - 1.0) * 0.28);
        self.dangerLayer.frame = self.bounds;
        self.dangerLayer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, 0.5, 0.5)
                                                          cornerRadius:MAX(4.0, radius)].CGPath;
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
/// 返回 YES 表示整层穿透：命中判断直接返回 nil，一次触摸都不接管。
/// 批次45 三次调整：主玻璃面板打开时置 YES，让点击直接落到面板外遮罩上（不改任何视图排序）。
@property (nonatomic, copy, nullable) BOOL (^blockAllTouches)(void);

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
    NESPauseSourceQuickPanel = 1 << 4,   // 批次50（P0）：快捷按键二级面板自持暂停，关闭即释放
};

static const CGFloat kNESGlassCornerRadius = 20.0;
/// 批次45 三次调整：主面板改纯磨砂——本体只靠系统超薄材质模糊层出透感，
/// 渐变填充 alpha 只留提亮（夜 0.58 / 日 0.52 → 0.15），不再压成深灰实心
/// 批次50（P2）：口径改为「菜单面板纯实心」——填充 alpha 0.15 → 1.0，与快进/静音等锚点键
/// 一样完全不透明；模糊层 alpha 归 0，不再从游戏画面取色，菜单里的文字/控件始终清晰。
/// 批次三十四：磨砂玻璃回归——霜层从 0.32 拉回 0.88 保留真实磨砂模糊，
/// 填充/叠色/外遮罩按 1.3.10 原值的 0.6 倍取值（填充 0.18/0.15，叠色 0.19/0.17，外遮罩 0.06），
/// 叠层后有效遮挡落在 0.35~0.45：既透又保留玻璃厚度感，文字靠暗影撑清晰度。
static const CGFloat kNESGlassFillAlphaNight = 0.15;
static const CGFloat kNESGlassFillAlphaDay = 0.18;
/// 主面板磨砂层透明度（1.3.10 原值 1.00 → 0.88，接近满强度）
static const CGFloat kNESGlassFrostAlpha = 0.88;
/// 面板外遮罩（1.3.10 原值 0.10 → 0.06）
static const CGFloat kNESGlassDimAlpha = 0.06;
/// 面板内容底部内边距：批次45 三次调整 14 → 24，五模块上移后离面板下沿留出呼吸
static const CGFloat kNESGlassBottomPadding = 24.0;
/// 批次46：主面板贴屏底时向下探出的高度，用于把面板自身底部圆角挤出可视区，
/// 保证底部安全区被完整盖住、不留圆角缺口
static const CGFloat kNESGlassPanelBottomBleed = 20.0;
/// 批次45 三次调整：底排七键浮层独立缩放系数（只作用于浮层，不影响"按键大小"面板的全局缩放与用户已保存值）
static const CGFloat kNESQuickFloatScale = 0.62;

/// 批次三十三：玻璃变透后统一给面板内文字补一道极轻暗影。
/// 偏移 1pt、半径 1.5pt，等效「轻微描边」，白字压在亮画面上也不糊。
static void NESApplyTextShadowToLabels(UIView *host) {
    if (!host) return;
    for (UIView *sub in host.subviews) {
        if (![sub isKindOfClass:[UILabel class]]) continue;
        UILabel *label = (UILabel *)sub;
        label.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.55].CGColor;
        label.layer.shadowOffset = CGSizeMake(0.0, 1.0);
        label.layer.shadowRadius = 1.5;
        label.layer.shadowOpacity = 1.0;
        label.layer.masksToBounds = NO;
    }
}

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
/// 遮罩层（点面板外收起用）：只读暴露，便于宿主调整视图层级
@property (nonatomic, strong, readonly, nullable) UIView *dimView;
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
    /// 批次45 三次调整：主面板的磨砂层（与"按键大小"面板同款系统超薄材质）
    UIVisualEffectView *_frostView;
}

@synthesize dimView = _dimView;

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;

        // 批次45 三次调整：主面板改纯磨砂——插入与"按键大小"面板同款的系统超薄材质模糊层，
        // 放在最底层（渐变填充只在其上留一点点提亮），背景画面真实透上来。
        UIBlurEffectStyle frostStyle = UIBlurEffectStyleLight;
        if (@available(iOS 13.0, *)) {
            frostStyle = UIBlurEffectStyleSystemUltraThinMaterialDark;
        }
        _frostView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:frostStyle]];
        _frostView.userInteractionEnabled = NO;
        _frostView.clipsToBounds = YES;
        // 批次50（P2）：模糊层 alpha 归 0，面板底色完全由纯实心渐变填充决定
        _frostView.alpha = kNESGlassFrostAlpha;
        [self addSubview:_frostView];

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

    // 批次45 三次调整：磨砂材质随时段切换（夜间超薄深色 / 日间超薄浅色），与二级面板同一套材质
    if (_frostView) {
        UIBlurEffectStyle frostStyle = UIBlurEffectStyleLight;
        if (@available(iOS 13.0, *)) {
            frostStyle = day ? UIBlurEffectStyleSystemUltraThinMaterialLight
                             : UIBlurEffectStyleSystemUltraThinMaterialDark;
        } else {
            frostStyle = day ? UIBlurEffectStyleLight : UIBlurEffectStyleDark;
        }
        _frostView.effect = [UIBlurEffect effectWithStyle:frostStyle];
        // 批次三十三：霜层减半后文字压在画面上，补一道轻描边式的暗影
        _frostView.alpha = kNESGlassFrostAlpha;
    }
    NESApplyTextShadowToLabels(_contentView);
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
    // 批次45 三次调整：磨砂层铺满整块并按面板圆角裁切
    if (_frostView) {
        _frostView.frame = b;
        _frostView.layer.cornerRadius = r;
        _frostView.clipsToBounds = YES;
    }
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
    // 批次45：遮罩必须可交互，点面板外空白即关闭
    _dimView.userInteractionEnabled = YES;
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
    UILabel *_fpsLabel;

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
    uint32_t _liveLocalMask;      // 当前手指实际按住的本地按键，不受远端帧覆盖
    NSUInteger _autoSaveFrameInterval;
    BOOL _autoSaveWarned;

    NSUInteger _tipToken;

    /// AB 组合键（一次按下同时置位 A 与 B）
    PadButton *_btnAB;
    // 批次四十三：十字方向键四枚（「摇杆/按键」的按键档，与摇杆互斥显示）
    PadButton *_btnDpadUp;
    PadButton *_btnDpadDown;
    PadButton *_btnDpadLeft;
    PadButton *_btnDpadRight;
    /// 批次54：十字整体底板（四向键退成隐形命中块，可见外形由它承担）
    NESDpadCrossView *_dpadCrossView;
    /// 批次54：最近一次布局的键偏移，拖动任一方向键时据此反推十字整体中心
    CGFloat _dpadKeyOffset;
    /// 批次56：十字方向键粘滞判定状态（当前合成掩码 / 是否有手指锁定在十字上）
    NSInteger _dpadStickyMask;
    BOOL _dpadStickyActive;
    /// 当前方向输入方式：NO = 摇杆（缺省），YES = 十字方向键
    BOOL _dpadMode;
    /// 批次50（P4）：单指覆盖 A、B 两键即合成 AB（默认开启，无界面开关）
    BOOL _singleFingerABCombo;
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
    CFTimeInterval _fpsWindowStart;
    NSUInteger _fpsWindowFrames;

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
    /// 批次46：面板贴住屏幕下沿后，底部用来接住安全区的补白高度（保证面板整体尺寸基本不变）
    CGFloat _glassBottomSafeFill;
    UILabel *_glassAutoSaveValueLabel;

    // ---- 批次五十六：双人联机播放器改造 ----
    BOOL _wasLANGame;                 // 本局是否双人局（断线后存档仍走双人槽，防污染单人槽）
    BOOL _exitingPlayer;              // 已开始退出（防 back_to_lobby / room_closed 重复退出）
    BOOL _exitStepsDone;              // 退出收尾只执行一次
    BOOL _applyingRemotePause;        // 应用远端暂停中（防 pause_state 回环广播）
    BOOL _remotePauseActive;          // 当前暂停由对方发起（谁暂停谁恢复，本地关面板不误恢复）
    BOOL _applyingRemoteSpeed;        // 应用房主调速中（玩家2本地调速拦截的豁免开关）
    BOOL _stickSizeAdjusting;         // 大小滑杆调节中（摇杆钳制到顶提示只在此期间弹）
    CFTimeInterval _lastStickMaxTipTime;   // 「摇杆已达最大尺寸」节流时间戳
    CFTimeInterval _lastGuestSpeedTipTime; // 「双人模式由房主调速」节流时间戳
    NSUInteger _simFrameCount;        // 模拟帧计数（存档元数据 / 快照 payload 的 frame）
    const uint32_t *_pendingNetworkBuffer; // 联机多帧推进时待上屏的最后一帧
    void (^_roundWillStartBlock)(void);    // 本播放器装到 lan.onRoundWillStart 的回调（销毁时比对清除）
    BOOL _hostAutoSaveKnown;
    NSUInteger _roundStartCount;       // round 开始次数（首局不提示复位）          // 玩家2已知房主自动存档开启（不再周期性请求快照）
    NSString *_lastAutoSnapshotHash;  // 房主上次已发送的双人自动快照哈希（数据未变不重发）
    NSString *_pendingSnapshotSaveKind;    // 等待对方 save_snapshot_ack 的存档种类（自动存档不提示）
    NSString *_pendingLoadSlotKind;   // 房主发起的双人读档：槽位种类
    NSString *_pendingLoadPath;       // 房主发起的双人读档：本地文件路径
    NSString *_pendingLoadHash;       // 房主发起的双人读档：快照哈希
    NSInteger _pendingLoadStage;      // 0 无 / 1 等 ready / 2 等落盘 ack / 3 等执行 ack
    NSUInteger _pendingLoadToken;     // 双人读档超时令牌（防旧超时误伤新流程）
    BOOL _pendingLoadFromPanel;       // 双人读档是否从存档槽面板发起（完成/中止时决定面板去留）
    NSString *_guestAwaitingLoadKind; // 玩家2已备好快照、等房主 execute 的槽位种类
    NSString *_guestAwaitingLoadHash; // 玩家2已备好快照的哈希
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

// 批次56：十字方向键整体响应区（滑出边界不断开）+ 编辑态拖动实时跟手
- (CGPoint)dpadCrossCenterPoint;
- (CGFloat)dpadCrossRadius;
- (CGPoint)normalizedDpadOffset:(CGPoint)delta radius:(CGFloat)radius;
- (NSInteger)dpadMaskForPoint:(CGPoint)point;
- (BOOL)isPointInDpadZone:(CGPoint)point;
- (BOOL)hasActiveDpadRefExcluding:(nullable NSValue *)ref;
- (void)applyDpadMask:(NSInteger)mask;
- (void)dpadArmDraggedWithCenter:(CGPoint)center name:(NSString *)name;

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
- (BOOL)runNetworkHostFrame;
- (void)runNetworkGuestFrames;
- (void)finishNetworkSimulationWithBuffer:(const uint32_t *)buffer;
- (void)advanceTurboIfNeeded;
- (void)performAutoSave;
- (void)handleResignActive;
- (void)handleBecomeActive;
- (void)ensureAudioSessionActive;
- (void)handleAudioInterruption:(NSNotification *)note;
- (void)handleAutoSavePrefChanged;
- (void)handleNESSettingChanged:(NSNotification *)notification;
- (void)setPaused:(BOOL)paused;
- (void)saveBattery;
- (NSArray<PadButton *> *)padButtons;
- (NSArray<UIView *> *)padControls;
- (nullable NSString *)nameForPadButton:(nullable PadButton *)button;
- (void)setHeld:(BOOL)held forKey:(nullable NSString *)key;
- (void)setLocalButton:(NESButton)button pressed:(BOOL)pressed;
- (void)updateOutputForKey:(NSString *)key;
- (void)applyStickMask:(NSInteger)mask;
- (BOOL)isPointInInteractiveChrome:(CGPoint)point;
- (void)syncTouchesFromEvent:(UIEvent *)event;
- (void)authoritativeTouchBeganAtPoint:(CGPoint)point ref:(nullable NSValue *)ref;
- (void)authoritativeTouchMovedAtPoint:(CGPoint)point ref:(nullable NSValue *)ref;
- (void)authoritativeTouchEndedWithRef:(nullable NSValue *)ref;
- (void)releaseAllPadButtons;
- (nullable PadButton *)padButtonAtPoint:(CGPoint)point;
// 批次50（P4）：单指覆盖 A/B 的合成判定与按键外观统一入口
- (NSString *)resolvedInputNameForButtonName:(NSString *)name point:(CGPoint)point currentName:(nullable NSString *)currentName;
- (CGFloat)distanceFromPoint:(CGPoint)point toPadButtonCenter:(PadButton *)button;
- (void)setPadButtonAppearancePressed:(BOOL)pressed forName:(NSString *)name;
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
/// 批次50（P0）：所有面板来源都释放、且无任何浮层时统一恢复运行（单一出口）
- (void)resumeIfNoBlockingPanel;
- (void)removeQuickPanelView;
- (void)removeSavePanelView;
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
/// 批次四十三：十字方向键布局（复用摇杆中心与半径）、方向位合成、摇杆/按键切换
- (void)layoutDpadControlsWithCenter:(CGPoint)center radius:(CGFloat)radius;
- (void)refreshDpadDirectionMask;
- (void)setDpadMode:(BOOL)mode;
- (void)refreshGlassPanelOptionIcon;
- (void)handleSizeSegmentChanged:(UISegmentedControl *)seg;
- (void)handleResetLayoutTapped;
- (void)handleLayoutDoneTapped;
- (void)showHint:(NSString *)text;
- (void)flashTip:(NSString *)text resumeAfter:(BOOL)resume;

// 批次五十六：双人联机（复位 / 退出 / 同步暂停 / 房主调速 / 前后台 / 存档快照同步）
- (BOOL)isLANConnected;
- (BOOL)isLANHost;
- (BOOL)isLANGuest;
- (BOOL)isDoubleModeGame;
- (NSString *)currentGameIdentifierForSave;
- (NSString *)currentGameTitleForSave;
- (void)installLANRoundCallback;
- (void)setupLANControlHandlers;
- (void)handleLANControlEvent:(NSNotification *)notification;
- (void)applyRemotePauseState:(BOOL)paused;
- (void)performExitSteps;
- (void)beginExitWithLANAction:(nullable void (^)(NESLANSession *lan))lanAction;
- (void)clearStickRadiusNormalizedAndPersist;
- (NSString *)doubleAutoStatePath;
- (NSString *)doubleQuickStatePath;
- (NSString *)currentAutoStatePath;
- (NSString *)currentQuickStatePath;
- (NSString *)pathForSlotKind:(NSString *)slotKind doubleMode:(BOOL)doubleMode;
- (NSString *)slotKindForSavePanelTag:(NSInteger)tag;
- (BOOL)isManualSlotKind:(NSString *)slotKind;
- (NSString *)sha256HexForData:(nullable NSData *)data;
- (NSString *)sha256HexForFileAtPath:(nullable NSString *)path;
- (nullable NSDictionary *)metadataForStatePath:(nullable NSString *)path;
- (NSString *)modeForStatePath:(nullable NSString *)path metadata:(nullable NSDictionary *)metadata;
- (void)writeMetadataForStatePath:(NSString *)path
                             mode:(NSString *)mode
                            frame:(NSUInteger)frame
                          savedAt:(NSTimeInterval)savedAt
                           gameId:(NSString *)gameId
                            title:(NSString *)title;
- (void)writeMetadataAfterSaveToPath:(NSString *)path;
- (BOOL)sendSnapshotForSlotKind:(NSString *)slotKind path:(NSString *)path purpose:(NSString *)purpose;
- (void)requestHostSnapshotForSlotKind:(NSString *)slotKind;
- (BOOL)performSaveForSlotKind:(NSString *)slotKind path:(NSString *)path;
- (void)performLoadForSlotKind:(NSString *)slotKind path:(NSString *)path fromPanel:(BOOL)fromPanel;
- (void)confirmOverwriteIfNeededForSlotKind:(NSString *)slotKind
                                       path:(NSString *)path
                                 completion:(void (^)(void))completion;
- (void)hostBeginDoubleLoadForSlotKind:(NSString *)slotKind path:(NSString *)path fromPanel:(BOOL)fromPanel;
- (void)hostAbortDoubleLoadWithTip:(NSString *)tip;
- (void)hostExecuteDoubleLoad;
- (void)guestHandleLoadSnapshotRequest:(NSDictionary *)payload;
- (void)handleSnapshotData:(NSDictionary *)payload;
- (void)handleSnapshotAck:(NSDictionary *)payload;
- (void)handleSaveSnapshotRequest:(NSDictionary *)payload;
- (void)performAutoSaveForceRequest:(BOOL)forceRequest localGuestFallback:(BOOL)localGuestFallback;
- (UIView *)modeBadgeViewDouble:(BOOL)isDouble day:(BOOL)day frame:(CGRect)frame;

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
    // 批次45 三次调整：主玻璃面板打开时本层整体穿透（一次触摸都不接管），
    // 点击直接落到面板外遮罩上，点面板外必然关闭；不依赖会被多处重排覆盖的视图排序。
    if (self.blockAllTouches && self.blockAllTouches()) {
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

/// 批次57：摇杆帽 / 底盘比例，取自素材实测（joy_cap 主体 590px / joy_base 主体 642px）。
/// 摇杆按素材真实比例绘制，行程随之收缩，maxKnobRadius 与方向死区都由此推导。
static const CGFloat kNESStickHeadRatio = 590.0 / 642.0;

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
    // 批次57：摇杆帽按素材真实比例占到底盘 0.9189R，可推行程只剩 R-headR。
    // 保底 0.25R，避免帽贴边时推不出方向（死区已同步收到 0.11R）。
    CGFloat r = _radius - _radius * kNESStickHeadRatio;
    r = MAX(r, _radius * 0.25);
    return MAX(10.0, r);
}

#pragma mark 方向判定

+ (NSInteger)directionMaskForOffset:(CGPoint)offset radius:(CGFloat)radius {
    CGFloat R = radius > 1.0 ? radius : 1.0;
    // 批次57：摇杆帽放大到 0.9189R 后可用行程只剩 0.25R，死区由 0.25R 收到 0.11R，
    // 否则必须把摇杆推到底才刚过死区，方向出不来。
    CGFloat dead = R * 0.11;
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

/// 批次57：皮肤态摇杆。底盘图与摇杆帽图同为 768 画布，按「同一整幅尺寸、各自中心落位」
/// 绘制，帽/盘 = 590/642 的素材真实比例自动成立，无需分别换算。
- (BOOL)drawSkinArtworkInBounds:(CGRect)bounds radius:(CGFloat)R {
    UIImage *baseImage = [PadSkin imageForPart:@"joy_base"];
    UIImage *capImage = [PadSkin imageForPart:@"joy_cap"];
    if (!baseImage || !capImage) return NO;

    CGPoint c = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    CGFloat side = (R * 2.0) * [PadSkin stickImageRatio];      // 底盘主体 642 ↔ 2R
    [baseImage drawInRect:CGRectMake(c.x - side * 0.5, c.y - side * 0.5, side, side)];
    // v1.6.9 最终方案:扁平摇杆不改结构,外加一圈对应皮肤主题色圆环(不大),圆环固定不动、摇杆动
    {
        NSString *key = [PadSkin currentKey];
        UIColor *ringColor = [UIColor colorWithRed:0.85 green:0.20 blue:0.22 alpha:0.90]; // famicom红
        if ([key isEqualToString:@"liquid"]) ringColor = [UIColor colorWithRed:0.45 green:0.80 blue:1.0 alpha:0.90];
        else if ([key isEqualToString:@"neon"]) ringColor = [UIColor colorWithRed:1.0 green:0.30 blue:0.78 alpha:0.95];
        else if ([key isEqualToString:@"macaron"]) ringColor = [UIColor colorWithRed:1.0 green:0.62 blue:0.78 alpha:0.90];
        else if ([key isEqualToString:@"carbon"]) ringColor = [UIColor colorWithRed:0.25 green:0.85 blue:0.95 alpha:0.90];
        else if ([key isEqualToString:@"sakura"]) ringColor = [UIColor colorWithRed:1.0 green:0.55 blue:0.68 alpha:0.90];
        else if ([key isEqualToString:@"blackgold"]) ringColor = [UIColor colorWithRed:0.95 green:0.76 blue:0.28 alpha:0.95];
        else if ([key isEqualToString:@"galaxy"]) ringColor = [UIColor colorWithRed:0.55 green:0.45 blue:1.0 alpha:0.95];
        // Build97 圆环按皮肤可见包围盒实测紧贴(768画布),椭圆环
        NSDictionary *vis=@{@"famicom":@[@333,@320],@"liquid":@[@472,@438],@"neon":@[@495,@461],@"macaron":@[@530,@466],@"carbon":@[@492,@483],@"sakura":@[@425,@430],@"blackgold":@[@471,@465],@"galaxy":@[@472,@463]};
        NSArray *v=vis[key]?:@[@472,@463];
        CGFloat rx=R*[v[0] doubleValue]/642.0, ry=R*[v[1] doubleValue]/642.0;
        UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(c.x-rx-3.25,c.y-ry-3.25,(rx+2)*2+2.5,(ry+2)*2+2.5)];
        ring.lineWidth = 2.5;
        CGContextRef rctx = UIGraphicsGetCurrentContext();
        if (rctx) {
            CGContextSaveGState(rctx);
            // v1.7.0 去阴影
            [ringColor setStroke];
            [ring stroke];
            CGContextRestoreGState(rctx);
        } else {
            [ringColor setStroke];
            [ring stroke];
        }
    }

    CGFloat headR = R * kNESStickHeadRatio;
    // v1.7.0 所有皮肤:素材帽图含底座,椭圆裁剪只取键帽头随手指动,底座固定不动,无阴影
    CGPoint kc = CGPointMake(c.x + _knobOffset.x * 1.20, c.y + _knobOffset.y * 1.20);
    CGFloat capSide = side;
    CGFloat offLen = hypot(_knobOffset.x, _knobOffset.y);
    CGFloat maxOff = MAX(1.0, [self maxKnobRadius]);
    CGFloat tiltAmt = MIN(1.0, offLen / maxOff);
    CGContextRef capCtx = UIGraphicsGetCurrentContext();
    if (capCtx && tiltAmt > 0.01) {
        CGContextSaveGState(capCtx);
        CGFloat squash = 1.0; // v1.7.1 不压扁
        CGFloat ang2 = atan2(_knobOffset.y, _knobOffset.x);
        CGContextTranslateCTM(capCtx, kc.x, kc.y);
        CGContextRotateCTM(capCtx, ang2);
        CGContextScaleCTM(capCtx, squash, 1.0);
        CGContextRotateCTM(capCtx, -ang2);
        CGContextTranslateCTM(capCtx, -kc.x, -kc.y);
        { CGContextSaveGState(UIGraphicsGetCurrentContext()); UIBezierPath *clip=[UIBezierPath bezierPathWithOvalInRect:CGRectMake(kc.x-capSide*0.245,kc.y-capSide*0.285,capSide*0.49,capSide*0.40)]; [clip addClip]; [capImage drawInRect:CGRectMake(kc.x - capSide * 0.5, kc.y - capSide * 0.5, capSide, capSide)]; CGContextRestoreGState(UIGraphicsGetCurrentContext()); }
        CGContextRestoreGState(capCtx);
    } else {
        { CGContextSaveGState(UIGraphicsGetCurrentContext()); UIBezierPath *clip=[UIBezierPath bezierPathWithOvalInRect:CGRectMake(kc.x-capSide*0.245,kc.y-capSide*0.285,capSide*0.49,capSide*0.40)]; [clip addClip]; [capImage drawInRect:CGRectMake(kc.x - capSide * 0.5, kc.y - capSide * 0.5, capSide, capSide)]; CGContextRestoreGState(UIGraphicsGetCurrentContext()); }
    }
    (void)headR;

    // 按下反馈只靠杆头偏移/压扁 + 暖光投影：不叠白罩、不描框，皮肤原色保留

    // 编辑模式：虚线边框提示可拖动，选中时金色高亮
    if (_editingLayout) {
        CGFloat inset = R * 0.42;
        CGRect borderRect = CGRectInset(bounds, inset, inset);
        UIBezierPath *border = [UIBezierPath bezierPathWithOvalInRect:borderRect];
        CGFloat dashes[2] = {4.0, 3.0};
        [border setLineDash:dashes count:2 phase:0.0];
        border.lineWidth = _selectedInEditing ? 2.0 : 1.0;
        UIColor *borderColor = _selectedInEditing
            ? [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:1.0]
            : [UIColor colorWithWhite:1.0 alpha:0.30];
        [borderColor setStroke];
        [border stroke];
    }
    return YES;
}

- (void)drawRect:(CGRect)rect {
    CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    CGFloat R = _radius > 1.0 ? _radius : MIN(CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds)) * 0.5;
    if (R < 1.0) return;

    // 批次57：皮肤态优先（有素材贴图），取不到图才走下面的原矢量摇杆
    if ([self drawSkinArtworkInBounds:self.bounds radius:R]) return;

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

/// 批次57：递归标脏，皮肤切换后整棵手柄视图树按新素材重绘
- (void)setNeedsDisplayRecursively:(UIView *)view {
    if (!view) return;
    [view setNeedsDisplay];
    for (UIView *sub in view.subviews) {
        [self setNeedsDisplayRecursively:sub];
    }
}

- (void)handlePadSkinDidChange:(NSNotification *)notification {
    if (![self isViewLoaded]) return;
    [self setNeedsDisplayRecursively:self.view];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor blackColor];

    // 批次57：皮肤切换后按新素材重绘手柄
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handlePadSkinDidChange:)
                                                 name:PadSkinDidChangeNotification
                                               object:nil];
    // 根视图必须能同时接收多根手指，否则子视图也无法多点按压
    self.view.userInteractionEnabled = YES;
    self.view.multipleTouchEnabled = YES;
    self.view.exclusiveTouch = NO;

    _paused = NO;
    _smooth = NO;
    _muted = NO;
    // 批次50（P4）：单指覆盖 A/B 合成 AB 默认开启
    _singleFingerABCombo = YES;
    _romReady = NO;
    _frameCount = 0;
    _liveLocalMask = 0;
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
    _fpsWindowStart = CACurrentMediaTime();
    _fpsWindowFrames = 0;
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
    // 批次45 三次调整（第四次提出、本次必做）：主玻璃面板打开时输入层整体穿透。
    // 输入层在 enforceViewOrder 等多处重排里被反复置顶、压在遮罩之上并吞掉全屏触摸，
    // 导致遮罩的点击手势永远收不到、点面板外不关闭；这里改在命中判断里加前置条件，
    // 与排序解耦，任何一次重排都不会让它失效。面板打开时游戏已暂停，输入层不接管无副作用；
    // 面板内控件位于输入层之下，穿透后照常接收。
    _inputLayer.blockAllTouches = ^BOOL(void) {
        __strong PlayViewController *s = weakSelfForInputLayer;
        if (!s) return NO;
        return s->_glassPanel != nil;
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
    // v1.7.2 无声排查：来电/Siri/耳机拔插后会话被停用，回前台不恢复就一直无声
    [nc addObserver:self selector:@selector(handleAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
    [nc addObserver:self selector:@selector(handleAudioInterruption:) name:AVAudioSessionRouteChangeNotification object:nil];
    [nc addObserver:self selector:@selector(handleAudioInterruption:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
    [self ensureAudioSessionActive];
    // 批次四十一：设置页切换自动存档后同步内存态，避免两处状态各说各话
    [nc addObserver:self selector:@selector(handleAutoSavePrefChanged)
               name:@"NESPrefAutoSaveDidChangeNotification" object:nil];
    [nc addObserver:self selector:@selector(handleNESSettingChanged:)
               name:NESSettingDidChangeNotification object:nil];

    // 批次五十六：双人控制事件（暂停/调速/退出/快照等）与 round 开始回调
    [self setupLANControlHandlers];

    [self loadGame];
    // v1.7.2 loadROM 后再同步一次静音态，防核心重建音频后状态漂移
    if (_core) [_core setMuted:_muted];
    [self ensureAudioSessionActive];
}

- (void)ensureAudioSessionActive {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers
                   error:&err];
    [session setActive:YES error:&err];
    if (err) NSLog(@"[音频] 会话激活失败 %@", err);
    if (_core) [_core setMuted:_muted];
}

- (void)handleAudioInterruption:(NSNotification *)note {
    if ([note.name isEqualToString:AVAudioSessionInterruptionNotification]) {
        NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
        if (type && type.unsignedIntegerValue != AVAudioSessionInterruptionTypeEnded) return;
    }
    [self ensureAudioSessionActive];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];

    // 批次五十六：onRoundWillStart 归播放器用，上屏时再确认一次（防菜单层中途改写）
    [self installLANRoundCallback];

    // 第二次强制重排：等视图真正上屏后按最终尺寸再算一遍，避免首帧 bounds 未定
    _screenView.frame = self.view.bounds;
    [self layoutPadControls];
    [self layoutPadTools];
    [self refreshPadToolIcons];
    [self ensureAudioSessionActive]; // v1.7.2 上屏恢复音频会话
    // 批次二十四：首帧 layoutQuickButtons 可能因 bounds 未定而提前返回，导致 SELECT/START 胶囊
    // 停在未上样式的默认态（透明底 + 隐藏文字，纯黑画面上完全看不见，第二次进入才恢复）。
    // 这里在真正上屏后再强制重排一次浮层，保证第一次进入与第二次进入表现一致
    [self refreshQuickButtonsVisibility];
    [self layoutQuickButtons];
    // 批次四十三：首帧按偏好把摇杆 / 十字键的互斥显示落实到位
    [self applyPadVisibility];
    [self layoutPadControls];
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
    CGFloat fpsWidth = 92.0;
    _fpsLabel.frame = CGRectMake(CGRectGetWidth(bounds) - inset.right - fpsWidth - 18.0,
                                 inset.top + 14.0, fpsWidth, 24.0);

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
    // 批次五十六：清掉本播放器装的 round 回调防野指针；若已被新播放器替换则不误清
    NESLANSession *lan = [NESLANSession sharedSession];
    if (_roundWillStartBlock && lan.onRoundWillStart == _roundWillStartBlock) {
        lan.onRoundWillStart = nil;
    }
    _roundWillStartBlock = nil;
    if (_link) {
        [_link invalidate];
        _link = nil;
    }
    [self saveBattery];
    // 批次五十六：正常退出已在退出收尾里存过，这里不重复存；
    // 否则退出回大厅后连接已断，重复存会把双人进度写进单人自动槽。
    // 非正常销毁且为玩家2时本地落一份双人自动槽兜底（请求房主快照已来不及回收）。
    if (_autoSaveEnabled && !_exitingPlayer) {
        [self performAutoSaveForceRequest:NO localGuestFallback:YES];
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
    // 批次50（P3）：与首页同口径，仅横屏但放开自动旋转，几何变化交给系统下发。
    return YES;
}

#pragma mark - 偏好设置

- (void)loadPreferences {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    // Build97 日志默认手柄布局(主人2026-12-28日志):一次性迁移,之后用户改动不再覆盖
    if ([defaults integerForKey:@"nespad.defaultlayoutver"] < 97) {
        [defaults setDouble:0.750 forKey:kPrefPadScale];
        NSMutableDictionary *lay = [NSMutableDictionary dictionaryWithDictionary:[defaults dictionaryForKey:kPrefPadLayout] ?: @{}];
        lay[@"stick"] = @"0.1245,0.5860"; lay[@"a"] = @"0.8871,0.6513"; lay[@"b"] = @"0.7931,0.5763";
        lay[@"aturbo"] = @"0.8861,0.4520"; lay[@"bturbo"] = @"0.7991,0.3905"; lay[@"ab"] = @"0.8085,0.7604";
        [defaults setObject:lay forKey:kPrefPadLayout];
        NSMutableDictionary *sz = [NSMutableDictionary dictionaryWithDictionary:[defaults dictionaryForKey:kPrefPadKeySize] ?: @{}];
        sz[@"stick"] = @1.400; sz[@"a"] = @1.050; sz[@"b"] = @1.000; sz[@"aturbo"] = @1.000; sz[@"bturbo"] = @1.000; sz[@"ab"] = @1.000;
        [defaults setObject:sz forKey:kPrefPadKeySize];
        [defaults setInteger:97 forKey:@"nespad.defaultlayoutver"];
        [defaults synchronize];
    }

    double savedScale = [defaults doubleForKey:kPrefPadScale];
    _padScale = [self normalizedScale:savedScale];

    if ([defaults objectForKey:kPrefAutoSave] == nil) {
        _autoSaveEnabled = YES;   // 默认开启
    } else {
        _autoSaveEnabled = [defaults boolForKey:kPrefAutoSave];
    }

    // 批次四十三：方向输入方式（摇杆 / 十字方向键），缺省摇杆
    _dpadMode = [defaults boolForKey:kPrefDpadMode];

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

/// 连续倍率：clamp 到 [0.45, 2.50] 并量化到 0.05 步进（无级调节，不再吸附四挡）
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
    _btnA.skinPartName = @"btn_a";
    _btnA.skinGlyphText = @"A";
    _btnB.titleLabel.text = @"B";
    _btnB.skinPartName = @"btn_b";
    _btnB.skinGlyphText = @"B";
    _btnTurboA.titleLabel.text = @"A＋";
    _btnTurboA.skinPartName = @"btn_a_plus";
    _btnTurboA.skinGlyphText = @"A＋";
    _btnTurboB.titleLabel.text = @"B＋";
    _btnTurboB.skinPartName = @"btn_b_plus";
    _btnTurboB.skinGlyphText = @"B＋";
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
    _btnAB.skinPartName = @"btn_ab";
    _btnAB.skinGlyphText = @"AB";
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

    // 批次四十三：十字方向键四枚——「摇杆/按键」的按键档，默认不显示（摇杆档缺省）
    if (!_btnDpadUp) {
        NSString *dpadNameList[4] = {@"dpad_up", @"dpad_down", @"dpad_left", @"dpad_right"};
        PadButtonShape dpadShapes[4] = {PadButtonShapeArrowUp, PadButtonShapeArrowDown,
                                        PadButtonShapeArrowLeft, PadButtonShapeArrowRight};
        PadButton *__strong *dpadSlots[4] = {&_btnDpadUp, &_btnDpadDown, &_btnDpadLeft, &_btnDpadRight};
        for (NSInteger i = 0; i < 4; i++) {
            PadButton *btn = [PadButton buttonWithShape:dpadShapes[i]];
            btn.tag = 7 + i;
            btn.inputEnabled = YES;
            btn.titleLabel.text = @"";
            // 批次54：四向键不再各画各的键帽，统一退成纯命中块，
            // 可见外形交给 _dpadCrossView 的连体十字（编辑态仍会画虚线轮廓，不会选不中）
            btn.bareIconOnly = YES;
            NSString *controlName = dpadNameList[i];
            NSInteger controlIndex = 8 + i;
            __weak PlayViewController *weakDpad = self;
            btn.onPressChanged = ^(BOOL pressed) {
                __strong PlayViewController *ss = weakDpad;
                if (!ss) return;
                [ss setHeld:pressed forKey:controlName];
            };
            btn.onSelectRequested = ^{
                __strong PlayViewController *ss = weakDpad;
                if (!ss) return;
                [ss selectPadControlAtIndex:controlIndex];
            };
            btn.onLayoutChanged = ^{
                __strong PlayViewController *ss = weakDpad;
                if (!ss) return;
                [ss persistControlCenterAtIndex:controlIndex];
            };
            // 批次56：拖动过程中整块十字实时跟手，不再等松手才移位
            btn.onDragging = ^(CGPoint center) {
                __strong PlayViewController *ss = weakDpad;
                if (!ss) return;
                [ss dpadArmDraggedWithCenter:center name:controlName];
            };
            *dpadSlots[i] = btn;
            [self.view addSubview:btn];
        }

        // 批次54：四向命中块之上压一片连体十字底板；底板在键之下，编辑态的虚线轮廓才不被挡住
        if (!_dpadCrossView) {
            _dpadCrossView = [[NESDpadCrossView alloc] initWithFrame:CGRectZero];
            _dpadCrossView.hidden = YES;
            [self.view addSubview:_dpadCrossView];
        }
        if (_dpadCrossView.superview == self.view && _btnDpadUp) {
            [self.view insertSubview:_dpadCrossView belowSubview:_btnDpadUp];
        }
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
    // 批次45 二次调整：右上角「菜单」中文按钮整体下线（不加入视图、隐藏且不响应触摸）
    _menuButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_menuButton setTitle:@"菜单" forState:UIControlStateNormal];
    [_menuButton setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.85] forState:UIControlStateNormal];
    _menuButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    _menuButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    _menuButton.layer.cornerRadius = 16.0;
    _menuButton.layer.borderWidth = 1.0;
    _menuButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    [_menuButton addTarget:self action:@selector(showMenu) forControlEvents:UIControlEventTouchUpInside];
    _menuButton.hidden = YES;
    _menuButton.alpha = 0.0;
    _menuButton.userInteractionEnabled = NO;
    _menuButton.accessibilityElementsHidden = YES;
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

    _fpsLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _fpsLabel.textAlignment = NSTextAlignmentRight;
    _fpsLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.86];
    _fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    _fpsLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.22];
    _fpsLabel.layer.cornerRadius = 6.0;
    _fpsLabel.layer.masksToBounds = YES;
    _fpsLabel.text = @"FPS --";
    _fpsLabel.hidden = !NESFPSVisible();
    [self.view addSubview:_fpsLabel];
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
    // 批次50（P1）：去掉 W*0.19 / H*0.26 的屏幕比例钳制——它会把 2.5 倍上限吃掉（iPad 上顶到约 2.05 倍就停）。
    // 现在只保留"单键不超过屏幕短边一半"的安全钳制，保证放大后仍完整落在屏内。
    CGFloat sideCap = MIN(W, H) * 0.5;
    if (side > sideCap) side = sideCap;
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
    if (radius > maxRadius) {
        radius = maxRadius;
        // 批次五十六：钳制到顶时给提示（只在大小滑杆调节期间、2.5 秒节流，防布局回调刷屏）
        if (_stickSizeAdjusting) {
            CFTimeInterval nowTip = CACurrentMediaTime();
            if (nowTip - _lastStickMaxTipTime > 2.5) {
                _lastStickMaxTipTime = nowTip;
                [self flashTip:@"摇杆已达最大尺寸" resumeAfter:NO];
            }
        }
    }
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
    // 批次50（P1）：连发键基准由 side*0.70 改为与 A/B 同为 side —— 修掉「A 与 A+ 放到最大尺寸不一致」
    baseSizes[2] = CGSizeMake(side, side);
    defaultCenters[3] = CGPointMake(bx + side * 0.12, by - side * 1.08);                              // B＋
    baseSizes[3] = CGSizeMake(side, side);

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
        // 批次50（P1）：AB 组合键基准直接取 side（与 A/B/连发同标准），安全钳制放宽到短边一半
        CGFloat abUnit = side;
        CGFloat abScale = [self keyScaleForName:@"ab"];
        CGFloat abW = MAX(26.0, MIN(abUnit * abScale, MIN(abViewSize.width, abViewSize.height) * 0.5));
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

    // 批次四十三：十字方向键中心与基准尺寸全部复用摇杆——切到按键档后摇杆已保存的位置/大小照旧生效
    [self layoutDpadControlsWithCenter:stickCenter radius:radius];

    // D 批：底排五图标与按键共用同一套缩放几何
    [self layoutPadTools];
}

#pragma mark - 游戏内底排五图标（速加 / 声音 / 存档 / 读档 / 菜单）

/// 底排图标视觉尺寸：28pt 基准，随按键大小整体缩放
- (CGFloat)padToolIconSide {
    CGFloat side = kPadToolIconBaseSide * _padScale;
    if (side < 16.0) side = 16.0;
    // 批次50（P1）：倍率上限提到 2.5 后，底排图标不再无限放大（底排本体已废弃，仅作让位基准）
    if (side > 40.0) side = 40.0;
    return side;
}

/// 底排图标命中区：44pt 基准，随按键大小缩放，且始终包住图标
- (CGFloat)padToolHitSide {
    CGFloat hit = kPadToolHitMinSide * _padScale;
    CGFloat iconSide = [self padToolIconSide];
    if (hit < iconSide + 6.0) hit = iconSide + 6.0;
    if (hit < 24.0) hit = 24.0;
    // 批次50（P1）：让位高度封顶，避免 2.5 倍时把 A/B 顶到画面中部
    if (hit > 60.0) hit = 60.0;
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
    // 批次45：底排已废弃，七项并入浮层；此方法只保留为空壳，避免旧调用点出现悬空。
    _padToolBar = nil;
    if (!_padToolButtons) _padToolButtons = [NSMutableArray arrayWithCapacity:0];
    [_padToolButtons removeAllObjects];
}

/// 批次45：底排工具条已整体废弃，布局方法改为空实现（保留签名供旧调用点复用）
- (void)layoutPadTools {
    return;
}

- (void)refreshPadToolIcons {
    // 批次45：底排已废弃；这里改为只刷新浮层快键的图标（日/夜主题切换时重取素材），
    // 保持 setMuted: / viewDidAppear / viewDidLayoutSubviews 等旧调用点不断链。
    for (NSUInteger i = 0; i < _quickButtons.count && i < kQuickButtonCount; i++) {
        PadButton *btn = _quickButtons[i];
        UIImageView *iconView = (UIImageView *)[btn viewWithTag:951];
        if (![iconView isKindOfClass:[UIImageView class]]) continue;
        NSString *iconName = kQuickButtonIcons[i];
        if (iconName.length == 0) continue;
        iconView.image = [self glassIconNamed:iconName];
        // v1.7.2 静音持久化要有可见指示，误触静音后不再看不出来
        if ([kQuickButtonKeys[i] isEqualToString:@"sound"]) {
            iconView.alpha = _muted ? 0.30 : 1.0;
        }
    }
}

/// 批次十九：底排 SELECT / START 单击注入，按下后约 80ms 自动抬起
- (void)tapCoreButton:(NESButton)button {
    if (!_core) return;
    NESHapticImpact(UIImpactFeedbackStyleLight);
    [self setLocalButton:button pressed:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_core) [self setLocalButton:button pressed:NO];
    });
}

- (void)setLocalButton:(NESButton)button pressed:(BOOL)pressed {
    if (!_core) return;
    NESLANSession *lan = [NESLANSession sharedSession];
    NSUInteger player = lan.isConnected ? lan.localPlayerIndex : 0;
    [_core setButton:button player:player pressed:pressed];
    if (lan.isConnected) {
        uint32_t bit = 1u << (uint32_t)button;
        _liveLocalMask = pressed ? (_liveLocalMask | bit) : (_liveLocalMask & ~bit);
    }
}

- (void)padToolTapped:(PadToolButton *)sender {
    // 批次45：底排已废弃，此方法仅作兼容入口——按 tag 映射到浮层键名后复用同一套动作，
    // 避免出现「底排一套、浮层一套」两份逻辑。
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= kQuickButtonCount) return;
    [self triggerQuickActionForKey:kQuickButtonKeys[idx]];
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

/// 强制层级：屏幕最底 → 摇杆 → 按键 → 浮层快键 → 菜单 → 提示 → 暂停 → 遮罩 → 面板 → 输入层
- (void)enforceViewOrder {
    if (_screenView.superview == self.view) {
        [self.view sendSubviewToBack:_screenView];
    }
    [self.view bringSubviewToFront:_stick];
    // 批次54：十字底板只属按键档，层级压在摇杆之上、四向命中块之下（编辑虚线不被挡）
    if (_dpadCrossView && _dpadCrossView.superview == self.view) [self.view bringSubviewToFront:_dpadCrossView];
    for (PadButton *button in [self padButtons]) {
        [self.view bringSubviewToFront:button];
    }
    // 批次45 二次调整：菜单按钮已下线（无父视图 / 隐藏），不参与层级排序
    if (_menuButton && _menuButton.superview == self.view) [self.view bringSubviewToFront:_menuButton];
    if (_hintLabel) [self.view bringSubviewToFront:_hintLabel];
    if (_pauseLabel) [self.view bringSubviewToFront:_pauseLabel];
    if (_layoutBar) [self.view bringSubviewToFront:_layoutBar];
    // 批次45：遮罩压在摇杆/手柄键之上（面板外一点即关），但必须低于浮层快键，
    // 否则与面板不相交的快键会被遮罩吞掉点击；与面板相交的快键由 refreshQuickButtonsVisibility 单独禁用。
    UIView *glassDim = _glassPanel.dimView;
    if (glassDim && glassDim.superview) [self.view bringSubviewToFront:glassDim];
    for (PadButton *quick in _quickButtons) {
        [self.view bringSubviewToFront:quick];
    }
    // 批次45：二级面板（按键位置 / 按键大小 / 按键显示 / 存档槽）必须在最前，避免被压住导致点关闭无效
    if (_tunePanel && _tunePanel.superview) [self.view bringSubviewToFront:_tunePanel];
    if (_quickPanel && _quickPanel.superview) [self.view bringSubviewToFront:_quickPanel];
    if (_glassPanel && _glassPanel.superview) [self.view bringSubviewToFront:_glassPanel];
    // 全屏输入层永远位于最上层：保证触摸先到达它，再由它统一分发到摇杆/按键
    if (_inputLayer) [self.view bringSubviewToFront:_inputLayer];
    if (_fpsLabel) [self.view bringSubviewToFront:_fpsLabel];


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
        // 批次五十六：联机时本机缺游戏要明确告诉对方，别让房主无限等 ready
        NESLANSession *lanMissing = [NESLANSession sharedSession];
        if (lanMissing.isConnected) {
            [lanMissing reportGameMissing:(self.romIdentifier.length > 0 ? self.romIdentifier : @"")];
        }
        return;
    }

    if (![_core loadROMAtPath:path]) {
        [self showHint:@"游戏加载失败\n请确认 ROM 文件完整"];
        NESLANSession *lanMissing = [NESLANSession sharedSession];
        if (lanMissing.isConnected) {
            [lanMissing reportGameMissing:(self.romIdentifier.length > 0 ? self.romIdentifier : path.lastPathComponent.stringByDeletingPathExtension)];
        }
        return;
    }

    _romReady = YES;
    _hintLabel.hidden = YES;

    NESLANSession *lan = [NESLANSession sharedSession];
    if (lan.isConnected) {
        _wasLANGame = YES;
        NSString *gameIdentifier = self.romIdentifier.length > 0 ? self.romIdentifier : path.lastPathComponent.stringByDeletingPathExtension;
        NSString *gameTitle = self.romTitle.length > 0 ? self.romTitle : gameIdentifier;
        [lan configureGameIdentifier:gameIdentifier title:gameTitle];
        // 批次五十六：速度以房主为准——房主进局即广播当前档位；
        // 玩家2主动 sync_request 请房主重发暂停/速度，避免两边本地偏好不一致
        if (lan.role == NESLANRoleHost) {
            [lan notifySpeedIndex:_speedIndex];
        } else if (lan.role == NESLANRoleGuest) {
            [lan sendControlEvent:@"sync_request" payload:@{}];
        }
    }

    double fps = _core.frameRate > 1.0 ? _core.frameRate : 60.0;
    _autoSaveFrameInterval = (NSUInteger)MAX(60.0, fps * kAutoSaveIntervalSeconds);
    _frameCount = 0;

    // 双人房间从同一份全新上电状态开始，避免两台设备各自的电池存档造成分叉。
    if (!lan.isConnected && [[NSFileManager defaultManager] fileExistsAtPath:_savePath]) {
        [_core loadBatteryFromPath:_savePath];
    }

    // ROM 就绪后统一重排一次：确保控件按最终几何落位并置顶
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self layoutPadControls];
    [self enforceViewOrder];

    [self startLoop];

    // 菜单长按「快速读档」：ROM 与电池存档就绪后，再把指定即时存档套上去
    // 批次五十六：联机局禁止本地套单人存档（必然分叉），双人读档统一走房主快照流程
    if (self.pendingStatePath.length > 0 && lan.isConnected) {
        NSLog(@"[双人] 联机局忽略菜单传入的本地存档 %@", self.pendingStatePath.lastPathComponent);
        self.pendingStatePath = nil;
    }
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

/// 自动存档独立槽位（单人）：<key>.auto.sta —— 批次五十六保持原名，兼容旧档
- (NSString *)autoStatePath {
    NSString *docs = [self documentsDirectory];
    if (!docs) return nil;
    NSString *name = [NSString stringWithFormat:@"%@.auto.sta", _saveKey];
    return [docs stringByAppendingPathComponent:name];
}

// 批次五十六：双人自动存档独立文件 <key>.auto2p.sta，与单人互不覆盖
- (NSString *)doubleAutoStatePath {
    NSString *docs = [self documentsDirectory];
    if (!docs) return nil;
    NSString *name = [NSString stringWithFormat:@"%@.auto2p.sta", _saveKey];
    return [docs stringByAppendingPathComponent:name];
}

// 批次五十六：双人快速存档独立文件 <key>.quick2p.sta（单人仍为 <key>.quick.sta）
- (NSString *)doubleQuickStatePath {
    NSString *docs = [self documentsDirectory];
    if (!docs) return nil;
    NSString *name = [NSString stringWithFormat:@"%@.quick2p.sta", _saveKey];
    return [docs stringByAppendingPathComponent:name];
}

/// 批次五十六：按当前模式选自动槽（联机/曾联机走双人槽，绝不读到单人槽）
- (NSString *)currentAutoStatePath {
    return [self isDoubleModeGame] ? [self doubleAutoStatePath] : [self autoStatePath];
}

/// 批次五十六：按当前模式选快速槽
- (NSString *)currentQuickStatePath {
    return [self isDoubleModeGame] ? [self doubleQuickStatePath] : [self quickStatePath];
}

/// 批次五十六：槽位种类（auto / quick / slot1~slot5）到文件路径；手动槽单双人共享同一文件
- (NSString *)pathForSlotKind:(NSString *)slotKind doubleMode:(BOOL)doubleMode {
    if ([slotKind isEqualToString:@"auto"]) {
        return doubleMode ? [self doubleAutoStatePath] : [self autoStatePath];
    }
    if ([slotKind isEqualToString:@"quick"]) {
        return doubleMode ? [self doubleQuickStatePath] : [self quickStatePath];
    }
    if ([slotKind hasPrefix:@"slot"]) {
        NSInteger n = [[slotKind substringFromIndex:4] integerValue];
        if (n >= 1 && n <= kSaveSlotCount) return [self statePathForSlot:n - 1];
    }
    return nil;
}

- (NSString *)slotKindForSavePanelTag:(NSInteger)tag {
    if (tag == kSaveQuickTag || tag == kSaveQuick1PTag || tag == kSaveQuick2PTag) return @"quick";
    if (tag <= 0 || tag == kSaveAuto1PTag || tag == kSaveAuto2PTag) return @"auto";
    return [NSString stringWithFormat:@"slot%ld", (long)tag];
}

/// v1.6.16 拆行槽的模式：-1 手动共享，0 单人，1 双人
- (NSInteger)savePanelModeForTag:(NSInteger)tag {
    if (tag == kSaveAuto1PTag || tag == kSaveQuick1PTag) return 0;
    if (tag == kSaveAuto2PTag || tag == kSaveQuick2PTag) return 1;
    return -1;
}

- (BOOL)isManualSlotKind:(NSString *)slotKind {
    return [slotKind hasPrefix:@"slot"];
}

#pragma mark - 批次五十六：存档元数据与哈希

/// 元数据 sidecar：<存档文件>.meta.json，含 mode/gameId/gameTitle/savedAt/frame/role
- (NSString *)metaPathForStatePath:(NSString *)path {
    return path.length > 0 ? [path stringByAppendingString:@".meta.json"] : nil;
}

- (nullable NSDictionary *)metadataForStatePath:(nullable NSString *)path {
    NSString *metaPath = [self metaPathForStatePath:path];
    if (metaPath.length == 0) return nil;
    NSData *data = [NSData dataWithContentsOfFile:metaPath];
    if (data.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

/// 模式判定：优先元数据；无元数据的旧手动槽默认单人，双人自动/快速槽按文件名判双人
- (NSString *)modeForStatePath:(nullable NSString *)path metadata:(nullable NSDictionary *)metadata {
    NSString *mode = [metadata[@"mode"] isKindOfClass:[NSString class]] ? metadata[@"mode"] : nil;
    if ([mode isEqualToString:@"double"] || [mode isEqualToString:@"single"]) return mode;
    NSString *name = path.lastPathComponent ?: @"";
    if ([name containsString:@".auto2p."] || [name containsString:@".quick2p."]) return @"double";
    return @"single";
}

- (void)writeMetadataForStatePath:(NSString *)path
                             mode:(NSString *)mode
                            frame:(NSUInteger)frame
                          savedAt:(NSTimeInterval)savedAt
                           gameId:(NSString *)gameId
                            title:(NSString *)title {
    NSString *metaPath = [self metaPathForStatePath:path];
    if (metaPath.length == 0) return;
    NESLANSession *lan = [NESLANSession sharedSession];
    NSString *role = @"single";
    if ([mode isEqualToString:@"double"]) {
        role = (lan.role == NESLANRoleHost) ? @"host" : ((lan.role == NESLANRoleGuest) ? @"guest" : @"double");
    }
    NSDictionary *meta = @{
        @"mode": mode ?: @"single",
        @"gameId": gameId ?: @"",
        @"gameTitle": title ?: @"",
        @"savedAt": @(savedAt > 0 ? savedAt : [[NSDate date] timeIntervalSince1970]),
        @"frame": @(frame),
        @"role": role,
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:meta options:0 error:nil];
    if (data.length > 0) [data writeToFile:metaPath atomically:YES];
}

/// 本地保存成功后按文件名/当前模式补写元数据（所有 saveStateToPath 调用点统一覆盖）
- (void)writeMetadataAfterSaveToPath:(NSString *)path {
    NSString *name = path.lastPathComponent ?: @"";
    NSString *mode = nil;
    if ([name containsString:@".auto2p."] || [name containsString:@".quick2p."]) {
        mode = @"double";
    } else if ([name containsString:@".auto."] || [name containsString:@".quick."]) {
        mode = @"single";
    } else {
        // 手动共享槽：按当前模式标注
        mode = [self isDoubleModeGame] ? @"double" : @"single";
    }
    [self writeMetadataForStatePath:path
                               mode:mode
                              frame:_simFrameCount
                            savedAt:[[NSDate date] timeIntervalSince1970]
                             gameId:[self currentGameIdentifierForSave]
                              title:[self currentGameTitleForSave]];
}

- (NSString *)sha256HexForData:(nullable NSData *)data {
    if (data.length == 0) return @"";
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

- (NSString *)sha256HexForFileAtPath:(nullable NSString *)path {
    if (path.length == 0) return @"";
    return [self sha256HexForData:[NSData dataWithContentsOfFile:path]];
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
    } else {
        // 批次五十六：手动槽共享靠元数据区分单/双人，每次保存都刷新 sidecar
        [self writeMetadataAfterSaveToPath:path];
    }
    return ok;
}

- (BOOL)loadStateFromPath:(nullable NSString *)path {
    if (!_romReady || path.length == 0) return NO;
    BOOL ok = [_core loadStateFromPath:path];
    if (ok) {
        _frameCount = 0;
        // 批次五十六：帧计数对齐到存档元数据记录的帧号（无元数据旧档归零）
        NSDictionary *meta = [self metadataForStatePath:path];
        NSNumber *frame = [meta[@"frame"] isKindOfClass:[NSNumber class]] ? meta[@"frame"] : nil;
        _simFrameCount = frame ? (NSUInteger)frame.unsignedLongLongValue : 0;
        _liveLocalMask = 0;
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

/// 批次五十六：返回是否真的推进了一帧；上屏/自动存档收尾由 tick 统一做（多帧只上屏最后一帧）
- (BOOL)runNetworkHostFrame {
    NESLANSession *lan = [NESLANSession sharedSession];
    [self advanceTurboIfNeeded];
    uint32_t hostMask = 0;
    uint32_t guestMask = 0;
    uint32_t localMask = _liveLocalMask;
    if (![lan prepareHostFrameWithLocalMask:localMask hostMask:&hostMask guestMask:&guestMask]) return NO;

    [_core setButtonMask:hostMask player:0];
    [_core setButtonMask:guestMask player:1];
    [_core runFrame];
    _simFrameCount++;
    [lan commitPreparedHostFrame];
    [_core flushAudioStage];
    _pendingNetworkBuffer = _core.pixelBuffer;
    return YES;
}

- (void)runNetworkGuestFrames {
    NESLANSession *lan = [NESLANSession sharedSession];
    const uint32_t *buffer = NULL;
    // 批次五十六：消费上限随房主速度放宽（1 倍 2 帧追赶余量，4 倍最多 8 帧），
    // 否则房主加速后玩家2帧队列只进不出、延迟越积越大
    double speed = [self currentSpeed];
    NSInteger maxFrames = (NSInteger)ceil(speed * 2.0);
    if (maxFrames < 2) maxFrames = 2;
    if (maxFrames > 8) maxFrames = 8;
    for (NSInteger i = 0; i < maxFrames; i++) {
        uint32_t hostMask = 0;
        uint32_t guestMask = 0;
        if (![lan consumeGuestFrameWithHostMask:&hostMask guestMask:&guestMask]) break;
        [self advanceTurboIfNeeded];
        [_core setButtonMask:hostMask player:0];
        [_core setButtonMask:guestMask player:1];
        [_core runFrame];
        _simFrameCount++;
        [_core flushAudioStage];
        buffer = _core.pixelBuffer;
    }
    if (buffer) [self finishNetworkSimulationWithBuffer:buffer];
}

- (void)finishNetworkSimulationWithBuffer:(const uint32_t *)buffer {
    if (buffer) {
        [_screenView presentBuffer:buffer width:_core.screenWidth height:_core.screenHeight];
    }
    _lastPresentTime = CACurrentMediaTime();
    _fpsWindowFrames++;

    if (_autoSaveEnabled) {
        _frameCount++;
        CFTimeInterval now = CACurrentMediaTime();
        if ((now - _lastAutoSaveTime) >= kAutoSaveIntervalSeconds) {
            _lastAutoSaveTime = now;
            [self performAutoSave];
        }
    }

    if (NESFPSVisible()) {
        CFTimeInterval now = CACurrentMediaTime();
        CFTimeInterval elapsed = now - _fpsWindowStart;
        if (elapsed >= 0.5) {
            double value = elapsed > 0.0 ? (double)_fpsWindowFrames / elapsed : 0.0;
            _fpsLabel.text = [NSString stringWithFormat:@"FPS %.1f", value];
            _fpsWindowStart = now;
            _fpsWindowFrames = 0;
        }
    }
}

- (void)tick {
    NESLANSession *lan = [NESLANSession sharedSession];
    if (lan.isConnected) {
        _wasLANGame = YES;
        [lan updateLocalInputMask:_liveLocalMask paused:_paused];
        if (_paused || !_romReady || !lan.gameSynchronized) return;
        if (lan.role == NESLANRoleHost) {
            // 批次五十六：房主按速度累加器决定本 tick 推进帧数（沿用单人累加与上限保护，0.5~4 倍）
            double speed = [self currentSpeed];
            if (speed < 0.5) speed = 0.5;
            if (speed > 4.0) speed = 4.0;
            _speedAcc += speed;
            NSInteger frames = 0;
            while (_speedAcc >= 1.0 && frames < 4) {
                _speedAcc -= 1.0;
                frames += 1;
            }
            if (_speedAcc > 4.0) _speedAcc = 0.0;   // 防御：异常累积直接归零
            if (frames <= 0) return;               // 低于 1 倍速的空 tick：不推进、不上屏
            _pendingNetworkBuffer = NULL;
            double tickStart = CACurrentMediaTime();
            NSInteger done = 0;
            for (NSInteger f = 0; f < frames; f++) {
                // 单帧时间预算与单人一致，超时放弃本 tick 剩余帧并把额度退回累加器（封顶防雪崩）
                if (f > 0 && CACurrentMediaTime() - tickStart > 0.012) {
                    _speedAcc += (double)(frames - f);
                    if (_speedAcc > 4.0) _speedAcc = 4.0;
                    break;
                }
                if (![self runNetworkHostFrame]) {
                    // 玩家2输入未到/超出确认窗口：剩余帧额度退回，等下一 tick 再试
                    _speedAcc += (double)(frames - f);
                    if (_speedAcc > 4.0) _speedAcc = 4.0;
                    break;
                }
                done++;
            }
            if (done > 0 && _pendingNetworkBuffer) {
                [self finishNetworkSimulationWithBuffer:_pendingNetworkBuffer];
            }
        } else if (lan.role == NESLANRoleGuest) {
            [self runNetworkGuestFrames];
        }
        return;
    }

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
        _simFrameCount++;
        _fpsWindowFrames++;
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

    if (NESFPSVisible()) {
        CFTimeInterval now = CACurrentMediaTime();
        CFTimeInterval elapsed = now - _fpsWindowStart;
        if (elapsed >= 0.5) {
            double value = (elapsed > 0.0) ? ((double)_fpsWindowFrames / elapsed) : 0.0;
            _fpsLabel.text = [NSString stringWithFormat:@"FPS %.1f", value];
            _fpsWindowStart = now;
            _fpsWindowFrames = 0;
        }
    }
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
    [self performAutoSaveForceRequest:NO localGuestFallback:NO];
}

/// 批次五十六：自动存档拆分。
/// 单人写 <key>.auto.sta（原名兼容）；双人写 <key>.auto2p.sta，且只由房主生成快照
/// 经 save_snapshot_data 同步给玩家2落同一份（哈希未变不重发，控制包大小）。
/// 玩家2周期性自动存档不写自己的核心（帧可能滞后），改为请求房主快照；
/// 已知房主自动存档开启后停发请求。退出/切后台 forceRequest 强制请求一次。
- (void)performAutoSaveForceRequest:(BOOL)forceRequest localGuestFallback:(BOOL)localGuestFallback {
    if (!_romReady) return;
    NESLANSession *lan = [NESLANSession sharedSession];
    BOOL doubleMode = [self isDoubleModeGame];

    if (doubleMode && lan.isConnected && lan.role == NESLANRoleGuest && !localGuestFallback) {
        if (forceRequest || !_hostAutoSaveKnown) {
            [self requestHostSnapshotForSlotKind:@"auto"];
        }
        [self saveBattery];
        return;
    }

    NSString *path = doubleMode ? [self doubleAutoStatePath] : [self autoStatePath];
    if (![self saveStateToPath:path]) {
        if (!_autoSaveWarned) {
            _autoSaveWarned = YES;
            NSLog(@"[自动存档] 写入失败，已停止重复提示");
        }
        return;
    }
    // 房主：把同一份快照同步给玩家2（sendSnapshot 内部按哈希去重）
    if (doubleMode && lan.isConnected && lan.role == NESLANRoleHost) {
        [self sendSnapshotForSlotKind:@"auto" path:path purpose:@"save"];
    }
    [self saveBattery];
}


#pragma mark - 前后台

- (void)handleResignActive {
    // 批次五十六：切后台先通知对方（对方提示等待），暂停本身走 setPaused 的 pause_state 同步
    NESLANSession *lan = [NESLANSession sharedSession];
    if (lan.isConnected) [lan notifyBackground:YES];
    [self acquirePauseSource:NESPauseSourceExternal];
    [self setPaused:YES];
    [self saveBattery];
    if (_autoSaveEnabled) {
        [self performAutoSaveForceRequest:YES localGuestFallback:NO];
    }
}

- (void)handleAutoSavePrefChanged {
    // 设置页已写盘，这里只对齐内存态，不重复写默认值
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL enabled = ([defaults objectForKey:kPrefAutoSave] == nil) ? YES : [defaults boolForKey:kPrefAutoSave];
    if (_autoSaveEnabled == enabled) return;
    _autoSaveEnabled = enabled;
    _autoSaveWarned = NO;
    _lastAutoSaveTime = 0.0;
}

- (void)handleNESSettingChanged:(NSNotification *)notification {
    (void)notification;
    BOOL visible = NESFPSVisible();
    _fpsLabel.hidden = !visible;
    if (!visible) {
        _fpsWindowStart = CACurrentMediaTime();
        _fpsWindowFrames = 0;
    }
}

- (void)handleBecomeActive {
    // 批次五十六：回前台通知对方；恢复仍走 setPaused 广播（对方暂停时不误恢复，见 setPaused）
    NESLANSession *lan = [NESLANSession sharedSession];
    if (lan.isConnected) [lan notifyBackground:NO];
    // 批次十九：面板在场时保持暂停；仅普通暂停在回前台后恢复
    [self releasePauseSource:NESPauseSourceExternal];
    if (_pauseSources == 0) [self setPaused:NO];
    // 从菜单返回后主题可能变化，底排图标与 select/start 需按日夜配色重取
    [self refreshPadToolIcons];
    [self ensureAudioSessionActive]; // v1.7.2 回前台恢复音频
    _fpsWindowStart = CACurrentMediaTime();
    _fpsWindowFrames = 0;
}

- (void)setPaused:(BOOL)paused {
    // 批次五十六：谁暂停谁恢复——对方暂停期间，本地关面板/提示到期等恢复动作不生效，
    // 等对方 pause_state 恢复（或 round 开始/读档执行时统一清）。应用远端状态时豁免。
    if (!paused && _remotePauseActive && !_applyingRemotePause && !_exitingPlayer) {
        [self refreshPauseLabelState];
        return;
    }
    BOOL changed = (_paused != paused);
    _paused = paused;
    if (paused) {
        _fpsWindowStart = CACurrentMediaTime();
        _fpsWindowFrames = 0;
    }
    // 批次十九：面板来源（玻璃面板 / 存档槽 / 布局编辑）在场时不显示"暂停"角标
    [self refreshPauseLabelState];

    // 暂停、编辑布局或整体隐藏按键时，控件不再驱动游戏输入
    BOOL inputOn = (!paused && !_layoutEditing && !_padAllHidden);
    for (PadButton *b in [self padButtons]) {
        NSString *buttonName = [self nameForPadButton:b];
        // 批次四十三：未选中的那套方向控件（摇杆 / 十字键）不喂输入
        BOOL modeBlocked = PadNameIsDpadKey(buttonName) && !_dpadMode;
        b.inputEnabled = (inputOn && !modeBlocked && ![self isPadControlHidden:buttonName]);
        if (!b.inputEnabled) [b releaseIfNeeded];
    }
    _stick.inputEnabled = (inputOn && !_dpadMode && ![self isPadControlHidden:kPadStickName]);
    if (!_stick.inputEnabled) [_stick releaseIfNeeded];

    if (paused) {
        [self releaseAllPadButtons];
        if (_core) [_core releaseAllButtons];
    }

    NESLANSession *lan = [NESLANSession sharedSession];
    if (lan.isConnected) {
        [lan updateLocalInputMask:_liveLocalMask paused:paused];
        // 批次五十六：同步暂停——面板类暂停（玻璃/存档槽/布局/调大小）都走 setPaused，
        // 在此统一广播即可全覆盖；应用远端暂停时不回发防回环，退出收尾不广播
        if (changed && !_applyingRemotePause && !_exitingPlayer) {
            [lan notifyPauseState:paused];
        }
    }
}

- (void)saveBattery {
    if (!_romReady || !_savePath) return;
    if (![_core saveBatteryToPath:_savePath]) {
        NSLog(@"[存档] 电池存档写入失败，可能该 ROM 不支持电池存档");
    }
}

#pragma mark - 批次五十六：双人联机控制（复位/退出/暂停/调速/前后台/快照同步）

- (BOOL)isLANConnected {
    return [NESLANSession sharedSession].isConnected;
}

- (BOOL)isLANHost {
    NESLANSession *lan = [NESLANSession sharedSession];
    return lan.isConnected && lan.role == NESLANRoleHost;
}

- (BOOL)isLANGuest {
    NESLANSession *lan = [NESLANSession sharedSession];
    return lan.isConnected && lan.role == NESLANRoleGuest;
}

/// 本局是否双人模式：已连接，或本局曾联机（断线后存档仍走双人槽，防污染单人进度）
- (BOOL)isDoubleModeGame {
    return _wasLANGame || [self isLANConnected];
}

- (NSString *)currentGameIdentifierForSave {
    NESLANSession *lan = [NESLANSession sharedSession];
    if (lan.isConnected && lan.currentGameIdentifier.length > 0) return lan.currentGameIdentifier;
    if (self.romIdentifier.length > 0) return self.romIdentifier;
    return _saveKey ?: @"game";
}

- (NSString *)currentGameTitleForSave {
    NESLANSession *lan = [NESLANSession sharedSession];
    if (lan.isConnected && lan.currentGameTitle.length > 0) return lan.currentGameTitle;
    if (self.romTitle.length > 0) return self.romTitle;
    return [self currentGameIdentifierForSave];
}

/// onRoundWillStart 归播放器用：双方同帧复位核心、清帧计数、释放按键、解除暂停
- (void)installLANRoundCallback {
    NESLANSession *lan = [NESLANSession sharedSession];
    if (_roundWillStartBlock && lan.onRoundWillStart == _roundWillStartBlock) return;
    __weak PlayViewController *weakSelf = self;
    void (^block)(void) = ^{
        __strong PlayViewController *s = weakSelf;
        if (!s || s->_exitingPlayer) return;
        if (s->_core) [s->_core reset];
        s->_frameCount = 0;
        s->_simFrameCount = 0;
        s->_speedAcc = 0.0;
        s->_liveLocalMask = 0;
        s->_lastAutoSnapshotHash = nil;
        s->_hostAutoSaveKnown = NO;
        s->_pendingLoadStage = 0;
        s->_pendingLoadToken++;
        s->_pendingSnapshotSaveKind = nil;
        s->_guestAwaitingLoadKind = nil;
        s->_guestAwaitingLoadHash = nil;
        [s releaseAllPadButtons];
        if (s->_core) [s->_core releaseAllButtons];
        // 收掉可能开着的面板并解除暂停；双方都会收到 round 开始，不再回发 pause_state
        s->_applyingRemotePause = YES;
        s->_remotePauseActive = NO;
        if (s->_glassPanel) [s dismissGlassPanelAndResume:NO];
        [s removeSavePanelView];
        [s removeQuickPanelView];
        if (s->_tunePanel) [s closeTunePanel];
        if (s->_layoutEditing) [s exitLayoutEditMode];
        s->_pauseSources = NESPauseSourceNone;
        [s setPaused:NO];
        s->_applyingRemotePause = NO;
        s->_roundStartCount++;
        if (s->_roundStartCount > 1) [s flashTip:@"已同步复位" resumeAfter:NO];
    };
    _roundWillStartBlock = [block copy];
    lan.onRoundWillStart = _roundWillStartBlock;
}

- (void)setupLANControlHandlers {
    if ([self isLANConnected]) _wasLANGame = YES;
    [self installLANRoundCallback];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleLANControlEvent:)
                                                 name:NESLANControlEventNotification
                                               object:nil];
}

/// 应用远端暂停/恢复（不回发）；本地面板在场时恢复只清远端标记、不强行开跑
- (void)applyRemotePauseState:(BOOL)paused {
    if (paused) {
        _remotePauseActive = YES;
        _applyingRemotePause = YES;
        [self setPaused:YES];
        _applyingRemotePause = NO;
        [self flashTip:@"对方已暂停" resumeAfter:NO];
        return;
    }
    _remotePauseActive = NO;
    BOOL blockedLocally = (_pauseSources != 0 || _glassPanel || _savePanel || _quickPanel || _tunePanel || _layoutEditing);
    if (!blockedLocally) {
        _applyingRemotePause = YES;
        [self setPaused:NO];
        _applyingRemotePause = NO;
        [self flashTip:@"对方已恢复，继续游戏" resumeAfter:NO];
    } else {
        [self flashTip:@"对方已恢复" resumeAfter:NO];
    }
}

/// 退出收尾（原 glassExitTapped 逻辑）：先存档（连接尚在，玩家2才能请求房主自动快照），再停循环回菜单
- (void)performExitSteps {
    if (_exitStepsDone) return;
    _exitStepsDone = YES;
    [self saveBattery];
    if (_autoSaveEnabled) [self performAutoSaveForceRequest:YES localGuestFallback:NO];
    [self setPaused:YES];
    [self stopLoop];
    _pauseSources = NESPauseSourceNone;
    if ([self.delegate respondsToSelector:@selector(playViewControllerDidRequestExit:)]) {
        [self.delegate playViewControllerDidRequestExit:self];
    }
}

/// 本地发起退出：先置退出标记防 back_to_lobby/room_closed 回声重复退出，
/// 连接尚在时先存档（玩家2请求房主自动快照/房主发送快照），再执行协议动作
/// （backToLobby/dissolveRoom/nil），最后走收尾；收尾里会再本地落一份双人自动槽兜底。
- (void)beginExitWithLANAction:(nullable void (^)(NESLANSession *lan))lanAction {
    if (_exitingPlayer) return;
    _exitingPlayer = YES;
    // 先存档再断协议：玩家2的自动快照请求、房主的自动快照发送都需要在连接尚在时发出
    [self saveBattery];
    if (_autoSaveEnabled) [self performAutoSaveForceRequest:YES localGuestFallback:NO];
    if (lanAction) lanAction([NESLANSession sharedSession]);
    // performExitSteps 会再存一次：连接已断时双人自动槽本地落盘兜底，内容一致无副作用
    [self performExitSteps];
}

- (void)handleLANControlEvent:(NSNotification *)notification {
    NSString *event = [notification.userInfo[@"event"] isKindOfClass:[NSString class]]
        ? notification.userInfo[@"event"] : nil;
    NSDictionary *payload = [notification.userInfo[@"payload"] isKindOfClass:[NSDictionary class]]
        ? notification.userInfo[@"payload"] : @{};
    if (_exitingPlayer) {
        // 退出窗口内只接收存档快照落盘（如退出时请求的双人自动存档），其余事件忽略防重复退出
        if ([event isEqualToString:@"save_snapshot_data"]) [self handleSnapshotData:payload];
        return;
    }
    if (event.length == 0) return;
    _wasLANGame = YES;

    if ([event isEqualToString:@"back_to_lobby"] || [event isEqualToString:@"room_closed"]) {
        BOOL dissolved = [event isEqualToString:@"room_closed"];
        // 先置退出标记防重复，提示一小会儿再自动退出回菜单
        _exitingPlayer = YES;
        [self flashTip:(dissolved ? @"房主已解散房间" : @"对方已回大厅") resumeAfter:NO];
        __weak PlayViewController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong PlayViewController *s = weakSelf;
            if (s) [s performExitSteps];
        });
        return;
    }
    if ([event isEqualToString:@"pause_state"]) {
        NSNumber *paused = [payload[@"paused"] isKindOfClass:[NSNumber class]] ? payload[@"paused"] : nil;
        if (paused) [self applyRemotePauseState:paused.boolValue];
        return;
    }
    if ([event isEqualToString:@"speed_index"]) {
        NSNumber *index = [payload[@"index"] isKindOfClass:[NSNumber class]] ? payload[@"index"] : nil;
        if (index) {
            _applyingRemoteSpeed = YES;
            [self setSpeedIndex:index.integerValue announce:NO];
            _applyingRemoteSpeed = NO;
            [self refreshGlassPanelDynamicLabels];
            [self refreshTunePanelLabels];
        }
        return;
    }
    if ([event isEqualToString:@"background"]) {
        [self flashTip:@"对方切到后台，已暂停等待" resumeAfter:NO];
        return;
    }
    if ([event isEqualToString:@"foreground"]) {
        [self flashTip:@"对方已回来" resumeAfter:NO];
        return;
    }
    if ([event isEqualToString:@"game_missing"]) {
        [self flashTip:@"对方缺少该游戏" resumeAfter:NO];
        return;
    }
    if ([event isEqualToString:@"reset_request"]) {
        // 真正的同帧复位由协议层定帧后经 onRoundWillStart 下发，这里只提示
        [self flashTip:@"对方请求同步复位" resumeAfter:NO];
        return;
    }
    if ([event isEqualToString:@"sync_request"]) {
        // 房主重发当前暂停/速度，玩家2进局或重连后对齐
        if ([self isLANHost]) {
            NESLANSession *lan = [NESLANSession sharedSession];
            [lan notifySpeedIndex:_speedIndex];
            [lan notifyPauseState:_paused];
        }
        return;
    }
    if ([event isEqualToString:@"save_snapshot_request"]) {
        [self handleSaveSnapshotRequest:payload];
        return;
    }
    if ([event isEqualToString:@"save_snapshot_data"]) {
        [self handleSnapshotData:payload];
        return;
    }
    if ([event isEqualToString:@"save_snapshot_ack"]) {
        [self handleSnapshotAck:payload];
        return;
    }
    if ([event isEqualToString:@"load_snapshot_request"]) {
        [self guestHandleLoadSnapshotRequest:payload];
        return;
    }
}

#pragma mark - 批次五十六：存档快照同步（房主快照为准）

/// 房主把已落盘的存档文件作为快照发给玩家2；自动快照哈希未变时跳过（省流量）
- (BOOL)sendSnapshotForSlotKind:(NSString *)slotKind path:(NSString *)path purpose:(NSString *)purpose {
    NESLANSession *lan = [NESLANSession sharedSession];
    if (!lan.isConnected || lan.role != NESLANRoleHost) return NO;
    NSData *data = path.length > 0 ? [NSData dataWithContentsOfFile:path] : nil;
    if (data.length == 0) {
        NSLog(@"[双人存档] 快照文件为空 kind=%@ path=%@", slotKind, path);
        return NO;
    }
    NSString *hash = [self sha256HexForData:data];
    if ([slotKind isEqualToString:@"auto"] && [purpose isEqualToString:@"save"] &&
        [hash isEqualToString:_lastAutoSnapshotHash]) {
        return NO;
    }
    if ([slotKind isEqualToString:@"auto"]) _lastAutoSnapshotHash = hash;
    NSDictionary *payload = @{
        @"slotKind": slotKind ?: @"",
        @"purpose": purpose ?: @"save",
        @"gameId": [self currentGameIdentifierForSave],
        @"gameTitle": [self currentGameTitleForSave],
        @"frame": @(_simFrameCount),
        @"savedAt": @([[NSDate date] timeIntervalSince1970]),
        @"sha256": hash,
        @"hostAutoSaveEnabled": @(_autoSaveEnabled),
        @"data": [data base64EncodedStringWithOptions:0],
    };
    [lan sendControlEvent:@"save_snapshot_data" payload:payload];
    return YES;
}

/// 玩家2请求房主生成某槽快照（快速/手动/自动存档都走这里，房主状态为准）
- (void)requestHostSnapshotForSlotKind:(NSString *)slotKind {
    NESLANSession *lan = [NESLANSession sharedSession];
    if (!lan.isConnected || lan.role != NESLANRoleGuest) return;
    if (![slotKind isEqualToString:@"auto"]) _pendingSnapshotSaveKind = slotKind;
    [lan sendControlEvent:@"save_snapshot_request" payload:@{
        @"slotKind": slotKind ?: @"",
        @"gameId": [self currentGameIdentifierForSave],
        @"frame": @(_simFrameCount),
    }];
}

/// 房主收到玩家2的存档请求：本地落盘同一槽，再把快照发回玩家2
- (void)handleSaveSnapshotRequest:(NSDictionary *)payload {
    if (![self isLANHost]) return;
    NSString *slotKind = [payload[@"slotKind"] isKindOfClass:[NSString class]] ? payload[@"slotKind"] : nil;
    NSString *gameId = [payload[@"gameId"] isKindOfClass:[NSString class]] ? payload[@"gameId"] : nil;
    if (gameId.length > 0 && ![gameId isEqualToString:[self currentGameIdentifierForSave]]) return;
    NSString *path = [self pathForSlotKind:slotKind doubleMode:YES];
    if (path.length == 0) return;
    if ([self saveStateToPath:path]) {
        [self sendSnapshotForSlotKind:slotKind path:path purpose:@"save"];
    }
}

/// 玩家2收到房主快照：校验哈希后写入对应双人/共享槽并回 ack；purpose=load 时只落盘不载入
- (void)handleSnapshotData:(NSDictionary *)payload {
    if (![self isLANGuest]) return;
    NSString *slotKind = [payload[@"slotKind"] isKindOfClass:[NSString class]] ? payload[@"slotKind"] : nil;
    NSString *purpose = [payload[@"purpose"] isKindOfClass:[NSString class]] ? payload[@"purpose"] : @"save";
    NSString *gameId = [payload[@"gameId"] isKindOfClass:[NSString class]] ? payload[@"gameId"] : nil;
    NSString *hash = [payload[@"sha256"] isKindOfClass:[NSString class]] ? payload[@"sha256"] : nil;
    NSString *base64 = [payload[@"data"] isKindOfClass:[NSString class]] ? payload[@"data"] : nil;
    NESLANSession *lan = [NESLANSession sharedSession];
    NSString *path = [self pathForSlotKind:slotKind doubleMode:YES];
    if (path.length == 0 || base64.length == 0) return;
    if (gameId.length > 0 && ![gameId isEqualToString:[self currentGameIdentifierForSave]]) {
        NSLog(@"[双人存档] 快照游戏不匹配，忽略 kind=%@ game=%@", slotKind, gameId);
        return;
    }
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (data.length == 0 || (hash.length > 0 && ![[self sha256HexForData:data] isEqualToString:hash])) {
        NSLog(@"[双人存档] 快照校验失败 kind=%@", slotKind);
        [lan sendControlEvent:@"save_snapshot_ack" payload:@{
            @"slotKind": slotKind ?: @"", @"purpose": purpose, @"ready": @NO, @"error": @"hash_mismatch",
        }];
        return;
    }
    if (![data writeToFile:path atomically:YES]) {
        [lan sendControlEvent:@"save_snapshot_ack" payload:@{
            @"slotKind": slotKind ?: @"", @"purpose": purpose, @"ready": @NO, @"error": @"write_failed",
        }];
        return;
    }
    NSNumber *frame = [payload[@"frame"] isKindOfClass:[NSNumber class]] ? payload[@"frame"] : nil;
    NSNumber *savedAt = [payload[@"savedAt"] isKindOfClass:[NSNumber class]] ? payload[@"savedAt"] : nil;
    NSString *title = [payload[@"gameTitle"] isKindOfClass:[NSString class]] ? payload[@"gameTitle"] : nil;
    [self writeMetadataForStatePath:path
                               mode:@"double"
                              frame:frame ? (NSUInteger)frame.unsignedLongLongValue : 0
                            savedAt:savedAt ? savedAt.doubleValue : [[NSDate date] timeIntervalSince1970]
                             gameId:gameId ?: [self currentGameIdentifierForSave]
                              title:title ?: (self.romTitle ?: @"")];
    if ([slotKind isEqualToString:@"auto"]) {
        NSNumber *hostAuto = [payload[@"hostAutoSaveEnabled"] isKindOfClass:[NSNumber class]]
            ? payload[@"hostAutoSaveEnabled"] : nil;
        _hostAutoSaveKnown = hostAuto ? hostAuto.boolValue : NO;
    }
    [lan sendControlEvent:@"save_snapshot_ack" payload:@{
        @"slotKind": slotKind ?: @"",
        @"purpose": purpose,
        @"sha256": hash ?: @"",
        @"ready": @YES,
    }];
    // 玩家2主动请求的快速/手动存档在此确认落盘（自动存档不打扰）
    if ([purpose isEqualToString:@"save"] && slotKind.length > 0 &&
        [slotKind isEqualToString:_pendingSnapshotSaveKind] &&
        ![slotKind isEqualToString:@"auto"]) {
        _pendingSnapshotSaveKind = nil;
        [self flashTip:@"已同步存档" resumeAfter:NO];
    }
}

/// 保存入口（单人本地 / 双人房主快照同步 / 双人玩家2请求房主），返回是否已受理
- (BOOL)performSaveForSlotKind:(NSString *)slotKind path:(NSString *)path {
    if (path.length == 0) return NO;
    // 双人读档同步中不并发存档，避免覆盖正在载入的快照
    if (_pendingLoadStage != 0 || _guestAwaitingLoadKind.length > 0) {
        [self flashTip:@"正在同步读档，请稍候" resumeAfter:NO];
        return NO;
    }
    if ([self isLANGuest]) {
        [self requestHostSnapshotForSlotKind:slotKind];
        return YES;
    }
    BOOL ok = [self saveStateToPath:path];
    if (ok && [self isLANHost]) {
        _pendingSnapshotSaveKind = slotKind;
        [self sendSnapshotForSlotKind:slotKind path:path purpose:@"save"];
    }
    return ok;
}

/// 跨模式覆盖二次确认：共享手动槽现有存档模式与当前模式不同时先问清覆盖的是哪种
- (void)confirmOverwriteIfNeededForSlotKind:(NSString *)slotKind
                                       path:(NSString *)path
                                 completion:(void (^)(void))completion {
    BOOL exists = path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path];
    if (![self isManualSlotKind:slotKind] || !exists) {
        if (completion) completion();
        return;
    }
    NSString *existingMode = [self modeForStatePath:path metadata:[self metadataForStatePath:path]];
    NSString *currentMode = [self isDoubleModeGame] ? @"double" : @"single";
    if ([existingMode isEqualToString:currentMode]) {
        if (completion) completion();
        return;
    }
    NSString *existingName = [existingMode isEqualToString:@"double"] ? @"双人" : @"单人";
    NSString *currentName = [currentMode isEqualToString:@"double"] ? @"双人" : @"单人";
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"覆盖存档"
                         message:[NSString stringWithFormat:@"该槽现有%@存档（%@），将以%@存档覆盖，确定继续？",
                                  existingName, [self describeTimeForPath:path], currentName]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"覆盖" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        if (completion) completion();
    }]];
    [self presentSheet:alert attempt:0];
}

#pragma mark - 批次五十六：双人读档（房主发起、哈希比对、双方同帧载入）

/// 读档入口：单人/断线本地载入；双人只有房主可发起，玩家2提示由房主操作
- (void)performLoadForSlotKind:(NSString *)slotKind path:(NSString *)path fromPanel:(BOOL)fromPanel {
    if (_pendingLoadStage != 0) {
        [self flashTip:@"正在同步读档，请稍候" resumeAfter:NO];
        return;
    }
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [self flashTip:@"该槽位还没有存档" resumeAfter:NO];
        return;
    }
    if ([self isLANGuest]) {
        [self flashTip:@"双人读档由房主操作" resumeAfter:NO];
        return;
    }
    if ([self isLANHost]) {
        [self hostBeginDoubleLoadForSlotKind:slotKind path:path fromPanel:fromPanel];
        return;
    }
    BOOL ok = [self loadStateFromPath:path];
    if (!ok) {
        [self flashTip:@"读取失败" resumeAfter:NO];
        return;
    }
    if (fromPanel) [self closeSaveSlotsPanel];
    [self flashTip:@"已读取存档" resumeAfter:YES];
}

/// 房主发起：暂停双方 → 发哈希请玩家2比对（相同免传输，不同再传快照）
- (void)hostBeginDoubleLoadForSlotKind:(NSString *)slotKind path:(NSString *)path fromPanel:(BOOL)fromPanel {
    NSString *hash = [self sha256HexForFileAtPath:path];
    if (hash.length == 0) {
        [self flashTip:@"读取失败" resumeAfter:NO];
        return;
    }
    _pendingLoadSlotKind = slotKind;
    _pendingLoadPath = path;
    _pendingLoadHash = hash;
    _pendingLoadStage = 1;
    _pendingLoadFromPanel = fromPanel;
    NSUInteger token = ++_pendingLoadToken;
    if (!_paused) [self setPaused:YES];   // 广播 pause_state，双方停在同一帧等载入
    [self flashTip:@"等待对方同步读档…" resumeAfter:NO];
    [[NESLANSession sharedSession] sendControlEvent:@"load_snapshot_request" payload:@{
        @"slotKind": slotKind ?: @"",
        @"gameId": [self currentGameIdentifierForSave],
        @"sha256": hash,
        @"frame": @(_simFrameCount),
        @"execute": @NO,
    }];
    __weak PlayViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong PlayViewController *s = weakSelf;
        if (!s || s->_pendingLoadToken != token || s->_pendingLoadStage == 0) return;
        [s hostAbortDoubleLoadWithTip:@"对方未响应，读档已取消"];
    });
}

- (void)hostAbortDoubleLoadWithTip:(NSString *)tip {
    _pendingLoadStage = 0;
    _pendingLoadToken++;
    _pendingLoadSlotKind = nil;
    _pendingLoadPath = nil;
    _pendingLoadHash = nil;
    [self flashTip:tip resumeAfter:NO];
    // 面板还在就保持暂停让用户重试/返回；快速读档发起的暂停则恢复并广播
    if (!_pendingLoadFromPanel && !_savePanel) [self setPaused:NO];
    _pendingLoadFromPanel = NO;
}

/// 玩家2收到读档请求：execute=NO 时比对本地哈希回 ready/needData；execute=YES 时载入本地快照
- (void)guestHandleLoadSnapshotRequest:(NSDictionary *)payload {
    if (![self isLANGuest]) return;
    NSString *slotKind = [payload[@"slotKind"] isKindOfClass:[NSString class]] ? payload[@"slotKind"] : nil;
    NSString *hash = [payload[@"sha256"] isKindOfClass:[NSString class]] ? payload[@"sha256"] : nil;
    NSString *gameId = [payload[@"gameId"] isKindOfClass:[NSString class]] ? payload[@"gameId"] : nil;
    BOOL execute = [payload[@"execute"] isKindOfClass:[NSNumber class]] && [payload[@"execute"] boolValue];
    NESLANSession *lan = [NESLANSession sharedSession];
    NSString *path = [self pathForSlotKind:slotKind doubleMode:YES];
    if (path.length == 0) return;
    if (gameId.length > 0 && ![gameId isEqualToString:[self currentGameIdentifierForSave]]) {
        [lan reportGameMissing:gameId];
        [lan sendControlEvent:@"save_snapshot_ack" payload:@{
            @"slotKind": slotKind ?: @"", @"purpose": @"load", @"ready": @NO, @"error": @"game_mismatch",
        }];
        return;
    }
    // 读档期间双方暂停（pause_state 已广播，这里兜底防漏）
    _remotePauseActive = YES;
    _applyingRemotePause = YES;
    [self setPaused:YES];
    _applyingRemotePause = NO;

    if (execute) {
        BOOL ok = [[self sha256HexForFileAtPath:path] isEqualToString:hash] && [self loadStateFromPath:path];
        _guestAwaitingLoadKind = nil;
        _guestAwaitingLoadHash = nil;
        [self removeSavePanelView];
        [self releasePauseSource:NESPauseSourceSlotPanel];
        [lan sendControlEvent:@"save_snapshot_ack" payload:@{
            @"slotKind": slotKind ?: @"", @"purpose": @"load",
            @"sha256": hash ?: @"", @"executed": @(ok), @"ready": @(ok),
        }];
        [self flashTip:(ok ? @"已同步读取存档" : @"同步读档失败") resumeAfter:NO];
        // 等房主广播恢复；3 秒未等到则自愈恢复，防 pause_state 丢失卡死
        __weak PlayViewController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong PlayViewController *s = weakSelf;
            if (!s || !s->_remotePauseActive || s->_exitingPlayer) return;
            if (s->_pauseSources != 0 || s->_glassPanel || s->_savePanel || s->_tunePanel || s->_quickPanel) return;
            s->_remotePauseActive = NO;
            [s setPaused:NO];
        });
        return;
    }

    NSString *localHash = [self sha256HexForFileAtPath:path];
    BOOL same = hash.length > 0 && [localHash isEqualToString:hash];
    if (same) {
        _guestAwaitingLoadKind = slotKind;
        _guestAwaitingLoadHash = hash;
    }
    [lan sendControlEvent:@"save_snapshot_ack" payload:@{
        @"slotKind": slotKind ?: @"",
        @"purpose": @"load",
        @"sha256": hash ?: @"",
        @"ready": @(same),
        @"needData": @(!same),
    }];
}

/// 房主收到 ack：存档同步提示 / 读档状态机推进
- (void)handleSnapshotAck:(NSDictionary *)payload {
    NSString *slotKind = [payload[@"slotKind"] isKindOfClass:[NSString class]] ? payload[@"slotKind"] : nil;
    NSString *purpose = [payload[@"purpose"] isKindOfClass:[NSString class]] ? payload[@"purpose"] : @"save";
    BOOL ready = [payload[@"ready"] isKindOfClass:[NSNumber class]] && [payload[@"ready"] boolValue];
    BOOL needData = [payload[@"needData"] isKindOfClass:[NSNumber class]] && [payload[@"needData"] boolValue];
    BOOL executed = [payload[@"executed"] isKindOfClass:[NSNumber class]] && [payload[@"executed"] boolValue];
    NSString *error = [payload[@"error"] isKindOfClass:[NSString class]] ? payload[@"error"] : nil;

    if ([purpose isEqualToString:@"save"]) {
        // 玩家2收到房主存档快照的 ack（自动存档不打扰）
        if ([self isLANHost] && slotKind.length > 0 &&
            [slotKind isEqualToString:_pendingSnapshotSaveKind] &&
            ![slotKind isEqualToString:@"auto"]) {
            _pendingSnapshotSaveKind = nil;
            [self flashTip:(ready ? @"对方已同步存档" : @"对方同步存档失败") resumeAfter:NO];
        }
        return;
    }
    if (![purpose isEqualToString:@"load"] || ![self isLANHost]) return;
    if (_pendingLoadStage == 0 || ![slotKind isEqualToString:_pendingLoadSlotKind]) return;

    if (error.length > 0) {
        [self hostAbortDoubleLoadWithTip:@"对方同步读档失败"];
        return;
    }
    if (_pendingLoadStage == 1 && needData) {
        // 玩家2本地没有相同快照：传数据，等落盘 ack
        _pendingLoadStage = 2;
        [self sendSnapshotForSlotKind:_pendingLoadSlotKind path:_pendingLoadPath purpose:@"load"];
        return;
    }
    if ((_pendingLoadStage == 1 || _pendingLoadStage == 2) && ready && !executed) {
        [self hostExecuteDoubleLoad];
        return;
    }
    if (_pendingLoadStage == 3 && executed) {
        _pendingLoadStage = 0;
        _pendingLoadToken++;
        _pendingLoadSlotKind = nil;
        _pendingLoadPath = nil;
        _pendingLoadHash = nil;
        _pendingLoadFromPanel = NO;
        [self setPaused:NO];   // 广播恢复，双方继续
    }
}

/// 房主下发 execute 并同帧载入本地快照；execute ack 或超时后广播恢复
- (void)hostExecuteDoubleLoad {
    _pendingLoadStage = 3;
    NSUInteger token = ++_pendingLoadToken;
    [[NESLANSession sharedSession] sendControlEvent:@"load_snapshot_request" payload:@{
        @"slotKind": _pendingLoadSlotKind ?: @"",
        @"gameId": [self currentGameIdentifierForSave],
        @"sha256": _pendingLoadHash ?: @"",
        @"execute": @YES,
    }];
    BOOL ok = [self loadStateFromPath:_pendingLoadPath];
    [self removeSavePanelView];
    [self releasePauseSource:NESPauseSourceSlotPanel];
    _pauseSources = NESPauseSourceNone;
    [self flashTip:(ok ? @"已同步读取存档" : @"读取失败") resumeAfter:NO];
    __weak PlayViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong PlayViewController *s = weakSelf;
        if (!s || s->_pendingLoadToken != token || s->_pendingLoadStage != 3) return;
        s->_pendingLoadStage = 0;
        s->_pendingLoadSlotKind = nil;
        s->_pendingLoadPath = nil;
        s->_pendingLoadHash = nil;
        s->_pendingLoadFromPanel = NO;
        [s setPaused:NO];
    });
}

#pragma mark - 输入核心

/// 功能键（顺序与 kPadButtonNames 一致）
- (NSArray<PadButton *> *)padButtons {
    NSMutableArray<PadButton *> *list = [NSMutableArray arrayWithCapacity:(NSUInteger)kPadControlCount];
    if (_btnA) [list addObject:_btnA];
    if (_btnB) [list addObject:_btnB];
    if (_btnTurboA) [list addObject:_btnTurboA];
    if (_btnTurboB) [list addObject:_btnTurboB];
    if (_btnStart) [list addObject:_btnStart];
    if (_btnSelect) [list addObject:_btnSelect];
    if (_btnAB) [list addObject:_btnAB];
    // 批次四十三：方向键固定排在最末，与 kPadButtonNames 的 7~10 一一对应
    if (_btnDpadUp) [list addObject:_btnDpadUp];
    if (_btnDpadDown) [list addObject:_btnDpadDown];
    if (_btnDpadLeft) [list addObject:_btnDpadLeft];
    if (_btnDpadRight) [list addObject:_btnDpadRight];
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
    if (index == NSNotFound || index < 0 || index >= kPadButtonNameCount) return nil;
    return kPadButtonNames[index];
}

/// 统一的按键按下态入口：通道 A 与通道 B 都走这里，重复调用无副作用
- (void)setHeld:(BOOL)held forKey:(nullable NSString *)key {
    if (key.length == 0) return;
    BOOL wasHeld = [_heldKeys containsObject:key];
    if (wasHeld == held) return;   // 幂等：同一状态重复上报直接忽略

    if (held) {
        [_heldKeys addObject:key];
        NESHapticImpact(UIImpactFeedbackStyleLight);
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

    // 批次四十三：十字方向键走方向位合成，不走 AB 通道
    if (PadNameIsDpadKey(key)) {
        [self refreshDpadDirectionMask];
        return;
    }

    if ([key isEqualToString:@"start"]) {
        [self setLocalButton:NESButtonStart pressed:[_heldKeys containsObject:@"start"]];
        return;
    }
    if ([key isEqualToString:@"select"]) {
        [self setLocalButton:NESButtonSelect pressed:[_heldKeys containsObject:@"select"]];
        return;
    }

    // A 与 B 必须各自独立刷新：AB 组合键同时驱动两路，写成 else-if 会导致只亮 A
    if ([key isEqualToString:@"a"] || [key isEqualToString:@"aturbo"] || [key isEqualToString:@"ab"]) {
        BOOL a = [_heldKeys containsObject:@"a"]
              || ([_heldKeys containsObject:@"aturbo"] && _turboAPhase)
              || [_heldKeys containsObject:@"ab"];
        [self setLocalButton:NESButtonA pressed:a];
    }
    if ([key isEqualToString:@"b"] || [key isEqualToString:@"bturbo"] || [key isEqualToString:@"ab"]) {
        BOOL b = [_heldKeys containsObject:@"b"]
              || ([_heldKeys containsObject:@"bturbo"] && _turboBPhase)
              || [_heldKeys containsObject:@"ab"];
        [self setLocalButton:NESButtonB pressed:b];
    }
}

/// 批次四十三：十字方向键布局。中心/半径取自摇杆，十字外缘贴合原摇杆圆边；
/// 每枚键独立读自己的尺寸档，单枚拖动后走 _customCenters 覆盖
- (void)layoutDpadControlsWithCenter:(CGPoint)center radius:(CGFloat)radius {
    PadButton *keys[4] = {_btnDpadUp, _btnDpadDown, _btnDpadLeft, _btnDpadRight};

    CGSize viewSize = self.view.bounds.size;
    if (viewSize.width <= 1.0 || viewSize.height <= 1.0) return;

    // 批次54：四向键不再各自成块。四块等大命中块相切成 2x2 方阵，正好铺满连体十字，
    // 十字外接边长 = 2 * 键块边长，可见外形统一由 _dpadCrossView 绘制。
    // 尺寸档只认十字整体一档（取 dpad_up 的倍率），避免四臂粗细不一致把十字撑歪。
    CGFloat scale = [self keyScaleForName:kPadButtonNames[7]];
    if (!isfinite(scale) || scale < 0.6) scale = 1.0;
    if (scale > 1.8) scale = 1.8;

    // 批次55：十字整体再收一档（0.92 -> 0.74 倍，屏短边封顶 0.34 -> 0.30），
    // 配合底板臂宽 0.50S -> 0.30S 的重绘，解决"太粗太大"。
    CGFloat cap = MIN(viewSize.width, viewSize.height) * 0.30;
    CGFloat sideW = radius * 0.74 * scale;
    if (sideW > cap) sideW = cap;
    if (sideW < 22.0) sideW = 22.0;

    CGFloat offset = sideW * 0.5;   // 四块相切，零空隙
    _dpadKeyOffset = offset;

    // 整体中心：优先读十字整体自定义位置，缺省时沿用摇杆基准位（两套控件互斥显示、共用一处落点）
    CGPoint crossCenter = center;
    NSValue *custom = _customCenters[kPadDpadCenterKey];
    if (custom) {
        CGPoint n = custom.CGPointValue;
        crossCenter = CGPointMake(n.x * viewSize.width, n.y * viewSize.height);
    }
    CGFloat halfCross = offset + sideW * 0.5;
    crossCenter.x = MAX(halfCross + 2.0, MIN(viewSize.width - halfCross - 2.0, crossCenter.x));
    crossCenter.y = MAX(halfCross + 2.0, MIN(viewSize.height - halfCross - 2.0, crossCenter.y));

    for (NSInteger i = 0; i < 4; i++) {
        PadButton *btn = keys[i];
        if (!btn) continue;
        CGPoint c = crossCenter;
        switch (i) {
            case 0: c = CGPointMake(crossCenter.x, crossCenter.y - offset); break;
            case 1: c = CGPointMake(crossCenter.x, crossCenter.y + offset); break;
            case 2: c = CGPointMake(crossCenter.x - offset, crossCenter.y); break;
            default: c = CGPointMake(crossCenter.x + offset, crossCenter.y); break;
        }
        btn.bounds = CGRectMake(0.0, 0.0, sideW, sideW);
        btn.center = c;
    }

    if (_dpadCrossView) {
        _dpadCrossView.bounds = CGRectMake(0.0, 0.0, sideW * 2.0, sideW * 2.0);
        _dpadCrossView.center = crossCenter;
        [_dpadCrossView setNeedsDisplay];
    }
}

/// 批次四十三：十字方向键按住状态合成方向位（可斜向），与摇杆走同一个输出出口
- (void)refreshDpadDirectionMask {
    if (!_dpadMode) return;

    NSInteger mask = 0;
    for (NSInteger i = 0; i < 4; i++) {
        NSString *name = kPadButtonNames[7 + i];
        if ([_heldKeys containsObject:name]) mask |= PadDirMaskForKey(name);
    }
    [self applyStickMask:mask];
    // 批次54：底板的臂高亮跟着按住态走，十字才有被压下去的手感
    if (_dpadCrossView) _dpadCrossView.directionMask = mask;
}

/// 批次56：编辑布局时拖动任意一条臂，整块十字实时跟手。
/// 旧实现四臂各自移动、底板只在松手后才重排，所以图标要等手指停下才移位。
- (void)dpadArmDraggedWithCenter:(CGPoint)center name:(NSString *)name {
    CGFloat off = _dpadKeyOffset;
    CGPoint delta = CGPointZero;
    if ([name isEqualToString:@"dpad_up"]) delta = CGPointMake(0.0, -off);
    else if ([name isEqualToString:@"dpad_down"]) delta = CGPointMake(0.0, off);
    else if ([name isEqualToString:@"dpad_left"]) delta = CGPointMake(-off, 0.0);
    else if ([name isEqualToString:@"dpad_right"]) delta = CGPointMake(off, 0.0);
    else return;

    CGPoint crossCenter = CGPointMake(center.x - delta.x, center.y - delta.y);

    PadButton *keys[4] = {_btnDpadUp, _btnDpadDown, _btnDpadLeft, _btnDpadRight};
    CGPoint offsets[4] = {CGPointMake(0.0, -off), CGPointMake(0.0, off),
                          CGPointMake(-off, 0.0), CGPointMake(off, 0.0)};
    for (NSInteger i = 0; i < 4; i++) {
        if (!keys[i]) continue;
        keys[i].center = CGPointMake(crossCenter.x + offsets[i].x, crossCenter.y + offsets[i].y);
    }

    if (_dpadCrossView && _dpadCrossView.superview == self.view) {
        _dpadCrossView.center = crossCenter;
    }
}

/// 批次四十三：摇杆 / 十字方向键切换。两套控件互斥显示但共用同一处位置与尺寸基准
- (void)setDpadMode:(BOOL)mode {
    if (_dpadMode == mode) {
        [self applyPadVisibility];
        return;
    }

    _dpadMode = mode;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:mode forKey:kPrefDpadMode];
    [defaults synchronize];

    [self applyStickMask:0];
    if (_dpadCrossView) _dpadCrossView.directionMask = 0;
    [self releaseAllPadButtons];
    [self applyPadVisibility];
    [self layoutPadControls];
    [self enforceViewOrder];
    [self refreshGlassPanelOptionIcon];
}

/// 批次四十三：面板上的「摇杆/按键」图标按当前档位换图（摇杆档显示摇杆图形，按键档显示十字键图形）
- (void)refreshGlassPanelOptionIcon {
    if (!_glassPanel) return;
    NSString *iconName = _dpadMode ? @"panel2_dpad" : @"panel2_stick";
    UIButton *btn = (UIButton *)[_glassPanel viewWithTag:101];
    if ([btn isKindOfClass:[UIButton class]]) {
        [btn setImage:[self solidIconNamed:iconName] forState:UIControlStateNormal];
    }
}

/// 摇杆方向位 -> 四个方向键（对角线同时置位两个方向）
- (void)applyStickMask:(NSInteger)mask {
    _stickMask = mask;
    if (mask != 0) {   // 通道 A 命中的按键同样并入本帧输入
    }
    if (_core) {
        [self setLocalButton:NESButtonUp pressed:(mask & kNESDirUp) != 0];
        [self setLocalButton:NESButtonDown pressed:(mask & kNESDirDown) != 0];
        [self setLocalButton:NESButtonLeft pressed:(mask & kNESDirLeft) != 0];
        [self setLocalButton:NESButtonRight pressed:(mask & kNESDirRight) != 0];
    }
}

- (void)releaseAllPadButtons {
    [_heldKeys removeAllObjects];
    [_fallbackTargets removeAllObjects];
    [_stickOrigins removeAllObjects];
    _fallbackStickActive = NO;
    _fallbackStickOrigin = CGPointZero;
    _stickMask = 0;
    // 批次56：十字方向键粘滞状态一并复位
    _dpadStickyActive = NO;
    _dpadStickyMask = 0;

    for (PadButton *button in [self padButtons]) button.pressed = NO;
    if (_stick) [_stick applyExternalOffset:CGPointZero pressed:NO];

    if (_core) {
        [self setLocalButton:NESButtonUp pressed:NO];
        [self setLocalButton:NESButtonDown pressed:NO];
        [self setLocalButton:NESButtonLeft pressed:NO];
        [self setLocalButton:NESButtonRight pressed:NO];
        [self setLocalButton:NESButtonA pressed:NO];
        [self setLocalButton:NESButtonB pressed:NO];
        [self setLocalButton:NESButtonStart pressed:NO];
        [self setLocalButton:NESButtonSelect pressed:NO];
    }
}

#pragma mark 通道 B：自行命中

- (nullable PadButton *)padButtonAtPoint:(CGPoint)point {
    NSArray<PadButton *> *buttons = [self padButtons];
    PadButton *slackHit = nil;   // 批次52：十字键贴边容错命中，优先级低于精确命中
    for (NSInteger i = (NSInteger)buttons.count - 1; i >= 0; i--) {
        PadButton *button = buttons[(NSUInteger)i];
        if (button.hidden || button.alpha <= 0.01) continue;
        if (!button.inputEnabled) continue;
        CGPoint local = [button convertPoint:point fromView:self.view];
        if (CGRectContainsPoint(button.bounds, local)) return button;
        // 批次52：十字键四枚紧贴，斜向按压常落在键框外几 pt，这里给 8pt 容错区
        if (!slackHit && PadNameIsDpadKey([self nameForPadButton:button])) {
            if (CGRectContainsPoint(CGRectInset(button.bounds, -8.0, -8.0), local)) slackHit = button;
        }
    }
    return slackHit;
}

#pragma mark - 批次50（P4）：单指覆盖 A、B 合成 AB

/// 触点落在 A 或 B 的命中框内时，判断是否升级成 AB。
/// 只有触点明显压在两键连线的中段（到两键中心距离的相对差 <= kSingleFingerABComboRatio）
/// 才合成 AB；偏在一侧仍给更靠近的那一键，避免边缘误触把 A、B 一起按下。
/// currentName 传当前已按住的键名：已合成 AB 时用更宽的保持阈值，避免抖动来回切换。
- (NSString *)resolvedInputNameForButtonName:(NSString *)name point:(CGPoint)point currentName:(nullable NSString *)currentName {
    if (name.length == 0) return name;
    if (!_singleFingerABCombo) return name;
    if (!([name isEqualToString:@"a"] || [name isEqualToString:@"b"])) return name;

    PadButton *buttonA = nil;
    PadButton *buttonB = nil;
    for (PadButton *button in [self padButtons]) {
        NSString *n = [self nameForPadButton:button];
        if ([n isEqualToString:@"a"]) buttonA = button;
        else if ([n isEqualToString:@"b"]) buttonB = button;
    }
    if (!buttonA || !buttonB) return name;

    CGFloat da = [self distanceFromPoint:point toPadButtonCenter:buttonA];
    CGFloat db = [self distanceFromPoint:point toPadButtonCenter:buttonB];
    CGFloat span = da + db;
    if (span <= 0.001) return name;

    CGFloat relative = (da > db ? da - db : db - da) / span;
    CGFloat limit = [currentName isEqualToString:@"ab"] ? kSingleFingerABComboHoldRatio : kSingleFingerABComboRatio;
    if (relative <= limit) return @"ab";
    return (da <= db) ? @"a" : @"b";
}

- (CGFloat)distanceFromPoint:(CGPoint)point toPadButtonCenter:(PadButton *)button {
    CGPoint local = [button convertPoint:point fromView:self.view];
    CGFloat dx = local.x - CGRectGetMidX(button.bounds);
    CGFloat dy = local.y - CGRectGetMidY(button.bounds);
    return sqrt(dx * dx + dy * dy);
}

/// 统一按键外观入口：合成 AB 时手指实际盖住的是 A、B 两键，两个都跟着亮/灭
/// 这里只改外观，不触发 onPressChanged：按键状态仍由调用方 setHeld:forKey: 精确维护，
/// 否则合成 AB 会同时往 _heldKeys 里写入 "a"/"b" 与 "ab"，抬起时互相干扰导致卡键。
- (void)setPadButtonAppearancePressed:(BOOL)pressed forName:(NSString *)name {
    if (name.length == 0) return;
    BOOL combo = [name isEqualToString:@"ab"];
    for (PadButton *button in [self padButtons]) {
        NSString *n = [self nameForPadButton:button];
        if ([n isEqualToString:name] || (combo && ([n isEqualToString:@"a"] || [n isEqualToString:@"b"]))) {
            void (^savedHandler)(BOOL) = button.onPressChanged;
            button.onPressChanged = nil;
            button.pressed = pressed;
            button.onPressChanged = savedHandler;
        }
    }
}

- (void)fallbackTouchBeganAtPoint:(CGPoint)point ref:(NSValue *)ref {
    if (!ref) return;

    if (_paused || !_romReady || _layoutEditing) {
        return;
    }

    PadButton *hitButton = [self padButtonAtPoint:point];
    NSString *hitName = [self resolvedInputNameForButtonName:[self nameForPadButton:hitButton] point:point currentName:nil];
    if (hitName.length > 0) {
        // 批次56：十字方向键锁成整体粘滞目标，滑出按键边界也保持响应
        if (PadNameIsDpadKey(hitName)) {
            _fallbackTargets[ref] = kPadDpadName;
            NSInteger mask = [self dpadMaskForPoint:point];
            if (mask == 0) mask = PadDirMaskForKey(hitName);
            [self applyDpadMask:mask];
            return;
        }
        _fallbackTargets[ref] = hitName;
        [self setPadButtonAppearancePressed:YES forName:hitName];
        [self setHeld:YES forKey:hitName];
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
    if (target.length == 0) return;

    // 批次56：十字方向键按圆心偏移持续算方向，不因滑出边界而抬键
    if ([target isEqualToString:kPadDpadName]) {
        [self applyDpadMask:[self dpadMaskForPoint:point]];
        return;
    }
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

    if ([target isEqualToString:kPadDpadName]) {
        _dpadStickyActive = NO;
        _dpadStickyMask = 0;
        [self applyDpadMask:0];
        return;
    }

    [self setHeld:NO forKey:target];
    [self setPadButtonAppearancePressed:NO forName:target];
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
        if (_dpadStickyActive || _heldKeys.count > 0) {
            _dpadStickyActive = NO;
            _dpadStickyMask = 0;
            [self applyDpadMask:0];
        }
        return;
    }

    NSArray<NSString *> *targets = [_fallbackTargets allValues];
    [_fallbackTargets removeAllObjects];

    for (NSString *target in targets) {
        if ([target isEqualToString:kPadStickName]) {
            _fallbackStickActive = NO;
            [self applyStickMask:0];
        } else if ([target isEqualToString:kPadDpadName]) {
            _dpadStickyActive = NO;
            _dpadStickyMask = 0;
            [self applyDpadMask:0];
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

#pragma mark - 批次56：十字方向键响应区（与摇杆同一套粘滞判定）

/// 十字整体圆心（self.view 坐标系）
- (CGPoint)dpadCrossCenterPoint {
    if (_dpadCrossView && _dpadCrossView.bounds.size.width > 1.0 && _dpadCrossView.superview) {
        UIView *host = _dpadCrossView.superview;
        if (host != self.view) return [host convertPoint:_dpadCrossView.center toView:self.view];
        return _dpadCrossView.center;
    }
    // 兜底：四臂中心均值（十字底板尚未落位时也能算出圆心）
    CGFloat sx = 0.0;
    CGFloat sy = 0.0;
    NSInteger n = 0;
    for (PadButton *button in [self padButtons]) {
        if (!PadNameIsDpadKey([self nameForPadButton:button])) continue;
        UIView *host = button.superview ?: self.view;
        CGPoint c = [host convertPoint:button.center toView:self.view];
        sx += c.x;
        sy += c.y;
        n++;
    }
    if (n == 0) return CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    return CGPointMake(sx / (CGFloat)n, sy / (CGFloat)n);
}

/// 十字外接半边长 = 方向判定半径基准（与可见十字外缘一致）
- (CGFloat)dpadCrossRadius {
    if (_dpadCrossView && _dpadCrossView.bounds.size.width > 1.0) {
        return _dpadCrossView.bounds.size.width * 0.5;
    }
    CGFloat sideW = _btnDpadUp ? _btnDpadUp.bounds.size.width : 0.0;
    if (sideW <= 1.0) sideW = 44.0;
    return sideW;
}

/// 方向判定偏移：按十字半径 1.25 倍归一化，手指划得再远也能立刻换向（与摇杆同构）
- (CGPoint)normalizedDpadOffset:(CGPoint)delta radius:(CGFloat)radius {
    CGFloat limit = radius > 1.0 ? radius * 1.25 : 1.0;
    CGFloat len = sqrt(delta.x * delta.x + delta.y * delta.y);
    if (len <= limit || len < 0.0001) return delta;
    CGFloat k = limit / len;
    return CGPointMake(delta.x * k, delta.y * k);
}

/// 某个触点相对十字圆心的方向位（死区 0.25R，与摇杆完全一致）
- (NSInteger)dpadMaskForPoint:(CGPoint)point {
    CGPoint center = [self dpadCrossCenterPoint];
    CGFloat radius = [self dpadCrossRadius];
    if (radius < 1.0) return 0;
    CGPoint delta = CGPointMake(point.x - center.x, point.y - center.y);
    CGPoint judging = [self normalizedDpadOffset:delta radius:radius];
    return [NESStickView directionMaskForOffset:judging radius:radius];
}

/// 十字起手区：圆心周围约 1.9 倍外接半径内都可起手（与摇杆「一圈外扩容错」同口径），
/// 已锁定的手指走粘滞路径，不再调用此处。
- (BOOL)isPointInDpadZone:(CGPoint)point {
    if (!_dpadMode) return NO;
    if (!_btnDpadUp || _btnDpadUp.hidden || _btnDpadUp.alpha <= 0.01) return NO;
    CGFloat radius = [self dpadCrossRadius];
    if (radius < 8.0) return NO;
    if (self.view.bounds.size.width <= 1.0) return NO;
    CGFloat topGuard = kStickZoneTopGuard;
    if (@available(iOS 11.0, *)) {
        topGuard = MAX(topGuard, self.view.safeAreaInsets.top + 12.0);
    }
    if (point.y < topGuard) return NO;
    CGPoint center = [self dpadCrossCenterPoint];
    CGFloat dx = point.x - center.x;
    CGFloat dy = point.y - center.y;
    CGFloat limit = radius * 1.9;
    if (dx * dx + dy * dy > limit * limit) return NO;
    // 兜底：按键优先，避免外扩区抢走其他按键
    if ([self nameForPadButton:[self padButtonAtPoint:point]].length > 0) return NO;
    return YES;
}

/// 是否已有另一根手指占用十字方向键（同一时刻只允许一根手指操作十字）
- (BOOL)hasActiveDpadRefExcluding:(nullable NSValue *)ref {
    for (NSValue *key in _fallbackTargets) {
        if (ref && key == ref) continue;
        if ([_fallbackTargets[key] isEqualToString:kPadDpadName]) return YES;
    }
    return NO;
}

/// 把「圆心偏移」算出的方向位落到四枚方向键上。
/// 走 setHeld 同一条出口，因此方向合成、底板臂高亮、核心输出与单键点按完全一致。
- (void)applyDpadMask:(NSInteger)mask {
    NSString *names[4] = {@"dpad_up", @"dpad_down", @"dpad_left", @"dpad_right"};
    for (NSInteger i = 0; i < 4; i++) {
        BOOL want = ((mask & PadDirMaskForKey(names[i])) != 0);
        BOOL held = [_heldKeys containsObject:names[i]];
        if (want == held) continue;
        [self setHeld:want forKey:names[i]];
        [self setPadButtonAppearancePressed:want forName:names[i]];
    }
    // 无核心（加载中 / 已释放）时 setHeld 不会触发刷新，这里兜一次，保证底板高亮跟着走
    [self refreshDpadDirectionMask];
}

#pragma mark - 通道 B 实现：全屏权威输入层

- (BOOL)isPointInInteractiveChrome:(CGPoint)point {
    if (_menuButton && !_menuButton.hidden && CGRectContainsPoint(_menuButton.frame, point)) return YES;
    if (_layoutBar && !_layoutBar.hidden && CGRectContainsPoint(_layoutBar.frame, point)) return YES;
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
    // 批次56：本帧十字方向键合成出的方向位（可斜向）与是否仍有手指按在十字上
    NSInteger dpadFrameMask = 0;
    BOOL dpadFrameActive = NO;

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

        // 已锁定为十字方向键的手指：按「圆心 + 偏移」继续算方向，
        // 手指划出按键边界（甚至划出十字外缘）也保持响应，与摇杆判定同一口径
        if ([_fallbackTargets[ref] isEqualToString:kPadDpadName]) {
            dpadFrameMask |= [self dpadMaskForPoint:point];
            dpadFrameActive = YES;
            continue;
        }

        // 起手阶段：菜单键 / 布局工具条 / 底排五图标 / 存档面板区域不放行
        if ([self isPointInInteractiveChrome:point]) {
            [_fallbackTargets removeObjectForKey:ref];
            [_stickOrigins removeObjectForKey:ref];
            continue;
        }

        // 按键优先：命中按键即归按键，避免半屏摇杆区抢走按键
        // 批次50（P4）：触点压在两键中段时按 AB 合成处理
        PadButton *hitPad = [self padButtonAtPoint:point];
        NSString *rawName = [self nameForPadButton:hitPad];
        NSString *buttonName = [self resolvedInputNameForButtonName:rawName
                                                              point:point
                                                        currentName:_fallbackTargets[ref]];
        if (buttonName.length > 0) {
            [_stickOrigins removeObjectForKey:ref];
            // 批次56：十字方向键改为「整体响应区」——命中任一方向臂都锁成同一个十字目标，
            // 之后只按手指相对圆心的偏移算方向，滑出边界不再判为未触摸
            if (PadNameIsDpadKey(buttonName)) {
                if ([self hasActiveDpadRefExcluding:ref]) {
                    // 十字已有一根手指在控方向，第二根手指不参与，避免两指方向互相打架
                    [_fallbackTargets removeObjectForKey:ref];
                    continue;
                }
                _fallbackTargets[ref] = kPadDpadName;
                NSInteger mask = [self dpadMaskForPoint:point];
                // 恰好压在十字中心死区时，至少按命中的那一臂给出方向，避免按了没反应
                if (mask == 0) mask = PadDirMaskForKey(buttonName);
                dpadFrameMask |= mask;
                dpadFrameActive = YES;
                continue;
            }
            _fallbackTargets[ref] = buttonName;
            // 单指合成出来的 AB 与真实 AB 键分开计数：后者要点亮 AB 键自身，
            // 前者只是把 A、B 两键一起按下去。
            NSString *countKey = ([buttonName isEqualToString:@"ab"] && ![rawName isEqualToString:@"ab"]) ? @"absyn" : buttonName;
            counts[countKey] = @(counts[countKey].integerValue + 1);
            continue;
        }

        // 十字响应区：按键框外一圈也可起手（与摇杆「整个圆域 + 外扩容错」同一口径）
        if ([self isPointInDpadZone:point] && ![self hasActiveDpadRefExcluding:ref]) {
            _fallbackTargets[ref] = kPadDpadName;
            [_stickOrigins removeObjectForKey:ref];
            dpadFrameMask |= [self dpadMaskForPoint:point];
            dpadFrameActive = YES;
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

    // 批次56：十字方向键整帧只提交一次合成掩码；手指仍在十字目标上就保持输出，
    // 只有真正抬起（目标被清理）才整体松开，滑出边界不会掉键
    if (dpadFrameActive) {
        _dpadStickyActive = YES;
        if (_dpadStickyMask != dpadFrameMask) {
            _dpadStickyMask = dpadFrameMask;
            [self applyDpadMask:dpadFrameMask];
        }
    } else if (_dpadStickyActive) {
        _dpadStickyActive = NO;
        _dpadStickyMask = 0;
        [self applyDpadMask:0];
    }

    NSArray<PadButton *> *buttons = [self padButtons];
    // 批次55 根因修复：这里原本只提交前 7 键（i < 7），方向键（索引 7~10）的 counts
    // 虽然算出来了却从不写进 _heldKeys，而全屏输入层永远置顶、按键自身收不到触摸，
    // 通道 A 实际不会走，于是十字方向键完全无响应。现改为覆盖全部 11 键。
    for (NSUInteger i = 0; i < buttons.count && i < (NSUInteger)kPadButtonNameCount; i++) {
        NSString *name = kPadButtonNames[i];
        // 批次56：十字方向键改由 applyDpadMask 统一驱动（要支持斜向与滑出边界保持），
        // 本循环若继续按 counts 提交会把它按下的方向立刻清零，因此这里跳过方向键
        if (PadNameIsDpadKey(name)) continue;
        BOOL pressed = counts[name].integerValue > 0;
        // 批次50（P4）：单指合成 AB 时，A、B 两键外观同步点亮（AB 键自身不亮）
        if (!pressed && counts[@"absyn"].integerValue > 0 && ([name isEqualToString:@"a"] || [name isEqualToString:@"b"])) {
            pressed = YES;
        }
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
    PadButton *hitButton = [self padButtonAtPoint:point];
    NSString *buttonName = [self resolvedInputNameForButtonName:[self nameForPadButton:hitButton] point:point currentName:nil];
    if (buttonName.length > 0) {
        // 批次56：十字方向键按整体响应区处理，滑出边界不断开
        if (PadNameIsDpadKey(buttonName) && ![self hasActiveDpadRefExcluding:ref]) {
            _fallbackTargets[ref] = kPadDpadName;
            _dpadStickyActive = YES;
            NSInteger mask = [self dpadMaskForPoint:point];
            if (mask == 0) mask = PadDirMaskForKey(buttonName);
            _dpadStickyMask = mask;
            [self applyDpadMask:mask];
            return;
        }
        _fallbackTargets[ref] = buttonName;
        [self setPadButtonAppearancePressed:YES forName:buttonName];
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

    // 批次56：十字方向键按圆心偏移持续算方向，与摇杆同一口径，滑出边界不断开
    if ([target isEqualToString:kPadDpadName]) {
        NSInteger mask = [self dpadMaskForPoint:point];
        _dpadStickyMask = mask;
        [self applyDpadMask:mask];
        return;
    }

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
    NSString *hitName = [self resolvedInputNameForButtonName:[self nameForPadButton:hit] point:point currentName:target];

    if (hitName.length == 0) {
        [_fallbackTargets removeObjectForKey:ref];
        [self setHeld:NO forKey:target];
        [self setPadButtonAppearancePressed:NO forName:target];
        return;
    }

    if (![hitName isEqualToString:target]) {
        [self setHeld:NO forKey:target];
        [self setPadButtonAppearancePressed:NO forName:target];
        _fallbackTargets[ref] = hitName;
        [self setPadButtonAppearancePressed:YES forName:hitName];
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

    if ([target isEqualToString:kPadDpadName]) {
        _dpadStickyActive = NO;
        _dpadStickyMask = 0;
        [self applyDpadMask:0];
        return;
    }

    [self setHeld:NO forKey:target];
    [self setPadButtonAppearancePressed:NO forName:target];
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

/// 批次50（P0）：暂停收敛的唯一出口。
/// 根因：快捷按键面板（closeQuickPanel）与存档槽（closeSaveSlotsPanel）此前只释放自己的
/// 来源位、不恢复运行；而打开侧走的是 dismissGlassPanelAndResume:NO，玻璃面板来源同时也被释放，
/// 于是 _pauseSources 归零、_paused 仍为 YES，形成"无来源的孤儿暂停"，画面永远停在冻结帧。
/// 这里把"来源位归零 + 无任何浮层"作为恢复条件，任何面板关闭都调它。
- (void)resumeIfNoBlockingPanel {
    if (_layoutEditing) return;
    if (!_romReady) return;
    if (_pauseSources != 0) return;
    if (_glassPanel || _quickPanel || _savePanel || _tunePanel) return;
    if (_paused) [self setPaused:NO];
}

- (void)presentGlassPanel {
    if (!self.view || _glassPanel) return;
    // 批次50（P0）：先自持玻璃面板来源位再收二级面板，避免收敛出口在中间态把游戏放跑一帧
    if (!_paused) [self setPaused:YES];
    [self acquirePauseSource:NESPauseSourceGlassPanel];
    // 批次45：保证任意时刻只有一个浮层窗口——打开玻璃面板前先关掉二级面板
    [self closeQuickPanel];
    [self closeTunePanel];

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
    // 批次46：面板不再停在安全区上方，直接贴住屏幕最下沿把底部安全区一并覆盖，消除底部空置区域。
    // 取负值让面板底边探出屏幕 20pt，把面板自身的两个底部圆角挤出可视区，
    // 否则贴底后会剩下两个圆角小缺口，仍会漏出游戏画面。
    CGFloat bottomInset = -kNESGlassPanelBottomBleed;
    // 批次46：贴底后在内容末尾补一段与安全区同高的留白，使面板整体高度与改动前基本一致
    _glassBottomSafeFill = inset.bottom + 8.0 + kNESGlassPanelBottomBleed;

    // 批次45 二次调整：上方留白放大到原来的 5 倍 = 5 ×（顶部安全区 + 20pt）
    CGFloat topGap = (inset.top + 20.0) * 5.0;
    // 批次46：可用高度不再扣除底部安全区（面板已贴底）
    CGFloat maxPanelH = MAX(240.0, self.view.bounds.size.height - topGap);
    _glassRowScale = 1.0;
    CGFloat panelH = [self buildGlassPanelContentWithWidth:panelW];
    if (panelH > maxPanelH) {
        // 先按比例压缩行距（下限 0.42）；仍放不下则继续降档到 0.34 / 0.28，保证没有任何一行跑出面板底边
        const CGFloat floors[3] = {0.42, 0.34, 0.28};
        for (NSInteger attempt = 0; attempt < 3; attempt++) {
            CGFloat fit = (maxPanelH - 120.0) / MAX(1.0, panelH - 120.0);
            _glassRowScale = MAX(floors[attempt], MIN(1.0, fit));
            panelH = [self buildGlassPanelContentWithWidth:panelW];
            if (panelH <= maxPanelH) break;
        }
    }
    if (panelH > maxPanelH) panelH = maxPanelH;

    [panel presentInView:self.view
                    size:CGSizeMake(panelW, panelH)
             bottomInset:bottomInset
              widthInset:14.0];
    [self refreshGlassPanelDynamicLabels];

    // 批次45：面板弹出后按「是否与面板相交」逐键禁用浮层，并把遮罩 / 面板提到最前
    [self refreshQuickButtonsVisibility];
    [self enforceViewOrder];
}

/// 收起玻璃面板；resume=YES 表示无其他面板来源时恢复运行
- (void)dismissGlassPanelAndResume:(BOOL)resume {
    NESGlassPanelView *panel = _glassPanel;
    _glassPanel = nil;
    _glassOpacityValueLabel = nil;
    _glassSpeedValueLabel = nil;
    [self releasePauseSource:NESPauseSourceGlassPanel];
    if (panel) [panel dismissAnimated:YES completion:nil];
    if (resume) [self resumeIfNoBlockingPanel];
    // 批次45：面板收起后恢复浮层的可点状态
    [self refreshQuickButtonsVisibility];
}

/// 批次44：面板素材取图，日间优先 _day 变体，缺图回退基名
- (UIImage *)glassIconNamed:(NSString *)base {
    if (!base.length) return nil;
    UIImage *image = nil;
    if ([self isDayTheme]) image = [UIImage imageNamed:[base stringByAppendingString:@"_day"]];
    if (!image) image = [UIImage imageNamed:base];
    return image;
}

/// 批次46：把半透明素材图标提升为完全不透明。
/// 素材本身 alpha 普遍只有 3%~20%，即使视图 alpha = 1 在磨砂底上依然发灰看不清；
/// 这里逐像素把 alpha 归一化（阈值以下清零、以上拉满），保留原 RGB 与形状。
- (UIImage *)solidIconNamed:(NSString *)base {
    if (!base.length) return nil;
    UIImage *src = [self glassIconNamed:base];
    if (!src) return nil;

    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%d|%.1f", base, (int)[self isDayTheme], (double)src.scale];
    UIImage *cached = cache[cacheKey];
    if (cached) return cached;

    CGImageRef cg = src.CGImage;
    if (!cg) return src;
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (w == 0 || h == 0) return src;

    size_t bytesPerRow = w * 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:bytesPerRow * h];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, bytesPerRow, space,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) return src;
    CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)w, (CGFloat)h), cg);

    uint8_t *buf = (uint8_t *)pixels.mutableBytes;
    for (size_t i = 0; i < w * h; i++) {
        uint8_t *px = buf + i * 4;
        double a = (double)px[3];
        if (a <= 0.0) continue;
        if (a < 24.0) {
            px[0] = 0; px[1] = 0; px[2] = 0; px[3] = 0;
            continue;
        }
        double na = (a >= 128.0) ? 255.0 : MIN(255.0, 24.0 + a * 2.0);
        double k = na / a;
        for (NSInteger c = 0; c < 3; c++) {
            double v = (double)px[c] * k;
            px[c] = (uint8_t)(v > 255.0 ? 255.0 : v);
        }
        px[3] = (uint8_t)na;
    }

    CGImageRef outImage = CGBitmapContextCreateImage(ctx);
    UIImage *result = outImage ? [UIImage imageWithCGImage:outImage scale:src.scale orientation:src.imageOrientation] : src;
    if (outImage) CGImageRelease(outImage);
    CGContextRelease(ctx);
    if (result) cache[cacheKey] = result;
    return result ?: src;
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
    button.layer.cornerRadius = 15.0;      // 批次45 二次调整：30×30 正方形 → 半径 15，正圆
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = stroke.CGColor;
    button.layer.masksToBounds = YES;

    // 批次46：图标改用完全不透明版本，磨砂底上不再发灰
    UIImageView *iconView = [[UIImageView alloc] initWithImage:[self solidIconNamed:iconName]];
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
    // 批次46：正文字色整体加深、次要文字不再压到 0.60 那么淡（原来在磨砂底上几乎看不清）
    UIColor *textColor = day ? [UIColor colorWithWhite:0.06 alpha:1.0] : [UIColor colorWithWhite:1.0 alpha:1.0];
    UIColor *dimColor = day ? [UIColor colorWithWhite:0.08 alpha:0.88] : [UIColor colorWithWhite:1.0 alpha:0.92];
    UIColor *lineColor = day ? [UIColor colorWithWhite:0.0 alpha:0.10] : [UIColor colorWithWhite:1.0 alpha:0.12];

    // 批次45 二次调整：面板变矮后行距压到 0.42 以下时，内边距同步收紧（18 → 12），避免内容顶到底边
    CGFloat pad = (_glassRowScale < 0.70) ? 12.0 : 18.0;
    CGFloat innerW = MAX(120.0, width - pad * 2.0);
    CGFloat hair = 1.0 / MAX(1.0, [UIScreen mainScreen].scale);
    // 批次44：行距压缩系数。屏幕矮时只压行距，不裁内容（批次45 二次调整：下限放宽到 0.42）
    CGFloat rowScale = MAX(0.42, _glassRowScale);
    CGFloat y = pad;

    // ---- 顶部：重启 / 退出（批次45 二次调整：缩成 30×30 圆钮，集中到右上角）----
    CGFloat topRowH = 30.0;
    CGFloat topBtnSide = 30.0;
    CGFloat topBtnGap = 8.0;
    CGFloat exitX = width - pad - topBtnSide;
    CGFloat restartX = exitX - topBtnGap - topBtnSide;
    UIButton *restart = [self glassIconButtonNamed:@"panel_restart" danger:NO];
    restart.frame = CGRectMake(restartX, y, topBtnSide, topBtnSide);
    [restart addTarget:self action:@selector(glassRestartTapped:) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:restart];

    UIButton *exitGame = [self glassIconButtonNamed:@"panel_exit" danger:YES];
    exitGame.frame = CGRectMake(exitX, y, topBtnSide, topBtnSide);
    [exitGame addTarget:self action:@selector(glassExitTapped:) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:exitGame];
    for (UIButton *topButton in @[restart, exitGame]) {
        UIView *iconView = [topButton viewWithTag:5551];
        iconView.frame = CGRectMake(floor((topButton.bounds.size.width - 18.0) * 0.5),
                                    floor((topButton.bounds.size.height - 18.0) * 0.5),
                                    18.0, 18.0);
        // 批次46：顶部圆钮图标强制完全不透明，在磨砂底上不再发灰
        iconView.alpha = 1.0;
    }
    y += topRowH + 10.0 * rowScale;

    UIView *line1 = [[UIView alloc] initWithFrame:CGRectMake(pad, y, innerW, hair)];
    line1.backgroundColor = lineColor;
    [content addSubview:line1];
    // 批次46：分隔线后留白 16 → 12
    y += 12.0;

    // ---- 按键透明度（无级，下限 kPadOpacityMin）----
    // 批次46：图标与文字行整体压缩（图标 26 → 22、行高 22 → 19），向上让出空间
    CGFloat rowIconSide = 22.0;
    CGFloat labelH = 19.0;
    CGFloat textX = pad + rowIconSide + 10.0;
    CGFloat valueW = floor(innerW * 0.40);

    UIImageView *opIcon = [[UIImageView alloc] initWithImage:[self solidIconNamed:@"panel_opacity"]];
    opIcon.contentMode = UIViewContentModeScaleAspectFit;
    opIcon.userInteractionEnabled = NO;
    opIcon.alpha = 1.0;
    opIcon.frame = CGRectMake(pad, floor(y - 2.0), rowIconSide, rowIconSide);
    [content addSubview:opIcon];

    // 批次46：标题字号 11.5 → 12 且字重 Medium → Semibold，颜色加深（见 textColor / dimColor）
    UILabel *opTitle = [self glassLabelWithText:@"按键透明度" color:dimColor size:12.0 weight:UIFontWeightSemibold];
    opTitle.frame = CGRectMake(textX, y, floor(innerW * 0.52), labelH);
    [content addSubview:opTitle];
    _glassOpacityValueLabel = [self glassLabelWithText:@"" color:textColor size:12.0 weight:UIFontWeightSemibold];
    _glassOpacityValueLabel.textAlignment = NSTextAlignmentRight;
    _glassOpacityValueLabel.frame = CGRectMake(width - pad - valueW, y, valueW, labelH);
    [content addSubview:_glassOpacityValueLabel];
    y += MAX(labelH, rowIconSide) + 4.0 * rowScale;

    // 批次45 三次调整：滑轨缩到行宽 50%、高 30 → 26
    // 批次46：继续缩小到行宽 42%、高 22
    CGFloat sliderW = floor(innerW * 0.42);
    UISlider *opacitySlider = [[UISlider alloc] initWithFrame:CGRectMake(textX, y, sliderW, 22.0)];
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
    // 批次45 三次调整：行后间距 34 → 28
    // 批次46：行后间距 28 → 20（第二行整体上移）
    y += 20.0 + 4.0 * rowScale;

    // ---- 游戏速度（8 档，带进度刻度）----
    UIImageView *speedIcon = [[UIImageView alloc] initWithImage:[self solidIconNamed:@"panel_speed"]];
    speedIcon.contentMode = UIViewContentModeScaleAspectFit;
    speedIcon.userInteractionEnabled = NO;
    speedIcon.alpha = 1.0;
    speedIcon.frame = CGRectMake(pad, floor(y - 2.0), rowIconSide, rowIconSide);
    [content addSubview:speedIcon];

    UILabel *speedTitle = [self glassLabelWithText:@"游戏速度" color:dimColor size:12.0 weight:UIFontWeightSemibold];
    speedTitle.frame = CGRectMake(textX, y, floor(innerW * 0.46), labelH);
    [content addSubview:speedTitle];
    _glassSpeedValueLabel = [self glassLabelWithText:@"" color:textColor size:12.0 weight:UIFontWeightSemibold];
    _glassSpeedValueLabel.textAlignment = NSTextAlignmentRight;
    _glassSpeedValueLabel.frame = CGRectMake(width - pad - valueW, y, valueW, labelH);
    [content addSubview:_glassSpeedValueLabel];
    y += MAX(labelH, rowIconSide) + 4.0 * rowScale;

    NSInteger speedIdx = _speedIndex;
    if (speedIdx < 0) speedIdx = 0;
    if (speedIdx > 7) speedIdx = 7;
    UISlider *speedSlider = [[UISlider alloc] initWithFrame:CGRectMake(textX, y, sliderW, 22.0)];
    speedSlider.minimumValue = 0.0f;
    speedSlider.maximumValue = 7.0f;
    speedSlider.value = (float)speedIdx;
    speedSlider.tag = 902;
    [speedSlider setThumbImage:thumb forState:UIControlStateNormal];
    [speedSlider setThumbImage:thumb forState:UIControlStateHighlighted];
    [speedSlider addTarget:self action:@selector(glassSpeedChanged:) forControlEvents:UIControlEventValueChanged];
    [content addSubview:speedSlider];
    // 批次45 三次调整：行后间距 32 → 26
    // 批次46：再收到 18，让刻度与下方五模块整体上移
    y += 18.0 + 3.0 * rowScale;

    CGFloat tickTrack = MAX(1.0, sliderW - 24.0);
    CGFloat tickOrigin = textX + 12.0;
    for (NSInteger i = 0; i < 8; i++) {
        CGFloat tx = tickOrigin + tickTrack * (CGFloat)i / 7.0;
        CGFloat th = (i == 0 || i == 7) ? 9.0 : 5.0;
        UIView *tick = [[UIView alloc] initWithFrame:CGRectMake(floor(tx), y, 1.0, th)];
        tick.backgroundColor = (i == speedIdx) ? textColor : lineColor;
        [content addSubview:tick];
    }
    // 批次46：刻度后留白 12 + 14 → 9 + 9
    y += 9.0 + 9.0 * rowScale;

    UIView *line2 = [[UIView alloc] initWithFrame:CGRectMake(pad, y, innerW, hair)];
    line2.backgroundColor = lineColor;
    [content addSubview:line2];
    // 批次46：第二条分隔线下留白 14 → 10（五模块继续上移）
    y += 10.0 * rowScale;

    // ---- 下部：存档槽 / 摇杆·按键 / 快捷按键 / 按键位置 / 按键大小 ----
    // 批次四十三：原「自动存档」已迁到设置页，本位置改为「摇杆/按键」方向控制切换
    // 批次44：图标在上、中文在下（与底排纯图标相反）；功能绑定保持原样，一项不丢
    NSArray<NSString *> *titles = @[@"存档槽", @"摇杆/按键", @"快捷按键", @"按键位置", @"按键大小"];
    // 批次四十三：第二格图标随档位换图——摇杆档画摇杆，按键档画十字键
    NSArray<NSString *> *iconNames = @[@"panel2_slots", (_dpadMode ? @"panel2_dpad" : @"panel2_stick"),
                                       @"panel2_quickkeys", @"panel2_padpos", @"panel2_padsize"];
    // 批次45 三次调整：五模块行高 62 → 56
    // 批次46：继续压到 52，做面板内部压缩
    CGFloat optionH = 52.0;
    CGFloat itemW = floor(innerW / (CGFloat)titles.count);
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        PadToolButton *button = [[PadToolButton alloc] initWithFrame:CGRectZero];
        button.tag = 100 + i;
        [button setImage:[self solidIconNamed:iconNames[(NSUInteger)i]] forState:UIControlStateNormal];
        button.imageView.contentMode = UIViewContentModeScaleAspectFit;
        button.iconRatio = 0.5;                 // 图标占上 3/4 区域的一半，约 24pt
        button.captionText = titles[(NSUInteger)i];
        button.captionColor = textColor;
        button.accessibilityLabel = titles[(NSUInteger)i];
        // 批次46：五模块图标与文案一律完全不透明
        button.imageView.alpha = 1.0;
        [button addTarget:self action:@selector(glassOptionTapped:) forControlEvents:UIControlEventTouchUpInside];
        button.frame = CGRectMake(floor(pad + itemW * (CGFloat)i), y, floor(itemW), optionH);
        // 批次四十三：本格已改为「摇杆/按键」切换，不再是开关态，去掉原自动存档的红色描边
        button.dangerStroke = NO;
        [content addSubview:button];
    }
    // 批次46：底部内边距由 24 收到 10（五模块贴近底沿），随后补一段与安全区同高的留白，
    // 使面板贴到屏幕最下沿后整体高度基本不变
    y += optionH + MAX(10.0, pad * 0.7);
    if (_glassBottomSafeFill > 0.0) y += _glassBottomSafeFill;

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

/// 批次45 二次调整：二级面板（存档槽 / 快捷按键 / 按键大小）统一磨砂玻璃底
/// 比主玻璃面板更透：系统超薄材质模糊铺满整块，不叠任何不透明实心底，只加 5% 极淡叠色提层次
- (UIVisualEffectView *)applyFrostedChromeToPanel:(UIView *)panel {
    return [self applyFrostedChromeToPanel:panel forceDark:NO];
}

/// 批次三十：文字固定为白色的面板（存档槽 / 按键透明度 / 按键显示 / 变速），
/// 磨砂底必须走深色口径，日间也不换白纱，否则白字看不清
- (UIVisualEffectView *)applyFrostedChromeToPanel:(UIView *)panel forceDark:(BOOL)forceDark {
    if (!panel) return nil;
    BOOL day = forceDark ? NO : [self isDayTheme];

    UIBlurEffect *effect = nil;
    if (@available(iOS 13.0, *)) {
        effect = [UIBlurEffect effectWithStyle:(day ? UIBlurEffectStyleSystemUltraThinMaterialLight
                                                   : UIBlurEffectStyleSystemUltraThinMaterialDark)];
    } else {
        effect = [UIBlurEffect effectWithStyle:(day ? UIBlurEffectStyleLight : UIBlurEffectStyleDark)];
    }
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:effect];
    blur.frame = panel.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blur.userInteractionEnabled = NO;
    blur.tag = 9872;
    // 批次50（P2）：模糊层关闭（alpha 归 0），二级面板与主菜单同口径改为纯实心
    blur.alpha = kNESGlassFrostAlpha;
    [panel insertSubview:blur atIndex:0];

    UIView *tint = [[UIView alloc] initWithFrame:panel.bounds];
    // 批次50（P2）：极淡叠色 0.05 → 实心。
    // 面板自带的底色若是接近不透明（存档槽 / 按键大小 = 白0.10 alpha0.97），直接沿用它，
    // 不再叠 tint——这些面板的文字是固定白色，换成浅色实心底会看不清。
    // 只有原底色本身是半透明的面板（快捷按键），才由 tint 提供纯实心底色。
    UIColor *base = panel.backgroundColor;
    CGFloat baseAlpha = 0.0;
    if (base) [base getWhite:NULL alpha:&baseAlpha];
    BOOL hasSolidBase = (baseAlpha >= 0.90);
    // 批次三十四：叠色取 1.3.10 原值（0.34/0.30）的 0.6 倍 → 0.19/0.17。
    // 实心底面板本身不透明，额外叠一层 0.13 的暗纱压住白字对比度。
    tint.backgroundColor = hasSolidBase ? [UIColor colorWithWhite:0.0 alpha:0.13]
                                        : (day ? [UIColor colorWithWhite:0.96 alpha:0.19]
                                               : [UIColor colorWithWhite:0.12 alpha:0.17]);
    tint.userInteractionEnabled = NO;
    tint.tag = 9873;
    tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [panel insertSubview:tint aboveSubview:blur];

    panel.backgroundColor = [UIColor clearColor];
    panel.opaque = NO;
    panel.layer.cornerRadius = 14.0;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = (day ? [UIColor colorWithWhite:0.0 alpha:0.18]
                                   : [UIColor colorWithWhite:1.0 alpha:0.22]).CGColor;
    NESApplyTextShadowToLabels(panel);
    return blur;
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
    // 批次五十六：双人模式只有房主可调速，玩家2恢复滑杆原值并提示（节流防拖动刷屏）
    if ([self isLANGuest]) {
        slider.value = (float)_speedIndex;
        CFTimeInterval nowTip = CACurrentMediaTime();
        if (nowTip - _lastGuestSpeedTipTime > 2.0) {
            _lastGuestSpeedTipTime = nowTip;
            [self flashTip:@"双人模式由房主调速" resumeAfter:NO];
        }
        [self refreshGlassPanelDynamicLabels];
        return;
    }
    NSInteger idx = (NSInteger)floor((double)slider.value + 0.5);
    if (idx < 0) idx = 0;
    if (idx > 7) idx = 7;
    slider.value = (float)idx;
    if (idx != _speedIndex) [self setSpeedIndex:idx announce:NO];   // 房主在 setSpeedIndex 内广播
    [self refreshGlassPanelDynamicLabels];
}

- (void)glassRestartTapped:(UIButton *)sender {
    [self dismissGlassPanelAndResume:NO];
    // 批次五十六：联机复位不再本地 reset，请求协议层定帧后双方经 onRoundWillStart 同帧复位；
    // 保持暂停等 round 开始统一解除，避免先恢复旧局再被复位
    if ([self isLANConnected]) {
        _pauseSources = NESPauseSourceNone;
        [[NESLANSession sharedSession] requestReset];
        [self flashTip:@"已请求双方同步复位" resumeAfter:NO];
        return;
    }
    if (_core) [_core reset];
    _frameCount = 0;
    _simFrameCount = 0;
    _liveLocalMask = 0;
    [self releaseAllPadButtons];
    _pauseSources = NESPauseSourceNone;
    [self setPaused:NO];
}

- (void)glassExitTapped:(UIButton *)sender {
    if (_exitingPlayer) return;
    NESLANSession *lan = [NESLANSession sharedSession];
    if (!lan.isConnected) {
        [self dismissGlassPanelAndResume:NO];
        [self beginExitWithLANAction:nil];
        return;
    }
    if (lan.role == NESLANRoleGuest) {
        // 批次五十六：玩家2退出只回大厅，不拆房
        [self dismissGlassPanelAndResume:NO];
        [self beginExitWithLANAction:^(NESLANSession *session) {
            [session backToLobby];
        }];
        return;
    }
    // 批次五十六：房主退出二选一——回大厅换游戏（保留房间）/ 解散房间；取消则留在玻璃面板
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"退出双人游戏"
                         message:@"回大厅换游戏将保留房间；解散房间将结束本次联机。"
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak PlayViewController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"回大厅换游戏" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        [s dismissGlassPanelAndResume:NO];
        [s beginExitWithLANAction:^(NESLANSession *session) {
            [session backToLobby];
        }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"解散房间" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        [s dismissGlassPanelAndResume:NO];
        [s beginExitWithLANAction:^(NESLANSession *session) {
            [session dissolveRoom];
        }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentSheet:alert attempt:0];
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
            // 批次四十三：摇杆 / 十字方向键原地切换（自动存档已迁到设置页），面板不关
            [self setDpadMode:!_dpadMode];
            if ([sender isKindOfClass:[PadToolButton class]]) {
                ((PadToolButton *)sender).dangerStroke = NO;
                sender.alpha = 1.0;
            }
            [self refreshGlassPanelOptionIcon];
            [self flashTip:(_dpadMode ? @"已切到十字方向键" : @"已切到摇杆") resumeAfter:NO];
            break;
        case 2:
            // 批次45：打开二级面板前先收起玻璃面板（不恢复运行，由二级面板接管暂停）
            [self dismissGlassPanelAndResume:NO];
            [self closeQuickPanel];
            [self showQuickButtonsPanel];
            break;
        case 3:
            [self dismissGlassPanelAndResume:NO];
            [self closeQuickPanel];
            [self showPadLayoutPanel];
            break;
        case 4:
            [self dismissGlassPanelAndResume:NO];
            [self closeQuickPanel];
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
        // 批次45 二次调整：菜单按钮已下线，改为屏幕正中心 1×1pt 锚点弹出
        BOOL menuAnchorUsable = (_menuButton != nil && !_menuButton.hidden && _menuButton.window != nil);
        if (menuAnchorUsable) {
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

    // 批次四十三：自动存档开关已迁到设置页，本弹窗同位置改为「摇杆 / 按键」方向控制切换
    NSString *dpadTitle = _dpadMode ? @"方向控制：十字方向键" : @"方向控制：摇杆";
    [sheet addAction:[UIAlertAction actionWithTitle:dpadTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        [s setDpadMode:!s->_dpadMode];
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
        // 批次五十六：与玻璃面板复位同一入口，联机走同步复位不本地 reset
        [s glassRestartTapped:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"返回游戏列表"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        // 批次五十六：与玻璃面板退出同一入口，联机先通知对方（回大厅/解散）再退出
        [s glassExitTapped:nil];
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
    // 批次五十六：自动槽按当前模式分流，手动槽共享
    NSString *slotKind = slot < 0 ? @"auto" : [NSString stringWithFormat:@"slot%ld", (long)(slot + 1)];
    NSString *path = slot < 0 ? [self currentAutoStatePath] : [self statePathForSlot:slot];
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
            [s performLoadForSlotKind:slotKind path:path fromPanel:NO];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"保存到此槽"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        [s confirmOverwriteIfNeededForSlotKind:slotKind path:path completion:^{
            BOOL ok = [s performSaveForSlotKind:slotKind path:path];
            [s saveBattery];
            [s flashTip:(ok ? ([s isLANGuest] ? @"已请求房主同步存档" : @"已保存到该槽位")
                             : @"保存失败") resumeAfter:YES];
        }];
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
    // v1.6.16 拆行：每行固定对应自己的文件，手动槽共享
    if (tag == kSaveAuto1PTag) return [self autoStatePath];
    if (tag == kSaveAuto2PTag) return [self doubleAutoStatePath];
    if (tag == kSaveQuick1PTag) return [self quickStatePath];
    if (tag == kSaveQuick2PTag) return [self doubleQuickStatePath];
    if (tag == kSaveQuickTag) return [self currentQuickStatePath];
    if (tag <= 0) return [self currentAutoStatePath];
    return [self statePathForSlot:tag - 1];
}

/// 批次五十六：模式徽标——代码矢量绘制玻璃胶囊（单人蓝 1P / 双人红 2P，小人剪影 + 文字），日夜适配
- (UIView *)modeBadgeViewDouble:(BOOL)isDouble day:(BOOL)day frame:(CGRect)frame {
    UIView *badge = [[UIView alloc] initWithFrame:frame];
    UIColor *accent = isDouble
        ? [UIColor colorWithRed:0.90 green:0.22 blue:0.25 alpha:1.0]
        : [UIColor colorWithRed:0.16 green:0.48 blue:1.00 alpha:1.0];
    badge.backgroundColor = [accent colorWithAlphaComponent:(day ? 0.14 : 0.26)];
    badge.layer.cornerRadius = frame.size.height * 0.5;
    badge.layer.borderWidth = 1.0;
    badge.layer.borderColor = [accent colorWithAlphaComponent:(day ? 0.65 : 0.85)].CGColor;
    badge.userInteractionEnabled = NO;

    UIColor *fg = day ? [accent colorWithAlphaComponent:0.95]
                      : [UIColor colorWithWhite:1.0 alpha:0.96];
    UIImage *icon = nil;
    if (@available(iOS 13.0, *)) {
        icon = [UIImage systemImageNamed:(isDouble ? @"person.2.fill" : @"person.fill")];
    }
    CGFloat labelX = 4.0;
    if (icon) {
        UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
        iconView.tintColor = fg;
        iconView.contentMode = UIViewContentModeScaleAspectFit;
        CGFloat iconW = isDouble ? 18.0 : 12.0;
        iconView.frame = CGRectMake(6.0, floor((frame.size.height - 12.0) * 0.5), iconW, 12.0);
        [badge addSubview:iconView];
        labelX = 6.0 + iconW + 2.0;
    }
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(labelX, 0,
                                                               frame.size.width - labelX - 3.0,
                                                               frame.size.height)];
    label.text = isDouble ? @"2P" : @"1P";
    label.textColor = fg;
    label.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    label.textAlignment = icon ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    [badge addSubview:label];
    return badge;
}

/// 批次50（P0）：只移除存档面板视图，不触碰暂停来源位（重建面板时用，避免中间态误恢复）
- (void)removeSavePanelView {
    if (_savePanel) {
        [_savePanel removeFromSuperview];
        _savePanel = nil;
    }
}

- (void)closeSaveSlotsPanel {
    // 批次十九：存档槽是独立出口，关闭时释放自己的暂停来源位；
    // 批次50（P0）：再走统一收敛出口，否则关掉面板后游戏仍停在冻结帧
    [self removeSavePanelView];
    [self releasePauseSource:NESPauseSourceSlotPanel];
    [self resumeIfNoBlockingPanel];
}

- (void)showSaveSlotsPanel {
    [self showSaveSlotsPanelPreferRead:NO];
}

- (void)showSaveSlotsPanelPreferRead:(BOOL)preferRead {
    // 批次50（P0）：重建面板只清旧视图，来源位先自持再置暂停，避免中间态把游戏放跑一帧
    [self removeSavePanelView];
    if (!_paused) [self setPaused:YES];

    CGRect viewBounds = self.view.bounds;
    CGFloat W = viewBounds.size.width;
    CGFloat H = viewBounds.size.height;
    if (W < 10.0 || H < 10.0) return;

    // 批次十九：存档槽自持暂停来源位（玻璃面板已收回时仍保持暂停）
    [self acquirePauseSource:NESPauseSourceSlotPanel];

    NSInteger rows = kSaveSlotCount + 4;   // v1.6.16 单双人自动/快速拆行共 9 行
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
    panel.backgroundColor = [UIColor colorWithRed:0.07 green:0.07 blue:0.10 alpha:0.96]; // Build97 存档槽不透明黑底可见
    panel.layer.cornerRadius = 16.0; panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    [self.view addSubview:panel];
    // 批次45 二次调整：存档槽面板改磨砂超薄玻璃（比主玻璃面板更透），只留 3%~6% 极淡叠色
    BOOL day = NO; panel.opaque = YES; panel.layer.masksToBounds = YES; // Build97 不叠磨砂透明层
    _savePanel = panel;

    // 标题条：FC 红（半透明薄染，不做不透明色块）
    UIView *titleBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, panelW, headerH)];
    titleBar.backgroundColor = [UIColor colorWithRed:0.760 green:0.118 blue:0.157 alpha:0.85];
    titleBar.layer.cornerRadius = 14.0;
    [panel addSubview:titleBar];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 0, panelW - 32.0, headerH)];
    // 批次五十六：标题标注当前模式（自动/快速槽已按模式拆分，手动槽共享靠徽标区分）
    title.text = [NSString stringWithFormat:@"存档槽（%@）· %@",
                  [self isDoubleModeGame] ? @"双人" : @"单人",
                  preferRead ? @"点「读」载入存档" : @"点「存」保存进度"];
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.97]; title.shadowColor=[UIColor blackColor]; title.shadowOffset=CGSizeMake(0,1);
    title.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    [titleBar addSubview:title];

    CGFloat nameW = floor(panelW * 0.20);
    CGFloat buttonW = 54.0;
    CGFloat buttonH = MAX(22.0, rowH - 10.0);
    CGFloat pad = 14.0;
    CGFloat storeX = panelW - pad - buttonW;
    CGFloat readX = storeX - 8.0 - buttonW;
    // 批次五十六：名称与时间之间留模式徽标位（玻璃胶囊 1P/2P）
    CGFloat badgeW = 54.0;
    CGFloat badgeX = pad + nameW + 6.0;
    CGFloat timeX = badgeX + badgeW + 8.0;
    CGFloat timeW = MAX(60.0, readX - 8.0 - timeX);

    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSInteger i = 0; i < rows; i++) {
        BOOL isManual = (i < kSaveSlotCount);
        BOOL isAuto = (i == kSaveSlotCount || i == kSaveSlotCount + 1);
        BOOL isQuick = (i >= kSaveSlotCount + 2);
        BOOL rowDouble = (i == kSaveSlotCount + 1 || i == kSaveSlotCount + 3);
        NSInteger tag = isManual ? (i + 1)
                        : (i == kSaveSlotCount ? kSaveAuto1PTag
                        : (i == kSaveSlotCount + 1 ? kSaveAuto2PTag
                        : (i == kSaveSlotCount + 2 ? kSaveQuick1PTag : kSaveQuick2PTag)));
        NSString *path = [self savePanelPathForTag:tag];
        BOOL modeMismatch = !isManual && (rowDouble != [self isDoubleModeGame]);
        BOOL exists = path.length > 0 && [fm fileExistsAtPath:path];
        CGFloat rowY = headerH + rowH * (CGFloat)i;

        UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, rowY, panelW, rowH)];
        // 批次45 二次调整：行底色改极淡半透明叠色（夜间 3% 白 / 日间 3% 黑）
        row.backgroundColor = (i % 2 == 0) ? [UIColor colorWithWhite:1.0 alpha:0.10] : [UIColor colorWithWhite:1.0 alpha:0.04];
        [panel addSubview:row];

        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(pad, 0, nameW, rowH)];
        name.text = isManual ? [NSString stringWithFormat:@"槽 %ld", (long)(i + 1)]
                    : (isAuto ? (rowDouble ? @"双人自动" : @"单人自动")
                              : (rowDouble ? @"双人快速" : @"单人快速"));
        name.textColor = exists ? [UIColor colorWithWhite:1.0 alpha:0.97] : [UIColor colorWithWhite:1.0 alpha:0.72];
        name.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [row addSubview:name];

        // 批次五十六：模式徽标 + 游戏名/时间/帧号（元数据缺失的旧槽默认单人、只显示时间）
        NSDictionary *meta = exists ? [self metadataForStatePath:path] : nil;
        BOOL badgeDouble = isManual
            ? (exists && [[self modeForStatePath:path metadata:meta] isEqualToString:@"double"])
            : rowDouble;
        if (exists || isAuto || isQuick) {
            CGFloat badgeH = MIN(20.0, MAX(16.0, rowH - 12.0));
            UIView *badge = [self modeBadgeViewDouble:badgeDouble day:day
                                                frame:CGRectMake(badgeX, floor((rowH - badgeH) * 0.5), badgeW, badgeH)];
            if (!exists) badge.alpha = 0.45;
            [row addSubview:badge];
        }

        UILabel *time = [[UILabel alloc] initWithFrame:CGRectMake(timeX, 0, timeW, rowH)];
        if (exists) {
            NSString *gameTitle = [meta[@"gameTitle"] isKindOfClass:[NSString class]] && [meta[@"gameTitle"] length] > 0
                ? meta[@"gameTitle"] : (self.romTitle.length > 0 ? self.romTitle : @"");
            NSNumber *metaFrame = [meta[@"frame"] isKindOfClass:[NSNumber class]] ? meta[@"frame"] : nil;
            NSMutableString *detail = [NSMutableString string];
            if (gameTitle.length > 0) [detail appendFormat:@"%@ · ", gameTitle];
            [detail appendString:[self describeTimeForPath:path]];
            if (metaFrame && metaFrame.unsignedLongLongValue > 0) {
                [detail appendFormat:@" · %llu帧", metaFrame.unsignedLongLongValue];
            }
            time.text = detail;
        } else {
            time.text = @"空";
        }
        time.lineBreakMode = NSLineBreakByTruncatingTail;
        time.adjustsFontSizeToFitWidth = YES;
        time.minimumScaleFactor = 0.7;
        time.textColor = exists
            ? [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:0.95]
            : [UIColor colorWithWhite:1.0 alpha:0.65];
        time.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightMedium];
        [row addSubview:time];

        UIButton *read = [UIButton buttonWithType:UIButtonTypeCustom];
        read.frame = CGRectMake(readX, floor((rowH - buttonH) * 0.5), buttonW, buttonH);
        read.tag = tag;
        [read setTitle:@"读" forState:UIControlStateNormal];
        [read setTitleColor:[UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:1.0] forState:UIControlStateNormal];
        [read setTitleColor:(day ? [UIColor colorWithWhite:0.0 alpha:0.30] : [UIColor colorWithWhite:1.0 alpha:0.35])
                   forState:UIControlStateDisabled];
        read.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
        read.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        read.layer.cornerRadius = 8.0;
        read.layer.borderWidth = 1.0;
        read.layer.borderColor = [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:0.70].CGColor;
        read.enabled = exists;
        if (modeMismatch) { row.alpha = 0.55; }
        [read addTarget:self action:@selector(savePanelReadTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:read];

        UIButton *store = [UIButton buttonWithType:UIButtonTypeCustom];
        store.frame = CGRectMake(storeX, floor((rowH - buttonH) * 0.5), buttonW, buttonH);
        store.tag = tag;
        [store setTitle:@"存" forState:UIControlStateNormal];
        [store setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.97] forState:UIControlStateNormal];
        [store setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.40] forState:UIControlStateDisabled];
        store.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
        // 批次45 二次调整：存键也降为半透明，不出现不透明深色块
        store.backgroundColor = [UIColor colorWithRed:0.760 green:0.118 blue:0.157 alpha:0.80];
        store.layer.cornerRadius = 8.0;
        store.enabled = _romReady;
        [store addTarget:self action:@selector(savePanelWriteTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:store];

        UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(pad, rowH - 0.5, panelW - pad * 2.0, 0.5)];
        sep.backgroundColor = day ? [UIColor colorWithWhite:0.0 alpha:0.08] : [UIColor colorWithWhite:1.0 alpha:0.10];
        [row addSubview:sep];
    }

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(floor((panelW - 96.0) * 0.5), panelH - footerH + 6.0, 96.0, footerH - 14.0);
    [close setTitle:@"返回游戏" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.97]
                forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    close.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    close.layer.cornerRadius = 9.0;
    close.layer.borderWidth = 1.0;
    close.layer.borderColor = (day ? [UIColor colorWithWhite:0.0 alpha:0.18]
                                   : [UIColor colorWithWhite:1.0 alpha:0.22]).CGColor;
    [close addTarget:self action:@selector(savePanelCloseTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];
}

- (void)savePanelReadTapped:(UIButton *)sender {
    NSInteger mode = [self savePanelModeForTag:sender.tag];
    if (mode >= 0 && ((mode == 1) != [self isDoubleModeGame])) {
        [self flashTip:(mode == 1 ? @"这是双人存档，请在双人模式读取" : @"这是单人存档，请在单人模式读取")
           resumeAfter:NO];
        return;
    }
    NSString *path = [self savePanelPathForTag:sender.tag];
    [self performLoadForSlotKind:[self slotKindForSavePanelTag:sender.tag] path:path fromPanel:YES];
}

- (void)savePanelWriteTapped:(UIButton *)sender {
    NSInteger mode = [self savePanelModeForTag:sender.tag];
    if (mode >= 0 && ((mode == 1) != [self isDoubleModeGame])) {
        [self flashTip:(mode == 1 ? @"双人槽请在双人模式保存" : @"单人槽请在单人模式保存")
           resumeAfter:NO];
        return;
    }
    NSString *path = [self savePanelPathForTag:sender.tag];
    NSString *slotKind = [self slotKindForSavePanelTag:sender.tag];
    __weak PlayViewController *weakSelf = self;
    // 批次五十六：共享手动槽跨模式覆盖先二次确认；双人存档房主快照同步/玩家2请求房主
    [self confirmOverwriteIfNeededForSlotKind:slotKind path:path completion:^{
        __strong PlayViewController *s = weakSelf;
        if (!s) return;
        BOOL ok = [s performSaveForSlotKind:slotKind path:path];
        [s saveBattery];
        if (!ok) {
            [s flashTip:@"保存失败" resumeAfter:NO];
            return;
        }
        // 批次十九：存盘后直接收面板并恢复运行（不再重建刷新行）
        [s closeSaveSlotsPanel];
        [s flashTip:([s isLANGuest] ? @"已请求房主同步存档" : @"已保存") resumeAfter:YES];
    }];
}

- (void)savePanelCloseTapped:(UIButton *)sender {
    // 批次五十六：双人读档等待对方 ack 时不关面板恢复，避免双方帧号先跑开再载入
    if (_pendingLoadStage != 0) {
        [self flashTip:@"正在同步读档，请稍候" resumeAfter:NO];
        return;
    }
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
    if (index < 0 || index >= kPadControlCount || index >= (NSInteger)controls.count) return;

    UIView *control = controls[(NSUInteger)index];
    CGSize containerSize = self.view.bounds.size;
    if (containerSize.width <= 0.0 || containerSize.height <= 0.0) return;

    CGFloat nx = control.center.x / containerSize.width;
    CGFloat ny = control.center.y / containerSize.height;
    nx = MAX(0.02, MIN(0.98, nx));
    ny = MAX(0.02, MIN(0.98, ny));

    NSString *name = kPadControlNames[index];

    // 批次54：十字四向键共用一个整体中心——拖任何一条臂都按整块平移保存，
    // 旧版逐键存的位置（dpad_up 等）一并作废，否则旧数据会把十字拆回四块。
    if (PadNameIsDpadKey(name)) {
        NSDictionary<NSString *, NSArray<NSNumber *> *> *offsets = @{
            @"dpad_up":    @[@0.0, @(-_dpadKeyOffset)],
            @"dpad_down":  @[@0.0, @(_dpadKeyOffset)],
            @"dpad_left":  @[@(-_dpadKeyOffset), @0.0],
            @"dpad_right": @[@(_dpadKeyOffset), @0.0]
        };
        NSArray<NSNumber *> *off = offsets[name];
        CGPoint cross = control.center;
        if (off.count == 2) {
            cross.x -= off[0].doubleValue;
            cross.y -= off[1].doubleValue;
        }
        CGFloat cnx = MAX(0.02, MIN(0.98, cross.x / containerSize.width));
        CGFloat cny = MAX(0.02, MIN(0.98, cross.y / containerSize.height));
        _customCenters[kPadDpadCenterKey] = [NSValue valueWithCGPoint:CGPointMake(cnx, cny)];
        for (NSString *stale in offsets) [_customCenters removeObjectForKey:stale];

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSMutableDictionary *layout = [NSMutableDictionary dictionary];
        NSDictionary *savedLayout = [defaults dictionaryForKey:kPrefPadLayout];
        if ([savedLayout isKindOfClass:[NSDictionary class]]) [layout addEntriesFromDictionary:savedLayout];
        for (NSString *stale in offsets) [layout removeObjectForKey:stale];
        layout[kPadDpadCenterKey] = [NSString stringWithFormat:@"%.4f,%.4f", cnx, cny];
        [defaults setObject:layout forKey:kPrefPadLayout];
        [defaults synchronize];
        [self layoutPadControls];
        return;
    }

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
    // 批次55：十字整体由底板画一个居中虚线框，四块命中块不再各画虚线（避免偏心黄线）
    _dpadCrossView.editingLayout = YES;
    _dpadCrossView.selectedInEditing = NO;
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
    [self flashTip:@"拖动摇杆 / 方向键或按键调整位置（只改位置，大小请用菜单「按键大小」）" resumeAfter:NO];
}

- (void)exitLayoutEditMode {
    if (!_layoutEditing) return;

    _layoutEditing = NO;
    _selectedPadIndex = NSNotFound;

    _stick.editingLayout = NO;
    _stick.selectedInEditing = NO;
    _dpadCrossView.editingLayout = NO;
    _dpadCrossView.selectedInEditing = NO;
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
    tip.text = @"拖动摇杆 / 方向键或按键调整位置（只改位置，大小请用菜单「按键大小」）";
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
    if (index < 0 || index >= kPadControlCount || index >= (NSInteger)controls.count) return;

    _selectedPadIndex = index;

    _stick.selectedInEditing = (index == 0);
    // 批次55：选中十字里任何一条臂，都按"整块十字"高亮底板外框，四臂不再各自高亮
    BOOL dpadSelected = (index >= 8 && index <= 11);
    _dpadCrossView.selectedInEditing = dpadSelected;
    NSArray<PadButton *> *buttons = [self padButtons];
    for (NSUInteger i = 0; i < buttons.count; i++) {
        BOOL sel = ((NSInteger)i + 1 == index);
        if (dpadSelected && PadNameIsDpadKey(kPadButtonNames[i])) sel = NO;
        buttons[i].selectedInEditing = sel;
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
    // 批次五十六：摇杆单键大小变动同样清归一化半径
    if ([name isEqualToString:kPadStickName]) [self clearStickRadiusNormalizedAndPersist];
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
    _dpadCrossView.selectedInEditing = NO;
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

    // 批次五十六：双人调速只有房主可发起（所有入口统一在此拦截，玩家2应用远端档位豁免）
    if ([self isLANGuest] && !_applyingRemoteSpeed) {
        CFTimeInterval nowTip = CACurrentMediaTime();
        if (nowTip - _lastGuestSpeedTipTime > 2.0) {
            _lastGuestSpeedTipTime = nowTip;
            [self flashTip:@"双人模式由房主调速" resumeAfter:NO];
        }
        [self refreshGlassPanelDynamicLabels];
        [self refreshTunePanelLabels];
        return;
    }

    _speedIndex = index;
    _speedAcc = 0.0;
    _lastPresentTime = CACurrentMediaTime();

    // 玩家2应用房主档位时不覆盖自己的单人倍速偏好
    if (!_applyingRemoteSpeed) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setInteger:index forKey:kPrefSpeedIndex];
        [defaults synchronize];
    }

    [_core setPlaybackSpeed:[self currentSpeed]];

    // 批次五十六：房主调速广播给玩家2
    if ([self isLANHost] && !_applyingRemoteSpeed) {
        [[NESLANSession sharedSession] notifySpeedIndex:index];
    }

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
    if ([self isLANGuest]) {
        // 批次五十六：玩家2恢复滑杆原值（setSpeedIndex 内会提示）
        [self setSpeedIndex:best announce:NO];
        slider.value = (float)[self currentSpeed];
        best = _speedIndex;
    } else if (best != _speedIndex) {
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
    if (_dpadCrossView) _dpadCrossView.alpha = v;
    for (PadButton *b in [self padButtons]) b.alpha = v;
    // 批次45：底排已废弃，透明度只作用于摇杆 / 手柄键 / 浮层快键
    // 批次46：左上（快进 / 静音）、右上（快速读档 / 快速存档）、底排 SELECT / START 这六颗锚点键不响应整体透明度，恒为 1.0
    // 批次51：浮层七颗快键全部不响应整体透明度（菜单键被漏掉是上一版 BUG），这里统一走同一个判定
    for (NSUInteger i = 0; i < _quickButtons.count; i++) {
        PadButton *b = _quickButtons[i];
        b.alpha = NESQuickIndexIgnoresPadOpacity((NSInteger)i) ? 1.0 : v;
    }

    // 批次51：菜单键兜底硬置不透明。它是唯一常驻入口，任何透明度下都不许变淡；
    // 这里再显式写一次，防止后续新增的透明度调用路径绕过上面的判定把 alpha 调下去。
    if (_quickButtons.count > (NSUInteger)kQuickMenuIndex) {
        PadButton *menuQuick = _quickButtons[(NSUInteger)kQuickMenuIndex];
        menuQuick.alpha = 1.0;
        menuQuick.titleLabel.alpha = 1.0;
        UIImageView *menuIcon = (UIImageView *)[menuQuick viewWithTag:951];
        if ([menuIcon isKindOfClass:[UIImageView class]]) menuIcon.alpha = 1.0;
    }

    // 批次50（P2）：菜单与三个二级面板恒为完全不透明。
    // 透明度滑轨只作用于摇杆 / 手柄键 / 浮层快键，任何时候都不许把面板本身调淡，
    // 与快进 / 静音这类「忽略整体透明度」的锚点键同一口径。
    _glassPanel.alpha = 1.0;
    _tunePanel.alpha = 1.0;
    _quickPanel.alpha = 1.0;
    _savePanel.alpha = 1.0;
}

/// 全部模拟按键（摇杆方向键 + AB 等功能键）整体隐藏/显示
- (NSArray<NSString *> *)hidePadControlNames {
    NSMutableArray<NSString *> *list = [NSMutableArray arrayWithCapacity:15];
    // 批次45：浮层七键里含 start / select，与手柄键同名，这里统一去重，避免同一键被写入两次
    NSArray<NSString *> *base = @[kPadStickName, @"a", @"b", @"aturbo", @"bturbo", @"ab", @"start", @"select"];
    for (NSString *name in base) {
        if (![list containsObject:name]) [list addObject:name];
    }
    for (NSInteger i = 0; i < kQuickButtonCount; i++) {
        NSString *key = kQuickButtonKeys[i];
        if (![list containsObject:key]) [list addObject:key];
    }
    return list;
}

- (NSArray<NSString *> *)hidePadToggleNames {
    NSMutableArray<NSString *> *list = [NSMutableArray arrayWithCapacity:12];
    // 批次45：6 项手柄键 + 浮层除「菜单」外的 6 项，共 12 项；
    // 菜单键是唯一且必须常驻的入口，任何开关都不得把它关掉，因此绝不进入可勾选列表。
    [list addObjectsFromArray:@[kPadStickName, @"a", @"b", @"aturbo", @"bturbo", @"ab"]];
    for (NSInteger i = 0; i < kQuickButtonCount; i++) {
        NSString *key = kQuickButtonKeys[i];
        if ([key isEqualToString:@"menu"]) continue;
        [list addObject:key];
    }
    return list;
}

- (NSString *)hidePadToggleTitle:(NSString *)name {
    if ([name isEqualToString:kPadStickName]) return @"摇杆（方向键）";
    if ([name isEqualToString:@"a"]) return @"A 键";
    if ([name isEqualToString:@"b"]) return @"B 键";
    if ([name isEqualToString:@"aturbo"]) return @"A+ 键（连发）";
    if ([name isEqualToString:@"bturbo"]) return @"B+ 键（连发）";
    if ([name isEqualToString:@"ab"]) return @"AB 组合键";
    // 批次45：浮层七键（SELECT / 快进 / 声音 / 快存 / 快读 / START / 菜单）
    if ([name isEqualToString:@"select"]) return @"选择 SELECT";
    if ([name isEqualToString:@"start"]) return @"开始 START";
    if ([name isEqualToString:@"speedup"]) return @"快进";
    if ([name isEqualToString:@"sound"]) return @"静音";
    if ([name isEqualToString:@"qsave"]) return @"快存";
    if ([name isEqualToString:@"qload"]) return @"快读";
    if ([name isEqualToString:@"menu"]) return @"菜单";
    return name;
}

- (BOOL)defaultHiddenForControl:(NSString *)name {
    if ([name isEqualToString:@"aturbo"] || [name isEqualToString:@"bturbo"]) return YES;
    return NO;
}

- (BOOL)isPadControlHidden:(NSString *)name {
    if (!name || name.length == 0) return NO;
    // 批次52：十字方向键的显隐只由「摇杆/按键」档位决定，
    // 不再读历史显隐表——旧表里一旦留过 YES，按键档四键就会整组不显示、按不到
    if (PadNameIsDpadKey(name)) return NO;
    // 批次45：菜单键常驻，永远不隐藏
    if ([name isEqualToString:@"menu"]) return NO;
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
    // 批次45：菜单键是唯一常驻入口，任何开关都不写它
    if ([name isEqualToString:@"menu"]) return;
    if (!_padHiddenMap) [self loadPadHidePreferences];
    _padHiddenMap[name] = @(hidden);
    [self persistPadHideMap];
}

- (void)applyPadVisibility {
    if (!_padHiddenMap) [self loadPadHidePreferences];
    BOOL allowInput = (!_paused && !_layoutEditing && !_padAllHidden);

    NSArray<PadButton *> *buttons = [self padButtons];
    for (NSUInteger i = 0; i < buttons.count; i++) {
        PadButton *btn = buttons[i];
        // 批次44：start / select 恒隐藏且不接收输入，旧显隐表也翻不回来
        BOOL hidden = PadNameIsRetiredCoreKey(kPadButtonNames[i]) ? YES : [self isPadControlHidden:kPadButtonNames[i]];
        // 批次四十三：十字方向键只在该档显示，摇杆档整组隐藏
        // 批次52：档位是唯一判据（上面已让 isPadControlHidden 对 dpad 直接返回 NO），一键隐藏仍整组让位
        if (PadNameIsDpadKey(kPadButtonNames[i])) hidden = (!_dpadMode || _padAllHidden);
        btn.hidden = hidden;
        btn.inputEnabled = (allowInput && !hidden);
        if (!btn.inputEnabled) [btn releaseIfNeeded];
    }

    // 批次四十三：切到十字方向键后摇杆让位（位置与尺寸仍保存在偏好里，切回即恢复）
    BOOL stickHidden = [self isPadControlHidden:kPadStickName] || _dpadMode;
    _stick.hidden = stickHidden;
    // 批次54：十字底板与四向命中共进退——按键档才出来，摇杆档 / 一键隐藏一并让位
    if (_dpadCrossView) _dpadCrossView.hidden = (!_dpadMode || _padAllHidden);
    _stick.inputEnabled = (allowInput && !stickHidden);
    if (!_stick.inputEnabled) [_stick releaseIfNeeded];

    // 批次45：底排工具条已废弃；浮层快键的显隐在下方按 quickVisible 单独处理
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
            for (NSString *name in names) {
                // 批次45：菜单键不参与快照，避免一键隐藏把它一起吞掉
                if ([name isEqualToString:@"menu"]) continue;
                snapshot[name] = @([self isPadControlHidden:name]);
            }
            [defaults setObject:snapshot forKey:kPrefPadHideSnapshot];
        }
        for (NSString *name in names) {
            // 批次45：菜单键保持可见可点
            if ([name isEqualToString:@"menu"]) continue;
            if (_padHiddenMap) _padHiddenMap[name] = @YES;
        }
    } else if (_padAllHidden) {
        NSDictionary *snapshot = [defaults dictionaryForKey:kPrefPadHideSnapshot];
        for (NSString *name in names) {
            // 批次45：菜单键不参与还原（本就恒为可见）
            if ([name isEqualToString:@"menu"]) continue;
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
    panel.backgroundColor = [UIColor clearColor];   // 批次三十：底色交给磨砂玻璃，不再铺不透明深灰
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

/// 按键位置面板：批次45 起不设中间面板，打开即直接进入自由拖动编辑态（预设入口已删）
- (void)showPadLayoutPanel {
    [self closeTunePanel];
    // 直接进编辑态：enterLayoutEditMode 内部负责 setPaused:YES 与布局栏，避免「建面板→立刻关面板」造成的一帧恢复
    [self enterLayoutEditMode];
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
    // 批次45 二次调整：改磨砂超薄玻璃，去掉不透明深灰底（比主玻璃面板更透）
    BOOL day = NO; panel.opaque = YES; panel.layer.masksToBounds = YES; // Build97 不叠磨砂透明层
    [self.view addSubview:panel];
    _tunePanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 10.0, panelW - 32.0, 26.0)];
    title.text = @"按键大小（只改大小，不改位置）";
    title.textColor = day ? [UIColor colorWithWhite:0.0 alpha:0.85] : [UIColor colorWithWhite:1.0 alpha:0.92];
    title.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
    [panel addSubview:title];

    UILabel *scaleLabel = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 42.0, panelW - 32.0, 20.0)];
    scaleLabel.tag = 802;
    scaleLabel.textColor = day ? [UIColor colorWithWhite:0.0 alpha:0.72] : [UIColor colorWithWhite:1.0 alpha:0.84];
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
    keyLabel.textColor = day ? [UIColor colorWithWhite:0.0 alpha:0.72] : [UIColor colorWithWhite:1.0 alpha:0.84];
    keyLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [panel addSubview:keyLabel];

    // 单键目标选择：批次四十三起列 10 个可编辑控件（start / select 仍不提供），两行五列
    NSArray<NSString *> *titles = @[@"摇杆", @"A", @"B", @"连发A", @"连发B", @"A+B", @"上", @"下", @"左", @"右"];
    CGFloat gap = 8.0;
    NSInteger perRow = 5;
    CGFloat btnW = floor((panelW - 32.0 - gap * (perRow - 1)) / perRow);
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        NSInteger realIndex = PadControlIndexForEditable(i);
        if (realIndex == NSNotFound) continue;
        NSInteger row = i / perRow;
        NSInteger col = i % perRow;
        UIButton *t = [UIButton buttonWithType:UIButtonTypeSystem];
        t.tag = 900 + realIndex;
        t.frame = CGRectMake(16.0 + col * (btnW + gap), 122.0 + row * 38.0, btnW, 32.0);
        [t setTitle:titles[(NSUInteger)i] forState:UIControlStateNormal];
        [t setTitleColor:(day ? [UIColor colorWithWhite:0.0 alpha:0.85] : [UIColor colorWithWhite:1.0 alpha:0.92])
                forState:UIControlStateNormal];
        t.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        t.backgroundColor = day ? [UIColor colorWithWhite:0.0 alpha:0.06] : [UIColor colorWithWhite:1.0 alpha:0.10];
        t.layer.cornerRadius = 8.0;
        t.layer.borderWidth = 1.0;
        t.layer.borderColor = (day ? [UIColor colorWithWhite:0.0 alpha:0.18]
                                   : [UIColor colorWithWhite:1.0 alpha:0.22]).CGColor;
        [t addTarget:self action:@selector(keySizeTargetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [panel addSubview:t];
    }

    UISlider *keySlider = [[UISlider alloc] initWithFrame:CGRectMake(16.0, 204.0, panelW - 32.0, 30.0)];
    keySlider.tag = 810;
    keySlider.minimumValue = (float)kPadScaleMin;
    keySlider.maximumValue = (float)kPadScaleMax;
    NSInteger sel = _selectedPadIndex;
    if (sel != NSNotFound && sel >= 0 && sel < kPadControlCount) {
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
    [resetSize setTitleColor:(day ? [UIColor colorWithWhite:0.0 alpha:0.80] : [UIColor colorWithWhite:1.0 alpha:0.88])
                    forState:UIControlStateNormal];
    resetSize.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    resetSize.backgroundColor = day ? [UIColor colorWithWhite:0.0 alpha:0.08] : [UIColor colorWithWhite:1.0 alpha:0.12];
    resetSize.layer.cornerRadius = 8.0;
    [resetSize addTarget:self action:@selector(padSizeResetTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:resetSize];

    // D 批：一键隐藏并入「按键大小」二级页（原独立入口取消）
    UIButton *hideAll = [UIButton buttonWithType:UIButtonTypeSystem];
    hideAll.tag = 814;
    hideAll.frame = CGRectMake(136.0, panelH - 46.0, MAX(72.0, panelW - 248.0), 34.0);
    [hideAll setTitle:(_padAllHidden ? @"已隐藏全部（点按恢复）" : @"一键隐藏全部按键") forState:UIControlStateNormal];
    [hideAll setTitleColor:(day ? [UIColor colorWithWhite:0.0 alpha:0.80] : [UIColor colorWithWhite:1.0 alpha:0.90])
                  forState:UIControlStateNormal];
    hideAll.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    hideAll.backgroundColor = day ? [UIColor colorWithWhite:0.0 alpha:0.08] : [UIColor colorWithWhite:1.0 alpha:0.12];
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

    // 批次五十六：恢复默认大小同样清摇杆归一化半径
    [self clearStickRadiusNormalizedAndPersist];
    [self layoutPadControls];
    [self layoutQuickButtons];
    [self refreshTunePanelLabels];
}

/// 选择要单独调大小的控件（不影响任何位置）
- (void)keySizeTargetTapped:(UIButton *)sender {
    NSInteger idx = sender.tag - 900;
    if (idx < 0 || idx >= kPadControlCount) return;
    _selectedPadIndex = idx;

    for (NSInteger i = 0; i < kPadEditableControlCount; i++) {
        NSInteger realIndex = PadControlIndexForEditable(i);
        if (realIndex == NSNotFound) continue;
        UIButton *b = (UIButton *)[_tunePanel viewWithTag:900 + realIndex];
        if (![b isKindOfClass:[UIButton class]]) continue;
        BOOL active = (realIndex == idx);
        BOOL dayTune = [self isDayTheme];
        b.backgroundColor = active ? [UIColor colorWithRed:0.20 green:0.60 blue:1.00 alpha:0.85]
                                   : (dayTune ? [UIColor colorWithWhite:0.0 alpha:0.06] : [UIColor colorWithWhite:1.0 alpha:0.10]);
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
    panel.backgroundColor = [UIColor clearColor];   // 批次三十：变速面板同样交给磨砂玻璃
    panel.layer.cornerRadius = 14.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.30].CGColor;
    // 批次三十：变速面板此前没套磨砂，一直是实心深灰板；补上超薄磨砂底
    [self applyFrostedChromeToPanel:panel forceDark:YES];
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
    // 批次50（P0）：统一走收敛出口，不再各面板各写一套判断
    [self resumeIfNoBlockingPanel];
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
        if (idx == NSNotFound || idx < 0 || idx >= kPadControlCount) {
            keyLabel.text = @"单键大小：请先点选下方目标按键";
        } else {
            keyLabel.text = [NSString stringWithFormat:@"单键大小（%@）：%.2f 倍",
                             kPadControlNames[idx], [self keyScaleForName:kPadControlNames[idx]]];
        }
    }

    // 批次45：「经典 / 紧凑」排布预设入口已删除，不再有 tag 804 / 805 按钮需要刷新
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

/// 批次五十六：清掉拖动布局时保存的摇杆归一化半径，否则它在 layoutPadControls 里
/// 覆盖整体/单键大小滑杆算出的半径，导致摇杆大小调不动。持久化条目只保留中心坐标两段。
- (void)clearStickRadiusNormalizedAndPersist {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary *saved = [defaults dictionaryForKey:kPrefPadLayout];
    NSString *entry = [saved[kPadStickName] isKindOfClass:[NSString class]] ? saved[kPadStickName] : nil;
    NSArray<NSString *> *parts = entry.length > 0 ? [entry componentsSeparatedByString:@","] : @[];
    if (_stickRadiusNormalized <= 0.0 && parts.count <= 2) return;   // 已干净，避免滑杆拖动反复写盘
    _stickRadiusNormalized = 0.0;
    if (![saved isKindOfClass:[NSDictionary class]]) return;
    NSMutableDictionary *layout = [saved mutableCopy];
    NSValue *center = _customCenters[kPadStickName];
    if (center) {
        CGPoint n = center.CGPointValue;
        layout[kPadStickName] = [NSString stringWithFormat:@"%.4f,%.4f", n.x, n.y];
    } else if (parts.count >= 2) {
        layout[kPadStickName] = [NSString stringWithFormat:@"%@,%@", parts[0], parts[1]];
    } else {
        [layout removeObjectForKey:kPadStickName];
    }
    [defaults setObject:layout forKey:kPrefPadLayout];
    [defaults synchronize];
}

/// 整体大小无级调节：只重排布局，松手才写盘
- (void)applyPadScaleContinuous:(double)scale persist:(BOOL)persist {
    double v = [self normalizedScale:scale];
    _padScale = (CGFloat)v;

    // 批次五十六：整体大小变动先清摇杆归一化半径，摇杆随滑杆一起缩放
    [self clearStickRadiusNormalizedAndPersist];
    _stickSizeAdjusting = YES;
    [self layoutPadControls];
    _stickSizeAdjusting = NO;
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
    if (idx == NSNotFound || idx < 0 || idx >= kPadControlCount) return;

    double v = [self normalizedScale:(double)slider.value];
    NSString *name = kPadControlNames[idx];
    if (!_keyScales) _keyScales = [NSMutableDictionary dictionary];
    _keyScales[name] = @(v);

    // 批次五十六：选中摇杆调单键大小时清归一化半径，否则滑杆对摇杆无效
    BOOL isStick = [name isEqualToString:kPadStickName];
    if (isStick) [self clearStickRadiusNormalizedAndPersist];
    _stickSizeAdjusting = isStick;
    [self layoutPadControls];
    _stickSizeAdjusting = NO;
    [self layoutQuickButtons];
    [self refreshTunePanelLabels];
}

- (void)keyScaleSliderCommitted:(UISlider *)slider {
    NSInteger idx = _selectedPadIndex;
    if (idx == NSNotFound || idx < 0 || idx >= kPadControlCount) return;

    double v = [self normalizedScale:(double)slider.value];
    [self persistKeyScale:v forName:kPadControlNames[idx]];
    BOOL isStick = [kPadControlNames[idx] isEqualToString:kPadStickName];
    if (isStick) [self clearStickRadiusNormalizedAndPersist];
    _stickSizeAdjusting = isStick;
    [self layoutPadControls];
    _stickSizeAdjusting = NO;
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
        for (NSInteger i = 0; i < kPadControlCount; i++) {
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
        // 批次45 二次调整：浮层七键统一纯图标无底衬外观
        btn.bareIconOnly = YES;
        btn.backgroundColor = [UIColor clearColor];
        btn.layer.borderWidth = 0.0;
        btn.titleLabel.text = kQuickButtonTitles[i];
        btn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
        // 批次44：浮层改纯图标，文字全部隐藏（PadButton 无图标能力，这里内嵌 UIImageView 承载）
        btn.titleLabel.hidden = YES;

        // 批次46：左上（快进 / 静音）与右上（快速读档 / 快速存档）四颗锚点键用完全不透明图标，
        // 它们不响应「按键透明度」，必须始终清晰可辨。
        // 批次51：菜单键一并纳入豁免，同样取完全不透明图标，不再跟随透明度滑轨变淡。
        UIImage *quickIcon = NESQuickIndexIgnoresPadOpacity((NSInteger)i)
            ? [self solidIconNamed:kQuickButtonIcons[i]]
            : [self glassIconNamed:kQuickButtonIcons[i]];
        UIImageView *iconView = [[UIImageView alloc] initWithImage:quickIcon];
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

    // 批次46：布局版本升级。旧的拖动坐标是按「底排整排均分」产生的，会盖住新的三组锚定布局，
    // 因此只在版本号不足时清一次拖动位置（不动按键缩放与显隐偏好）
    NSInteger savedLayoutVer = [defaults integerForKey:kPrefQuickLayoutVersion];
    BOOL quickLayoutMigrated = (savedLayoutVer >= kQuickLayoutVersion);
    if (!quickLayoutMigrated) {
        [defaults removeObjectForKey:kPrefQuickLayout];
        [defaults setInteger:kQuickLayoutVersion forKey:kPrefQuickLayoutVersion];
    }

    NSDictionary *savedLayout = quickLayoutMigrated ? [defaults dictionaryForKey:kPrefQuickLayout] : nil;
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
    // 批次45：面板弹出期间，与面板重叠的浮层键只禁交互（不隐藏、不改透明度、不改外观）
    BOOL panelUp = (_glassPanel != nil);
    CGRect panelFrame = panelUp ? _glassPanel.frame : CGRectZero;
    for (NSUInteger i = 0; i < _quickButtons.count && i < kQuickButtonCount; i++) {
        PadButton *btn = _quickButtons[i];
        NSString *key = kQuickButtonKeys[i];
        BOOL on = ![self isPadControlHidden:key];
        _quickVisible[key] = @(on);
        btn.hidden = !on;
        BOOL covered = NO;
        if (on && panelUp && !CGRectIsEmpty(panelFrame)) {
            covered = CGRectIntersectsRect(btn.frame, panelFrame);
        }
        btn.inputEnabled = (on && _savePanel == nil && !covered);
    }
}


- (void)layoutQuickButtons {
    CGSize size = self.view.bounds.size;
    if (size.width < 40.0 || size.height < 40.0) return;

    UIEdgeInsets inset = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        inset = self.view.safeAreaInsets;
    }

    NSUInteger count = MIN(_quickButtons.count, (NSUInteger)kQuickButtonCount);
    if (count == 0) return;

    // 批次45：默认位置严格复用已废弃底排 layoutPadTools 的几何，保证逐像素重合
    CGFloat hit = [self padToolHitSide];
    if (hit < 30.0) hit = 44.0;
    // 批次45 三次调整：底排七键浮层整体缩到 0.62 倍（约 27pt），底距 6 → 2 下移贴住屏幕下沿；
    // 该系数只作用于浮层，不改"按键大小"面板里的全局缩放与用户已保存值。
    hit *= kNESQuickFloatScale;
    CGFloat edge = MAX(4.0, hit * 0.16);
    CGFloat capW = MAX(hit, hit * 1.55);

    // 批次46：浮层改成三组锚定——左上（快进 / 静音）、右上（快速读档 / 快速存档）、
    // 底部（SELECT 贴左安全沿 / 菜单居中 / START 贴右安全沿），把屏幕中部画面让出来
    CGFloat topEdge = MAX(6.0, hit * 0.26);
    CGFloat topCenterY = inset.top + topEdge + hit * 0.5;
    // 批次二十四：组内间距加宽，避免相邻快键挨在一起误触
    CGFloat groupGap = MAX(9.0, hit * 0.34);
    CGFloat leftAnchor = inset.left + edge;
    CGFloat rightAnchor = size.width - inset.right - edge;
    CGFloat baseCenterY = size.height - inset.bottom - 2.0 - hit * 0.5;

    CGFloat widths[8] = {0.0};
    CGFloat scales[8] = {1.0};
    for (NSUInteger i = 0; i < count; i++) {
        BOOL capsule = ((NSInteger)i == kQuickSelectIndex || (NSInteger)i == kQuickStartIndex);
        NSNumber *savedScale = _quickScales[kQuickButtonKeys[i]];
        CGFloat keyScale = savedScale ? (CGFloat)[self normalizedScale:savedScale.doubleValue] : 1.0;
        scales[i] = keyScale;
        widths[i] = (capsule ? capW : hit) * keyScale;
    }
    // 右上组整组贴住右安全沿：左起「快速读档」，最右「快速存档」
    CGFloat rightGroupW = widths[4] + groupGap + widths[3];
    CGFloat rightGroupStart = MAX(leftAnchor, rightAnchor - rightGroupW);

    // 批次二十四：左上组改为「快进 / 静音 / 菜单」三键并排，间距与右上组取同一个 groupGap；
    // 窄屏放不下时按可用宽度等比收窄（下限 3.0），避免左上三键压到右上组上
    CGFloat leftGroupSumW = widths[kPadToolSpeedIndex] + widths[kPadToolSoundIndex] + widths[kPadToolMenuIndex];
    CGFloat leftGap = groupGap;
    if (count > (NSUInteger)kPadToolMenuIndex) {
        CGFloat availLeftW = MAX(0.0, rightGroupStart - groupGap - leftAnchor);
        if (leftGroupSumW + leftGap * 2.0 > availLeftW) {
            leftGap = MAX(3.0, (availLeftW - leftGroupSumW) / 2.0);
        }
    }
    CGFloat leftGroupCursor = leftAnchor;

    for (NSUInteger i = 0; i < count; i++) {
        PadButton *btn = _quickButtons[i];
        NSString *key = kQuickButtonKeys[i];

        CGFloat scale = scales[i];
        CGFloat w = widths[i];
        CGFloat h = hit * scale;

        // 默认位置：只做内存计算，绝不写盘（只有拖动才持久化）
        NSInteger idx = (NSInteger)i;
        CGPoint center = CGPointZero;
        if (idx == kPadToolSpeedIndex || idx == kPadToolSoundIndex || idx == kPadToolMenuIndex) {
            // 左上组：快进、静音、菜单（三键并排，间距 leftGap，与右上存读档组一致）
            center = CGPointMake(leftGroupCursor + w * 0.5, topCenterY);
            leftGroupCursor += w + leftGap;
        } else if (idx == 4) {
            // 右上组左侧：快速读档
            center = CGPointMake(rightGroupStart + w * 0.5, topCenterY);
        } else if (idx == 3) {
            // 右上组最右：快速存档
            center = CGPointMake(rightAnchor - w * 0.5, topCenterY);
        } else if (idx == kQuickSelectIndex) {
            // 底排左侧：SELECT 贴左安全沿（继续左移）
            center = CGPointMake(leftAnchor + w * 0.5, baseCenterY);
        } else if (idx == kQuickStartIndex) {
            // 底排右侧：START 贴右安全沿（继续右移）
            center = CGPointMake(rightAnchor - w * 0.5, baseCenterY);
        } else {
            // 兜底键：水平居中，避免压住 SELECT 与 START（菜单键已并入左上组）
            center = CGPointMake(size.width * 0.5, baseCenterY);
        }

        NSValue *saved = _quickCenters[key];
        if (saved) {
            CGPoint n = saved.CGPointValue;
            center = CGPointMake(n.x * size.width, n.y * size.height);
        }

        center.x = MAX(w * 0.5, MIN(size.width - w * 0.5, center.x));
        center.y = MAX(h * 0.5, MIN(size.height - h * 0.5, center.y));

        btn.bounds = CGRectMake(0.0, 0.0, w, h);
        btn.center = center;

        // 批次45 二次调整：七个快捷按键回退上一版外观——无键帽、无框线、无底衬
        BOOL textPill = ((NSInteger)i == kQuickSelectIndex || (NSInteger)i == kQuickStartIndex);
        btn.glassCapsule = NO;
        btn.bareIconOnly = YES;
        btn.layer.borderWidth = 0.0;
        btn.layer.borderColor = [UIColor clearColor].CGColor;
        UIImageView *iconView = (UIImageView *)[btn viewWithTag:951];
        if (textPill) {
            // 批次二十四：SELECT / START 胶囊改为与主题无关的高对比样式——
            // 深色底 0.62 + 白色文字 1.0 + 1pt 白色描边，纯黑画面与明亮画面下都清晰可见。
            // 原方案日间主题是「黑底 0.26 + 黑字」，在纯黑游戏画面上黑上加黑，等于整键隐形
            btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
            btn.layer.borderWidth = 1.0;
            btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.90].CGColor;
            btn.layer.cornerRadius = h * 0.5;
            btn.layer.masksToBounds = YES;
            if ([iconView isKindOfClass:[UIImageView class]]) iconView.hidden = YES;
            UILabel *label = btn.titleLabel;
            label.hidden = NO;
            label.text = kQuickButtonTitles[i];
            label.textColor = [UIColor colorWithWhite:1.0 alpha:1.0];
            label.alpha = 1.0;
            // 批次45 三次调整：SELECT/START 胶囊字号随 0.62 折算（下限同步下调，保持原字形占比）
            label.font = [UIFont systemFontOfSize:MAX(7.5, hit * 0.26) weight:UIFontWeightBold];
            label.frame = CGRectInset(btn.bounds, 2.5, 1.5);
        } else {
            btn.backgroundColor = [UIColor clearColor];
            btn.layer.cornerRadius = 0.0;
            btn.layer.masksToBounds = NO;
            if ([iconView isKindOfClass:[UIImageView class]]) {
                iconView.hidden = NO;
                // 批次45 三次调整：图标内边距随 0.62 折算，避免小键被内缩吃掉
                CGFloat iconInset = 2.5;
                iconView.frame = CGRectMake(iconInset,
                                            iconInset,
                                            MAX(0.0, w - iconInset * 2.0),
                                            MAX(0.0, h - iconInset * 2.0));
            }
            btn.titleLabel.hidden = YES;
        }
        // 批次51：浮层七键（含菜单键）恒为完全不透明，整体透明度只作用于摇杆与手柄键；
        // 每次重排都重新压回 1.0，避免上一轮滑轨留下的 alpha 被带进新的布局
        if (NESQuickIndexIgnoresPadOpacity(idx)) {
            btn.alpha = 1.0;
            if ([iconView isKindOfClass:[UIImageView class]]) iconView.alpha = 1.0;
            btn.titleLabel.alpha = 1.0;
        }
        [btn setNeedsDisplay];
    }
    // 几何变化后重新判定可点态（面板重叠禁用 / 存档面板禁用）
    [self refreshQuickButtonsVisibility];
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
        // 批次五十六：快速槽单/双人拆分；双人房主快照同步、玩家2请求房主
        NSString *path = [self currentQuickStatePath];
        if (path.length == 0) {
            [self flashTip:@"快速存档失败：路径无效" resumeAfter:NO];
            return;
        }
        BOOL ok = [self performSaveForSlotKind:@"quick" path:path];
        [self flashTip:(ok ? ([self isLANGuest] ? @"已请求房主快速存档" : @"已快速存档")
                           : @"快速存档失败") resumeAfter:NO];
        return;
    }

    if ([key isEqualToString:@"qload"]) {
        // 批次十九：取消 3 秒双击确认，点一次即直接读取快速存档
        // 批次五十六：双人快速槽独立文件；双人快读只有房主可发起并同步载入
        NSString *path = [self currentQuickStatePath];
        if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [self flashTip:@"还没有快速存档" resumeAfter:NO];
            return;
        }
        [self performLoadForSlotKind:@"quick" path:path fromPanel:NO];
        return;
    }

    if ([key isEqualToString:@"speedup"]) {
        // 批次二十四：加到最高档（4.0 倍）后循环回最低档 0.5 倍，不再停在顶档
        NSInteger nextIndex = _speedIndex + 1;
        if (nextIndex >= (NSInteger)(sizeof(kSpeedSteps) / sizeof(kSpeedSteps[0]))) nextIndex = 0;
        [self setSpeedIndex:nextIndex announce:YES];
        return;
    }

    if ([key isEqualToString:@"hideall"]) {
        BOOL next = !_padAllHidden;
        [self applyPadAllHidden:next];
        [self flashTip:(next ? @"已隐藏全部按键（「显示按键」可恢复）" : @"已显示全部按键") resumeAfter:NO];
        return;
    }

    // 批次45：底排七项并入浮层，统一走这里分发
    if ([key isEqualToString:@"select"]) {
        [self tapCoreButton:NESButtonSelect];
        return;
    }

    if ([key isEqualToString:@"start"]) {
        [self tapCoreButton:NESButtonStart];
        return;
    }

    if ([key isEqualToString:@"sound"]) {
        [self setMuted:!_muted announce:YES];
        return;
    }

    if ([key isEqualToString:@"menu"]) {
        [self showMenu];
        return;
    }
}

/// 底排「快速存档」：单人写 .quick.sta / 双人写 .quick2p.sta 并同步，不弹面板
- (void)quickSaveDirect {
    [self triggerQuickActionForKey:@"qsave"];
}

/// 底排「快速读档」：单人读 .quick.sta / 双人房主同步读 .quick2p.sta，无二次确认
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
    // 批次50（P0）：快捷按键二级面板自持暂停来源位。
    // 顺序必须是「先自持来源 → 再关调参面板」，否则 closeTunePanel 会因来源位归零而先恢复一帧。
    [self removeQuickPanelView];
    if (!_paused) [self setPaused:YES];
    [self acquirePauseSource:NESPauseSourceQuickPanel];
    // 批次45：任意时刻只保留一个浮层窗口
    [self closeTunePanel];

    CGRect bounds = self.view.bounds;
    if (bounds.size.width < 10.0 || bounds.size.height < 10.0) return;

    // 批次45：两列网格（左列前一半、右列后一半），行高 38pt，高度按条目数自适应
    NSArray<NSString *> *names = [self hidePadToggleNames];
    const NSInteger columns = 2;
    const NSInteger rows = (NSInteger)((names.count + (NSUInteger)columns - 1) / (NSUInteger)columns);
    CGFloat panelW = MIN(bounds.size.width - 28.0, 520.0);
    CGFloat headerH = 46.0;
    CGFloat rowH = 38.0;
    CGFloat footerH = 52.0;
    CGFloat panelH = headerH + rowH * (CGFloat)rows + footerH;
    CGFloat maxPanelH = bounds.size.height - 16.0;
    if (panelH > maxPanelH) {
        rowH = floor((maxPanelH - headerH - footerH) / (CGFloat)MAX(1.0, (CGFloat)rows));
        rowH = MAX(30.0, rowH);
        panelH = MIN(maxPanelH, headerH + rowH * (CGFloat)rows + footerH);
    }

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(floor((bounds.size.width - panelW) * 0.5),
                                                             floor((bounds.size.height - panelH) * 0.5),
                                                             panelW, panelH)];
    // 批次45 二次调整：改磨砂超薄玻璃，去掉不透明深灰底（比主玻璃面板更透）
    BOOL day = NO; panel.opaque = YES; panel.layer.masksToBounds = YES; // Build97 不叠磨砂透明层
    [self.view addSubview:panel];
    _quickPanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 8.0, panelW - 32.0, 28.0)];
    title.text = @"按键显示（勾选后显示到屏幕）";
    title.textColor = day ? [UIColor colorWithWhite:0.0 alpha:0.85] : [UIColor colorWithWhite:1.0 alpha:0.92];
    title.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
    [panel addSubview:title];

    CGFloat sideInset = 12.0;
    CGFloat colGap = 10.0;
    CGFloat colW = floor((panelW - sideInset * 2.0 - colGap) / 2.0);
    CGFloat toggleW = MIN(74.0, floor(colW * 0.46));

    for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
        NSInteger col = i / MAX(1, rows);   // 左列取前 rows 项，右列取后 rows 项
        NSInteger row = i % MAX(1, rows);
        NSString *name = names[(NSUInteger)i];
        CGFloat x = sideInset + (CGFloat)col * (colW + colGap);
        CGFloat y = headerH + rowH * (CGFloat)row;

        UILabel *rowLabel = [[UILabel alloc] initWithFrame:CGRectMake(x + 8.0, y, colW - toggleW - 16.0, rowH)];
        rowLabel.text = [self hidePadToggleTitle:name];
        rowLabel.textColor = day ? [UIColor colorWithWhite:0.0 alpha:0.82] : [UIColor colorWithWhite:1.0 alpha:0.90];
        rowLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        rowLabel.adjustsFontSizeToFitWidth = YES;
        rowLabel.minimumScaleFactor = 0.7;
        [panel addSubview:rowLabel];

        UIButton *toggle = [UIButton buttonWithType:UIButtonTypeSystem];
        toggle.frame = CGRectMake(x + colW - toggleW, y + floor((rowH - 30.0) * 0.5), toggleW, 30.0);
        toggle.tag = i;
        NSString *stateTitle = [self isPadControlHidden:name] ? @"已隐藏" : @"显示中";
        [toggle setTitle:stateTitle forState:UIControlStateNormal];
        [toggle setTitleColor:(day ? [UIColor colorWithWhite:0.0 alpha:0.85] : [UIColor colorWithWhite:1.0 alpha:0.92])
                    forState:UIControlStateNormal];
        toggle.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        toggle.backgroundColor = day ? [UIColor colorWithWhite:0.0 alpha:0.06] : [UIColor colorWithWhite:1.0 alpha:0.10];
        toggle.layer.cornerRadius = 8.0;
        toggle.layer.borderWidth = 1.0;
        toggle.layer.borderColor = (day ? [UIColor colorWithWhite:0.0 alpha:0.18]
                                        : [UIColor colorWithWhite:1.0 alpha:0.22]).CGColor;
        [toggle addTarget:self action:@selector(padToggleTapped:) forControlEvents:UIControlEventTouchUpInside];
        [panel addSubview:toggle];
    }

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16.0, panelH - 44.0, panelW - 140.0, 32.0)];
    hint.text = @"隐藏的按键不再响应触摸，位置在「调整按键布局」中拖动";
    hint.textColor = day ? [UIColor colorWithWhite:0.0 alpha:0.50] : [UIColor colorWithWhite:1.0 alpha:0.55];
    hint.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    hint.numberOfLines = 2;
    [panel addSubview:hint];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(panelW - 104.0, panelH - 44.0, 88.0, 32.0);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.97]
                forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    close.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    close.layer.cornerRadius = 8.0;
    close.layer.borderWidth = 1.0;
    close.layer.borderColor = (day ? [UIColor colorWithWhite:0.0 alpha:0.18]
                                   : [UIColor colorWithWhite:1.0 alpha:0.22]).CGColor;
    [close addTarget:self action:@selector(quickPanelCloseTapped:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];

    // 批次45：面板置顶并确保控件可点，修复「打开后点关闭无效」
    panel.userInteractionEnabled = YES;
    close.userInteractionEnabled = YES;
    [self.view bringSubviewToFront:panel];
    [self enforceViewOrder];
}


/// 批次50（P0）：只移除快捷面板视图，不触碰暂停来源位（重建面板时用）
- (void)removeQuickPanelView {
    if (!_quickPanel) return;
    [_quickPanel removeFromSuperview];
    _quickPanel = nil;
}

- (void)closeQuickPanel {
    // 批次50（P0）：关闭即释放自己的来源位并走统一收敛出口 → 关掉快捷按键面板立刻恢复运行
    BOOL hadPanel = (_quickPanel != nil);
    [self removeQuickPanelView];
    if (hadPanel) [self releasePauseSource:NESPauseSourceQuickPanel];
    [self resumeIfNoBlockingPanel];
    [self refreshQuickButtonsVisibility];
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

