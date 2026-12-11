//
//  NESGameArchiveStore.mm
//  红白机合集 - 收藏 / 访问记录 / 存档时间扫描 数据层实现
//

#import "NESGameArchiveStore.h"

static NSString *const kNESFavListKey   = @"nesmenu.favorites.v1";
static NSString *const kNESVisitMapKey  = @"nesmenu.visits.v1";
// 批次三十六：逻辑删除（隐藏）与置顶，键名与口径一致，均为 v1
static NSString *const kNESHiddenListKey = @"nesmenu.hidden.v1";
static NSString *const kNESPinnedMapKey  = @"nesmenu.pinned.v1";
static const NSUInteger kNESVisitLimit  = 40;   // 访问记录最多保留 40 条，防无限膨胀

/// 与 PlayViewController 的 kSaveSlotCount 保持一致
static const NSInteger kNESStoreSlotCount = 5;

@implementation NESGameArchiveStore

+ (instancetype)sharedStore {
    static NESGameArchiveStore *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[NESGameArchiveStore alloc] init];
    });
    return shared;
}

#pragma mark - 基础工具

/// 只有非空字符串才算合法 id，其余一律当脏数据处理
static BOOL NESStoreValidId(NSString *identifier) {
    if (![identifier isKindOfClass:[NSString class]]) return NO;
    return identifier.length > 0;
}

/// 存档文件名前缀规则必须与 PlayViewController 的 _saveKey 完全一致
static NSString *NESStoreSaveKey(NSString *identifier) {
    if (NESStoreValidId(identifier)) return identifier;
    return @"game";
}

static NSString *NESStoreDocumentsDirectory(void) {
    NSArray *list = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return list.firstObject;
}

- (NSUserDefaults *)defaults {
    return [NSUserDefaults standardUserDefaults];
}

#pragma mark - 收藏

- (NSArray<NSString *> *)favoriteIdentifiers {
    id raw = [[self defaults] objectForKey:kNESFavListKey];
    if (![raw isKindOfClass:[NSArray class]]) return @[];

    NSMutableArray<NSString *> *clean = [NSMutableArray arrayWithCapacity:((NSArray *)raw).count];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)raw) {
        if (!NESStoreValidId(item)) continue;
        if ([seen containsObject:item]) continue;
        [seen addObject:item];
        [clean addObject:item];
    }
    return clean;
}

- (void)saveFavoriteIdentifiers:(NSArray<NSString *> *)list {
    [[self defaults] setObject:(list ?: @[]) forKey:kNESFavListKey];
}

- (BOOL)isFavorite:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return NO;
    return [[self favoriteIdentifiers] containsObject:identifier];
}

- (BOOL)setFavorite:(BOOL)favorite forIdentifier:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return NO;

    NSMutableArray<NSString *> *list = [[self favoriteIdentifiers] mutableCopy];
    BOOL isFav = [list containsObject:identifier];

    if (favorite && !isFav) {
        [list insertObject:identifier atIndex:0];      // 最新收藏排最前
    } else if (!favorite && isFav) {
        [list removeObject:identifier];
    } else {
        return isFav;
    }

    [self saveFavoriteIdentifiers:list];
    return favorite;
}

- (BOOL)toggleFavorite:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return NO;
    BOOL isFav = [self isFavorite:identifier];
    return [self setFavorite:!isFav forIdentifier:identifier];
}

- (void)removeAllFavorites {
    [self saveFavoriteIdentifiers:@[]];
}

#pragma mark - 访问记录

- (NSDictionary *)visitMap {
    id raw = [[self defaults] objectForKey:kNESVisitMapKey];
    if (![raw isKindOfClass:[NSDictionary class]]) return @{};
    return (NSDictionary *)raw;
}

- (void)saveVisitMap:(NSDictionary *)map {
    [[self defaults] setObject:(map ?: @{}) forKey:kNESVisitMapKey];
}

