//
//  PadButton.mm
//  红白机合集 - 虚拟按键
//

#import "PadButton.h"
#import "PadSkin.h"
#import <math.h>

static const CGFloat kPadButtonInset = 4.0;
static const CGFloat kPadButtonStrokeWidth = 1.5;

@implementation PadButton {
    BOOL _pressed;
    NSMutableSet<NSValue *> *_activeTouches;
    BOOL _dragging;
    BOOL _didMove;
    CGPoint _dragTouchOffset;
}

+ (instancetype)buttonWithShape:(PadButtonShape)shape {
    PadButton *button = [[PadButton alloc] initWithFrame:CGRectMake(0.0, 0.0, 64.0, 64.0)];
    button.shape = shape;
    return button;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _activeTouches = [NSMutableSet set];
        _pressed = NO;
        _dragging = NO;
        _didMove = NO;
        _dragTouchOffset = CGPointZero;

        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.clearsContextBeforeDrawing = YES;
        // 自主接收触摸：A 通道不依赖任何父容器的命中链
        self.userInteractionEnabled = YES;
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        self.inputEnabled = YES;
        self.shape = PadButtonShapeCircle;
    }
    return self;
}

- (void)setShape:(PadButtonShape)shape {
    _shape = shape;
    [self setNeedsDisplay];
}

- (UILabel *)titleLabel {
    if (!_titleLabel) {
        UILabel *label = [[UILabel alloc] initWithFrame:self.bounds];
        label.backgroundColor = [UIColor clearColor];
        label.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
        label.textAlignment = NSTextAlignmentCenter;
        label.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];
        label.userInteractionEnabled = NO;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.5;
        [self addSubview:label];
        _titleLabel = label;
    }
    return _titleLabel;
}

- (void)setEmphasized:(BOOL)emphasized {
    _emphasized = emphasized;
    [self setNeedsDisplay];
}

- (void)setGlassCapsule:(BOOL)glassCapsule {
    if (_glassCapsule == glassCapsule) return;
    _glassCapsule = glassCapsule;
    [self setNeedsDisplay];
}

- (void)setCapsuleCornerRadius:(CGFloat)capsuleCornerRadius {
    _capsuleCornerRadius = capsuleCornerRadius;
    [self setNeedsDisplay];
}

- (void)setBareIconOnly:(BOOL)bareIconOnly {
    if (_bareIconOnly == bareIconOnly) return;
    _bareIconOnly = bareIconOnly;
    [self setNeedsDisplay];
}

#pragma mark - 批次57 皮肤

- (void)setSkinPartName:(NSString *)skinPartName {
    _skinPartName = [skinPartName copy];
    [self setNeedsDisplay];
}

- (void)setSkinGlyphText:(NSString *)skinGlyphText {
    _skinGlyphText = [skinGlyphText copy];
    [self setNeedsDisplay];
}

