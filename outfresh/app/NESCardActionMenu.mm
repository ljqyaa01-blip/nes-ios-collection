//
//  NESCardActionMenu.m
//  红白机合集 - 游戏卡带长按弹层（快速读档 / 收藏）
//
//  透明玻璃弹层：整屏极淡遮罩 + 中央超薄毛玻璃圆角卡，
//  卡面带 0.8pt 高光描边与柔和投影，夜间自动切深色玻璃。
//

#import "NESCardActionMenu.h"

static NESCardActionMenu *gNESPresentingMenu = nil;

static const CGFloat kNESMenuCardWidth = 292.0;
static const CGFloat kNESMenuCorner    = 26.0;
static const CGFloat kNESMenuTitleH    = 26.0;
static const CGFloat kNESMenuRowH      = 52.0;
static const CGFloat kNESMenuPadX      = 10.0;
static const CGFloat kNESMenuPadY      = 14.0;

// 行内图标：30pt 圆角玻璃底 + 26pt 位图图标（批次C：改用 card_* 图标资源，不再自绘路径）
static const CGFloat kNESMenuIconBox   = 30.0;
static const CGFloat kNESMenuIconSize  = 26.0;

static const NSInteger kNESMenuRowTag     = 9000;
static const NSInteger kNESMenuIconBoxTag = 9101;
static const NSInteger kNESMenuSubTag     = 9102;
// 批次十五：收藏行布局标记（不占用 row.tag，避免破坏 kNESMenuRowTag 的行收集）
static const NSInteger kNESMenuPillLabelTag = 9103;

// 批次十五：收藏/取消收藏胶囊尺寸，横向居中，比小圆底明显一圈
static const CGFloat kNESMenuPillW    = 148.0;
static const CGFloat kNESMenuPillH    = 38.0;
static const CGFloat kNESMenuPillIcon = 20.0;

// 批次十七：胶囊主题改为显式枚举，不再让配色直接吃隐式 dark 布尔。
// 判定口径与 menu.night 完全一致（night 值 >= 0.35 即夜间），同时接受已解析的布尔，
// 任一通道认定为夜间即按夜间出图，避免「面板走浅色、胶囊走深色」这类分支错位。
static NSString * const kNESMenuPillIdentifier = @"nes.pill";
typedef NS_ENUM(NSInteger, NESPillTheme) {
    NESPillThemeDay   = 0,
    NESPillThemeNight = 1
};

static NESPillTheme NESPillThemeResolve(CGFloat nightValue, BOOL resolvedNight) {
    if (resolvedNight) return NESPillThemeNight;
    CGFloat n = MAX(0.0, MIN(1.0, nightValue));
    return (n >= 0.35) ? NESPillThemeNight : NESPillThemeDay;
}

#pragma mark - 图标（批次C：改用批次A图标资源，日间换 _day 变体）

/// 按基名取图：夜间用原图，日间优先取「基名_day」加深变体，缺图逐级回退，绝不返回空
static UIImage *NESMenuIconImage(NSString *baseName, BOOL dark) {
    if (baseName.length == 0) return nil;
    UIImage *dayImage = [UIImage imageNamed:[baseName stringByAppendingString:@"_day"]];
    UIImage *baseImage = [UIImage imageNamed:baseName];
    return dark ? (baseImage ?: dayImage) : (dayImage ?: baseImage);
}

@interface NESCardActionMenu ()
@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIVisualEffectView *glass;
@property (nonatomic, strong) UIView *tint;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIView *separator;
@property (nonatomic, assign) BOOL night;
@property (nonatomic, assign) BOOL closing;
@property (nonatomic, assign) BOOL quickEnabled;
@property (nonatomic, assign) BOOL favIsOn;
@property (nonatomic, copy) void (^onQuick)(void);
@property (nonatomic, copy) void (^onFav)(void);
@end

#pragma mark 菜单行视图（单一 tap 手势 + 自身触摸高亮，避免手势抢占导致点击失效）

