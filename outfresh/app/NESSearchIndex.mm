//
//  NESSearchIndex.mm
//  红白机合集 - 游戏库搜索索引实现
//

#import "NESSearchIndex.h"

#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <string.h>

#pragma mark - 后缀词表

/// 常见版本 / 魔改后缀，匹配前统一剥离；顺序按长度降序，先剥长词避免残留
static NSArray<NSString *> *NESSearchSuffixTokens(void) {
    static NSArray<NSString *> *tokens = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tokens = @[
            @"高跳无限命", @"无限跳无敌", @"高跳无敌",
            @"三十条命", @"30条命", @"30 条命",
            @"无限条命", @"无限命", @"无限血",
            @"简体中文版", @"繁体中文版", @"中文汉化版", @"汉化修正版",
            @"无敌版", @"无敌", @"修改版", @"加强版", @"重制版", @"复刻版",
            @"汉化版", @"中文版", @"日文版", @"英文版", @"美版", @"日版",
            @"原版", @"经典版", @"简化版", @"通关版", @"完美版", @"收藏版",
            @"无限版", @"跳关版", @"选关版",
        ];
    });
    return tokens;
}

/// 分隔符与噪声字符，统一剔除后再做前缀 / 子串判断
static NSString *NESSearchNormalizeText(NSString *text) {
    if (text.length == 0) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:text.length];
    NSString *lower = [text lowercaseString];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        // 保留字母、数字、汉字，剔除空格与标点（括号、连字符、冒号等）
        BOOL keep = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
        if (!keep && c > 0x007F) {
            keep = YES;
        }
        if (keep) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

#pragma mark - 拼音转写

/// 汉字转无声调拼音；非汉字原样保留（数字、字母、符号由 Normalize 处理）
static NSString *NESToLatin(NSString *text) {
    if (text.length == 0) return @"";
    NSMutableString *ms = [text mutableCopy];
    CFStringTransform((__bridge CFMutableStringRef)ms, NULL, kCFStringTransformMandarinLatin, false);
    CFStringTransform((__bridge CFMutableStringRef)ms, NULL, kCFStringTransformStripDiacritics, false);
    return ms;
}

