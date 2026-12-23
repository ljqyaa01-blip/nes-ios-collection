//
//  NESActionLog.mm
//  红白机合集 - 操作流水日志实现（批次三十六）
//

#import "NESActionLog.h"
#import <sys/sysctl.h>

#include <signal.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <limits.h>
#include <time.h>

static NSString *const kNESLogDirectoryName = @"logs";
static NSString *const kNESActionLogName    = @"action.log";
static NSString *const kNESCrashLogName     = @"crash.log";
static NSString *const kNESDeletedGameLogName = @"deleted_games.log";

/// 批次三十八：操作流水文件行数上限。超过后自动砍掉最旧的行，只保留最近的 5000 行，
/// 避免长期使用把 action.log 顶到几十兆、导出与查看都变慢。
static const NSInteger kNESActionLogMaxLines = 5000;
/// 当前 action.log 的行数缓存；-1 表示还没统计过（进程内第一次写日志时统计一次）
static NSInteger gNESActionLogLineCount = -1;
/// 批次61：首次实际删除时间，只保存最近一次的非空设置，避免每次删除重复读取偏好
static NSDate *gNESDeleteWindowStart = nil;
/// 批次61：日历两个月截止时间
static NSDate *gNESDeleteWindowEnd = nil;

/// 异常处理器实现放在文件末尾，这里先声明，供 installCrashHandler 注册使用
static void NESLogUncaughtExceptionHandler(NSException *exception);

/// 串行队列：所有追加写都排在同一队列，避免多线程同时写同一文件交错
static dispatch_queue_t NESLogQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.txapp.nes.actionlog", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSString *NESLogDocumentsDirectory(void) {
    NSArray *list = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return list.firstObject ?: @"";
}

/// 异常退出也可能在文件系统初始化前触发，这里只用 C 里做过安全检查的调用。
/// path 由调用方拼好（NSString/UTF8 指针在 handler 里取有时不安全），所以预先缓存。
static char gCrashLogPath[PATH_MAX];

static void NESLogWriteRaw(const char *path, const char *text) {
    if (!path || !text) return;
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    size_t len = strlen(text);
    ssize_t written = 0;
    while (written < (ssize_t)len) {
        ssize_t step = write(fd, text + written, len - (size_t)written);
        if (step <= 0) break;
        written += step;
    }
    close(fd);
}

static void NESLogSignalHandler(int sig) {
    const char *name = "SIGNAL";
    switch (sig) {
        case SIGABRT: name = "SIGABRT"; break;
        case SIGILL:  name = "SIGILL";  break;
        case SIGSEGV: name = "SIGSEGV"; break;
        case SIGFPE:  name = "SIGFPE";  break;
        case SIGBUS:  name = "SIGBUS";  break;
        case SIGPIPE: name = "SIGPIPE"; break;
        case SIGTRAP: name = "SIGTRAP"; break;
        default: break;
    }

    char buffer[512];
    time_t now = time(NULL);
    struct tm tmValue;
    struct tm *tmPtr = localtime_r(&now, &tmValue);
    char clockText[32] = "0000-00-00 00:00:00";
    if (tmPtr) {
        snprintf(clockText, sizeof(clockText), "%04d-%02d-%02d %02d:%02d:%02d",
                 tmValue.tm_year + 1900, tmValue.tm_mon + 1, tmValue.tm_mday,
                 tmValue.tm_hour, tmValue.tm_min, tmValue.tm_sec);
    }
    snprintf(buffer, sizeof(buffer), "%s | 异常退出 | 信号 %s(%d)\n", clockText, name, sig);

    if (gCrashLogPath[0] != '\0') {
        NESLogWriteRaw(gCrashLogPath, buffer);
    }

    // 恢复默认处理并重新抛出，保持系统原有的崩溃行为
    signal(sig, SIG_DFL);
    raise(sig);
}

@interface NESActionLog ()
@property (nonatomic, assign) BOOL crashHandlerInstalled;
+ (void)loadDeleteWindow;
@end

@implementation NESActionLog

+ (instancetype)shared {
    static NESActionLog *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[NESActionLog alloc] init];
    });
    return shared;
}

#pragma mark - 路径

