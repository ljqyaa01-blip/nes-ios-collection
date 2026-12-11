//
//  NESGameArchiveStore.h
//  红白机合集 - 收藏 / 访问记录 / 存档时间扫描 数据层
//
//  纯数据，无 UI 依赖。所有读写全部容错：
//  文件不存在、NSUserDefaults 内容被改坏、id 为空，一律静默降级，绝不抛异常、绝不崩。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface NESGameArchiveStore : NSObject

+ (instancetype)sharedStore;

#pragma mark - 收藏

/// 收藏 id 列表，最近收藏排在最前
- (NSArray<NSString *> *)favoriteIdentifiers;

- (BOOL)isFavorite:(nullable NSString *)identifier;

/// 切换收藏状态，返回切换后是否处于已收藏
- (BOOL)toggleFavorite:(nullable NSString *)identifier;

/// 直接设定收藏状态，返回操作后是否已收藏
- (BOOL)setFavorite:(BOOL)favorite forIdentifier:(nullable NSString *)identifier;

- (void)removeAllFavorites;

#pragma mark - 访问记录

/// 打开一次游戏后记账（次数 +1，刷新最后打开时间）
- (void)recordOpenForIdentifier:(nullable NSString *)identifier;

- (NSUInteger)openCountForIdentifier:(nullable NSString *)identifier;

/// 经常访问 id：打开次数 >= 2，按次数降序，同次数按最近存档时间降序
- (NSArray<NSString *> *)frequentIdentifiersLimitedTo:(NSUInteger)limit;

- (void)clearVisitRecords;

/// 按 id 摘除访问记录：没选中的条目次数、打开时间、顺序一律原样保留；返回实际删除条数
- (NSUInteger)removeVisitRecordsForIdentifiers:(nullable NSArray<NSString *> *)identifiers;

#pragma mark - 隐藏（批次三十六：逻辑删除）

/// 已隐藏 id 列表；隐藏后游戏库 / 分类 / 收藏 / 主页全部不再出现
- (NSArray<NSString *> *)hiddenIdentifiers;

- (BOOL)isHidden:(nullable NSString *)identifier;

/// 设定隐藏状态，返回操作后是否处于已隐藏
- (BOOL)setHidden:(BOOL)hidden forIdentifier:(nullable NSString *)identifier;

#pragma mark - 置顶（批次三十六）

/// 置顶映射：id -> 置顶时间戳（秒），用于「最新置顶排最前」
- (NSDictionary<NSString *, NSNumber *> *)pinnedMap;

- (BOOL)isPinned:(nullable NSString *)identifier;

/// 设定置顶状态，返回操作后是否处于已置顶
- (BOOL)setPinned:(BOOL)pinned forIdentifier:(nullable NSString *)identifier;

/// 置顶 id 按置顶时间倒序（最新置顶在最前）
- (NSArray<NSString *> *)pinnedIdentifiersByLatest;

#pragma mark - 存档时间
/// 六个槽位（auto + slot1~5）里最新的存档修改时间，毫秒时间戳；没有任何存档返回 0
- (NSTimeInterval)latestSaveTimeForIdentifier:(nullable NSString *)identifier;

/// 六个槽位里最新存档的可读时间（MM-dd HH:mm），无存档返回 nil
- (nullable NSString *)latestSaveDescriptionForIdentifier:(nullable NSString *)identifier;

/// 最新存档的来源与时间，形如「自动存档 12-08 20:15」/「手动存档 12-08 20:15」；无存档返回 nil
- (nullable NSString *)latestSaveSourceDescriptionForIdentifier:(nullable NSString *)identifier;

/// 最新存档的绝对路径（快速读档用），无存档返回 nil
- (nullable NSString *)latestSavePathForIdentifier:(nullable NSString *)identifier;

#pragma mark - 维护

/// 把已经不在游戏库里的 id 静默剔除（脏数据清理，不触发任何重排动画）
- (void)pruneWithValidIdentifiers:(nullable NSSet<NSString *> *)validIdentifiers;

@end

NS_ASSUME_NONNULL_END
