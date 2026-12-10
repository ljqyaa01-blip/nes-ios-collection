//
//  AppDelegate.mm
//  红白机合集
//
//  批次三十二（v1.3.12 / Build 60）：iPad 方向错位根治。
//
//  Build59 的病根不在"申请不够狠"，而在 verifyLandscapeGeometry 里对场景化窗口做了画布归一：
//  它把 window.bounds 换成横屏画布、再给 window.transform 加 90° 旋转。可是场景化窗口
//  （initWithWindowScene: 建的那个）的 bounds / transform 本来就归 UIKit 按场景方向管理，
//  UIKit 转一次、我们又转一次，画面就相对设备偏 90° —— 设备横放看到竖屏画面、竖放看到横屏画面。
//  更糟的是：归一那一下只在冷启动瞬间（系统还没把场景转成横屏、UIScreen.bounds 仍为竖屏）才进得去；
//  写完之后窗口已是横屏宽高比，后续每次校验都在 width >= height 处 return，那个 transform
//  再也没人清理，于是错位被永久钉死在窗口上，重开应用都恢复不了。
//
//  本批次的口径：方向只申请、只锁定，绝不改写窗口几何。横屏由四层保证：
//    ① Info.plist 只声明 LandscapeLeft / LandscapeRight（+ UIRequiresFullScreen / UIDeviceFamily 1,2）；
//    ② 控制器 supportedInterfaceOrientations 只返回 Landscape，首页放开 shouldAutorotate；
//    ③ iOS16+ 用 UIWindowSceneGeometryPreferencesIOS 申请横屏几何；
//    ④ iOS26+ 用 prefersInterfaceOrientationLocked 把方向钉住（UIRequiresFullScreen 已废弃）。
//

#import "AppDelegate.h"
#import "MenuViewController.h"
#import <math.h>
#import <dispatch/dispatch.h>

@interface AppDelegate ()
/// 方向校验次数（仅用于日志，不再参与任何几何改写）
@property (nonatomic, assign) NSInteger sceneGeometryMissCount;
- (void)nudgeOrientationReevaluation;
- (void)handleSceneGeometryStateChanged:(NSNotification *)note;
- (void)requestLandscapeGeometry;
- (void)verifyLandscapeGeometry;
- (void)scheduleLandscapeGeometryRetries;
- (void)lockInterfaceOrientationIfPossible;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)launchOptions;
    // 批次50（P3）：能用场景就用场景建窗口；拿不到再退回 UIScreen.bounds 建框
    UIWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in application.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState != UISceneActivationStateForegroundActive &&
                ws.activationState != UISceneActivationStateForegroundInactive) {
                continue;
            }
            window = [[UIWindow alloc] initWithWindowScene:ws];
            if (window != nil) break;
        }
    }
    if (window == nil) {
        window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }

    self.window = window;
    self.sceneGeometryMissCount = 0;
    self.window.backgroundColor = [UIColor blackColor];
    self.window.rootViewController = [[MenuViewController alloc] init];
    [self.window makeKeyAndVisible];

    // 只申请方向：不碰 bounds / center / transform
    [self requestLandscapeGeometry];
    [self scheduleLandscapeGeometryRetries];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (@available(iOS 13.0, *)) {
        [nc addObserver:self selector:@selector(handleSceneGeometryStateChanged:)
                   name:UISceneDidActivateNotification object:nil];
        [nc addObserver:self selector:@selector(handleSceneGeometryStateChanged:)
                   name:UISceneWillEnterForegroundNotification object:nil];
    }

    // 方向变换在 finishLaunching 之后才由系统落定，下一轮 runloop 再校验一次
    __weak AppDelegate *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf verifyLandscapeGeometry];
    });
    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    (void)application;
    [self requestLandscapeGeometry];
    [self scheduleLandscapeGeometryRetries];
}

/// 冷启动 / 回前台后补几次校验：覆盖 requestGeometryUpdate 在启动早期被系统忽略、
/// 以及后台停成竖屏两种情形。
- (void)scheduleLandscapeGeometryRetries {
    static const double delays[] = {0.15, 0.45, 1.00};
    __weak AppDelegate *weakSelf = self;
    for (int i = 0; i < 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf verifyLandscapeGeometry];
        });
    }
}