+ (NSString *)logDirectoryPath {
    NSString *docs = NESLogDocumentsDirectory();
    if (docs.length == 0) return @"";
    return [docs stringByAppendingPathComponent:kNESLogDirectoryName];
}

+ (NSString *)actionLogPath {
    NSString *dir = [self logDirectoryPath];
    if (dir.length == 0) return @"";
    return [dir stringByAppendingPathComponent:kNESActionLogName];
}

+ (NSString *)crashLogPath {
    NSString *dir = [self logDirectoryPath];
    if (dir.length == 0) return @"";
    return [dir stringByAppendingPathComponent:kNESCrashLogName];
}

+ (NSString *)deletedGamesLogPath {
    NSString *dir = [self logDirectoryPath];
    if (dir.length == 0) return @"";
    return [dir stringByAppendingPathComponent:kNESDeletedGameLogName];
}

/// 目录不存在就建，失败返回 NO（日志失败绝不影响主流程）
+ (BOOL)ensureLogDirectory {
    NSString *dir = [self logDirectoryPath];
    if (dir.length == 0) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:dir isDirectory:&isDir]) return isDir;
    return [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
}

/// 机型标识（如 iPhone13,2）；取不到时返回 - 
+ (NSString *)machineModelIdentifier {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        size_t size = 0;
        if (sysctlbyname("hw.machine", NULL, &size, NULL, 0) == 0 && size > 0) {
            char *machine = (char *)malloc(size);
            if (machine) {
                if (sysctlbyname("hw.machine", machine, &size, NULL, 0) == 0) {
                    cached = [NSString stringWithUTF8String:machine];
                }
                free(machine);
            }
        }
        if (cached.length == 0) cached = @"-";
    });
    return cached;
}

/// 非空行数，用于给导出的两段各带一个条数
+ (NSUInteger)nonEmptyLineCount:(NSString *)text {
    if (text.length == 0) return 0;
    __block NSUInteger count = 0;
    [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        if ([line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length > 0) {
            count++;
        }
    }];
    return count;
}

+ (NSString *)clockTextFromDate:(NSDate *)date {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    // 批次三十八：加毫秒，方便看清「置顶 → 重排 → 点开游戏」这类连续动作的先后顺序
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    return [fmt stringFromDate:(date ?: [NSDate date])];
}

/// 统计文件里的换行数（即行数），只用于判断要不要截断
+ (NSInteger)lineCountOfFileAtPath:(NSString *)path {
    if (path.length == 0) return 0;
    NSError *readError = nil;
    NSString *text = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:&readError];
    if (text.length == 0) return 0;
    NSInteger count = 0;
    NSUInteger len = text.length;
    unichar *buffer = (unichar *)malloc(sizeof(unichar) * len);
    if (!buffer) return 0;
    [text getCharacters:buffer range:NSMakeRange(0, len)];
    for (NSUInteger i = 0; i < len; i++) {
        if (buffer[i] == '\n') count++;
    }
    free(buffer);
    return count;
}

/// 批次三十八：超过 5000 行就地截断，只留最后 4999 行（写完当前这行正好 5000 行）
+ (void)trimActionLogIfNeededAtPath:(NSString *)path {
    if (path.length == 0) return;
    @try {
        if (gNESActionLogLineCount < 0) {
            gNESActionLogLineCount = [NESActionLog lineCountOfFileAtPath:path];
        }
        gNESActionLogLineCount += 1;   // 刚追加的那一行
        if (gNESActionLogLineCount <= kNESActionLogMaxLines) return;

        NSString *text = [NSString stringWithContentsOfFile:path
                                                   encoding:NSUTF8StringEncoding
                                                      error:NULL];
        if (text.length == 0) {
            gNESActionLogLineCount = 0;
            return;
        }

        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
            [lines addObject:line];
        }];
        if (lines.count == 0) {
            gNESActionLogLineCount = 0;
            return;
        }

        NSInteger keep = kNESActionLogMaxLines - 1;
        if ((NSInteger)lines.count > keep) {
            [lines removeObjectsInRange:NSMakeRange(0, lines.count - (NSUInteger)keep)];
        }
        NSString *trimmed = [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
        [trimmed writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        gNESActionLogLineCount = (NSInteger)lines.count;
    } @catch (NSException *exception) {
        // 截断失败不影响写日志本身，下次再试
        gNESActionLogLineCount = -1;
    }
}

