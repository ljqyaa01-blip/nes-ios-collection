//
//  GameScreenView.mm
//  红白机合集 - NES 画面渲染视图
//

#import "GameScreenView.h"
#import <CoreGraphics/CoreGraphics.h>

@implementation GameScreenView {
    CGContextRef _bitmap;
    void *_bitmapData;
    int _bufW;
    int _bufH;
    CGImageRef _image;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor blackColor];
        self.opaque = YES;
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
        _smoothScaling = NO;
    }
    return self;
}

- (void)dealloc {
    if (_image) {
        CGImageRelease(_image);
        _image = NULL;
    }
    if (_bitmap) {
        CGContextRelease(_bitmap);
        _bitmap = NULL;
    }
    if (_bitmapData) {
        free(_bitmapData);
        _bitmapData = NULL;
    }
}

/// 用像素缓冲直接构造 CGImage（CGDataProvider 指向同一块内存，
/// 每帧只 memcpy + 重绘，不再反复分配 CGImage，3 倍速以上显著降低主线程开销）
- (void)rebuildImageFromBuffer {
    if (_image) { CGImageRelease(_image); _image = NULL; }
    if (!_bitmapData || _bufW <= 0 || _bufH <= 0) return;

    size_t bytesPerRow = (size_t)_bufW * 4;
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, _bitmapData,
                                                              bytesPerRow * (size_t)_bufH,
                                                              NULL);
    if (!provider) return;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo info = (CGBitmapInfo)(kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    _image = CGImageCreate((size_t)_bufW, (size_t)_bufH, 8, 32, bytesPerRow, cs, info,
                           provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(provider);
}

- (void)recreateBitmapWithWidth:(int)w height:(int)h {
    if (_image) { CGImageRelease(_image); _image = NULL; }
    if (_bitmap) { CGContextRelease(_bitmap); _bitmap = NULL; }
    if (_bitmapData) { free(_bitmapData); _bitmapData = NULL; }

    size_t bytesPerRow = (size_t)w * 4;
    _bitmapData = calloc((size_t)h, bytesPerRow);
    _bufW = w;
    _bufH = h;
    [self rebuildImageFromBuffer];
}

- (void)presentBuffer:(const uint32_t *)pixels width:(int)width height:(int)height {
    if (!pixels || width <= 0 || height <= 0) return;

    if (!_bitmapData || _bufW != width || _bufH != height) {
        [self recreateBitmapWithWidth:width height:height];
    }
    if (!_bitmapData) return;
    if (!_image) [self rebuildImageFromBuffer];

    memcpy(_bitmapData, pixels, (size_t)width * height * 4);

    [self setNeedsDisplay];
}

- (void)clear {
    if (_image) { CGImageRelease(_image); _image = NULL; }
    [self setNeedsDisplay];
}

- (CGRect)imageRect {
    if (!_image) return CGRectZero;
    CGFloat vw = CGRectGetWidth(self.bounds);
    CGFloat vh = CGRectGetHeight(self.bounds);
    if (vw <= 0 || vh <= 0) return CGRectZero;
    CGFloat iw = (CGFloat)CGImageGetWidth(_image);
    CGFloat ih = (CGFloat)CGImageGetHeight(_image);
    if (iw <= 0 || ih <= 0) return CGRectZero;

    CGFloat scale = MIN(vw / iw, vh / ih);
    CGFloat w = iw * scale;
    CGFloat h = ih * scale;
    return CGRectMake((vw - w) * 0.5, (vh - h) * 0.5, w, h);
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    [[UIColor blackColor] setFill];
    CGContextFillRect(ctx, self.bounds);

    if (!_image) return;

    CGContextSetInterpolationQuality(ctx, _smoothScaling ? kCGInterpolationHigh : kCGInterpolationNone);
    CGContextSetShouldAntialias(ctx, NO);
    CGContextSaveGState(ctx);
    // CGImage 坐标系上下翻转
    CGContextTranslateCTM(ctx, 0, CGRectGetHeight(self.bounds));
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGRect r = [self imageRect];
    r.origin.y = CGRectGetHeight(self.bounds) - r.origin.y - r.size.height;
    CGContextDrawImage(ctx, r, _image);
    CGContextRestoreGState(ctx);
}

@end