/// 方向守卫（批次三十二重写）：申请一次横屏几何 + 催系统重读方向声明 + 能锁就锁。
/// 绝不改 self.window.bounds / center / transform —— 这是 Build59 错位的唯一来源。
- (void)verifyLandscapeGeometry {
    UIWindow *window = self.window;
    if (window == nil) return;

    [self requestLandscapeGeometry];
    [self nudgeOrientationReevaluation];
    [self lockInterfaceOrientationIfPossible];
    self.sceneGeometryMissCount += 1;

    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = window.windowScene;
        if (scene != nil) {
            CGSize winSize = window.bounds.size;
            UIViewController *top = window.rootViewController;
            while (top.presentedViewController != nil) {
                top = top.presentedViewController;
            }
            NSLog(@"[NES] 方向校验 #%ld：窗口 %.0fx%.0f，场景方向 %ld，栈顶 %@",
                  (long)self.sceneGeometryMissCount,
                  winSize.width, winSize.height,
                  (long)scene.interfaceOrientation,
                  NSStringFromClass([top class]));
        }
    }
}

/// 对外统一入口（AppDelegate.h 已声明）：主界面 / 游戏页在 viewDidAppear、游戏页 present 前后调用。
/// 批次三十二起只做三件事——申请横屏几何、催系统重读方向声明、能锁就锁；
/// 不再改写 window.bounds / center / transform（Build59 的 90° 错位正是这么来的）。
- (void)ensureLandscapeOrientation {
    UIWindow *window = self.window;
    if (window == nil) return;
    [self requestLandscapeGeometry];
    [self nudgeOrientationReevaluation];
    [self lockInterfaceOrientationIfPossible];
}

/// iOS16+：向系统申请横屏几何。这是"请求"不是"命令"，系统可拒绝；
/// 真正保证横屏的是 plist 声明 + 控制器方向声明 + iOS26 的方向锁。
- (void)requestLandscapeGeometry {
    if (@available(iOS 16.0, *)) {
        UIWindowScene *scene = self.window.windowScene;
        if (scene == nil) return;
        UIWindowSceneGeometryPreferencesIOS *preferences =
            [[UIWindowSceneGeometryPreferencesIOS alloc]
                initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
        [scene requestGeometryUpdateWithPreferences:preferences errorHandler:^(NSError *error) {
            NSLog(@"[NES] 横屏几何申请未生效: %@", error.localizedDescription);
        }];
    }
}

/// iOS16+：setNeedsUpdateOfSupportedInterfaceOrientations 是控制器方向声明唯一生效路径
- (void)nudgeOrientationReevaluation {
    UIViewController *top = self.window.rootViewController;
    if (top == nil) return;
    while (top.presentedViewController != nil) {
        top = top.presentedViewController;
    }
    if (@available(iOS 16.0, *)) {
        [top setNeedsUpdateOfSupportedInterfaceOrientations];
    } else {
        [UIViewController attemptRotationToDeviceOrientation];
    }
}

/// 方向锁：iOS26 起 UIRequiresFullScreen 已废弃，官方唯一途径是
/// UIViewController.prefersInterfaceOrientationLocked（首页与游戏页都已声明返回 YES）。
/// 这里催控制器重读一次该声明；老系统没有这个选择器，respondsToSelector 会挡掉。
- (void)lockInterfaceOrientationIfPossible {
    SEL refreshSelector = NSSelectorFromString(@"setNeedsUpdateOfPrefersInterfaceOrientationLocked");
    if (refreshSelector == NULL) return;
    UIViewController *top = self.window.rootViewController;
    if (top == nil) return;
    while (top.presentedViewController != nil) {
        top = top.presentedViewController;
    }
    if ([top respondsToSelector:refreshSelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [top performSelector:refreshSelector];
#pragma clang diagnostic pop
    }
}

- (void)handleSceneGeometryStateChanged:(NSNotification *)note {
    (void)note;
    [self requestLandscapeGeometry];
    [self nudgeOrientationReevaluation];
    __weak AppDelegate *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf verifyLandscapeGeometry];
        UIViewController *root = weakSelf.window.rootViewController;
        [root.view setNeedsLayout];
    });
}

- (UIInterfaceOrientationMask)application:(UIApplication *)application
  supportedInterfaceOrientationsForWindow:(UIWindow *)window {
    (void)application;
    (void)window;
    return UIInterfaceOrientationMaskLandscape;
}

@end