#pragma mark - 写入

/// 追加一行到指定日志文件；整段包在 @try 里，磁盘满 / 权限异常一律吞掉
+ (void)appendLine:(NSString *)line toFile:(NSString *)fileName {
    if (line.length == 0 || fileName.length == 0) return;
    if (![self ensureLogDirectory]) return;

    NSString *dir = [self logDirectoryPath];
    NSString *path = [dir stringByAppendingPathComponent:fileName];
    NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length == 0) return;

    BOOL isActionLog = [fileName isEqualToString:kNESActionLogName];

    NSFileManager *fm = [NSFileManager defaultManager];
    @try {
        if (![fm fileExistsAtPath:path]) {
            [data writeToFile:path atomically:YES];
            if (isActionLog) gNESActionLogLineCount = 1;
            return;
        }
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!handle) {
            [data writeToFile:path atomically:YES];
            if (isActionLog) gNESActionLogLineCount = -1;
            return;
        }
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle closeFile];
        // 批次三十八：写完就地判断要不要截断到 5000 行
        if (isActionLog) {
            [NESActionLog trimActionLogIfNeededAtPath:path];
        }
    } @catch (NSException *exception) {
        // 静默降级：日志不是关键路径
    }
}

+ (void)logAction:(NSString *)action identifier:(NSString *)identifier title:(NSString *)title {
    [self logAction:action identifier:identifier title:title detail:nil];
}

+ (void)logAction:(NSString *)action
       identifier:(NSString *)identifier
            title:(NSString *)title
           detail:(NSString *)detail {
    NSString *actionText = ([action isKindOfClass:[NSString class]] && action.length > 0) ? action : @"未知动作";
    NSString *idText = ([identifier isKindOfClass:[NSString class]] && identifier.length > 0) ? identifier : @"-";
    NSString *titleText = ([title isKindOfClass:[NSString class]] && title.length > 0) ? title : @"-";
    // 批次三十七：备注可选，有值才追加，没值时保持原来的四段格式
    NSString *detailText = ([detail isKindOfClass:[NSString class]] && detail.length > 0) ? detail : nil;

    dispatch_async(NESLogQueue(), ^{
        NSString *line = nil;
        NSString *stamp = [NESActionLog clockTextFromDate:[NSDate date]];
        if (detailText) {
            line = [NSString stringWithFormat:@"%@ | %@ | %@ | %@ | %@",
                    stamp, actionText, idText, titleText, detailText];
        } else {
            line = [NSString stringWithFormat:@"%@ | %@ | %@ | %@",
                    stamp, actionText, idText, titleText];
        }
        [NESActionLog appendLine:line toFile:kNESActionLogName];
    });
}

+ (void)loadDeleteWindow {
    if (gNESDeleteWindowStart && gNESDeleteWindowEnd) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDate *start = [defaults objectForKey:@"nes.deleteAudit.windowStart"];
    NSDate *end = [defaults objectForKey:@"nes.deleteAudit.windowEnd"];
    if (start && !end) {
        NSDateComponents *offset = [[NSDateComponents alloc] init];
        offset.month = 2;
        end = [[NSCalendar currentCalendar] dateByAddingComponents:offset toDate:start options:0];
        [defaults setObject:end forKey:@"nes.deleteAudit.windowEnd"];
    }
    gNESDeleteWindowStart = start;
    gNESDeleteWindowEnd = end;
}

+ (void)logDeletedGameWithIdentifier:(NSString *)identifier
                               title:(NSString *)title
                              detail:(NSString *)detail {
    if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) return;
    NSString *actionText = @"删除";
    NSString *idText = identifier;
    NSString *titleText = ([title isKindOfClass:[NSString class]] && title.length > 0) ? title : @"-";
    NSString *detailText = ([detail isKindOfClass:[NSString class]] && detail.length > 0) ? detail : @"-";
    dispatch_sync(NESLogQueue(), ^{
        [NESActionLog loadDeleteWindow];
        NSDate *now = [NSDate date];
        if (!gNESDeleteWindowStart) {
            gNESDeleteWindowStart = now;
            NSDateComponents *offset = [[NSDateComponents alloc] init];
            offset.month = 2;
            gNESDeleteWindowEnd = [[NSCalendar currentCalendar] dateByAddingComponents:offset toDate:now options:0];
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            [defaults setObject:gNESDeleteWindowStart forKey:@"nes.deleteAudit.windowStart"];
            [defaults setObject:gNESDeleteWindowEnd forKey:@"nes.deleteAudit.windowEnd"];
            [defaults synchronize];
        }
        if ([now compare:gNESDeleteWindowEnd] != NSOrderedAscending) return;
        NSString *line = [NSString stringWithFormat:@"%@ | %@ | %@ | %@ | %@",
                          [NESActionLog clockTextFromDate:now],
                          actionText, idText, titleText, detailText];
        [NESActionLog appendLine:line toFile:kNESDeletedGameLogName];
    });
}

