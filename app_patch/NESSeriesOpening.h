#import <UIKit/UIKit.h>
NS_ASSUME_NONNULL_BEGIN
// v1.7.2 系列页 + 开场动画（与五主题无关，6 种滑动卡片选择）
@interface NESSeriesPageView : UIView
@property (nonatomic, copy, nullable) void (^onOpenIdentifier)(NSString *ident);
@property (nonatomic, copy, nullable) void (^onLongPressIdentifier)(NSString *ident);
@property (nonatomic, copy, nullable) void (^onSeriesAction)(NSString *name, NSArray<NSString *> *idents, BOOL isFavorite);
- (void)toggleFavoriteSeries:(NSString *)name;
- (void)removeSeriesLocally:(NSString *)name;
- (void)reloadWithGames:(NSArray<NSDictionary *> *)games night:(CGFloat)night;
- (void)applyThemeNight:(CGFloat)night;
@end

@interface NESOpeningStyle : NSObject
+ (NSArray<NSString *> *)names;
+ (NSInteger)currentIndex; // 0粒子 1CRT 2卡带插入 3玻璃门 4像素蘑菇 5手柄节奏
+ (void)setCurrentIndex:(NSInteger)idx;
+ (NSTimeInterval)durationForIndex:(NSInteger)idx;
@end

@interface NESOpeningOverlayView : UIView
// 非玻璃门样式的开场覆盖层；玻璃门仍走 Menu 原有门板。tap 跳过。
+ (void)playStyle:(NSInteger)idx inView:(UIView *)host completion:(void (^)(void))completion;
+ (void)playSoundForStyle:(NSInteger)idx;
@end

// 洞洞板两侧装饰层（贴纸/小搁板/挂件），frame 由宿主给全屏
@interface NESPegboardDecorView : UIView
@end
NS_ASSUME_NONNULL_END