@interface NESCardActionRowView : UIView
@end

@implementation NESCardActionRowView

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [UIView animateWithDuration:0.1 animations:^{
        self.transform = CGAffineTransformMakeScale(0.98, 0.98);
        self.alpha = 0.72;
    }];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    [UIView animateWithDuration:0.14 animations:^{
        self.transform = CGAffineTransformIdentity;
        self.alpha = 1.0;
    }];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    self.transform = CGAffineTransformIdentity;
    self.alpha = 1.0;
}

@end

@implementation NESCardActionMenu

+ (void)showInView:(UIView *)host
             title:(NSString *)title
        quickTitle:(NSString *)quickTitle
      quickEnabled:(BOOL)quickEnabled
     quickSubtitle:(NSString *)quickSubtitle
          favIsOn:(BOOL)favIsOn
             night:(CGFloat)night
           onQuick:(void (^)(void))onQuick
             onFav:(void (^)(void))onFav {
    if (!host) return;

    if (gNESPresentingMenu) {
        [gNESPresentingMenu removeFromSuperview];
        gNESPresentingMenu = nil;
    }

    CGFloat n = MAX(0.0, MIN(1.0, night));
    NESCardActionMenu *menu = [[NESCardActionMenu alloc] initWithFrame:host.bounds];
    menu.night = (n >= 0.35);
    menu.quickEnabled = quickEnabled;
    menu.favIsOn = favIsOn;
    menu.onQuick = onQuick;
    menu.onFav = onFav;

    [menu buildWithTitle:title
              quickTitle:quickTitle
           quickSubtitle:quickSubtitle
                   night:n];

    menu.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:menu];
    gNESPresentingMenu = menu;

    [menu playPresentAnimation];
}

+ (void)dismissFromView:(UIView *)host animated:(BOOL)animated {
    NESCardActionMenu *menu = gNESPresentingMenu;
    if (!menu) return;
    [menu playDismissAnimationAnimated:animated];
}

+ (BOOL)isPresenting {
    return (gNESPresentingMenu != nil);
}

#pragma mark 构建

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    _dimView = [[UIView alloc] initWithFrame:self.bounds];
    // 批次三十四：0.18 → 0.11（原值 0.6 倍）
    _dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.11];
    _dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:_dimView];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleBackgroundTap:)];
    [_dimView addGestureRecognizer:tap];

    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.backgroundColor = [UIColor clearColor];
    _card.layer.cornerRadius = kNESMenuCorner;
    _card.layer.masksToBounds = NO;
    _card.layer.shadowColor = [UIColor blackColor].CGColor;
    _card.layer.shadowOpacity = 0.22;
    _card.layer.shadowRadius = 28.0;
    _card.layer.shadowOffset = CGSizeMake(0.0, 14.0);
    [self addSubview:_card];

    _glass = [[UIVisualEffectView alloc] initWithFrame:CGRectZero];
    _glass.layer.cornerRadius = kNESMenuCorner;
    _glass.layer.masksToBounds = YES;
    // 批次三十四：霜层回到近满强度，保留真实磨砂模糊
    _glass.alpha = 0.88;
    [_card addSubview:_glass];

    // 极淡 tint：保证毛玻璃通透的同时，文字仍然可读
    _tint = [[UIView alloc] initWithFrame:CGRectZero];
    _tint.userInteractionEnabled = NO;
    // 批次三十四：0.10 → 0.06（原值 0.6 倍）
    _tint.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    [_glass.contentView addSubview:_tint];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.layer.shadowColor = [UIColor colorWithWhite:(0.0) alpha:0.35].CGColor;
    _titleLabel.layer.shadowOffset = CGSizeMake(0.0, 1.0);
    _titleLabel.layer.shadowRadius = 1.5;
    _titleLabel.layer.shadowOpacity = 1.0;
    _titleLabel.layer.masksToBounds = NO;
    _titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_glass.contentView addSubview:_titleLabel];

    _separator = [[UIView alloc] initWithFrame:CGRectZero];
    [_glass.contentView addSubview:_separator];

    return self;
}

