#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NESLANRole) {
    NESLANRoleNone = 0,
    NESLANRoleHost,
    NESLANRoleGuest,
};

@interface NESLANRoom : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, strong) id endpoint;
@end

@interface NESLANSession : NSObject
+ (instancetype)sharedSession;

@property (nonatomic, assign, readonly) NESLANRole role;
@property (nonatomic, assign, readonly, getter=isConnected) BOOL connected;
@property (nonatomic, assign, readonly, getter=isGameSynchronized) BOOL gameSynchronized;
@property (nonatomic, assign, readonly) NSUInteger localPlayerIndex;
@property (nonatomic, assign, readonly) uint32_t remoteButtonMask;
@property (nonatomic, copy, readonly) NSString *statusText;
@property (nonatomic, copy, readonly) NSArray<NESLANRoom *> *rooms;

/// 房间列表变化、连接状态变化时回调，回调在主线程。
@property (nonatomic, copy, nullable) void (^onStateChanged)(void);
/// 收到远端玩家的按键掩码时回调，frame 是远端发送时的帧号。
@property (nonatomic, copy, nullable) void (^onRemoteInput)(uint32_t mask, uint64_t frame);
/// 玩家 2 收到玩家 1 当前选择的游戏，回调在主线程。
@property (nonatomic, copy, nullable) void (^onRemoteGame)(NSString *identifier, NSString *title);

- (void)startHostingWithGameIdentifier:(NSString *)gameIdentifier title:(NSString *)title;
- (void)startBrowsing;
- (void)joinRoom:(NESLANRoom *)room gameIdentifier:(NSString *)gameIdentifier title:(NSString *)title;
- (void)configureGameIdentifier:(NSString *)gameIdentifier title:(NSString *)title;
- (void)sendInputMask:(uint32_t)mask frame:(uint64_t)frame;
- (void)updateLocalInputMask:(uint32_t)mask paused:(BOOL)paused;
/// 房主准备下一帧；玩家 2 的输入尚未到达或超出确认窗口时返回 NO。
- (BOOL)prepareHostFrameWithLocalMask:(uint32_t)localMask
                             hostMask:(nullable uint32_t *)hostMask
                            guestMask:(nullable uint32_t *)guestMask;
- (void)commitPreparedHostFrame;
/// 玩家 2 取出按顺序到达的下一帧；没有新帧时返回 NO。
- (BOOL)consumeGuestFrameWithHostMask:(nullable uint32_t *)hostMask
                            guestMask:(nullable uint32_t *)guestMask;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
