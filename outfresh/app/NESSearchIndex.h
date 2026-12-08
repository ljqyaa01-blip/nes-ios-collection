//
//  NESSearchIndex.h
//  红白机合集 - 游戏库搜索索引（全拼 / 首字母 / 标题子串）
//
//  S3b 新增：
//  1. 运行时读 roms.json 的 games 数组构建索引，不落盘、不改 ROM 包；
//  2. 拼音用 CFStringTransform(kCFStringTransformMandarinLatin) 转写后取首字母；
//  3. 匹配全拼、首字母、标题子串三种方式；
//  4. 排序优先级：标题前缀 > 全拼前缀 > 首字母前缀 > 标题子串 > 拼音/首字母子串；
//  5. 匹配前剥离常见后缀词（无敌版 / 修改版 / 中文版 / 30条命 / 高跳无限命 等），
//     避免「魂斗罗 无敌版」这类长尾把结果排序带偏。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface NESSearchIndex : NSObject

/// 用 roms.json 的 games 数组初始化（元素需含 title 字段）
- (instancetype)initWithGames:(NSArray<NSDictionary *> *)games;

/// 索引条目数
@property (nonatomic, readonly) NSUInteger count;

/// 检索：返回命中的游戏在原始 games 数组中的下标（NSNumber），已按优先级排序
/// keyword 为 nil 或空串时返回空数组
- (NSArray<NSNumber *> *)searchGameIndicesWithKeyword:(nullable NSString *)keyword;

/// 把标题按后缀词表剥离后的主体（便于调试与单测，不做匹配）
+ (NSString *)strippedTitleForTitle:(NSString *)title;

@end

NS_ASSUME_NONNULL_END
