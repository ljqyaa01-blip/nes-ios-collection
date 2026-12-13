//
//  PadSkin.mm
//  红白机合集 - 手柄皮肤（按键皮肤）
//

#import "PadSkin.h"

NSString * const PadSkinDidChangeNotification = @"PadSkinDidChangeNotification";

/// 按需从 bundle 读图并走自有 NSCache（不用 imageNamed:，避免四套 48 张全量常驻内存）
static UIImage *PadSkinLoadImage(NSString *name) {
    static NSCache<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 20;      // 单套 12 张，留一点余量给切换过渡
    });

    UIImage *cached = [cache objectForKey:name];
    if (cached) return cached;

    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:@"png"];
    if (path.length == 0) return nil;
    UIImage *image = [UIImage imageWithContentsOfFile:path];
    if (image) [cache setObject:image forKey:name];
    return image;
}

static NSString * const kPadSkinDefaultsKey = @"nespad.skin.key";
static NSString * const kPadSkinDefaultKey  = @"plastic";

// 素材实测：按键图 512 画布、主体 402；十字键 768 画布、主体 602；
// 摇杆底盘 768 画布、主体 642（摇杆帽 590，帽/盘 = 0.91894，绘制时两图共用同一映射自然保持比例）。
static const CGFloat kPadSkinButtonImageRatio = 512.0 / 402.0;
static const CGFloat kPadSkinDpadImageRatio   = 768.0 / 602.0;
static const CGFloat kPadSkinStickImageRatio  = 768.0 / 642.0;

@implementation PadSkin

+ (NSArray<NSString *> *)allKeys {
    return @[@"plastic", @"cartoon", @"glass", @"metal"];
}

// 批次58（v1.5.3）：皮肤对外名称统一成「材质 + 手柄」，内部 key 仍是 plastic / cartoon / glass / metal
+ (NSArray<NSString *> *)allDisplayNames {
    return @[@"塑料手柄", @"糖果手柄", @"玻璃手柄", @"金属手柄"];
}

+ (NSString *)currentKey {
    NSString *key = [[NSUserDefaults standardUserDefaults] stringForKey:kPadSkinDefaultsKey];
    if (key.length == 0 || ![[self allKeys] containsObject:key]) {
        return kPadSkinDefaultKey;
    }
    return key;
}

+ (void)setCurrentKey:(NSString *)key {
    if (key.length == 0 || ![[self allKeys] containsObject:key]) return;
    if ([[self currentKey] isEqualToString:key]) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:key forKey:kPadSkinDefaultsKey];
    [defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:PadSkinDidChangeNotification object:nil];
}

+ (NSString *)displayNameForKey:(NSString *)key {
    NSInteger idx = [[self allKeys] indexOfObject:key];
    if (idx == NSNotFound || idx >= (NSInteger)[[self allDisplayNames] count]) {
        return [[self allDisplayNames] firstObject];
    }
    return [self allDisplayNames][(NSUInteger)idx];
}

+ (NSString *)currentDisplayName {
    return [self displayNameForKey:[self currentKey]];
}

+ (nullable UIImage *)imageForPart:(NSString *)part {
    if (part.length == 0) return nil;
    NSString *name = [NSString stringWithFormat:@"skin_%@_%@", [self currentKey], part];
    UIImage *image = PadSkinLoadImage(name);
    if (!image) {
        // 退一步：缺图时按“无字版”兜底，仍不显示文字（字符由代码绘制）
        image = PadSkinLoadImage([NSString stringWithFormat:@"skin_plastic_%@", part]);
    }
    return image;
}


+ (PadSkinGlyphStyle)glyphStyleForCurrentSkin {
    NSString *key = [self currentKey];
    if ([key isEqualToString:@"metal"])   return PadSkinGlyphStyleDark;
    if ([key isEqualToString:@"cartoon"]) return PadSkinGlyphStyleStroke;
    return PadSkinGlyphStyleLight;   // plastic / glass
}

+ (CGFloat)buttonImageRatio { return kPadSkinButtonImageRatio; }
+ (CGFloat)dpadImageRatio   { return kPadSkinDpadImageRatio; }
+ (CGFloat)stickImageRatio  { return kPadSkinStickImageRatio; }

@end