- (void)recordOpenForIdentifier:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return;

    NSMutableDictionary *map = [[self visitMap] mutableCopy];
    NSDictionary *old = map[identifier];
    NSUInteger count = 0;
    if ([old isKindOfClass:[NSDictionary class]]) {
        id rawCount = old[@"count"];
        if ([rawCount isKindOfClass:[NSNumber class]]) count = [rawCount unsignedIntegerValue];
    }
    count += 1;

    map[identifier] = @{ @"count": @(count), @"last": @([[NSDate date] timeIntervalSince1970]) };

    // 只保留最近 40 条，避免字典无限变大
    if (map.count > kNESVisitLimit) {
        NSArray *sorted = [map.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            id la = [map[a] isKindOfClass:[NSDictionary class]] ? map[a][@"last"] : nil;
            id lb = [map[b] isKindOfClass:[NSDictionary class]] ? map[b][@"last"] : nil;
            NSTimeInterval ta = [la isKindOfClass:[NSNumber class]] ? [la doubleValue] : 0.0;
            NSTimeInterval tb = [lb isKindOfClass:[NSNumber class]] ? [lb doubleValue] : 0.0;
            if (ta > tb) return NSOrderedAscending;
            if (ta < tb) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        NSMutableDictionary *trimmed = [NSMutableDictionary dictionary];
        NSUInteger keep = MIN(sorted.count, kNESVisitLimit);
        for (NSUInteger i = 0; i < keep; i++) {
            trimmed[sorted[i]] = map[sorted[i]];
        }
        map = trimmed;
    }

    [self saveVisitMap:map];
}

- (NSUInteger)openCountForIdentifier:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return 0;
    id item = [self visitMap][identifier];
    if (![item isKindOfClass:[NSDictionary class]]) return 0;
    id raw = ((NSDictionary *)item)[@"count"];
    if (![raw isKindOfClass:[NSNumber class]]) return 0;
    return [raw unsignedIntegerValue];
}

- (NSArray<NSString *> *)frequentIdentifiersLimitedTo:(NSUInteger)limit {
    NSDictionary *map = [self visitMap];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];

    for (id key in map) {
        if (!NESStoreValidId(key)) continue;
        if ([self openCountForIdentifier:(NSString *)key] < 2) continue;   // 打开不足 2 次不进「经常访问」
        [ids addObject:(NSString *)key];
    }

    [ids sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSUInteger ca = [self openCountForIdentifier:a];
        NSUInteger cb = [self openCountForIdentifier:b];
        if (ca != cb) return (ca > cb) ? NSOrderedAscending : NSOrderedDescending;

        NSTimeInterval ta = [self latestSaveTimeForIdentifier:a];
        NSTimeInterval tb = [self latestSaveTimeForIdentifier:b];
        if (ta != tb) return (ta > tb) ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];

    if (limit > 0 && ids.count > limit) {
        return [ids subarrayWithRange:NSMakeRange(0, limit)];
    }
    return ids;
}

- (void)clearVisitRecords {
    [self saveVisitMap:@{}];
}

- (NSUInteger)removeVisitRecordsForIdentifiers:(NSArray<NSString *> *)identifiers {
    if (![identifiers isKindOfClass:[NSArray class]] || identifiers.count == 0) return 0;

    NSDictionary *map = [self visitMap];
    if (map.count == 0) return 0;

    NSMutableDictionary *kept = [map mutableCopy];
    NSUInteger removed = 0;
    for (id ident in identifiers) {
        if (!NESStoreValidId(ident)) continue;
        if (kept[(NSString *)ident] == nil) continue;
        [kept removeObjectForKey:(NSString *)ident];
        removed++;
    }
    if (removed == 0) return 0;

    [self saveVisitMap:kept];      // 只删指定键，其余条目的 count / last 不动，排序自然不会乱
    return removed;
}

#pragma mark - 隐藏（批次三十六：逻辑删除）

- (NSArray<NSString *> *)hiddenIdentifiers {
    id raw = [[self defaults] objectForKey:kNESHiddenListKey];
    if (![raw isKindOfClass:[NSArray class]]) return @[];

    NSMutableArray<NSString *> *clean = [NSMutableArray arrayWithCapacity:((NSArray *)raw).count];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)raw) {
        if (!NESStoreValidId(item)) continue;
        if ([seen containsObject:item]) continue;
        [seen addObject:item];
        [clean addObject:item];
    }
    return clean;
}

