//
//  NESCardActionMenu.h
//  红白机合集 - 游戏卡带长按弹层（快速读档 / 收藏）
//
//  自绘玻璃卡片：整屏透明遮罩 + 中央毛玻璃圆角卡，点遮罩即关，
//  不拦截页面滚动，不改变菜单页任何既有布局。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface NESCardActionMenu : UIView

/// 弹出长按菜单。night 取 0~1 的夜间程度，与菜单页日夜同步。
/// 批次三十六：三行布局（快速读档 / 收藏 / 置顶+删除），pinned 与 hidden 为该游戏当前状态。
+ (void)showInView:(UIView *)host
             title:(nullable NSString *)title
        quickTitle:(nullable NSString *)quickTitle
      quickEnabled:(BOOL)quickEnabled
     quickSubtitle:(nullable NSString *)quickSubtitle
          favIsOn:(BOOL)favIsOn
            pinned:(BOOL)pinned
            hidden:(BOOL)hidden
             night:(CGFloat)night
           onQuick:(nullable void (^)(void))onQuick
             onFav:(nullable void (^)(void))onFav
             onPin:(nullable void (^)(void))onPin
          onDelete:(nullable void (^)(void))onDelete
          onLaunch:(nullable void (^)(void))onLaunch;

/// 强制关闭（切页、进游戏前都可调）
+ (void)dismissFromView:(nullable UIView *)host animated:(BOOL)animated;

/// 当前是否有弹层在显示
+ (BOOL)isPresenting;

@end

NS_ASSUME_NONNULL_END
