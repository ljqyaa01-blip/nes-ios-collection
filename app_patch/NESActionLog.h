//
//  NESActionLog.h
//  红白机合集 - 操作流水日志（批次三十六）
//
//  纯 Foundation，无 UI 依赖。日志落在 Documents/logs/，可经 iOS「文件」App 查看与分享。
//  覆盖：收藏 / 取消收藏 / 置顶 / 取消置顶 / 删除 / 导出，以及未捕获异常与信号导致的异常退出。
//  说明：被系统直接杀进程、OOM、断电等来不及执行任何代码的终止，无法记录。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface NESActionLog : NSObject

/// 日志目录 Documents/NESLogs
+ (NSString *)logDirectoryPath;

/// 操作流水文件 Documents/logs/action.log
+ (NSString *)actionLogPath;

/// 异常退出记录 Documents/logs/crash.log
+ (NSString *)crashLogPath;

/// 批次61：永久删除审计记录 Documents/logs/deleted_games.log
/// 不截断，专用于导出用户实际删除过的稳定游戏 ID
+ (NSString *)deletedGamesLogPath;

/// 注册未捕获异常与信号处理，把异常退出事件也写进日志；重复调用安全
+ (void)installCrashHandler;

/// 记一条操作流水：动作类型、游戏编号、游戏名（游戏可以没有 id / 名字，导出类动作传 nil）
+ (void)logAction:(nullable NSString *)action
       identifier:(nullable NSString *)identifier
            title:(nullable NSString *)title;

/// 同上，末尾多带一段备注（如删除时的清存档份数）
+ (void)logAction:(nullable NSString *)action
       identifier:(nullable NSString *)identifier
            title:(nullable NSString *)title
           detail:(nullable NSString *)detail;

/// 批次61：记录可长期导出的删除审计；首次删除启动日历两个月采集窗口
+ (void)logDeletedGameWithIdentifier:(nullable NSString *)identifier
                              title:(nullable NSString *)title
                             detail:(nullable NSString *)detail;

/// 导出日志：把操作流水与异常记录合并成一份 txt 写入 Documents，返回文件绝对路径；失败返回 nil
+ (nullable NSString *)exportLogToDocuments;

@end

NS_ASSUME_NONNULL_END