/// 皮肤态字符：字高按可见直径 34% 定标，中心垂直略偏下 2.5%，双字符按 76% 直径限宽
- (void)drawSkinGlyphInBounds:(CGRect)b visibleDiameter:(CGFloat)D {
    if (_skinGlyphText.length == 0 || D <= 4.0) return;

    PadSkinGlyphStyle style = [PadSkin glyphStyleForCurrentSkin];
    if (style == PadSkinGlyphStyleNone) return;   // 有字版皮肤：字母在图里，不重复画
    // 批次58（v1.5.3）：糖果款字符由「细描边空心字」改为「粗白字 + 柔和深色描边 + 顶部高光」，
    // 字重用 Heavy 顶满可见圆，描边宽度收到 -4.0、透明度降到 0.62，避免出现旧版那圈生硬黑边。
    CGFloat fontSize = MAX(9.0, D * 0.47);
    CGFloat glyphWeightValue = (style == PadSkinGlyphStyleStroke) ? UIFontWeightHeavy : UIFontWeightBold;
    UIFont *font = [UIFont systemFontOfSize:fontSize weight:glyphWeightValue];

    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    ps.lineBreakMode = NSLineBreakByClipping;

    UIColor *fillColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    UIColor *strokeColor = nil;
    CGFloat strokeWidth = -4.0;
    if (style == PadSkinGlyphStyleDark) {
        fillColor = [UIColor colorWithWhite:0.13 alpha:0.94];
    } else if (style == PadSkinGlyphStyleStroke) {
        fillColor = [UIColor colorWithWhite:1.0 alpha:0.99];
        strokeColor = [UIColor colorWithWhite:0.09 alpha:0.62];
    }

    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    attrs[NSFontAttributeName] = font;
    attrs[NSForegroundColorAttributeName] = fillColor;
    attrs[NSParagraphStyleAttributeName] = ps;
    if (strokeColor) {
        attrs[NSStrokeColorAttributeName] = strokeColor;
        attrs[NSStrokeWidthAttributeName] = @(strokeWidth);
    }

    // 双字符（A＋ / B＋ / AB）限宽，避免溢出可见圆
    CGSize textSize = [_skinGlyphText sizeWithAttributes:attrs];
    CGFloat maxWidth = D * 0.76;
    if (textSize.width > maxWidth && textSize.width > 0.0) {
        CGFloat scaled = MAX(9.0, fontSize * (maxWidth / textSize.width));
        attrs[NSFontAttributeName] = [UIFont systemFontOfSize:scaled weight:glyphWeightValue];
        font = attrs[NSFontAttributeName];
    }

    CGFloat lineHeight = ceil(font.lineHeight);
    CGFloat topY = CGRectGetMidY(b) - lineHeight * 0.5 + D * 0.025;
    CGRect textRect = CGRectMake(CGRectGetMinX(b), round(topY), CGRectGetWidth(b), lineHeight);
    [_skinGlyphText drawInRect:textRect withAttributes:attrs];

    // 批次58：糖果款顶部轻微高光——只在字身上半部叠一层白，做出糖果漆面的反光，
    // 高光是按字身裁剪的，不会在键帽上留出一块矩形亮斑。
    if (style == PadSkinGlyphStyleStroke) {
        CGContextRef gctx = UIGraphicsGetCurrentContext();
        if (gctx) {
            CGContextSaveGState(gctx);
            CGContextClipToRect(gctx, CGRectMake(textRect.origin.x,
                                                 textRect.origin.y,
                                                 textRect.size.width,
                                                 textRect.size.height * 0.46));
            NSMutableDictionary *hiAttrs = [attrs mutableCopy];
            hiAttrs[NSForegroundColorAttributeName] = [UIColor colorWithWhite:1.0 alpha:0.42];
            [hiAttrs removeObjectForKey:NSStrokeColorAttributeName];
            [hiAttrs removeObjectForKey:NSStrokeWidthAttributeName];
            [_skinGlyphText drawInRect:textRect withAttributes:hiAttrs];
            CGContextRestoreGState(gctx);
        }
    }
}

