#import "NESSeriesOpening.h"
#import "NESSettings.h"
#import "AudioOut.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>

static NSString *const kOpeningKey = @"nes.opening.style";
static NSString *const kSeriesFavKey = @"nes.series.favorites";
static NSString *const kSeriesDeletedKey = @"nes.series.deleted";

@implementation NESOpeningStyle
+ (NSArray<NSString *> *)names { return @[@"像素粒子", @"CRT开机", @"卡带插入", @"玻璃门", @"像素蘑菇", @"手柄节奏"]; }
+ (NSInteger)currentIndex {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (![d objectForKey:kOpeningKey]) return 3; // 默认玻璃门（原有）
    NSInteger i = [d integerForKey:kOpeningKey];
    return (i < 0 || i > 5) ? 3 : i;
}
+ (void)setCurrentIndex:(NSInteger)idx {
    [[NSUserDefaults standardUserDefaults] setInteger:MAX(0, MIN(5, idx)) forKey:kOpeningKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
+ (NSTimeInterval)durationForIndex:(NSInteger)idx { return idx == 3 ? 4.0 : 2.2; }
@end

#pragma mark - 系列页
@interface NESSeriesPageView () <UIScrollViewDelegate>
@end
@implementation NESSeriesPageView {
    UIScrollView *_scroll;
    UIView *_detail;
    UIScrollView *_detailScroll;
    UILabel *_detailTitle;
    NSArray<NSDictionary *> *_series;      // {name,count,games:[{id,name}]}
    NSSet<NSString *> *_packageIds;        // 包内前100可启动
    NSDictionary<NSString *, NSDictionary *> *_packageById;
    CGFloat _night;
    NSString *_openSeries;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    _scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scroll.backgroundColor = [UIColor clearColor];
    _scroll.alwaysBounceVertical = YES;
    _scroll.showsVerticalScrollIndicator = NO;
    [self addSubview:_scroll];
    _detail = [[UIView alloc] initWithFrame:CGRectZero];
    _detail.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.55];
    _detail.hidden = YES;
    [self addSubview:_detail];
    UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
    [back setTitle:@"‹ 系列" forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    [back setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    back.frame = CGRectMake(14, 8, 90, 36);
    [back addTarget:self action:@selector(closeDetail) forControlEvents:UIControlEventTouchUpInside];
    [_detail addSubview:back];
    _detailTitle = [[UILabel alloc] initWithFrame:CGRectMake(110, 8, 500, 36)];
    _detailTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    _detailTitle.textColor = [UIColor whiteColor];
    [_detail addSubview:_detailTitle];
    _detailScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _detailScroll.alwaysBounceVertical = YES;
    [_detail addSubview:_detailScroll];
    [self loadSeriesData];
    return self;
}
- (void)loadSeriesData {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"series" ofType:@"json"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    id root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSArray *list = [root isKindOfClass:[NSArray class]] ? root : @[];
    NSSet *deleted = [NSSet setWithArray:[[NSUserDefaults standardUserDefaults] arrayForKey:kSeriesDeletedKey] ?: @[]];
    NSMutableArray *keep = [NSMutableArray array];
    for (NSDictionary *s in list) if (![deleted containsObject:s[@"name"]]) [keep addObject:s];
    _series = [self sortedSeries:keep];
}
- (NSArray *)sortedSeries:(NSArray *)list {
    NSArray *favs = [[NSUserDefaults standardUserDefaults] arrayForKey:kSeriesFavKey] ?: @[];
    return [list sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSUInteger fa = [favs indexOfObject:a[@"name"]], fb = [favs indexOfObject:b[@"name"]];
        BOOL aFav = fa != NSNotFound, bFav = fb != NSNotFound;
        if (aFav != bFav) return aFav ? NSOrderedAscending : NSOrderedDescending;
        if (aFav && fa != fb) return fa < fb ? NSOrderedAscending : NSOrderedDescending;
        NSInteger ca = [a[@"count"] integerValue], cb = [b[@"count"] integerValue];
        return ca == cb ? [a[@"name"] compare:b[@"name"]] : (ca > cb ? NSOrderedAscending : NSOrderedDescending);
    }];
}
- (void)reloadWithGames:(NSArray<NSDictionary *> *)games night:(CGFloat)night {
    _night = night;
    NSMutableSet *ids = [NSMutableSet set];
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    for (NSDictionary *g in games) {
        NSString *gid = g[@"id"];
        if (gid.length) { [ids addObject:gid]; byId[gid] = g; }
    }
    _packageIds = ids; _packageById = byId;
    [self loadSeriesData];
    [self rebuild];
}
- (void)applyThemeNight:(CGFloat)night { _night = night; [self rebuild]; }
- (void)toggleFavoriteSeries:(NSString *)name {
    NSMutableArray *favs = [NSMutableArray arrayWithArray:[[NSUserDefaults standardUserDefaults] arrayForKey:kSeriesFavKey] ?: @[]];
    if ([favs containsObject:name]) [favs removeObject:name]; else [favs insertObject:name atIndex:0];
    [[NSUserDefaults standardUserDefaults] setObject:favs forKey:kSeriesFavKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    _series = [self sortedSeries:_series];
    [self rebuild];
}
- (void)removeSeriesLocally:(NSString *)name {
    NSMutableArray *del = [NSMutableArray arrayWithArray:[[NSUserDefaults standardUserDefaults] arrayForKey:kSeriesDeletedKey] ?: @[]];
    if (![del containsObject:name]) [del addObject:name];
    [[NSUserDefaults standardUserDefaults] setObject:del forKey:kSeriesDeletedKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self loadSeriesData];
    [self closeDetail];
    [self rebuild];
}
- (UIColor *)ink { return _night > 0.5 ? [UIColor whiteColor] : [UIColor colorWithWhite:0.12 alpha:1]; }
- (void)rebuild {
    for (UIView *v in [_scroll.subviews copy]) [v removeFromSuperview];
    CGFloat W = CGRectGetWidth(self.bounds);
    if (W < 10) return;
    NSInteger cols = W > 700 ? 4 : 3;
    CGFloat gap = 12, inset = 18;
    CGFloat cw = floor((W - inset * 2 - gap * (cols - 1)) / cols);
    CGFloat ch = 132;
    NSArray *favs = [[NSUserDefaults standardUserDefaults] arrayForKey:kSeriesFavKey] ?: @[];
    for (NSUInteger i = 0; i < _series.count; i++) {
        NSDictionary *s = _series[i];
        CGFloat x = inset + (i % cols) * (cw + gap);
        CGFloat y = 14 + (i / cols) * (ch + gap);
        UIControl *card = [[UIControl alloc] initWithFrame:CGRectMake(x, y, cw, ch)];
        card.tag = (NSInteger)i;
        card.clipsToBounds = YES;
        // v1.7.3 精致玻璃卡:渐变底+高光描边+柔影
        CAGradientLayer *grad = [CAGradientLayer layer];
        grad.frame = card.bounds;
        grad.cornerRadius = 18;
        grad.colors = _night > 0.5
            ? @[(id)[UIColor colorWithRed:0.20 green:0.22 blue:0.34 alpha:0.92].CGColor,
                (id)[UIColor colorWithRed:0.08 green:0.09 blue:0.16 alpha:0.94].CGColor]
            : @[(id)[UIColor colorWithWhite:1.0 alpha:0.94].CGColor,
                (id)[UIColor colorWithRed:0.92 green:0.95 blue:1.0 alpha:0.92].CGColor];
        grad.startPoint = CGPointMake(0, 0); grad.endPoint = CGPointMake(0, 1);
        [card.layer insertSublayer:grad atIndex:0];
        card.layer.cornerRadius = 18;
        card.layer.borderWidth = 1.2;
        card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.65].CGColor;
        card.layer.shadowColor = [UIColor blackColor].CGColor;
        card.layer.shadowOpacity = 0.28; card.layer.shadowRadius = 9;
        card.layer.shadowOffset = CGSizeMake(0, 4);
        NSArray *games = s[@"games"];
        NSMutableArray *covers = [NSMutableArray array];
        for (NSDictionary *g in games) {
            NSString *gid = g[@"id"];
            if (gid.length && [self isInPackage:g]) [covers addObject:gid];
            if (covers.count >= 4) break;
        }
        if (covers.count == 0 && games.count) {
            for (NSDictionary *g in games) { if ([g[@"id"] length]) [covers addObject:g[@"id"]]; if (covers.count >= 4) break; }
        }
        CGFloat covH = 66;
        CGFloat covInset = 6;
        CGFloat covW = cw - covInset * 2;
        for (NSUInteger c = 0; c < covers.count; c++) {
            NSString *name = [NSString stringWithFormat:@"frames/%@", [covers[c] lowercaseString]];
            NSString *pp = [[NSBundle mainBundle] pathForResource:name ofType:@"png"];
            UIImage *img = pp ? [UIImage imageWithContentsOfFile:pp] : nil;
            UIImageView *iv = [[UIImageView alloc] initWithImage:img];
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.clipsToBounds = YES;
            iv.backgroundColor = [UIColor colorWithRed:0.85 green:0.55 blue:0.15 alpha:1];
            CGFloat eachW = covW / MAX(1, (NSInteger)covers.count);
            iv.frame = CGRectMake(covInset + c * eachW + (c ? 1 : 0), covInset, eachW - (c ? 1 : 0), covH);
            iv.layer.cornerRadius = 12;
            iv.layer.maskedCorners = (c == 0 ? (kCALayerMinXMinYCorner | kCALayerMinXMaxYCorner) : 0)
                                   | (c == covers.count - 1 ? (kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner) : 0);
            [card addSubview:iv];
        }
        // 系列名正下方居中艺术字:描边+投影
        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(6, covH + 12, cw - 12, 26)];
        NSString *title = [favs containsObject:s[@"name"]] ? [@"★ " stringByAppendingString:s[@"name"]] : s[@"name"];
        NSMutableAttributedString *art = [[NSMutableAttributedString alloc] initWithString:title];
        [art addAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightBlack],
                             NSForegroundColorAttributeName: _night > 0.5 ? [UIColor whiteColor] : [UIColor colorWithRed:0.10 green:0.14 blue:0.30 alpha:1],
                             NSStrokeColorAttributeName: [UIColor colorWithRed:0.95 green:0.45 blue:0.10 alpha:0.85],
                             NSStrokeWidthAttributeName: @-1.2} range:NSMakeRange(0, title.length)];
        name.attributedText = art;
        name.textAlignment = NSTextAlignmentCenter;
        name.adjustsFontSizeToFitWidth = YES; name.minimumScaleFactor = 0.65;
        name.layer.shadowColor = [UIColor blackColor].CGColor;
        name.layer.shadowOpacity = 0.25; name.layer.shadowRadius = 2; name.layer.shadowOffset = CGSizeMake(0, 1);
        [card addSubview:name];
        // 数量胶囊居中下一行
        UILabel *count = [[UILabel alloc] initWithFrame:CGRectMake((cw - 64) / 2, covH + 42, 64, 18)];
        count.text = [NSString stringWithFormat:@"%@ 款", s[@"count"]];
        count.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
        count.textColor = [UIColor whiteColor];
        count.textAlignment = NSTextAlignmentCenter;
        count.backgroundColor = [UIColor colorWithRed:0.92 green:0.42 blue:0.10 alpha:0.95];
        count.layer.cornerRadius = 9; count.clipsToBounds = YES;
        [card addSubview:count];
        [card addTarget:self action:@selector(cardTapped:) forControlEvents:UIControlEventTouchUpInside];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(cardLongPressed:)];
        [card addGestureRecognizer:lp];
        [_scroll addSubview:card];
    }
    NSUInteger rows = (_series.count + cols - 1) / MAX(1, cols);
    _scroll.contentSize = CGSizeMake(W, 14 + rows * (ch + gap) + 70);
    if (_openSeries) [self openDetailForName:_openSeries];
}
- (void)cardTapped:(UIControl *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)_series.count) return;
    [self openDetailForName:_series[sender.tag][@"name"]];
}
- (void)cardLongPressed:(UILongPressGestureRecognizer *)lp {
    if (lp.state != UIGestureRecognizerStateBegan) return;
    UIControl *card = (UIControl *)lp.view;
    if (card.tag < 0 || card.tag >= (NSInteger)_series.count) return;
    NSDictionary *s = _series[card.tag];
    NSMutableArray *idents = [NSMutableArray array];
    for (NSDictionary *g in s[@"games"]) if ([g[@"id"] length]) [idents addObject:g[@"id"]];
    NSArray *favs = [[NSUserDefaults standardUserDefaults] arrayForKey:kSeriesFavKey] ?: @[];
    if (self.onSeriesAction) self.onSeriesAction(s[@"name"], idents, [favs containsObject:s[@"name"]]);
}
- (void)openDetailForName:(NSString *)name {
    NSDictionary *found = nil;
    for (NSDictionary *s in _series) if ([s[@"name"] isEqualToString:name]) { found = s; break; }
    if (!found) return;
    _openSeries = name;
    _detailTitle.text = [NSString stringWithFormat:@"%@系列 · %@款", name, found[@"count"]];
    for (UIView *v in [_detailScroll.subviews copy]) [v removeFromSuperview];
    CGFloat W = CGRectGetWidth(self.bounds);
    NSInteger cols = 6;
    CGFloat gap = 10, inset = 16;
    CGFloat cw = floor((W - inset * 2 - gap * (cols - 1)) / cols);
    CGFloat ch = 104;
    NSArray *games = found[@"games"];
    for (NSUInteger i = 0; i < games.count; i++) {
        NSDictionary *g = games[i];
        NSString *gid = g[@"id"] ?: @"";
        BOOL inPkg = [self isInPackage:g];
        CGFloat x = inset + (i % cols) * (cw + gap);
        CGFloat y = 10 + (i / cols) * (ch + gap);
        UIControl *card = [[UIControl alloc] initWithFrame:CGRectMake(x, y, cw, ch)];
        card.backgroundColor = inPkg ? [UIColor colorWithRed:0.35 green:0.75 blue:0.95 alpha:0.9]
                                     : [UIColor colorWithWhite:0.35 alpha:0.75];
        card.layer.cornerRadius = 12;
        card.alpha = inPkg ? 1.0 : 0.75;
        NSString *p = [[NSBundle mainBundle] pathForResource:[NSString stringWithFormat:@"frames/%@", [gid lowercaseString]] ofType:@"png"];
        UIImageView *iv = [[UIImageView alloc] initWithImage:(p ? [UIImage imageWithContentsOfFile:p] : nil)];
        iv.contentMode = UIViewContentModeScaleToFill;
        iv.clipsToBounds = YES;
        iv.frame = CGRectMake(4, 4, cw - 8, ch - 34);
        iv.layer.cornerRadius = 8;
        [card addSubview:iv];
        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(4, ch - 28, cw - 8, 24)];
        lab.text = inPkg ? g[@"name"] : [NSString stringWithFormat:@"%@（未导入）", g[@"name"]];
        lab.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
        lab.textColor = [UIColor whiteColor];
        lab.adjustsFontSizeToFitWidth = YES; lab.minimumScaleFactor = 0.6;
        lab.numberOfLines = 2;
        [card addSubview:lab];
        card.accessibilityLabel = gid;
        [card addTarget:self action:@selector(gameTapped:) forControlEvents:UIControlEventTouchUpInside];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(gameLongPressed:)];
        [card addGestureRecognizer:lp];
        [_detailScroll addSubview:card];
    }
    NSUInteger rows = (games.count + cols - 1) / cols;
    _detailScroll.contentSize = CGSizeMake(W, 10 + rows * (ch + gap) + 70);
    _detail.hidden = NO;
    [self setNeedsLayout];
}
- (BOOL)isInPackage:(NSDictionary *)g {
    NSString *gid = g[@"id"];
    if (!gid.length || ![_packageIds containsObject:gid]) return NO;
    NSString *title = _packageById[gid][@"title"];
    NSString *name = g[@"name"];
    // extra 19款 id 与原库有冲突，必须 id+游戏名同时对上才算包内
    return title.length == 0 || name.length == 0 || [title isEqualToString:name];
}
- (void)gameTapped:(UIControl *)sender {
    NSString *gid = sender.accessibilityLabel;
    if (gid.length && [_packageIds containsObject:gid] && self.onOpenIdentifier) self.onOpenIdentifier(gid);
}
- (void)gameLongPressed:(UILongPressGestureRecognizer *)lp {
    if (lp.state != UIGestureRecognizerStateBegan) return;
    NSString *gid = lp.view.accessibilityLabel;
    if (gid.length && [_packageIds containsObject:gid] && self.onLongPressIdentifier) self.onLongPressIdentifier(gid);
}
- (void)closeDetail { _openSeries = nil; _detail.hidden = YES; }
- (void)layoutSubviews {
    [super layoutSubviews];
    _scroll.frame = self.bounds;
    _detail.frame = self.bounds;
    _detailScroll.frame = CGRectMake(0, 48, CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds) - 48);
    static CGFloat lastW = 0;
    if (fabs(CGRectGetWidth(self.bounds) - lastW) > 1) { lastW = CGRectGetWidth(self.bounds); [self rebuild]; }
}
@end