- (void)buildWithTitle:(NSString *)title
            quickTitle:(NSString *)quickTitle
         quickSubtitle:(NSString *)quickSubtitle
                 night:(CGFloat)night {
    BOOL dark = self.night;

    // 批次三十四：取原值 0.6 倍（夜 0.26→0.156、昼 0.12→0.072）
    self.dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:(dark ? 0.156 : 0.072)];

    if (@available(iOS 13.0, *)) {
        self.glass.effect = [UIBlurEffect effectWithStyle:(dark ? UIBlurEffectStyleSystemUltraThinMaterialDark
                                                          : UIBlurEffectStyleSystemUltraThinMaterialLight)];
    } else {
        self.glass.effect = [UIBlurEffect effectWithStyle:(dark ? UIBlurEffectStyleDark : UIBlurEffectStyleLight)];
    }

    // 胶囊玻璃更通透：tint 压到极淡，只保证图标与副标题可读
    // 批次三十四：取原值 0.6 倍（夜 0.06→0.036、昼 0.05→0.03）
    self.tint.backgroundColor = [UIColor colorWithWhite:(dark ? 0.0 : 1.0) alpha:(dark ? 0.036 : 0.03)];

    self.card.layer.borderWidth = 0.8;
    self.card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(dark ? 0.20 : 0.46)].CGColor;

    self.titleLabel.text = (title.length > 0 ? title : @"游戏");
    self.titleLabel.textColor = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.95 : 0.86)];
    self.separator.backgroundColor = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.14 : 0.10)];

    UIColor *ink = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.94 : 0.88)];
    UIColor *subInk = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.56 : 0.48)];
    // 批次十五：底色加厚——日间近白毛玻璃上原来只有 6% 的黑，胶囊几乎等于没画
    UIColor *iconBg = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.16 : 0.14)];

    UIView *quickRow = [self makeRowWithIconNamed:@"card_quickload"
                                           iconBg:iconBg
                                              ink:ink
                                           subInk:subInk
                                            title:quickTitle
                                         subtitle:quickSubtitle
                                        available:self.quickEnabled
                                           action:@selector(handleQuickTap)];
    quickRow.accessibilityLabel = (quickTitle.length > 0 ? quickTitle : @"快速读档");

    // 主行不再显示文字，只保留图标；收藏态换 on/off 图标区分。
    // 批次十五修正：card_fav_on＝五角星＋横线＝「加入收藏」，card_fav_off＝带斜杠的星＝「取消收藏」，
    // 取图必须按「当前点下去会发生什么」来选，原来按收藏态反选，导致未收藏时只看到取消收藏图标。
    NSString *favIconName = self.favIsOn ? @"card_fav_off" : @"card_fav_on";
    UIView *favRow = [self makeRowWithIconNamed:favIconName
                                         iconBg:iconBg
                                            ink:ink
                                         subInk:subInk
                                          title:nil
                                       subtitle:nil
                                      available:YES
                                         action:@selector(handleFavTap)];
    favRow.accessibilityLabel = self.favIsOn ? @"取消收藏" : @"加入收藏";

    // 批次十七：胶囊必须与面板反色对撞，第一眼就是一实体药丸，不再靠 14% 淡灰或单一布尔猜主题。
    // 主题走显式枚举：日间＝深色实心（white 0.12 / alpha 1.0）+ 白图标白字 + 亮外描边；
    // 夜间＝亮白实心（white 0.95 / alpha 1.0）+ 深色图标深字 + 深外描边。
    NESPillTheme pillTheme = NESPillThemeResolve(night, self.night);
    BOOL pillIsNight = (pillTheme == NESPillThemeNight);
    UIColor *pillFill = pillIsNight ? [UIColor colorWithWhite:0.95 alpha:1.0]
                                    : [UIColor colorWithWhite:0.12 alpha:1.0];
    UIColor *pillInk  = pillIsNight ? [UIColor colorWithWhite:0.08 alpha:1.0]
                                    : [UIColor colorWithWhite:0.97 alpha:1.0];
    // 描边取与填充对撞的一侧（夜间深描边、日间亮描边），保证在面板底色上也能切出轮廓
    UIColor *pillEdge = pillIsNight ? [UIColor colorWithWhite:0.0 alpha:0.60]
                                    : [UIColor colorWithWhite:1.0 alpha:0.90];
    UIView *pillBox = [favRow viewWithTag:kNESMenuIconBoxTag];
    if (pillBox) {
        pillBox.backgroundColor = pillFill;
        pillBox.clipsToBounds = NO;          // 不裁阴影，投影才落得下去
        pillBox.layer.masksToBounds = NO;
        pillBox.layer.cornerRadius = kNESMenuPillH * 0.5;
        pillBox.layer.borderWidth = 1.6;     // 批次十七：1.4 -> 1.6，浅面板上也能切开
        pillBox.layer.borderColor = pillEdge.CGColor;
        pillBox.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:1.0].CGColor;
        pillBox.layer.shadowOpacity = 0.26;
        pillBox.layer.shadowRadius = 8.0;
        pillBox.layer.shadowOffset = CGSizeMake(0.0, 3.0);
        pillBox.accessibilityIdentifier = kNESMenuPillIdentifier;   // 布局阶段识别胶囊行
        for (UIView *sub in pillBox.subviews) {
            if ([sub isKindOfClass:[UIImageView class]]) {
                UIImageView *pillIconView = (UIImageView *)sub;
                pillIconView.image = [pillIconView.image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
                pillIconView.tintColor = pillInk;
            }
        }
    }

    // 批次十五：胶囊里补一行字，图标之外还有语义，远看也知道这块是什么。
    // 注意不能改 favRow.tag——布局靠 kNESMenuRowTag 收集行，改了收藏行就整行漏排。
    UILabel *favLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    favLabel.text = self.favIsOn ? @"取消收藏" : @"收藏";
    favLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    favLabel.textColor = pillInk;
    favLabel.textAlignment = NSTextAlignmentLeft;
    favLabel.userInteractionEnabled = NO;
    favLabel.tag = kNESMenuPillLabelTag;
    // 批次十七：标签必须挂在胶囊内部——原来挂在行上却按胶囊内坐标摆位，x/y 少了胶囊位移，
    // 字被挤出可视区，真机上就成了「一块白底、没有字」。
    if (pillBox) {
        [pillBox addSubview:favLabel];
    } else {
        [favRow addSubview:favLabel];
    }

    [self.card addSubview:quickRow];
    [self.card addSubview:favRow];

    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (UIView *)makeRowWithIconNamed:(NSString *)iconName
                          iconBg:(UIColor *)iconBg
                             ink:(UIColor *)ink
                          subInk:(UIColor *)subInk
                           title:(NSString *)title
                        subtitle:(NSString *)subtitle
                       available:(BOOL)available
                          action:(SEL)action {
    NESCardActionRowView *row = [[NESCardActionRowView alloc] initWithFrame:CGRectZero];
    row.backgroundColor = [UIColor clearColor];
    row.userInteractionEnabled = available;
    row.alpha = available ? 1.0 : 0.38;
    row.tag = kNESMenuRowTag;

    UIView *iconBox = [[UIView alloc] initWithFrame:CGRectZero];
    iconBox.backgroundColor = iconBg;
    iconBox.layer.cornerRadius = kNESMenuIconBox * 0.5;
    // 批次十五：描一圈细边，日间浅底上也能看出这是一块可点的胶囊
    iconBox.layer.borderWidth = 0.8;
    iconBox.layer.borderColor = [UIColor colorWithWhite:(self.night ? 1.0 : 0.0)
                                                  alpha:(self.night ? 0.30 : 0.26)].CGColor;
    iconBox.userInteractionEnabled = NO;
    iconBox.tag = kNESMenuIconBoxTag;
    [row addSubview:iconBox];

    // 位图图标：统一 AspectFit，禁止 AlwaysTemplate（多色玻璃渐变会被模板渲染抹平层次）
    UIImageView *iconView = [[UIImageView alloc] initWithFrame:CGRectMake((kNESMenuIconBox - kNESMenuIconSize) * 0.5,
                                                                         (kNESMenuIconBox - kNESMenuIconSize) * 0.5,
                                                                         kNESMenuIconSize,
                                                                         kNESMenuIconSize)];
    iconView.userInteractionEnabled = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.backgroundColor = [UIColor clearColor];
    iconView.image = NESMenuIconImage(iconName, self.night);
    [iconBox addSubview:iconView];

    // 主行不显示文字（口径：主行删文字只留图标），仅在副标题有内容时才建标签
    if (subtitle.length > 0) {
        UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        subLabel.text = subtitle;
        subLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
        subLabel.textColor = subInk;
        subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        subLabel.userInteractionEnabled = NO;
        subLabel.tag = kNESMenuSubTag;
        [row addSubview:subLabel];
    }

    if (title.length > 0) {
        // title 仅用于无障碍语义，不参与布局
        row.accessibilityLabel = title;
    }

    if (available) {
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:action];
        tap.cancelsTouchesInView = NO;
        [row addGestureRecognizer:tap];
    }

    return row;
}