- (void)saveHiddenIdentifiers:(NSArray<NSString *> *)list {
    [[self defaults] setObject:(list ?: @[]) forKey:kNESHiddenListKey];
}

- (BOOL)isHidden:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return NO;
    return [[self hiddenIdentifiers] containsObject:identifier];
}

- (BOOL)setHidden:(BOOL)hidden forIdentifier:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return NO;

    NSMutableArray<NSString *> *list = [[self hiddenIdentifiers] mutableCopy];
    BOOL nowHidden = [list containsObject:identifier];

    if (hidden && !nowHidden) {
        [list addObject:identifier];
    } else if (!hidden && nowHidden) {
        [list removeObject:identifier];
    } else {
        return nowHidden;
    }

    [self saveHiddenIdentifiers:list];
    return hidden;
}

#pragma mark - 置顶（批次三十六）

- (NSDictionary<NSString *, NSNumber *> *)pinnedMap {
    id raw = [[self defaults] objectForKey:kNESPinnedMapKey];
    if (![raw isKindOfClass:[NSDictionary class]]) return @{};

    NSMutableDictionary<NSString *, NSNumber *> *clean = [NSMutableDictionary dictionary];
    for (id key in (NSDictionary *)raw) {
        if (!NESStoreValidId(key)) continue;
        id value = ((NSDictionary *)raw)[key];
        if (![value isKindOfClass:[NSNumber class]]) continue;
        clean[(NSString *)key] = (NSNumber *)value;
    }
    return clean;
}

- (void)savePinnedMap:(NSDictionary<NSString *, NSNumber *> *)map {
    [[self defaults] setObject:(map ?: @{}) forKey:kNESPinnedMapKey];
}

- (BOOL)isPinned:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return NO;
    return [[self pinnedMap] objectForKey:identifier] != nil;
}

- (BOOL)setPinned:(BOOL)pinned forIdentifier:(NSString *)identifier {
    if (!NESStoreValidId(identifier)) return NO;

    NSMutableDictionary<NSString *, NSNumber *> *map = [[self pinnedMap] mutableCopy];
    BOOL nowPinned = (map[identifier] != nil);

    if (pinned && !nowPinned) {
        // 重排只认时间戳：新置顶取当前时间，保证「最新置顶排最前」
        map[identifier] = @([[NSDate date] timeIntervalSince1970]);
    } else if (!pinned && nowPinned) {
        [map removeObjectForKey:identifier];
    } else {
        return nowPinned;
    }

    [self savePinnedMap:map];
    return pinned;
}

- (NSArray<NSString *> *)pinnedIdentifiersByLatest {
    NSDictionary<NSString *, NSNumber *> *map = [self pinnedMap];
    if (map.count == 0) return @[];

    NSArray<NSString *> *keys = map.allKeys;
    return [keys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSTimeInterval ta = [map[a] doubleValue];
        NSTimeInterval tb = [map[b] doubleValue];
        if (ta != tb) return (ta > tb) ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];   // 同一秒内按 id 兜底，保证顺序稳定
    }];
}

#pragma mark - 存档时间

/// 返回该 id 六个槽位里最新的存档文件路径，无存档返回 nil
- (NSString *)latestSavePathForIdentifier:(NSString *)identifier {
    return [self latestSavePathWithSource:NULL forIdentifier:identifier];
}