#pragma mark - 开场覆盖层
static AVAudioPlayer *gOpeningPlayer = nil;
@implementation NESOpeningOverlayView {
    NSInteger _style;
    void (^_completion)(void);
    BOOL _done;
    CGSize _builtSize;
}
+ (void)playSoundForStyle:(NSInteger)idx {
    if (!NESMenuSoundsEnabled()) return;
    NSArray *names = @[@"sfx_open_particles", @"sfx_open_crt", @"sfx_open_insert",
                       @"sfx_door", @"sfx_open_mushroom", @"sfx_open_rhythm"];
    if (idx < 0 || idx >= (NSInteger)names.count) return;
    NSString *path = [[NSBundle mainBundle] pathForResource:names[idx] ofType:@"m4a"];
    if (!path) return;
    // 开场音效不抢占游戏音频会话类别，仅短播
    gOpeningPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil];
    gOpeningPlayer.volume = 0.85;
    [gOpeningPlayer play];
}
+ (void)playStyle:(NSInteger)idx inView:(UIView *)host completion:(void (^)(void))completion {
    NESOpeningOverlayView *v = [[NESOpeningOverlayView alloc] initWithFrame:host.bounds];
    v->_style = idx;
    v->_completion = [completion copy];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:v];
    [self playSoundForStyle:idx];
    [v setNeedsLayout];
    [v layoutIfNeeded];
    NSTimeInterval dur = [NESOpeningStyle durationForIndex:idx];
    __weak typeof(v) weakV = v;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakV finish];
    });
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.96];
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(finish)]];
    }
    return self;
}
- (void)finish {
    if (_done) return; _done = YES;
    [gOpeningPlayer stop];
    void (^c)(void) = _completion; _completion = nil;
    [UIView animateWithDuration:0.25 animations:^{ self.alpha = 0; } completion:^(BOOL f) {
        [self removeFromSuperview];
        if (c) c();
    }];
}
- (UILabel *)centerLabel:(NSString *)text size:(CGFloat)size color:(UIColor *)color y:(CGFloat)y {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, y, CGRectGetWidth(self.bounds), 60)];
    l.text = text; l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:size weight:UIFontWeightBlack];
    l.textColor = color;
    [self addSubview:l];
    return l;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    // v1.7.3 冷启动横屏尺寸未定/旋转/五主题切换后 bounds 变化:按最终尺寸重建,防移位
    CGSize sz = self.bounds.size;
    if (_done || sz.width < 10 || sz.height < 10) return;
    if (fabs(sz.width - _builtSize.width) < 1 && fabs(sz.height - _builtSize.height) < 1) return;
    _builtSize = sz;
    for (UIView *v in [self.subviews copy]) [v removeFromSuperview];
    [self.layer removeAllAnimations];
    [self buildAnimation];
}
- (void)buildAnimation {
    CGFloat W = CGRectGetWidth(self.bounds), H = CGRectGetHeight(self.bounds);
    CGFloat cx = W / 2, cy = H / 2;
    if (_style == 0) { // 像素粒子汇聚
        for (int i = 0; i < 90; i++) {
            UIView *p = [[UIView alloc] initWithFrame:CGRectMake(arc4random_uniform(MAX(1,(int)W)), arc4random_uniform(MAX(1,(int)H)), 7, 7)];
            p.backgroundColor = (i % 3 == 0) ? [UIColor redColor] : (i % 3 == 1 ? [UIColor whiteColor] : [UIColor cyanColor]);
            [self addSubview:p];
            CGFloat tx = cx - 90 + (i % 18) * 10, ty = cy - 30 + (i / 18) * 12;
            [UIView animateWithDuration:1.2 delay:0.02 * (i % 10) options:UIViewAnimationOptionCurveEaseInOut
                             animations:^{ p.center = CGPointMake(tx, ty); } completion:nil];
        }
        UILabel *l = [self centerLabel:@"NES 经典合集" size:34 color:[UIColor whiteColor] y:cy + 50];
        l.alpha = 0;
        [UIView animateWithDuration:0.6 delay:1.2 options:0 animations:^{ l.alpha = 1; } completion:nil];
    } else if (_style == 1) { // CRT
        UIView *line = [[UIView alloc] initWithFrame:CGRectMake(W * 0.15, cy, W * 0.7, 3)];
        line.backgroundColor = [UIColor whiteColor];
        [self addSubview:line];
        for (int i = 0; i < 18; i++) {
            UIView *scan = [[UIView alloc] initWithFrame:CGRectMake(W * 0.15, cy - 90 + i * 10, W * 0.7, 1)];
            scan.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
            scan.alpha = 0; [self addSubview:scan];
            [UIView animateWithDuration:0.4 delay:0.5 + i * 0.03 options:0 animations:^{ scan.alpha = 1; } completion:nil];
        }
        [UIView animateWithDuration:0.5 animations:^{ line.frame = CGRectMake(W * 0.15, cy - 95, W * 0.7, 190); line.alpha = 0.12; } completion:nil];
        UILabel *l = [self centerLabel:@"NES 经典合集" size:36 color:[UIColor colorWithRed:0.4 green:1 blue:0.6 alpha:1] y:cy - 30];
        l.alpha = 0;
        [UIView animateWithDuration:0.15 delay:0.7 options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse
                         animations:^{ l.alpha = 1; } completion:nil];
        [self centerLabel:@"PRESS START" size:16 color:[UIColor whiteColor] y:cy + 40];
    } else if (_style == 2) { // 卡带插入
        UIView *console = [[UIView alloc] initWithFrame:CGRectMake(cx - 150, cy + 30, 300, 70)];
        console.backgroundColor = [UIColor colorWithWhite:0.85 alpha:1];
        console.layer.cornerRadius = 12;
        UIView *stripe = [[UIView alloc] initWithFrame:CGRectMake(0, 18, 300, 16)];
        stripe.backgroundColor = [UIColor redColor]; [console addSubview:stripe];
        [self addSubview:console];
        UIView *cart = [[UIView alloc] initWithFrame:CGRectMake(cx - 70, -140, 140, 150)];
        cart.backgroundColor = [UIColor colorWithRed:0.95 green:0.72 blue:0.18 alpha:1];
        cart.layer.cornerRadius = 10;
        UILabel *cl = [[UILabel alloc] initWithFrame:CGRectMake(8, 40, 124, 50)];
        cl.text = @"NES"; cl.textAlignment = NSTextAlignmentCenter;
        cl.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBlack];
        [cart addSubview:cl];
        [self addSubview:cart];
        [UIView animateWithDuration:0.9 delay:0.2 options:UIViewAnimationOptionCurveEaseIn
                         animations:^{ cart.center = CGPointMake(cx, cy - 5); } completion:^(BOOL f) {
            UILabel *l = [self centerLabel:@"NES 经典合集" size:30 color:[UIColor whiteColor] y:cy + 115];
            l.alpha = 0;
            [UIView animateWithDuration:0.5 animations:^{ l.alpha = 1; } completion:nil];
        }];
    } else if (_style == 4) { // 像素蘑菇收集金币
        for (int i = 0; i < 6; i++) {
            UILabel *coin = [self centerLabel:@"●" size:26 color:[UIColor yellowColor] y:cy - 70];
            coin.frame = CGRectMake(cx - 180 + i * 65, cy - 70, 40, 40);
            coin.alpha = 0;
            [UIView animateWithDuration:0.2 delay:0.25 + i * 0.22 options:0 animations:^{ coin.alpha = 1; } completion:nil];
        }
        UILabel *m = [self centerLabel:@"🍄" size:54 color:[UIColor whiteColor] y:cy];
        m.frame = CGRectMake(cx - 200, cy, 70, 70);
        [UIView animateKeyframesWithDuration:1.6 delay:0.1 options:0 animations:^{
            for (int i = 0; i < 6; i++) {
                [UIView addKeyframeWithRelativeStartTime:i / 6.0 relativeDuration:1 / 12.0 animations:^{
                    m.center = CGPointMake(cx - 165 + i * 65, cy - 35);
                }];
                [UIView addKeyframeWithRelativeStartTime:(i + 0.5) / 6.0 relativeDuration:1 / 12.0 animations:^{
                    m.center = CGPointMake(cx - 135 + i * 65, cy + 20);
                }];
            }
        } completion:nil];
        [self centerLabel:@"NES 经典合集" size:28 color:[UIColor whiteColor] y:cy + 90];
    } else { // 手柄节奏
        UIImageView *pad = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"logo_pad_red_front"]];
        pad.contentMode = UIViewContentModeScaleAspectFit;
        pad.frame = CGRectMake(cx - 130, cy - 85, 260, 150);
        [self addSubview:pad];
        for (int i = 0; i < 8; i++) {
            UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(cx - 140 + i * 36, cy + 95, 20, 10)];
            bar.backgroundColor = (i % 2) ? [UIColor cyanColor] : [UIColor redColor];
            [self addSubview:bar];
            [UIView animateWithDuration:0.22 delay:i * 0.11
                                options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse
                             animations:^{ bar.frame = CGRectMake(bar.frame.origin.x, cy + 55, 20, 50); } completion:nil];
        }
        [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse
                         animations:^{ pad.transform = CGAffineTransformMakeScale(1.07, 1.07); } completion:nil];
        [self centerLabel:@"A  B  A  B" size:24 color:[UIColor whiteColor] y:cy + 70];
    }
}
@end