#pragma mark 交互

- (void)handleBackgroundTap:(UITapGestureRecognizer *)gesture {
    [self playDismissAnimationAnimated:YES];
}

- (void)handleQuickTap {
    if (!self.quickEnabled) return;
    void (^cb)(void) = self.onQuick;
    [self playDismissAnimationAnimated:YES];
    if (cb) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * (double)NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ cb(); });
}

- (void)handleFavTap {
    void (^cb)(void) = self.onFav;
    [self playDismissAnimationAnimated:YES];
    if (cb) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * (double)NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ cb(); });
}

#pragma mark 布局

- (void)layoutSubviews {
    [super layoutSubviews];

    self.dimView.frame = self.bounds;

    CGFloat maxWidth = MAX(220.0, self.bounds.size.width - 56.0);
    CGFloat cardW = MIN(kNESMenuCardWidth, maxWidth);
    CGFloat cardH = kNESMenuPadY * 2.0 + kNESMenuTitleH + 8.0 + kNESMenuRowH * 2.0;

    self.card.frame = CGRectMake(floor((self.bounds.size.width - cardW) * 0.5),
                                 floor((self.bounds.size.height - cardH) * 0.5) - 8.0,
                                 cardW, cardH);
    self.card.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.card.bounds
                                                           cornerRadius:kNESMenuCorner].CGPath;

    self.glass.frame = self.card.bounds;
    self.tint.frame = self.glass.contentView.bounds;

    CGFloat innerW = cardW - kNESMenuPadX * 2.0;
    self.titleLabel.frame = CGRectMake(kNESMenuPadX, kNESMenuPadY, innerW, kNESMenuTitleH);
    self.separator.frame = CGRectMake(kNESMenuPadX + 6.0, CGRectGetMaxY(self.titleLabel.frame) + 4.0,
                                      innerW - 12.0, 0.5);

    CGFloat rowY = CGRectGetMaxY(self.separator.frame) + 4.0;

    NSMutableArray<UIView *> *rows = [NSMutableArray array];
    for (UIView *sub in self.card.subviews) {
        if (sub.tag == kNESMenuRowTag) [rows addObject:sub];
    }
    for (NSUInteger i = 0; i < rows.count; i++) {
        UIView *row = rows[i];
        row.frame = CGRectMake(kNESMenuPadX, rowY + (CGFloat)i * kNESMenuRowH, innerW, kNESMenuRowH);

        UIView *iconBox = [row viewWithTag:kNESMenuIconBoxTag];
        UILabel *subLabel = (UILabel *)[row viewWithTag:kNESMenuSubTag];
        UILabel *pillLabel = (UILabel *)[row viewWithTag:kNESMenuPillLabelTag];

        // 批次十七：胶囊行双通道判定——带 pillLabel 或打过 pill 标识都算，避免标签被挪动后整行退回小图标
        BOOL isPillRow = (iconBox != nil) &&
                         (pillLabel != nil ||
                          [iconBox.accessibilityIdentifier isEqualToString:kNESMenuPillIdentifier]);
        if (isPillRow) {
            CGFloat pillW = MIN(kNESMenuPillW, MAX(96.0, innerW - 96.0));
            iconBox.frame = CGRectMake(floor((innerW - pillW) * 0.5),
                                       floor((kNESMenuRowH - kNESMenuPillH) * 0.5),
                                       pillW, kNESMenuPillH);
            iconBox.layer.cornerRadius = kNESMenuPillH * 0.5;
            iconBox.layer.borderWidth = MAX(iconBox.layer.borderWidth, 1.6);

            UIImageView *iconView = nil;
            for (UIView *sub in iconBox.subviews) {
                if ([sub isKindOfClass:[UIImageView class]]) { iconView = (UIImageView *)sub; break; }
            }
            if (iconView) {
                iconView.frame = CGRectMake(12.0, floor((kNESMenuPillH - kNESMenuPillIcon) * 0.5),
                                            kNESMenuPillIcon, kNESMenuPillIcon);
            }
            CGFloat textX = iconView ? CGRectGetMaxX(iconView.frame) + 7.0 : 12.0;
            pillLabel.frame = CGRectMake(textX, 0.0, pillW - textX - 12.0, kNESMenuPillH);
        } else if (iconBox) {
            // 普通图标行：图标盒整体垂直居中，无副标题时也不偏移
            iconBox.frame = CGRectMake(8.0, floor((kNESMenuRowH - kNESMenuIconBox) * 0.5), kNESMenuIconBox, kNESMenuIconBox);
        }

        if (subLabel) {
            CGFloat textX = CGRectGetMaxX(iconBox.frame) + 12.0;
            CGFloat textW = innerW - textX - 10.0;
            subLabel.frame = CGRectMake(textX, floor((kNESMenuRowH - 16.0) * 0.5), textW, 16.0);
        }
    }
}