/// 扫描自动存档与六个手动槽位，回传最新路径；
/// sourceOut 顺带回传这份存档的来源（自动存档 / 手动存档），供长按弹层副标题标注
- (NSString *)latestSavePathWithSource:(NSString **)sourceOut forIdentifier:(NSString *)identifier {
    if (sourceOut) *sourceOut = nil;
    if (identifier.length == 0) return nil;
    NSString *docs = NESStoreDocumentsDirectory();
    if (docs.length == 0) return nil;

    NSString *key = NESStoreSaveKey(identifier);
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:(NSUInteger)(kNESStoreSlotCount + 1)];
    [names addObject:[NSString stringWithFormat:@"%@.auto.sta", key]];
    for (NSInteger slot = 0; slot < kNESStoreSlotCount; slot++) {
        [names addObject:[NSString stringWithFormat:@"%@.slot%ld.sta", key, (long)(slot + 1)]];
    }

    NSString *bestPath = nil;
    NSTimeInterval bestTime = 0.0;
    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSString *name in names) {
        NSString *path = [docs stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
        if (![attrs isKindOfClass:[NSDictionary class]]) continue;
        NSDate *date = attrs[NSFileModificationDate];
        if (![date isKindOfClass:[NSDate class]]) continue;
        NSTimeInterval t = [date timeIntervalSince1970];
        if (t > bestTime) {
            bestTime = t;
            bestPath = path;
            if (sourceOut) {
                *sourceOut = ([name hasSuffix:@".auto.sta"] ? @"自动存档" : @"手动存档");
            }
        }
    }
    return bestPath;
}

- (NSTimeInterval)latestSaveTimeForIdentifier:(NSString *)identifier {
    NSString *path = [self latestSavePathForIdentifier:identifier];
    if (path.length == 0) return 0.0;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    NSDate *date = [attrs isKindOfClass:[NSDictionary class]] ? attrs[NSFileModificationDate] : nil;
    if (![date isKindOfClass:[NSDate class]]) return 0.0;
    return [date timeIntervalSince1970];
}

- (NSString *)latestSaveDescriptionForIdentifier:(NSString *)identifier {
    NSTimeInterval t = [self latestSaveTimeForIdentifier:identifier];
    if (t <= 0.0) return nil;

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"MM-dd HH:mm";
    return [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:t]];
}

- (NSString *)latestSaveSourceDescriptionForIdentifier:(NSString *)identifier {
    NSString *source = nil;
    NSString *path = [self latestSavePathWithSource:&source forIdentifier:identifier];
    if (path.length == 0 || source.length == 0) return nil;

    NSString *clock = [self latestSaveDescriptionForIdentifier:identifier];
    if (clock.length == 0) return source;
    return [NSString stringWithFormat:@"%@ %@", source, clock];
}

#pragma mark - 维护

- (void)pruneWithValidIdentifiers:(NSSet<NSString *> *)validIdentifiers {
    if (validIdentifiers.count == 0) return;   // 游戏库还没解析出来时一律不动，避免误删全部记录

    // 收藏
    NSArray<NSString *> *favorites = [self favoriteIdentifiers];
    NSMutableArray<NSString *> *keptFavorites = [NSMutableArray arrayWithCapacity:favorites.count];
    for (NSString *ident in favorites) {
        if ([validIdentifiers containsObject:ident]) [keptFavorites addObject:ident];
    }
    if (keptFavorites.count != favorites.count) {
        [self saveFavoriteIdentifiers:keptFavorites];
    }

    // 访问记录
    NSDictionary *map = [self visitMap];
    NSMutableDictionary *keptVisits = [NSMutableDictionary dictionaryWithCapacity:map.count];
    for (id key in map) {
        if (!NESStoreValidId(key)) continue;
        if (![validIdentifiers containsObject:(NSString *)key]) continue;
        keptVisits[key] = map[key];
    }
    if (keptVisits.count != map.count) {
        [self saveVisitMap:keptVisits];
    }

    // 置顶：只清理包里已经不存在的 id；隐藏集合刻意不参与清理，
    // 否则被删游戏若从库中消失，会连带丢掉隐藏记录导致其复活。
    NSDictionary<NSString *, NSNumber *> *pinned = [self pinnedMap];
    NSMutableDictionary<NSString *, NSNumber *> *keptPinned = [NSMutableDictionary dictionaryWithCapacity:pinned.count];
    for (id key in pinned) {
        if (![validIdentifiers containsObject:(NSString *)key]) continue;
        keptPinned[key] = pinned[key];
    }
    if (keptPinned.count != pinned.count) {
        [self savePinnedMap:keptPinned];
    }
}

@end
