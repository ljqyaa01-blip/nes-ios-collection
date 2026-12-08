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
static const CGFloat kNESMenuRowH      = 58.0;
static const CGFloat kNESMenuPadX      = 10.0;
static const CGFloat kNESMenuPadY      = 14.0;

#pragma mark - 图标（自绘，不依赖图片资源）

static UIBezierPath *NESMenuStarPath(CGFloat size) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    CGFloat center = size * 0.5;
    CGFloat outer = size * 0.48;
    CGFloat inner = outer * 0.44;
    for (NSInteger i = 0; i < 10; i++) {
        CGFloat radius = (i % 2 == 0) ? outer : inner;
        CGFloat angle = -M_PI_2 + (CGFloat)i * M_PI / 5.0;
        CGPoint p = CGPointMake(center + cos(angle) * radius, center + sin(angle) * radius);
        if (i == 0) [path moveToPoint:p]; else [path addLineToPoint:p];
    }
    [path closePath];
    return path;
}

static UIBezierPath *NESMenuClockPath(CGFloat size) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    CGFloat c = size * 0.5;
    CGFloat r = size * 0.40;
    [path addArcWithCenter:CGPointMake(c, c) radius:r startAngle:0.0 endAngle:(CGFloat)(M_PI * 2.0) clockwise:YES];
    UIBezierPath *hand = [UIBezierPath bezierPath];
    [hand moveToPoint:CGPointMake(c, c)];
    [hand addLineToPoint:CGPointMake(c, c - r * 0.62)];
    [hand moveToPoint:CGPointMake(c, c)];
    [hand addLineToPoint:CGPointMake(c + r * 0.50, c + r * 0.14)];
    [path appendPath:hand];
    return path;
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
    _dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.18];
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
    [_card addSubview:_glass];

    // 极淡 tint：保证毛玻璃通透的同时，文字仍然可读
    _tint = [[UIView alloc] initWithFrame:CGRectZero];
    _tint.userInteractionEnabled = NO;
    _tint.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    [_glass.contentView addSubview:_tint];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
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

    self.dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:(dark ? 0.32 : 0.16)];

    if (@available(iOS 13.0, *)) {
        self.glass.effect = [UIBlurEffect effectWithStyle:(dark ? UIBlurEffectStyleSystemUltraThinMaterialDark
                                                          : UIBlurEffectStyleSystemUltraThinMaterialLight)];
    } else {
        self.glass.effect = [UIBlurEffect effectWithStyle:(dark ? UIBlurEffectStyleDark : UIBlurEffectStyleLight)];
    }

    self.tint.backgroundColor = [UIColor colorWithWhite:(dark ? 0.0 : 1.0) alpha:(dark ? 0.14 : 0.12)];

    self.card.layer.borderWidth = 0.8;
    self.card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(dark ? 0.20 : 0.46)].CGColor;

    self.titleLabel.text = (title.length > 0 ? title : @"游戏");
    self.titleLabel.textColor = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.95 : 0.86)];
    self.separator.backgroundColor = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.14 : 0.10)];

    UIColor *ink = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.94 : 0.88)];
    UIColor *subInk = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.56 : 0.48)];
    UIColor *iconInk = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.92 : 0.80)];
    UIColor *iconBg = [UIColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:(dark ? 0.10 : 0.06)];

    UIView *quickRow = [self makeRowWithIconPath:NESMenuClockPath(26.0)
                                      iconStroke:NO
                                          tint:iconInk
                                        iconBg:iconBg
                                           ink:ink
                                        subInk:subInk
                                           title:quickTitle
                                        subtitle:quickSubtitle
                                       available:self.quickEnabled
                                          action:@selector(handleQuickTap)];

    NSString *favTitle = self.favIsOn ? @"取消收藏" : @"加入收藏";
    NSString *favSubtitle = self.favIsOn ? @"从「我的收藏」里移除" : @"收藏后可在收藏页直达";
    UIView *favRow = [self makeRowWithIconPath:NESMenuStarPath(26.0)
                                    iconStroke:(!self.favIsOn)
                                        tint:iconInk
                                      iconBg:iconBg
                                         ink:ink
                                      subInk:subInk
                                         title:favTitle
                                      subtitle:favSubtitle
                                     available:YES
                                        action:@selector(handleFavTap)];

    [self.card addSubview:quickRow];
    [self.card addSubview:favRow];

    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (UIView *)makeRowWithIconPath:(UIBezierPath *)iconPath
                     iconStroke:(BOOL)iconStroke
                           tint:(UIColor *)tint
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
    row.tag = 9000;

    UIView *iconBox = [[UIView alloc] initWithFrame:CGRectZero];
    iconBox.backgroundColor = iconBg;
    iconBox.layer.cornerRadius = 15.0;
    iconBox.userInteractionEnabled = NO;
    [row addSubview:iconBox];

    CAShapeLayer *icon = [CAShapeLayer layer];
    icon.path = iconPath.CGPath;
    icon.fillColor = (iconStroke ? [UIColor clearColor].CGColor : tint.CGColor);
    icon.strokeColor = tint.CGColor;
    icon.lineWidth = 1.6;
    icon.frame = CGRectMake(7.0, 7.0, 26.0, 26.0);
    [iconBox.layer addSublayer:icon];

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    titleLabel.textColor = ink;
    titleLabel.userInteractionEnabled = NO;
    [row addSubview:titleLabel];

    UILabel *subLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    subLabel.text = subtitle;
    subLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    subLabel.textColor = subInk;
    subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    subLabel.userInteractionEnabled = NO;
    [row addSubview:subLabel];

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
        if (sub.tag == 9000) [rows addObject:sub];
    }
    for (NSUInteger i = 0; i < rows.count; i++) {
        UIView *row = rows[i];
        row.frame = CGRectMake(kNESMenuPadX, rowY + (CGFloat)i * kNESMenuRowH, innerW, kNESMenuRowH);

        UIView *iconBox = nil;
        UILabel *titleLabel = nil;
        UILabel *subLabel = nil;
        for (UIView *sub in row.subviews) {
            if ([sub isKindOfClass:[UILabel class]]) {
                if (!titleLabel) titleLabel = (UILabel *)sub; else subLabel = (UILabel *)sub;
            } else if (!iconBox) {
                iconBox = sub;
            }
        }

        iconBox.frame = CGRectMake(8.0, (kNESMenuRowH - 30.0) * 0.5, 30.0, 30.0);

        CGFloat textX = CGRectGetMaxX(iconBox.frame) + 12.0;
        CGFloat textW = innerW - textX - 10.0;
        titleLabel.frame = CGRectMake(textX, 10.0, textW, 20.0);
        subLabel.frame = CGRectMake(textX, 30.0, textW, 16.0);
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