/// 皮肤态：整幅素材图按「主体直径 = 可见直径」等比铺入，再叠按下态与字符
- (BOOL)drawSkinArtworkIfAvailable {
    if (_skinPartName.length == 0) return NO;
    UIImage *image = [PadSkin imageForPart:_skinPartName];
    if (!image) {
        self.titleLabel.hidden = NO;   // 回退矢量键帽时恢复系统文字标签
        return NO;
    }
    self.titleLabel.hidden = YES;      // 皮肤态文字由代码绘制，避免与原标签重复

    CGRect b = self.bounds;
    CGFloat D = MIN(CGRectGetWidth(b), CGRectGetHeight(b)) - kPadButtonInset * 2.0;
    if (D <= 4.0) return NO;

    CGFloat side = D * [PadSkin buttonImageRatio];
    CGRect imgRect = CGRectMake(CGRectGetMidX(b) - side * 0.5,
                                CGRectGetMidY(b) - side * 0.5,
                                side, side);

    if (_pressed) {
        // v1.6.8 按下态：缩小 0.92 + 下沉 2pt 模拟真实按压（只改绘制不改命中区）
        CGFloat side2 = side * 0.92;
        imgRect = CGRectMake(CGRectGetMidX(b) - side2 * 0.5,
                             CGRectGetMidY(b) - side2 * 0.5 + 2.0,
                             side2, side2);
    }
    [image drawInRect:imgRect];

    if (_pressed) {
        // v1.6.8：提亮 0.22 + 边缘发光环，禁止变黑（八套皮肤统一）
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        if (ctx) {
            CGFloat d2 = D * 0.92;
            CGRect pressedRect = CGRectMake(CGRectGetMidX(b) - d2 * 0.5,
                                            CGRectGetMidY(b) - d2 * 0.5 + 2.0,
                                            d2, d2);
            CGContextSaveGState(ctx);
            CGContextAddEllipseInRect(ctx, pressedRect);
            CGContextClip(ctx);
            [[UIColor colorWithWhite:1.0 alpha:0.22] setFill];
            UIRectFill(b);
            CGContextRestoreGState(ctx);
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeZero, 7.0,
                [UIColor colorWithRed:1.0 green:0.86 blue:0.45 alpha:0.95].CGColor);
            UIBezierPath *glowRing = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(pressedRect, 1.5, 1.5)];
            glowRing.lineWidth = 2.5;
            [[UIColor colorWithWhite:1.0 alpha:0.95] setStroke];
            [glowRing stroke];
            CGContextRestoreGState(ctx);
        }
    }

    [self drawSkinGlyphInBounds:b visibleDiameter:D];

    if (_editingLayout) {
        UIBezierPath *border = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, 1.0, 1.0)
                                                              cornerRadius:10.0];
        CGFloat dashes[2] = {4.0, 3.0};
        [border setLineDash:dashes count:2 phase:0.0];
        if (_selectedInEditing) {
            border.lineWidth = 2.0;
            [[UIColor colorWithRed:1.0 green:0.82 blue:0.20 alpha:0.95] setStroke];
        } else {
            border.lineWidth = 1.5;
            [[UIColor colorWithWhite:1.0 alpha:0.30] setStroke];
        }
        [border stroke];
    }
    return YES;
}

/// 批次45：玻璃胶囊（浮层 SELECT / START 文字键）——不画键帽，只画玻璃底 + 细描边
- (void)drawGlassCapsule {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGRect rect = CGRectInset(self.bounds, 0.5, 0.5);
    if (rect.size.width <= 1.0 || rect.size.height <= 1.0) return;

    CGFloat radius = _capsuleCornerRadius;
    if (radius <= 0.0) radius = MIN(rect.size.width, rect.size.height) * 0.5;
    radius = MIN(radius, MIN(rect.size.width, rect.size.height) * 0.5);

    UIBezierPath *pill = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
    // 与玻璃胶囊取值一致：填充 1.0/0.10，描边 1.0/0.55
    // v1.6.8 按下：提亮+发光描边，不变黑
    [[UIColor colorWithWhite:1.0 alpha:(_pressed ? 0.32 : 0.10)] setFill];
    [pill fill];
    pill.lineWidth = _pressed ? 2.2 : 1.0;
    [[UIColor colorWithWhite:1.0 alpha:(_pressed ? 0.98 : 0.55)] setStroke];
    if (_pressed) {
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeZero, 6.0,
            [UIColor colorWithRed:1.0 green:0.86 blue:0.45 alpha:0.9].CGColor);
        [pill stroke];
        CGContextRestoreGState(ctx);
    } else {
        [pill stroke];
    }

    if (_editingLayout) {
        UIBezierPath *border = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
        CGFloat dashes[2] = {4.0, 3.0};
        [border setLineDash:dashes count:2 phase:0.0];
        if (_selectedInEditing) {
            border.lineWidth = 2.0;
            [[UIColor colorWithRed:1.0 green:0.82 blue:0.20 alpha:0.95] setStroke];
        } else {
            border.lineWidth = 1.5;
            [[UIColor colorWithWhite:1.0 alpha:0.30] setStroke];
        }
        [border stroke];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (_titleLabel) {
        _titleLabel.frame = CGRectInset(self.bounds, 6.0, 6.0);
    }
}

