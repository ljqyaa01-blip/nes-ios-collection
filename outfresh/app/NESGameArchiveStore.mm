//
//  NESGameArchiveStore.mm
//  红白机合集 - 收藏 / 访问记录 / 存档时间扫描 数据层实现
//

#import "NESGameArchiveStore.h"

static NSString *const kNESFavListKey   = @"nesmenu.favorites.v1";
static NSString *const kNESVisitMapKey  = @"nesmenu.visits.v1";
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

#pragma mark - 存档时间

/// 返回该 id 六个槽位里最新的存档文件路径，无存档返回 nil
- (NSString *)latestSavePathForIdentifier:(NSString *)identifier {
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
}

@end