#pragma mark - 洞洞板两侧装饰 v1.7.3 手办级
@implementation NESPegboardDecorView {
    UIImageView *_leftFig;
    UIImageView *_rightFig;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor]; self.userInteractionEnabled = NO;
        _leftFig = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"decor_left"]];
        _rightFig = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"decor_right"]];
        for (UIImageView *iv in @[_leftFig, _rightFig]) {
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.layer.shadowColor = [UIColor blackColor].CGColor;
            iv.layer.shadowOpacity = 0.35; iv.layer.shadowRadius = 6; iv.layer.shadowOffset = CGSizeMake(0, 4);
            [self addSubview:iv];
        }
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds), H = CGRectGetHeight(self.bounds);
    CGFloat figW = MIN(112.0, W * 0.135), figH = figW * 1.55;
    CGFloat y = H * 0.52 - figH / 2;
    _leftFig.frame = CGRectMake(2, y, figW, figH);
    _rightFig.frame = CGRectMake(W - figW - 2, y, figW, figH);
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGFloat W = CGRectGetWidth(rect), H = CGRectGetHeight(rect);
    CGFloat figW = MIN(112.0, W * 0.135), figH = figW * 1.55;
    CGFloat shelfY = H * 0.52 + figH / 2 + 2;
    for (int side = 0; side < 2; side++) {
        CGFloat x = side == 0 ? 0 : W - figW - 4;
        // 木质小搁板+金属支架,手办站在搁板上
        [[UIColor colorWithRed:0.55 green:0.36 blue:0.20 alpha:0.95] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x, shelfY, figW + 4, 7) cornerRadius:3] fill];
        [[UIColor colorWithRed:0.72 green:0.50 blue:0.30 alpha:0.95] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x, shelfY, figW + 4, 3) cornerRadius:1.5] fill];
        [[UIColor colorWithWhite:0.25 alpha:0.8] setFill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(x + 8, shelfY + 7, 4, 12)] fill];
        [[UIBezierPath bezierPathWithRect:CGRectMake(x + figW - 12, shelfY + 7, 4, 12)] fill];
    }
}
@end