#pragma mark - 绘制

- (UIBezierPath *)pathForCurrentShape {
    CGRect rect = CGRectInset(self.bounds, kPadButtonInset, kPadButtonInset);
    if (rect.size.width <= 0.0 || rect.size.height <= 0.0) {
        return [UIBezierPath bezierPathWithRect:CGRectZero];
    }

    switch (self.shape) {
        case PadButtonShapeRoundedRect: {
            CGFloat radius = MIN(rect.size.width, rect.size.height) * 0.28;
            return [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
        }
        case PadButtonShapeArrowUp:
        case PadButtonShapeArrowDown:
        case PadButtonShapeArrowLeft:
        case PadButtonShapeArrowRight: {
            CGFloat cx = CGRectGetMidX(rect);
            CGFloat cy = CGRectGetMidY(rect);
            CGFloat s = MIN(rect.size.width, rect.size.height) * 0.5;
            UIBezierPath *path = [UIBezierPath bezierPath];
            if (self.shape == PadButtonShapeArrowUp) {
                [path moveToPoint:CGPointMake(cx, cy - s)];
                [path addLineToPoint:CGPointMake(cx - s, cy + s)];
                [path addLineToPoint:CGPointMake(cx + s, cy + s)];
            } else if (self.shape == PadButtonShapeArrowDown) {
                [path moveToPoint:CGPointMake(cx, cy + s)];
                [path addLineToPoint:CGPointMake(cx - s, cy - s)];
                [path addLineToPoint:CGPointMake(cx + s, cy - s)];
            } else if (self.shape == PadButtonShapeArrowLeft) {
                [path moveToPoint:CGPointMake(cx - s, cy)];
                [path addLineToPoint:CGPointMake(cx + s, cy - s)];
                [path addLineToPoint:CGPointMake(cx + s, cy + s)];
            } else {
                [path moveToPoint:CGPointMake(cx + s, cy)];
                [path addLineToPoint:CGPointMake(cx - s, cy - s)];
                [path addLineToPoint:CGPointMake(cx - s, cy + s)];
            }
            [path closePath];
            return path;
        }
        case PadButtonShapeCircle:
        default:
            return [UIBezierPath bezierPathWithOvalInRect:rect];
    }
}

- (void)drawRect:(CGRect)rect {

    // 批次45 二次调整：浮层快捷按键纯图标态——不画键帽、不画任何框线底衬
    if (_bareIconOnly) {
        // 批次55：十字四向键仍是纯命中块，但编辑布局态的虚线轮廓改由
        // NESDpadCrossView 底板统一画"整块居中一个框"。
        // 原先是四块各画一个虚线框，四个框叠在一起视觉上就是一条偏心黄线。
        return;
    }

    // 批次45：浮层 SELECT / START 走玻璃胶囊，不画键帽
    if (_glassCapsule) {
        [self drawGlassCapsule];
        return;
    }

    // 批次57：皮肤态优先（有图贴图 + 代码绘字符），取不到图则回退下面的原矢量键帽
    if ([self drawSkinArtworkIfAvailable]) {
        return;
    }

    UIBezierPath *path = [self pathForCurrentShape];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!path || !ctx) return;
    CGRect b = self.bounds;

    // FC 红白机配色：按下=红金高光；连发=深灰+金环；常规=深灰面板+米白描边
    UIColor *topColor = nil;
    UIColor *bottomColor = nil;
    UIColor *rimColor = nil;
    if (_pressed) CGContextTranslateCTM(ctx, 0.0, 1.5);  // v1.6.8 下沉
    if (_pressed && !_emphasized) {
        topColor = [UIColor colorWithRed:1.000 green:0.460 blue:0.390 alpha:0.98];
        bottomColor = [UIColor colorWithRed:0.820 green:0.150 blue:0.180 alpha:0.98];
        rimColor = [UIColor colorWithRed:1.000 green:0.965 blue:0.910 alpha:0.95];
    } else if (_emphasized) {
        topColor = [UIColor colorWithRed:0.325 green:0.325 blue:0.365 alpha:0.95];
        bottomColor = [UIColor colorWithRed:0.145 green:0.145 blue:0.176 alpha:0.95];
        rimColor = [UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:0.90];
    } else {
        topColor = [UIColor colorWithRed:0.290 green:0.290 blue:0.325 alpha:0.92];
        bottomColor = [UIColor colorWithRed:0.121 green:0.121 blue:0.149 alpha:0.92];
        rimColor = [UIColor colorWithRed:0.953 green:0.918 blue:0.855 alpha:0.62];
    }

    // 1) 键帽主体：下层深色铺满，上层浅色填上半部，形成立体面
    [bottomColor setFill];
    [path fill];

    CGContextSaveGState(ctx);
    [path addClip];
    [topColor setFill];
    UIRectFill(CGRectMake(b.origin.x, b.origin.y, b.size.width, b.size.height * 0.52));
    CGRect glossRect = CGRectInset(b, b.size.width * 0.16, b.size.height * 0.16);
    glossRect.size.height *= 0.42;
    glossRect.origin.y = b.origin.y + b.size.height * 0.10;
    if (glossRect.size.width > 2.0 && glossRect.size.height > 2.0) {
        UIBezierPath *gloss = [UIBezierPath bezierPathWithOvalInRect:glossRect];
        [[UIColor colorWithWhite:1.0 alpha:(_pressed ? 0.36 : 0.14)] setFill];
        [gloss fill];
    }
    CGContextRestoreGState(ctx);

    // 2) 边缘描边
    path.lineWidth = _pressed ? 2.8 : 1.6;
    [rimColor setStroke];
    if (_pressed) {  // v1.6.8 边缘发光
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeZero, 7.0,
            [UIColor colorWithRed:1.0 green:0.86 blue:0.45 alpha:0.95].CGColor);
        [path stroke];
        CGContextRestoreGState(ctx);
    } else {
        [path stroke];
    }

    // 3) 连发键：金色虚线内环
    if (_emphasized) {
        CGRect ringRect = CGRectInset(b, 9.0, 9.0);
        if (ringRect.size.width > 6.0 && ringRect.size.height > 6.0) {
            UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:ringRect];
            CGFloat dashes[2] = {4.0, 3.0};
            [ring setLineDash:dashes count:2 phase:0.0];
            ring.lineWidth = 1.5;
            [[UIColor colorWithRed:0.902 green:0.698 blue:0.235 alpha:(_pressed ? 0.95 : 0.70)] setStroke];
            [ring stroke];
        }
    }

    // 4) 布局编辑模式的提示边框
    if (_editingLayout) {
        UIBezierPath *border = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, 1.0, 1.0)
                                                              cornerRadius:10.0];
        CGFloat dashes2[2] = {4.0, 3.0};
        [border setLineDash:dashes2 count:2 phase:0.0];
        if (_selectedInEditing) {
            border.lineWidth = 2.0;
            [[UIColor colorWithRed:1.0 green:0.82 blue:0.20 alpha:0.95] setStroke];
        } else {
            border.lineWidth = 1.5;
            [[UIColor colorWithWhite:1.0 alpha:0.30] setStroke];
        }
        [border stroke];
    }
}