#pragma mark 动效

- (void)playPresentAnimation {
    self.alpha = 0.0;
    self.dimView.alpha = 0.0;
    self.card.transform = CGAffineTransformMakeScale(0.94, 0.94);
    self.card.center = CGPointMake(self.card.center.x, self.card.center.y + 12.0);

    [UIView animateWithDuration:0.30
                          delay:0.0
         usingSpringWithDamping:0.82
          initialSpringVelocity:0.2
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self.alpha = 1.0;
        self.dimView.alpha = 1.0;
        self.card.transform = CGAffineTransformIdentity;
        self.card.center = CGPointMake(self.card.center.x, self.card.center.y - 12.0);
    } completion:nil];
}

- (void)playDismissAnimationAnimated:(BOOL)animated {
    if (self.closing) return;
    self.closing = YES;

    void (^finish)(void) = ^{
        if (gNESPresentingMenu == self) gNESPresentingMenu = nil;
        [self removeFromSuperview];
    };

    if (!animated) {
        finish();
        return;
    }

    [UIView animateWithDuration:0.18
                          delay:0.0
                        options:(UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
        self.alpha = 0.0;
        self.card.transform = CGAffineTransformMakeScale(0.96, 0.96);
    } completion:^(BOOL finished) {
        finish();
    }];
}

- (void)dealloc {
    if (gNESPresentingMenu == self) gNESPresentingMenu = nil;
}

@end
