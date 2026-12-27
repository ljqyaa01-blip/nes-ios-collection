#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NESLANRole) {
    NESLANRoleNone = 0,
    NESLANRoleHost,
    NESLANRoleGuest,
};

/// 批次五十六：控制事件通知。userInfo 含 @"event"(NSString) 与 @"payload"(NSDictionary)，
/// 在主线程广播。事件名约定：reset_request、back_to_lobby、room_closed、pause_state、
/// speed_index、background、foreground、game_missing、sync_request、
/// save_snapshot_request、save_snapshot_data、save_snapshot_ack、load_snapshot_request。
extern NSNotificationName const NESLANControlEventNotification;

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
/// 批次五十六：当前房间游戏（configureGameIdentifier 时更新，回大厅/stop 时清空）。
@property (nonatomic, copy, readonly) NSString *currentGameIdentifier;
@property (nonatomic, copy, readonly) NSString *currentGameTitle;
/// 批次五十六：对方协议版本（proto 字段）；0 表示尚未知晓，<3 表示对方版本较旧。
@property (nonatomic, assign, readonly) NSInteger peerProtocolVersion;

/// 房间列表变化、连接状态变化时回调，回调在主线程。
@property (nonatomic, copy, nullable) void (^onStateChanged)(void);
/// 收到远端玩家的按键掩码时回调，frame 是远端发送时的帧号。
@property (nonatomic, copy, nullable) void (^onRemoteInput)(uint32_t mask, uint64_t frame);
/// 玩家 2 收到玩家 1 当前选择的游戏，回调在主线程。
@property (nonatomic, copy, nullable) void (^onRemoteGame)(NSString *identifier, NSString *title);
/// 批次五十六：每局同步开始、gameSynchronized 置 YES 之前在主线程同步调用，
/// 播放器在此复位核心，保证帧推进前已执行。回调内不要调用 stop/dissolveRoom。
@property (nonatomic, copy, nullable) void (^onRoundWillStart)(void);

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
/// 批次五十六：请求复位。房主直接以当前游戏开新 round；玩家 2 发 reset_request 由房主开新 round。
- (void)requestReset;
/// 批次五十六：回大厅。重置同步状态并通知对方，保持连接与角色。
- (void)backToLobby;
/// 批次五十六：解散房间（房主调用）。发 room_closed 后延时约 0.3 秒再 stop。
- (void)dissolveRoom;
/// 批次五十六：发送控制事件，确认制重发（对方回 control_ack 才停），接收方按 id 去重后
/// 通过 NESLANControlEventNotification 广播。大 payload 自动分片重组。
- (void)sendControlEvent:(NSString *)event payload:(NSDictionary *)payload;
/// 批次五十六：通知对方暂停/恢复状态（pause_state 事件）。
- (void)notifyPauseState:(BOOL)paused;
/// 批次五十六：通知对方调速档位（speed_index 事件）。
- (void)notifySpeedIndex:(NSInteger)speedIndex;
/// 批次五十六：通知对方切后台/回前台（background/foreground 事件）。
- (void)notifyBackground:(BOOL)background;
/// 批次五十六：报告本地缺少房主选择的游戏（game_missing 事件）。
- (void)reportGameMissing:(NSString *)identifier;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