#pragma mark - 状态

- (BOOL)pressed {
    return _pressed;
}

- (void)setPressed:(BOOL)pressed {
    if (_pressed == pressed) return;

    _pressed = pressed;
    [self setNeedsDisplay];

    if (_onPressChanged) {
        _onPressChanged(pressed);
    }
}

- (void)setInputEnabled:(BOOL)inputEnabled {
    if (_inputEnabled == inputEnabled) return;

    _inputEnabled = inputEnabled;
    if (!inputEnabled) {
        [self releaseIfNeeded];
    }
}

- (void)setEditingLayout:(BOOL)editingLayout {
    if (_editingLayout == editingLayout) return;

    _editingLayout = editingLayout;
    if (!editingLayout) {
        _dragging = NO;
        _didMove = NO;
        _selectedInEditing = NO;
    }
    [self setNeedsDisplay];
}

- (void)setSelectedInEditing:(BOOL)selectedInEditing {
    if (_selectedInEditing == selectedInEditing) return;

    _selectedInEditing = selectedInEditing;
    [self setNeedsDisplay];
}

- (void)releaseIfNeeded {
    [_activeTouches removeAllObjects];
    _dragging = NO;
    _didMove = NO;
    self.pressed = NO;
}

#pragma mark - 触摸（通道 A：控件自主接收）

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_editingLayout) {
        UITouch *touch = touches.anyObject;
        [self beginDragWithTouch:touch];
        return;
    }

    [self addTouches:touches];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_dragging) {
        UITouch *touch = touches.anyObject;
        if (touch) {
            [self moveDragWithTouch:touch];
        }
        return;
    }

    if (!_inputEnabled) return;
    if (_activeTouches.count > 0) {
        self.pressed = YES;
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_dragging) {
        [self endDrag];
    }
    [self removeTouches:touches];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_dragging) {
        [self endDrag];
    }
    [self removeTouches:touches];
}

