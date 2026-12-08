//
//  PlayViewController.h
//  红白机合集 - 主界面
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class PlayViewController;

@protocol PlayViewControllerDelegate <NSObject>
- (void)playViewControllerDidRequestExit:(PlayViewController *)controller;
@end

@interface PlayViewController : UIViewController

/// 要加载的 ROM 绝对路径；为空时回退到旧版 game.nes 查找逻辑
@property (nonatomic, copy, nullable) NSString *romPath;
/// ROM 标识（如 g001），用于生成独立存档文件名
@property (nonatomic, copy, nullable) NSString *romIdentifier;
/// 启动装载 ROM 后要自动读取的即时存档绝对路径（菜单长按「快速读档」用）；为空则照旧只加载电池存档
@property (nonatomic, copy, nullable) NSString *pendingStatePath;
/// 游戏显示名称，用于菜单标题
@property (nonatomic, copy, nullable) NSString *romTitle;
@property (nonatomic, weak, nullable) id<PlayViewControllerDelegate> delegate;

/// 主动保存当前游戏存档
- (void)saveBattery;

@end

NS_ASSUME_NONNULL_END
