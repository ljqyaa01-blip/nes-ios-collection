//
//  AppDelegate.h
//  红白机合集
//

#import <UIKit/UIKit.h>

@interface AppDelegate : UIResponder <UIApplicationDelegate>

@property (nonatomic, strong) UIWindow *window;

/// 批次三十一（v1.3.11 / Build59）：统一方向入口。主界面 / 游戏页在 viewDidAppear、
/// 游戏页 present 前后调用，重新申请一次横屏几何并推动系统重评估方向声明。
- (void)ensureLandscapeOrientation;

@end