- (void)addTouches:(NSSet<UITouch *> *)touches {
    if (!_inputEnabled) return;

    for (UITouch *touch in touches) {
        [_activeTouches addObject:[NSValue valueWithNonretainedObject:touch]];
    }
    if (_activeTouches.count > 0) {
        self.pressed = YES;
    }
}

- (void)removeTouches:(NSSet<UITouch *> *)touches {
    for (UITouch *touch in touches) {
        [_activeTouches removeObject:[NSValue valueWithNonretainedObject:touch]];
    }
    if (_activeTouches.count == 0) {
        self.pressed = NO;
    }
}

#pragma mark - 编辑模式拖动

- (void)beginDragWithTouch:(nullable UITouch *)touch {
    _dragging = YES;
    _didMove = NO;

    if (touch) {
        CGPoint point = [touch locationInView:self];
        _dragTouchOffset = CGPointMake(point.x - self.bounds.size.width * 0.5,
                                       point.y - self.bounds.size.height * 0.5);
    } else {
        _dragTouchOffset = CGPointZero;
    }

    [self.superview bringSubviewToFront:self];
    if (_onSelectRequested) {
        _onSelectRequested();
    }
}

- (void)moveDragWithTouch:(UITouch *)touch {
    if (!_dragging) return;

    UIView *container = self.superview;
    if (!container) return;

    CGPoint point = [touch locationInView:container];
    CGPoint center = CGPointMake(point.x - _dragTouchOffset.x, point.y - _dragTouchOffset.y);

    CGFloat halfW = self.bounds.size.width * 0.5;
    CGFloat halfH = self.bounds.size.height * 0.5;
    center.x = MAX(halfW, MIN(container.bounds.size.width - halfW, center.x));
    center.y = MAX(halfH, MIN(container.bounds.size.height - halfH, center.y));

    if (fabs(center.x - self.center.x) > 0.5 || fabs(center.y - self.center.y) > 0.5) {
        _didMove = YES;
    }
    self.center = center;

    // 批次56：拖动过程中就回调，连体控件（十字方向键底板）可实时跟手，不再等松手才移位
    if (_didMove && _onDragging) {
        _onDragging(self.center);
    }
}

- (void)endDrag {
    if (!_dragging) return;

    _dragging = NO;
    if (_didMove && _onLayoutChanged) {
        _onLayoutChanged();
    }
    _didMove = NO;
}

@end