#pragma mark - 异常退出

+ (void)installCrashHandler {
    NESActionLog *log = [self shared];
    if (log.crashHandlerInstalled) return;
    log.crashHandlerInstalled = YES;

    [self ensureLogDirectory];

    // 预先缓存 UTF8 路径，信号处理里不再触碰 Objective-C 对象
    NSString *crashPath = [self crashLogPath];
    if (crashPath.length > 0) {
        const char *utf8 = [crashPath fileSystemRepresentation];
        if (utf8) {
            strncpy(gCrashLogPath, utf8, sizeof(gCrashLogPath) - 1);
            gCrashLogPath[sizeof(gCrashLogPath) - 1] = '\0';
        }
    }

    NSSetUncaughtExceptionHandler(&NESLogUncaughtExceptionHandler);

    int signals[] = { SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGPIPE, SIGTRAP };
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        signal(signals[i], NESLogSignalHandler);
    }
}

#pragma mark - 导出

+ (NSString *)exportLogToDocuments {
    NSString *docs = NESLogDocumentsDirectory();
    if (docs.length == 0) return nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    [self ensureLogDirectory];

    NSDate *now = [NSDate date];
    NSDateFormatter *nameFmt = [[NSDateFormatter alloc] init];
    nameFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    nameFmt.dateFormat = @"yyyyMMdd_HHmmss";
    NSString *fileName = [NSString stringWithFormat:@"NES日志_%@.txt", [nameFmt stringFromDate:now]];
    NSString *outPath = [docs stringByAppendingPathComponent:fileName];

    NSMutableString *text = [NSMutableString string];
    [text appendString:@"红白机合集 · 操作日志\n"];
    [text appendFormat:@"导出时间：%@\n", [self clockTextFromDate:now]];

    NSString *version = ([[NSBundle mainBundle] infoDictionary][@"CFBundleShortVersionString"]) ?: @"-";
    NSString *build = ([[NSBundle mainBundle] infoDictionary][@"CFBundleVersion"]) ?: @"-";
    [text appendFormat:@"版本：%@ (Build %@)\n", version, build];
    // 批次三十七：补设备与落盘位置，排查线上问题时不用再追问机型与系统版本
    [text appendFormat:@"系统：iOS %@\n", [[NSProcessInfo processInfo] operatingSystemVersionString]];
    [text appendFormat:@"机型：%@\n", [self machineModelIdentifier]];
    [text appendFormat:@"导出文件：Documents/%@\n", fileName];
    [text appendString:@"日志目录：Documents/NESLogs（以上两者均可在「文件」App ›「我的 iPhone」›「红白机合集」查看）\n"];
    [text appendString:@"================================\n\n"];

    dispatch_sync(NESLogQueue(), ^{});
    [self loadDeleteWindow];

    [text appendString:@"【操作流水】\n"];
    NSString *actionPath = [self actionLogPath];
    NSString *actionText = (actionPath.length > 0 && [fm fileExistsAtPath:actionPath])
        ? [NSString stringWithContentsOfFile:actionPath encoding:NSUTF8StringEncoding error:NULL]
        : nil;
    NSUInteger actionLines = [self nonEmptyLineCount:actionText];
    if (actionText.length > 0) {
        [text appendFormat:@"共 %lu 条\n", (unsigned long)actionLines];
        [text appendString:actionText];
        if (![actionText hasSuffix:@"\n"]) [text appendString:@"\n"];
    } else {
        [text appendString:@"共 0 条\n（暂无操作记录）\n"];
    }

    [text appendString:@"\n【异常记录】\n"];
    NSString *crashPath = [self crashLogPath];
    NSString *crashText = (crashPath.length > 0 && [fm fileExistsAtPath:crashPath])
        ? [NSString stringWithContentsOfFile:crashPath encoding:NSUTF8StringEncoding error:NULL]
        : nil;
    NSUInteger crashLines = [self nonEmptyLineCount:crashText];
    if (crashText.length > 0) {
        [text appendFormat:@"共 %lu 条\n", (unsigned long)crashLines];
        [text appendString:crashText];
        if (![crashText hasSuffix:@"\n"]) [text appendString:@"\n"];
    } else {
        [text appendString:@"共 0 条\n（本次统计周期内无异常退出记录）\n"];
    }

    [text appendString:@"\n【字段说明】\n"];
    [text appendString:@"操作流水每行格式：时间 | 动作 | 游戏ID | 游戏名 | 备注\n"];
    [text appendString:@"时间精确到毫秒，形如 2026-12-11 15:04:05.123。\n"];
    [text appendString:@"动作类型：收藏 / 取消收藏 / 置顶 / 取消置顶 / 删除 / 启动游戏 / 导出日志。\n"];
    [text appendString:@"备注段：删除写明清掉多少份存档，启动游戏写明从哪个页面进入。\n"];
    [text appendString:@"操作流水最多保留最近 5000 行，超出后自动丢弃最旧的行。\n"];
    [text appendString:@"删除记录不会因流水上限截断；两个月窗口到期后停止新增，但已有记录继续导出。\n"];
    [text appendString:@"系统直接杀进程、OOM、断电这类来不及执行代码的终止，无法留下记录。\n"];

    [text appendString:@"\n【删除记录】\n"];
    NSString *deletedPath = [self deletedGamesLogPath];
    NSString *deletedText = (deletedPath.length > 0 && [fm fileExistsAtPath:deletedPath])
        ? [NSString stringWithContentsOfFile:deletedPath encoding:NSUTF8StringEncoding error:NULL]
        : nil;
    NSUInteger deletedLines = [self nonEmptyLineCount:deletedText];
    [text appendFormat:@"采集窗口开始：%@ / 截止：%@ / 状态：%@ / 共 %lu 条\n",
        gNESDeleteWindowStart ? [self clockTextFromDate:gNESDeleteWindowStart] : @"未开始",
        gNESDeleteWindowEnd ? [self clockTextFromDate:gNESDeleteWindowEnd] : @"未开始",
        !gNESDeleteWindowStart ? @"未开始" : ((gNESDeleteWindowEnd && [now compare:gNESDeleteWindowEnd] != NSOrderedAscending) ? @"已冻结" : @"采集中"),
        (unsigned long)deletedLines];
    if (deletedText.length > 0) {
        [text appendString:deletedText];
        if (![deletedText hasSuffix:@"\n"]) [text appendString:@"\n"];
    }

    NSError *writeError = nil;
    BOOL ok = [text writeToFile:outPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
    if (!ok) {
        return nil;
    }

    // 导出动作本身也留一条流水，方便追溯导出过几次
    [self logAction:@"导出日志" identifier:nil title:fileName];
    return outPath;
}

@end

/// 未捕获异常：记录异常名、原因与调用栈顶部若干帧，随后交回系统默认处理
static void NESLogUncaughtExceptionHandler(NSException *exception) {
    @try {
        NSString *name = exception.name ?: @"未知异常";
        NSString *reason = exception.reason ?: @"";
        NSArray<NSString *> *symbols = exception.callStackSymbols ?: @[];

        NSMutableString *line = [NSMutableString string];
        [line appendFormat:@"%@ | 异常退出 | %@ | %@", [NESActionLog clockTextFromDate:[NSDate date]], name, reason];
        if (symbols.count > 0) {
            NSUInteger limit = MIN(symbols.count, (NSUInteger)12);
            for (NSUInteger i = 0; i < limit; i++) {
                [line appendFormat:@"\n    %@", symbols[i]];
            }
        }
        [NESActionLog appendLine:line toFile:kNESCrashLogName];
    } @catch (NSException *inner) {
        // 异常处理器本身绝不能再抛
    }
}