/// 生成全拼（去空格小写）与首字母（每段首字符小写）
static void NESBuildPinyin(NSString *text, NSMutableString *fullOut, NSMutableString *initialsOut) {
    if (text.length == 0) return;

    NSString *latin = NESToLatin(text);
    if (latin.length == 0) return;

    NSArray<NSString *> *parts = [latin componentsSeparatedByCharactersInSet:
                                  [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    for (NSString *raw in parts) {
        NSString *norm = NESSearchNormalizeText(raw);
        if (norm.length == 0) continue;
        [fullOut appendString:norm];
        unichar head = [norm characterAtIndex:0];
        if (head > 0x007F) continue;   // 个别未转写的非 ASCII 符号不进首字母表
        [initialsOut appendFormat:@"%C", head];
    }
}

#pragma mark - 索引条目

@interface NESSearchEntry : NSObject
@property (nonatomic, assign) NSUInteger gameIndex;
@property (nonatomic, copy) NSString *titleLower;
@property (nonatomic, copy) NSString *coreTitleLower;
@property (nonatomic, copy) NSString *pinyinFull;
@property (nonatomic, copy) NSString *pinyinInitials;
@property (nonatomic, copy) NSString *corePinyinFull;
@property (nonatomic, copy) NSString *corePinyinInitials;
@end

@implementation NESSearchEntry
@end

#pragma mark - NESSearchIndex

@interface NESSearchIndex ()
@property (nonatomic, strong) NSArray<NESSearchEntry *> *entries;
@end

@implementation NESSearchIndex

+ (NSString *)strippedTitleForTitle:(NSString *)title {
    NSString *work = [title copy] ?: @"";
    if (work.length == 0) return @"";

    NSArray<NSString *> *tokens = NESSearchSuffixTokens();
    BOOL changed = YES;
    NSInteger guard = 0;
    while (changed && guard++ < 12) {
        changed = NO;
        NSString *trimmed = [work stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // 只剥尾部：版本词几乎都挂在标题末尾
        for (NSString *token in tokens) {
            if (trimmed.length <= token.length) continue;
            if ([trimmed hasSuffix:token]) {
                NSString *cut = [trimmed substringToIndex:trimmed.length - token.length];
                cut = [cut stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                // 剥完还要有主体，否则保留原样（如标题本体就叫「无敌」）
                NSMutableCharacterSet *junk = [[NSCharacterSet punctuationCharacterSet] mutableCopy];
                [junk addCharactersInString:@"-—·、,，.。()（）【】[]"];
                NSString *probe = [cut stringByTrimmingCharactersInSet:junk];
                if (probe.length >= 1) {
                    work = cut;
                    changed = YES;
                    break;
                }
            }
        }
    }
    return [work stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

- (instancetype)initWithGames:(NSArray<NSDictionary *> *)games {
    self = [super init];
    if (!self) return nil;

    NSMutableArray<NESSearchEntry *> *list = [NSMutableArray array];
    if ([games isKindOfClass:[NSArray class]]) {
        for (NSUInteger i = 0; i < games.count; i++) {
            id item = games[i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;

            id rawTitle = ((NSDictionary *)item)[@"title"];
            NSString *title = [rawTitle isKindOfClass:[NSString class]] ? (NSString *)rawTitle : @"";
            if (title.length == 0) {
                id rawId = ((NSDictionary *)item)[@"id"];
                title = [rawId isKindOfClass:[NSString class]] ? (NSString *)rawId : @"";
            }

            NESSearchEntry *e = [[NESSearchEntry alloc] init];
            e.gameIndex = i;
            e.titleLower = NESSearchNormalizeText(title);

            NSString *core = [[self class] strippedTitleForTitle:title];
            if (core.length == 0) core = title;
            e.coreTitleLower = NESSearchNormalizeText(core);

            NSMutableString *full = [NSMutableString string];
            NSMutableString *initials = [NSMutableString string];
            NESBuildPinyin(title, full, initials);
            e.pinyinFull = full;
            e.pinyinInitials = initials;

            NSMutableString *coreFull = [NSMutableString string];
            NSMutableString *coreInitials = [NSMutableString string];
            NESBuildPinyin(core, coreFull, coreInitials);
            e.corePinyinFull = coreFull.length > 0 ? coreFull : full;
            e.corePinyinInitials = coreInitials.length > 0 ? coreInitials : initials;

            [list addObject:e];
        }
    }

    _entries = list;
    return self;
}

- (NSUInteger)count {
    return _entries.count;
}

- (NSArray<NSNumber *> *)searchGameIndicesWithKeyword:(NSString *)keyword {
    NSString *q = NESSearchNormalizeText(keyword ?: @"");
    // 纯符号输入视为空查询
    if (q.length == 0) return @[];

    NSString *qCore = [[self class] strippedTitleForTitle:(keyword ?: @"")];
    qCore = NESSearchNormalizeText(qCore);
    if (qCore.length == 0) qCore = q;

    // rank 越小越靠前
    NSMutableArray<NSNumber *> *ranks = [NSMutableArray arrayWithCapacity:_entries.count];
    for (NESSearchEntry *e in _entries) {
        NSInteger rank = NSIntegerMax;

        BOOL titlePrefix   = [e.titleLower hasPrefix:q] || [e.coreTitleLower hasPrefix:q];
        BOOL fullPrefix    = [e.pinyinFull hasPrefix:q] || [e.corePinyinFull hasPrefix:q];
        BOOL initialPrefix = [e.pinyinInitials hasPrefix:q] || [e.corePinyinInitials hasPrefix:q];

        if (titlePrefix) {
            rank = 0;
        } else if (fullPrefix) {
            rank = 1;
        } else if (initialPrefix) {
            rank = 2;
        } else if ([e.titleLower rangeOfString:q].location != NSNotFound
                   || (qCore.length >= 2 && [e.coreTitleLower rangeOfString:qCore].location != NSNotFound)) {
            rank = 3;
        } else if ([e.pinyinFull rangeOfString:q].location != NSNotFound
                   || [e.corePinyinFull rangeOfString:q].location != NSNotFound
                   || (q.length >= 2
                       && ([e.pinyinInitials rangeOfString:q].location != NSNotFound
                           || [e.corePinyinInitials rangeOfString:q].location != NSNotFound))) {
            // 首字母子串只在两字符以上启用，避免单字母满屏命中
            rank = 4;
        }

        [ranks addObject:@(rank)];
    }

    // 稳定排序：先按 rank，再按原始下标
    NSMutableArray<NSNumber *> *indices = [NSMutableArray array];
    for (NSUInteger i = 0; i < ranks.count; i++) {
        if (ranks[i].integerValue != NSIntegerMax) {
            [indices addObject:@(i)];
        }
    }

    [indices sortUsingComparator:^NSComparisonResult(NSNumber *lhs, NSNumber *rhs) {
        NSInteger rl = ranks[lhs.unsignedIntegerValue].integerValue;
        NSInteger rr = ranks[rhs.unsignedIntegerValue].integerValue;
        if (rl != rr) return rl < rr ? NSOrderedAscending : NSOrderedDescending;
        if (lhs.unsignedIntegerValue == rhs.unsignedIntegerValue) return NSOrderedSame;
        return lhs.unsignedIntegerValue < rhs.unsignedIntegerValue ? NSOrderedAscending : NSOrderedDescending;
    }];

    NSMutableArray<NSNumber *> *result = [NSMutableArray arrayWithCapacity:indices.count];
    for (NSNumber *localIndex in indices) {
        NESSearchEntry *e = _entries[localIndex.unsignedIntegerValue];
        [result addObject:@(e.gameIndex)];
    }
    return result;
}

@end
