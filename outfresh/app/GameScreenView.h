//
//  GameScreenView.h
//  红白机合集 - NES 画面渲染视图
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface GameScreenView : UIView

/// 每帧把核心的 XRGB8888 缓冲区贴上来
- (void)presentBuffer:(const uint32_t *)pixels width:(int)width height:(int)height;

/// 关闭时画面暂停，保留最后一帧
- (void)clear;

/// 最近邻（默认）或平滑缩放
@property (nonatomic, assign) BOOL smoothScaling;

@end

NS_ASSUME_NONNULL_END
