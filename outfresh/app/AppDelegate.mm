//
//  AppDelegate.mm
//  红白机合集
//

#import "AppDelegate.h"
#import "MenuViewController.h"
#import "NESActionLog.h"
#import <math.h>

@interface AppDelegate ()
/// 批次50（P3）：主动向系统申请一次横屏几何
- (void)requestLandscapeGeometry;
/// 批次51：校验窗口几何，仅在系统仍未给出横屏几何时做一次归一
- (void)verifyLandscapeGeometry;
- (void)scheduleLandscapeGeometryRetries;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // 批次三十六：异常退出也要进日志，注册越早越好，先于任何 UI 搭建
    [NESActionLog installCrashHandler];

    // 批次50（P3）：优先用窗口场景建窗口。[UIScreen mainScreen].bounds 在冷启动那一瞬
    // 有可能仍是竖屏宽高比，直接拿它建窗口会让首页按竖向几何排一次版（这正是 iPad
    // 进首页不横屏、灯架被第一行游戏卡压住的直接来源）。
    UIWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState != UISceneActivationStateForegroundActive &&
                ws.activationState != UISceneActivationStateForegroundInactive) {
                continue;
            }
            window = [[UIWindow alloc] initWithWindowScene:ws];
            break;
        }
    }
    if (window == nil) {
        window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }

    // 批次51 修复「竖屏启动只显示半个横屏画面」：
    // 批次50 在这里直接把窗口 frame 换成 (高, 宽) 来「交换长宽」，但此时窗口的
    // 坐标空间还停在竖屏（例如 390x844），换成 844x390 等于让窗口比屏幕还宽，
    // 系统随后仍按竖屏屏幕裁切这个窗口，于是手机上只能看到横屏画面的左半部分；
    // 手拿横屏启动时首帧本来就是横屏几何、不触发交换，所以表现正常。
    // 现在不再改写窗口尺寸：本 App 只支持横屏，系统会自己把窗口摆成横屏几何；
    // 只有系统确实没转（下一轮 runloop 后 bounds 仍是高大于宽）时才归一，见
    // verifyLandscapeGeometry —— 那条路径用「横屏画布 + 旋转铺满」而不是「加宽窗口」。
    self.window = window;
    self.window.backgroundColor = [UIColor blackColor];
    self.window.rootViewController = [[MenuViewController alloc] init];
    [self.window makeKeyAndVisible];

    // iOS16+ 再向系统要一次横屏几何，兜底分屏、后台恢复等场景。
    [self requestLandscapeGeometry];
    // 批次三十：iPad 冷启动时 scene 往往还没激活，首次 requestGeometryUpdate 会被系统忽略，按节奏补几次
    [self scheduleLandscapeGeometryRetries];

    // 系统的方向变换发生在 didFinishLaunching 之后，下一轮 runloop 再校验一次，
    // 避免「首帧几何归一」与系统的旋转互相打架。
    __weak AppDelegate *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf verifyLandscapeGeometry];
    });

    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    // 回到前台后重新确认一次：分屏 / 从后台唤醒 / 外接显示切换都可能带回竖屏几何
    [self requestLandscapeGeometry];
    [self verifyLandscapeGeometry];
    [self scheduleLandscapeGeometryRetries];
}

/// 批次51：窗口几何守护。本 App 只支持横屏，窗口必须是横屏几何（宽 >= 高）。
/// - 系统已经给出横屏几何：什么都不做，绝不覆盖系统自己的旋转；
/// - 系统仍是竖屏几何：把窗口当作横屏画布绕中心旋转 90° 铺满屏幕，
///   使排版永远跑在横屏几何上，屏幕上看到的是完整画面（旋转放置），
///   而不是「窗口比屏幕宽、只露出前半部分」。
/// 批次三十：iPad 首次启动常见「停在竖屏」——窗口场景刚建好时还不在前台，
/// requestGeometryUpdateWithPreferences 会被系统直接忽略（iPad 会按设备姿态给竖屏）。
/// 这里在首帧之后分几次重试，保证一进首页就是横屏几何；对 iPhone 无副作用（横屏本来就唯一支持）。
- (void)scheduleLandscapeGeometryRetries {
    const CGFloat delays[] = {0.10, 0.40, 1.00, 2.00};
    NSInteger count = (NSInteger)(sizeof(delays) / sizeof(delays[0]));
    for (NSInteger i = 0; i < count; i++) {
        __weak AppDelegate *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            AppDelegate *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            [strongSelf requestLandscapeGeometry];
            [strongSelf verifyLandscapeGeometry];
        });
    }
}

- (void)verifyLandscapeGeometry {
    UIWindow *window = self.window;
    if (window == nil) return;

    // 场景化窗口（iOS13+ 命中窗口场景创建的那条分支）几何由系统按场景下发，
    // 手工改它的 bounds / transform 会被系统覆盖，这类情况只走 requestLandscapeGeometry，
    // 不在这里动几何——本方法只兜底「非场景化窗口」拿不到横屏几何的情形。
    if (@available(iOS 13.0, *)) {
        if (window.windowScene != nil) return;
    }

    CGSize size = window.bounds.size;
    if (size.width <= 0.0 || size.height <= 0.0) return;
    // 已是横屏几何：系统已经转过，保持原样
    if (size.width >= size.height) return;

    CGSize screen = [UIScreen mainScreen].bounds.size;
    if (screen.width <= 0.0 || screen.height <= 0.0) return;
    CGSize canvas = (screen.width >= screen.height) ? screen : CGSizeMake(screen.height, screen.width);

    window.transform = CGAffineTransformIdentity;
    window.bounds = CGRectMake(0.0, 0.0, canvas.width, canvas.height);
    window.center = CGPointMake(screen.width * 0.5, screen.height * 0.5);
    if (screen.height > screen.width) {
        // 竖屏屏幕：横屏画布绕中心转 90°，视觉占满整块屏幕
        window.transform = CGAffineTransformMakeRotation((CGFloat)M_PI_2);
    }

    [window.rootViewController.view setNeedsLayout];
    NSLog(@"[NES] 窗口几何归一为横屏画布 %.0fx%.0f（屏幕 %.0fx%.0f）",
          canvas.width, canvas.height, screen.width, screen.height);
}

/// 批次50（P3）：iOS16 起窗口几何由系统按场景偏好下发，主动申请一次横屏，
/// 避免冷启动/回到前台后停在竖屏比例上。低版本系统上这里什么都不做。
- (void)requestLandscapeGeometry {
    if (@available(iOS 16.0, *)) {
        UIWindowScene *scene = self.window.windowScene;
        if (scene == nil) return;
        UIWindowSceneGeometryPreferencesIOS *prefs =
            [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
        [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError *error) {
            NSLog(@"[NES] 横屏几何申请未生效: %@", error.localizedDescription);
        }];
    }
}

- (UIInterfaceOrientationMask)application:(UIApplication *)application
  supportedInterfaceOrientationsForWindow:(UIWindow *)window {
    return UIInterfaceOrientationMaskLandscape;
}

@end
