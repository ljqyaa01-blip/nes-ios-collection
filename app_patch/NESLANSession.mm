#import "NESLANSession.h"

#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static const uint16_t kNESLANPort = 42135;
static NSString * const kNESLANControlProtocol = @"nes-pad-udp-v1";
static NSString * const kNESLANSyncProtocol = @"nes-pad-udp-v2";
static const NSInteger kNESLANSyncVersion = 2;
static const NSTimeInterval kNESLANScanInterval = 1.0;
static const NSTimeInterval kNESLANHeartbeatInterval = 0.5;
static const NSTimeInterval kNESLANPeerTimeout = 5.0;
static const uint64_t kNESLANInputDelayFrames = 6;
static const uint64_t kNESLANAckWindowFrames = 24;
static const NSUInteger kNESLANGuestInputHistory = 24;
static const NSUInteger kNESLANHostTickHistory = 32;

// 批次五十六：控制事件通知与协议版本。握手 protocol 字符串保持 nes-pad-udp-v1/v2 不变，
// 新功能靠消息里的 proto 字段区分；proto<3 的旧版保持帧同步兼容、控制事件不可用。
NSNotificationName const NESLANControlEventNotification = @"NESLANControlEventNotification";
static const NSInteger kNESLANProtocolVersion = 3;
static const NSTimeInterval kNESLANControlResendInterval = 0.5;
static const NSUInteger kNESLANControlDedupLimit = 256;
static const NSUInteger kNESLANControlSinglePacketLimit = 60000;
static const NSUInteger kNESLANControlChunkRawSize = 32768;
static const NSUInteger kNESLANControlMaxChunks = 512;
static const NSUInteger kNESLANControlChunkAssemblyLimit = 8;
static const NSTimeInterval kNESLANHealThrottleInterval = 1.0;

static NSString *NESLANAddressString(const struct sockaddr_storage *address) {
    if (!address || address->ss_family != AF_INET) return @"";
    const struct sockaddr_in *ipv4 = (const struct sockaddr_in *)address;
    char buffer[INET_ADDRSTRLEN] = {0};
    if (!inet_ntop(AF_INET, &ipv4->sin_addr, buffer, sizeof(buffer))) return @"";
    return [NSString stringWithUTF8String:buffer] ?: @"";
}

static BOOL NESLANAddressEqual(const struct sockaddr_storage *left,
                               const struct sockaddr_storage *right) {
    if (!left || !right || left->ss_family != AF_INET || right->ss_family != AF_INET) return NO;
    const struct sockaddr_in *a = (const struct sockaddr_in *)left;
    const struct sockaddr_in *b = (const struct sockaddr_in *)right;
    return a->sin_addr.s_addr == b->sin_addr.s_addr && a->sin_port == b->sin_port;
}

static int NESLANCreateSocket(uint16_t port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int reuse = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    int broadcast = 1;
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, sizeof(broadcast));

    struct sockaddr_in address = {0};
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    address.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static NSArray<NSString *> *NESLANScanAddresses(void) {
    NSMutableOrderedSet<NSString *> *addresses = [NSMutableOrderedSet orderedSet];
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0) return @[];
    BOOL addedLimitedBroadcast = NO;

    for (struct ifaddrs *current = interfaces; current; current = current->ifa_next) {
        if (!current->ifa_addr || !current->ifa_netmask) continue;
        if (current->ifa_addr->sa_family != AF_INET) continue;
        if (!(current->ifa_flags & IFF_UP) || !(current->ifa_flags & IFF_BROADCAST) ||
            (current->ifa_flags & IFF_LOOPBACK)) continue;

        const struct sockaddr_in *ipAddress = (const struct sockaddr_in *)current->ifa_addr;
        const struct sockaddr_in *netmask = (const struct sockaddr_in *)current->ifa_netmask;
        uint32_t ip = ntohl(ipAddress->sin_addr.s_addr);
        uint32_t mask = ntohl(netmask->sin_addr.s_addr);
        uint32_t network = ip & mask;
        uint32_t broadcast = network | ~mask;
        if (broadcast <= network + 1) continue;
        if (!addedLimitedBroadcast) {
            [addresses addObject:@"255.255.255.255"];
            addedLimitedBroadcast = YES;
        }
        struct in_addr broadcastAddress = {0};
        broadcastAddress.s_addr = htonl(broadcast);
        char broadcastBuffer[INET_ADDRSTRLEN] = {0};
        if (inet_ntop(AF_INET, &broadcastAddress, broadcastBuffer, sizeof(broadcastBuffer))) {
            [addresses addObject:[NSString stringWithUTF8String:broadcastBuffer]];
        }

        uint64_t hostCount = (uint64_t)broadcast - network - 1;
        uint64_t limit = MIN(hostCount, (uint64_t)65534);
        uint64_t firstOffset = 1;
        if (hostCount > limit) {
            uint64_t localOffset = (uint64_t)ip - network;
            if (localOffset > limit / 2) firstOffset = localOffset - limit / 2;
            if (firstOffset + limit - 1 > hostCount) firstOffset = hostCount - limit + 1;
        }
        for (uint64_t index = 0; index < limit; index++) {
            uint64_t offset = firstOffset + index;
            uint32_t candidate = network + (uint32_t)offset;
            if (candidate == ip) continue;
            struct in_addr address = {0};
            address.s_addr = htonl(candidate);
            char buffer[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &address, buffer, sizeof(buffer))) {
                [addresses addObject:[NSString stringWithUTF8String:buffer]];
            }
        }
    }
    freeifaddrs(interfaces);
    return addresses.array;
}

@implementation NESLANRoom
@end

@interface NESLANSession ()
@property (nonatomic, assign, readwrite) NESLANRole role;
@property (nonatomic, assign, readwrite, getter=isConnected) BOOL connected;
@property (nonatomic, assign, readwrite, getter=isGameSynchronized) BOOL gameSynchronized;
@property (nonatomic, assign, readwrite) NSUInteger localPlayerIndex;
@property (nonatomic, assign, readwrite) uint32_t remoteButtonMask;
@property (nonatomic, copy, readwrite) NSString *statusText;
@property (nonatomic, copy, readwrite) NSArray<NESLANRoom *> *rooms;
- (void)handleDatagram:(NSData *)data
          fromAddress:(const struct sockaddr_storage *)address
               length:(socklen_t)length;
@end

@implementation NESLANSession {
    int _socketFD;
    dispatch_source_t _readSource;
    dispatch_queue_t _ioQueue;
    NSMutableDictionary<NSString *, NESLANRoom *> *_roomMap;
    NSString *_gameIdentifier;
    NSString *_gameTitle;
    NSString *_remoteGameIdentifier;
    NSString *_roundIdentifier;
    NSString *_readyRoundIdentifier;
    NSString *_remoteRoundIdentifier;
    uint32_t _remoteButtonMask;
    struct sockaddr_storage _peerAddress;
    socklen_t _peerAddressLength;
    BOOL _hasPeer;
    BOOL _connectionPending;
    BOOL _hasSeenDiscoveries;
    BOOL _hasSeenRoom;
    NSUInteger _scanOffset;
    NSUInteger _scanGeneration;
    NSUInteger _joinGeneration;
    NSMutableDictionary<NSNumber *, NSNumber *> *_guestInputByFrame;
    NSMutableDictionary<NSNumber *, NSString *> *_hostFramesByNumber;
    NSMutableArray<NSString *> *_guestInputHistory;
    NSMutableArray<NSString *> *_hostTickHistory;
    uint64_t _networkFrame;
    uint64_t _nextLocalScheduleFrame;
    uint64_t _peerAckFrame;
    uint32_t _lastLocalInputMask;
    uint32_t _preparedHostMask;
    uint32_t _preparedGuestMask;
    BOOL _hasPreparedHostFrame;
    BOOL _remotePaused;
    BOOL _localPaused;
    BOOL _remoteGameAwaitingOpen;
    BOOL _linkActive;
    BOOL _heartbeatEnabled;
    BOOL _hasSeenIncompatibleRoom;
    NSTimeInterval _lastPeerActivity;
    NSUInteger _connectionGeneration;
    // 批次五十六：控制消息确认制/去重/分片重组与自愈节流状态。
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_pendingControlMessages;
    NSMutableOrderedSet<NSString *> *_receivedControlIDs;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_controlChunkAssemblies;
    NSMutableArray<NSString *> *_controlChunkAssemblyOrder;
    BOOL _controlResendScheduled;
    BOOL _beginningSynchronization;
    BOOL _inLobby;
    BOOL _stopRequested;
    NSInteger _peerProtocolVersion;
    NSString *_lobbyRoundIdentifier;
    NSString *_gameRetryRound;
    NSString *_readyRetryRound;
    NSString *_gameRetrySuppressedRound;
    NSTimeInterval _lastSyncRequestTime;
    NSTimeInterval _lastGameResendTime;
}

+ (instancetype)sharedSession {
    static NESLANSession *session;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ session = [[self alloc] init]; });
    return session;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _socketFD = -1;
    _ioQueue = dispatch_queue_create("com.txapp.nes.lan", DISPATCH_QUEUE_SERIAL);
    _role = NESLANRoleNone;
    _statusText = @"未连接";
    _rooms = @[];
    _roomMap = [NSMutableDictionary dictionary];
    _guestInputByFrame = [NSMutableDictionary dictionary];
    _hostFramesByNumber = [NSMutableDictionary dictionary];
    _guestInputHistory = [NSMutableArray array];
    _hostTickHistory = [NSMutableArray array];
    _pendingControlMessages = [NSMutableDictionary dictionary];
    _receivedControlIDs = [NSMutableOrderedSet orderedSet];
    _controlChunkAssemblies = [NSMutableDictionary dictionary];
    _controlChunkAssemblyOrder = [NSMutableArray array];
    return self;
}

- (uint32_t)remoteButtonMask {
    @synchronized (self) { return _remoteButtonMask; }
}

- (void)setRemoteButtonMask:(uint32_t)mask {
    @synchronized (self) { _remoteButtonMask = mask; }
}

// 批次五十六：当前游戏直接读 _gameIdentifier/_gameTitle，configure 时更新、回大厅/stop 时清空，
// 保证与协议层内部状态始终一致。
- (NSString *)currentGameIdentifier {
    @synchronized (self) { return [_gameIdentifier copy] ?: @""; }
}

- (NSString *)currentGameTitle {
    @synchronized (self) { return [_gameTitle copy] ?: @""; }
}

- (NSInteger)peerProtocolVersion {
    @synchronized (self) { return _peerProtocolVersion; }
}

// 批次五十六：清空待 ack 控制消息（断开连接、对方版本过旧时调用，停止无意义重发）。
- (void)clearPendingControlMessages {
    @synchronized (self) { [_pendingControlMessages removeAllObjects]; }
}

// 批次五十六：stop 时清空待 ack 控制消息、去重表与分片重组状态。
- (void)clearControlState {
    @synchronized (self) {
        [_pendingControlMessages removeAllObjects];
        [_receivedControlIDs removeAllObjects];
        [_controlChunkAssemblies removeAllObjects];
        [_controlChunkAssemblyOrder removeAllObjects];
    }
}

// 批次五十六：记录对方协议版本。旧版消息不带 proto 字段，按 proto=2 推断；
// 对方版本较旧时清掉待 ack 控制消息（旧版不会回 ack），状态文案在 setStatus 里追加提示。
- (void)recordPeerProtocolVersion:(NSInteger)version {
    if (version <= 0) version = 2;
    BOOL changed = (version != _peerProtocolVersion);
    _peerProtocolVersion = version;
    if (version < kNESLANProtocolVersion) {
        [self clearPendingControlMessages];
        if (changed && self.connected) {
            [self setStatus:self.statusText connected:YES role:self.role];
        }
    }
}

- (void)resetSynchronizationState {
    @synchronized (self) {
        _gameSynchronized = NO;
        _networkFrame = 0;
        _nextLocalScheduleFrame = kNESLANInputDelayFrames;
        _peerAckFrame = 0;
        _lastLocalInputMask = 0;
        _preparedHostMask = 0;
        _preparedGuestMask = 0;
        _hasPreparedHostFrame = NO;
        _remotePaused = NO;
        _localPaused = NO;
        _remoteGameAwaitingOpen = NO;
        [_guestInputByFrame removeAllObjects];
        [_hostFramesByNumber removeAllObjects];
        [_guestInputHistory removeAllObjects];
        [_hostTickHistory removeAllObjects];
    }
}

- (void)appendGuestInputFrame:(uint64_t)frame mask:(uint32_t)mask {
    NSString *entry = [NSString stringWithFormat:@"%llu:%u",
                       (unsigned long long)frame, mask];
    [_guestInputHistory addObject:entry];
    while (_guestInputHistory.count > kNESLANGuestInputHistory) {
        [_guestInputHistory removeObjectAtIndex:0];
    }
}

- (void)appendHostTickFrame:(uint64_t)frame
                   hostMask:(uint32_t)hostMask
                  guestMask:(uint32_t)guestMask {
    NSString *entry = [NSString stringWithFormat:@"%llu:%u:%u",
                       (unsigned long long)frame, hostMask, guestMask];
    [_hostTickHistory addObject:entry];
    while (_hostTickHistory.count > kNESLANHostTickHistory) {
        [_hostTickHistory removeObjectAtIndex:0];
    }
}

- (void)notifyState {
    void (^block)(void) = self.onStateChanged;
    if (block) block();
}

- (void)setStatus:(NSString *)status connected:(BOOL)connected role:(NESLANRole)role {
    void (^update)(void) = ^{
        NSString *displayStatus = status ?: @"未连接";
        // 批次五十六：对方 proto<3 时持续提示新功能不可用，但保持 v2 帧同步兼容不断连。
        if (connected && self->_peerProtocolVersion > 0 &&
            self->_peerProtocolVersion < kNESLANProtocolVersion &&
            ![displayStatus containsString:@"对方版本较旧"]) {
            displayStatus = [displayStatus stringByAppendingString:
                @"（对方版本较旧，换游戏/复位等新功能不可用，请更新）"];
        }
        self.statusText = displayStatus;
        self.connected = connected;
        self.role = role;
        self.localPlayerIndex = (role == NESLANRoleGuest ? 1 : 0);
        if (!connected) {
            self.remoteButtonMask = 0;
            [self resetSynchronizationState];
        }
        [self notifyState];
    };
    if (NSThread.isMainThread) update();
    else dispatch_async(dispatch_get_main_queue(), update);
}

- (void)stopSocket {
    dispatch_sync(_ioQueue, ^{
        self->_scanGeneration += 1;
        self->_joinGeneration += 1;
        if (self->_readSource) {
            dispatch_source_cancel(self->_readSource);
            self->_readSource = nil;
        }
        if (self->_socketFD >= 0) {
            close(self->_socketFD);
            self->_socketFD = -1;
        }
        self->_hasPeer = NO;
        self->_peerAddressLength = 0;
        self->_hasSeenDiscoveries = NO;
        self->_hasSeenRoom = NO;
        self->_hasSeenIncompatibleRoom = NO;
        self->_scanOffset = 0;
        self->_linkActive = NO;
        self->_heartbeatEnabled = NO;
        self->_lastPeerActivity = 0;
        self->_connectionGeneration += 1;
    });
}

- (void)stop {
    _stopRequested = YES;
    // 批次五十六：stop 时清空待 ack 控制消息与去重表。
    [self clearControlState];
    _peerProtocolVersion = 0;
    _inLobby = NO;
    _lobbyRoundIdentifier = nil;
    _gameRetryRound = nil;
    _readyRetryRound = nil;
    _gameRetrySuppressedRound = nil;
    if (_hasPeer && self.connected) {
        struct sockaddr_storage peer = _peerAddress;
        socklen_t length = _peerAddressLength;
        dispatch_sync(_ioQueue, ^{
            [self sendMessage:@{ @"type": @"leave" } toAddress:&peer length:length];
        });
    }
    [self stopSocket];
    [_roomMap removeAllObjects];
    self.rooms = @[];
    _gameIdentifier = @"";
    _gameTitle = @"";
    _remoteGameIdentifier = nil;
    _roundIdentifier = nil;
    _readyRoundIdentifier = nil;
    _remoteRoundIdentifier = nil;
    _remoteGameAwaitingOpen = NO;
    _connectionPending = NO;
    [self setStatus:@"未连接" connected:NO role:NESLANRoleNone];
    _stopRequested = NO;
}

- (BOOL)prepareSocketOnPort:(uint16_t)port {
    _socketFD = NESLANCreateSocket(port);
    if (_socketFD < 0) return NO;

    int fd = _socketFD;
    __weak NESLANSession *weakSelf = self;
    _readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _ioQueue);
    dispatch_source_set_event_handler(_readSource, ^{
        NESLANSession *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_socketFD != fd) return;
        for (;;) {
            uint8_t buffer[65535];
            struct sockaddr_storage address = {0};
            socklen_t length = sizeof(address);
            ssize_t count = recvfrom(fd, buffer, sizeof(buffer), MSG_DONTWAIT,
                                     (struct sockaddr *)&address, &length);
            if (count <= 0) break;
            [strongSelf handleDatagram:[NSData dataWithBytes:buffer length:(NSUInteger)count]
                           fromAddress:&address
                                length:length];
        }
    });
    dispatch_resume(_readSource);
    return YES;
}

- (BOOL)sendMessage:(NSDictionary *)message
           protocol:(NSString *)protocol
          toAddress:(const struct sockaddr_storage *)address
             length:(socklen_t)length {
    if (_socketFD < 0 || !address || length == 0) return NO;
    NSMutableDictionary *payload = [message mutableCopy];
    payload[@"protocol"] = protocol;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!data) return NO;
    ssize_t sent = sendto(_socketFD, data.bytes, data.length, 0,
                          (const struct sockaddr *)address, length);
    return sent == (ssize_t)data.length;
}

- (BOOL)sendMessage:(NSDictionary *)message
          toAddress:(const struct sockaddr_storage *)address
             length:(socklen_t)length {
    return [self sendMessage:message protocol:kNESLANSyncProtocol
                   toAddress:address length:length];
}

- (void)sendMessage:(NSDictionary *)message toPeerIfConnected:(BOOL)required {
    if (required && !self.connected) return;
    if (!_hasPeer) return;
    [self sendMessage:message toAddress:&_peerAddress length:_peerAddressLength];
}

- (NSDictionary *)heartbeatMessageWithType:(NSString *)type {
    // 批次五十六：心跳带 round/game/state/proto，供双方自愈对齐与版本判断。
    NSString *state = self.gameSynchronized ? @"synchronized"
        : (_gameIdentifier.length > 0 ? @"waiting" : @"lobby");
    return @{ @"type": type,
              @"round": _roundIdentifier ?: @"",
              @"game": _gameIdentifier ?: @"",
              @"state": state,
              @"proto": @(kNESLANProtocolVersion) };
}

- (void)sendHeartbeatForGeneration:(NSUInteger)generation {
    if (generation != _connectionGeneration || !_linkActive || !_hasPeer) return;
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (now - _lastPeerActivity > kNESLANPeerTimeout) {
        NESLANRole role = self.role;
        _linkActive = NO;
        _heartbeatEnabled = NO;
        _hasPeer = NO;
        _peerAddressLength = 0;
        _connectionGeneration += 1;
        // 批次五十六：断开连接后停止控制消息重发。
        [self clearPendingControlMessages];
        _peerProtocolVersion = 0;
        NSString *status = role == NESLANRoleHost
            ? @"玩家连接超时，等待重新加入"
            : @"连接超时，请重新搜索房间";
        [self setStatus:status connected:NO role:role];
        return;
    }
    [self sendMessage:[self heartbeatMessageWithType:@"ping"]
             toAddress:&_peerAddress length:_peerAddressLength];
    __weak NESLANSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kNESLANHeartbeatInterval * NSEC_PER_SEC)),
                   _ioQueue, ^{
        [weakSelf sendHeartbeatForGeneration:generation];
    });
}

- (void)beginHeartbeat {
    if (!_heartbeatEnabled || !_linkActive || !_hasPeer) return;
    NSUInteger generation = ++_connectionGeneration;
    [self sendHeartbeatForGeneration:generation];
}

- (void)sendDiscoveries:(NSArray<NSString *> *)addresses generation:(NSUInteger)generation {
    if (generation != _scanGeneration || _socketFD < 0 || self.isConnected || self.role != NESLANRoleGuest) return;
    if (addresses.count == 0) {
        [self setStatus:@"未检测到可用 Wi-Fi 网卡，请连接局域网后重试"
              connected:NO role:NESLANRoleGuest];
        return;
    }
    NSUInteger count = addresses.count;
    NSUInteger start = _scanOffset % count;
    NSUInteger batchCount = MIN((NSUInteger)4096, count - start);
    NSUInteger failedCount = 0;
    int lastError = 0;
    for (NSUInteger i = 0; i < batchCount; i++) {
        if (generation != _scanGeneration || _socketFD < 0) return;
        NSString *addressString = addresses[start + i];
        struct sockaddr_in address = {0};
        address.sin_len = sizeof(address);
        address.sin_family = AF_INET;
        address.sin_port = htons(kNESLANPort);
        if (inet_pton(AF_INET, addressString.UTF8String, &address.sin_addr) != 1) continue;
        struct sockaddr_storage storage = {0};
        memcpy(&storage, &address, sizeof(address));
        NSDictionary *discover = @{ @"type": @"discover",
                                    @"sync": @(kNESLANSyncVersion),
                                    @"heartbeat": @YES,
                                    @"proto": @(kNESLANProtocolVersion) };
        BOOL sentControl = [self sendMessage:discover
                                    protocol:kNESLANControlProtocol
                                   toAddress:&storage length:sizeof(address)];
        BOOL sentV2 = [self sendMessage:discover
                               protocol:kNESLANSyncProtocol
                              toAddress:&storage length:sizeof(address)];
        if (!sentControl || !sentV2) {
            failedCount += 1;
            lastError = errno;
        }
    }
    _scanOffset = start + batchCount;
    NSUInteger progress = _scanOffset;
    if (_scanOffset >= count) {
        _scanOffset = 0;
        progress = count;
    }
    if (!_connectionPending && !self.isConnected && !_hasSeenRoom) {
        NSString *status = nil;
        if (failedCount) {
            status = [NSString stringWithFormat:@"搜索发送失败 %lu 次（errno %d），请检查 LiveContainer 本地网络权限",
                      (unsigned long)failedCount, lastError];
        } else if (_hasSeenIncompatibleRoom) {
            status = @"发现旧版房间，但版本不兼容，请将两台设备升级到同一版本";
        } else {
            status = [NSString stringWithFormat:@"搜索中：已探测 %lu / %lu 个地址，尚未发现房间",
                      (unsigned long)progress, (unsigned long)count];
        }
        if (![self.statusText isEqualToString:status]) {
            [self setStatus:status connected:NO role:NESLANRoleGuest];
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kNESLANScanInterval * NSEC_PER_SEC)), _ioQueue, ^{
        [self sendDiscoveries:addresses generation:generation];
    });
}

- (void)startHostingWithGameIdentifier:(NSString *)gameIdentifier title:(NSString *)title {
    [self stop];
    _gameIdentifier = [gameIdentifier copy] ?: @"";
    _gameTitle = [title copy] ?: @"NES 游戏";
    self.role = NESLANRoleHost;
    if (![self prepareSocketOnPort:kNESLANPort]) {
        [self setStatus:@"无法创建房间，请检查本地网络权限后重试" connected:NO role:NESLANRoleNone];
        return;
    }
    [self setStatus:@"房间已创建，等待玩家加入" connected:NO role:NESLANRoleHost];
}

- (void)startBrowsing {
    [self stop];
    self.role = NESLANRoleGuest;
    if (![self prepareSocketOnPort:0]) {
        [self setStatus:@"无法搜索房间，请检查本地网络权限后重试" connected:NO role:NESLANRoleGuest];
        return;
    }

    NSArray<NSString *> *addresses = NESLANScanAddresses();
    NSUInteger generation = ++_scanGeneration;
    [self setStatus:@"正在搜索附近房间" connected:NO role:NESLANRoleGuest];
    dispatch_async(_ioQueue, ^{ [self sendDiscoveries:addresses generation:generation]; });
}

- (void)sendJoinToPeer {
    NSDictionary *join = @{ @"type": @"join",
                            @"sync": @(kNESLANSyncVersion),
                            @"heartbeat": @YES,
                            @"proto": @(kNESLANProtocolVersion) };
    [self sendMessage:join protocol:kNESLANControlProtocol
            toAddress:&_peerAddress length:_peerAddressLength];
    [self sendMessage:join protocol:kNESLANSyncProtocol
            toAddress:&_peerAddress length:_peerAddressLength];
}

- (void)joinRoom:(NESLANRoom *)room gameIdentifier:(NSString *)gameIdentifier title:(NSString *)title {
    if (![room.endpoint isKindOfClass:[NSDictionary class]] || _socketFD < 0) return;
    NSDictionary *endpoint = room.endpoint;
    NSString *host = [endpoint[@"host"] isKindOfClass:[NSString class]] ? endpoint[@"host"] : nil;
    uint16_t port = [endpoint[@"port"] unsignedShortValue];
    if (host.length == 0 || port == 0) return;

    struct sockaddr_in address = {0};
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    if (inet_pton(AF_INET, host.UTF8String, &address.sin_addr) != 1) return;
    memset(&_peerAddress, 0, sizeof(_peerAddress));
    memcpy(&_peerAddress, &address, sizeof(address));
    _peerAddressLength = sizeof(address);
    _hasPeer = YES;
    _gameIdentifier = [gameIdentifier copy] ?: @"";
    _gameTitle = [title copy] ?: @"NES 游戏";
    // 批次五十六：房间信息里带了房主 proto，先记下，连接后状态文案即可提示旧版。
    _peerProtocolVersion = [endpoint[@"proto"] integerValue];
    self.role = NESLANRoleGuest;
    _connectionPending = YES;
    NSUInteger generation = ++_joinGeneration;
    [self setStatus:@"正在连接房间" connected:NO role:NESLANRoleGuest];
    dispatch_async(_ioQueue, ^{ [self sendJoinToPeer]; });
    for (NSUInteger attempt = 1; attempt <= 3; attempt++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(attempt * 0.7 * NSEC_PER_SEC)), _ioQueue, ^{
            if (generation != self->_joinGeneration || !self->_connectionPending) return;
            [self sendJoinToPeer];
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), _ioQueue, ^{
        if (generation != self->_joinGeneration || !self->_connectionPending) return;
        self->_connectionPending = NO;
        [self setStatus:@"连接房间失败，请确认双方在同一 Wi-Fi" connected:NO role:NESLANRoleGuest];
    });
}

- (void)sendHello {
    NSString *game = _gameIdentifier ?: @"";
    if (game.length == 0 || !_hasPeer) return;
    NSDictionary *message = @{ @"type": @"hello", @"game": game,
                               @"title": _gameTitle ?: @"NES 游戏",
                               @"proto": @(kNESLANProtocolVersion) };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        [self sendMessage:message toAddress:&peer length:length];
    });
}

- (void)sendCurrentGameToPeer {
    if (self.role != NESLANRoleHost || _gameIdentifier.length == 0 ||
        _roundIdentifier.length == 0 || !_hasPeer) return;
    NSDictionary *message = @{ @"type": @"game", @"game": _gameIdentifier,
                               @"title": _gameTitle ?: @"NES 游戏",
                               @"round": _roundIdentifier,
                               @"proto": @(kNESLANProtocolVersion) };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        [self sendMessage:message toAddress:&peer length:length];
    });
    // 批次五十六：game 确认制重发，直到收到对应 round 的 ready（同步成功）为止，无次数上限。
    if (!self.gameSynchronized) [self retryCurrentGameRound:[_roundIdentifier copy]];
}

- (void)retryCurrentGameRound:(NSString *)round {
    if (round.length == 0 || [_gameRetryRound isEqualToString:round]) return;
    _gameRetryRound = [round copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   _ioQueue, ^{
        [self gameRetryTickForRound:round];
    });
}

- (void)gameRetryTickForRound:(NSString *)round {
    // 批次五十六：校验 round/connected/未同步；玩家2报告缺游戏的 round 不再重发。
    if (self.role != NESLANRoleHost || !self.connected ||
        ![_roundIdentifier isEqualToString:round] || self.gameSynchronized ||
        _inLobby || [_gameRetrySuppressedRound isEqualToString:round]) {
        if ([_gameRetryRound isEqualToString:round]) _gameRetryRound = nil;
        return;
    }
    [self sendCurrentGameToPeer];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   _ioQueue, ^{
        [self gameRetryTickForRound:round];
    });
}

- (void)sendReadyToPeer {
    if (self.role != NESLANRoleGuest || _gameIdentifier.length == 0 ||
        _readyRoundIdentifier.length == 0 || !_hasPeer) return;
    NSDictionary *message = @{ @"type": @"ready", @"game": _gameIdentifier,
                               @"round": _readyRoundIdentifier,
                               @"proto": @(kNESLANProtocolVersion) };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        [self sendMessage:message toAddress:&peer length:length];
    });
    // 批次五十六：ready 确认制重发，直到收到 start 同步成功为止；房主收到重复 ready 会重发 start。
    if (!self.gameSynchronized) [self retryReadyRound:[_readyRoundIdentifier copy]];
}

// 批次五十六：玩家2 ready 重发循环，同 round 只跑一个。
- (void)retryReadyRound:(NSString *)round {
    if (round.length == 0 || [_readyRetryRound isEqualToString:round]) return;
    _readyRetryRound = [round copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   _ioQueue, ^{
        [self readyRetryTickForRound:round];
    });
}

- (void)readyRetryTickForRound:(NSString *)round {
    if (self.role != NESLANRoleGuest || !self.connected ||
        ![_readyRoundIdentifier isEqualToString:round] || self.gameSynchronized || _inLobby) {
        if ([_readyRetryRound isEqualToString:round]) _readyRetryRound = nil;
        return;
    }
    [self sendReadyToPeer];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   _ioQueue, ^{
        [self readyRetryTickForRound:round];
    });
}

- (void)beginGameSynchronization {
    if (!self.connected || !_hasPeer || _stopRequested) return;
    @synchronized (self) {
        // 批次五十六：防重入——已同步或正在同步（回调中/重复 ready/start/tick）直接返回。
        if (_gameSynchronized || _beginningSynchronization) return;
        _beginningSynchronization = YES;
    }
    NSString *round = [_roundIdentifier copy];
    [self resetSynchronizationState];
    // 批次五十六：gameSynchronized 置 YES 之前在主线程同步调用 onRoundWillStart，
    // 播放器在此复位核心，保证帧推进前已执行。回调内不要调用 stop/dissolveRoom。
    void (^callback)(void) = self.onRoundWillStart;
    if (callback) {
        if (NSThread.isMainThread) callback();
        else dispatch_sync(dispatch_get_main_queue(), callback);
    }
    // 回调里可能回大厅/换 round/断开，此时放弃本次同步，避免把已退出的局又置为同步。
    BOOL shouldSynchronize = self.connected && _hasPeer && !_inLobby &&
        ((round == nil && _roundIdentifier == nil) ||
         [round isEqualToString:_roundIdentifier]);
    @synchronized (self) {
        _beginningSynchronization = NO;
        if (!shouldSynchronize) return;
        _gameSynchronized = YES;
        _networkFrame = 0;
        _nextLocalScheduleFrame = kNESLANInputDelayFrames;
        _peerAckFrame = 0;
    }
    [self setStatus:@"已同步，游戏开始" connected:YES role:self.role];
}

- (void)sendInputMask:(uint32_t)mask frame:(uint64_t)frame {
    (void)frame;
    [self updateLocalInputMask:mask paused:NO];
}

- (void)updateLocalInputMask:(uint32_t)mask paused:(BOOL)paused {
    if (!self.connected || !self.gameSynchronized || self.role != NESLANRoleGuest || !_hasPeer) return;

    NSArray<NSString *> *history = nil;
    NSString *round = nil;
    uint64_t ackFrame = 0;
    @synchronized (self) {
        if (!_gameSynchronized) return;
        _lastLocalInputMask = mask;
        _localPaused = paused;

        uint64_t desiredFrame = _networkFrame + kNESLANInputDelayFrames;
        while (_nextLocalScheduleFrame < desiredFrame) {
            [self appendGuestInputFrame:_nextLocalScheduleFrame mask:_lastLocalInputMask];
            _nextLocalScheduleFrame += 1;
        }
        // 只在已确认帧窗口向前推进时生成新输入；等待房主期间重复发送历史即可，
        // 否则暂停或丢包时输入帧号会一路超前，恢复后房主永远等不到中间帧。
        if (_nextLocalScheduleFrame <= desiredFrame) {
            [self appendGuestInputFrame:_nextLocalScheduleFrame mask:mask];
            _nextLocalScheduleFrame += 1;
        }
        history = [_guestInputHistory copy];
        round = [_roundIdentifier copy];
        ackFrame = (_networkFrame > 0) ? (_networkFrame - 1) : 0;
    }

    NSDictionary *message = @{ @"type": @"inputs", @"history": (history ?: @[]),
                               @"paused": @(paused), @"ack": @(ackFrame),
                               @"round": (round ?: @"") };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        if (!self.isConnected) return;
        [self sendMessage:message toAddress:&peer length:length];
    });
}

- (BOOL)prepareHostFrameWithLocalMask:(uint32_t)localMask
                             hostMask:(uint32_t *)hostMask
                            guestMask:(uint32_t *)guestMask {
    @synchronized (self) {
        if (!_gameSynchronized || self.role != NESLANRoleHost || _remotePaused) return NO;
        uint64_t frame = _networkFrame;
        if (frame > _peerAckFrame + kNESLANAckWindowFrames) return NO;

        NSNumber *guestValue = _guestInputByFrame[@(frame)];
        if (!guestValue && frame >= kNESLANInputDelayFrames) return NO;
        uint32_t resolvedGuestMask = guestValue ? guestValue.unsignedIntValue : 0;
        _preparedHostMask = localMask;
        _preparedGuestMask = resolvedGuestMask;
        _hasPreparedHostFrame = YES;
        if (hostMask) *hostMask = localMask;
        if (guestMask) *guestMask = resolvedGuestMask;
        return YES;
    }
}

- (void)commitPreparedHostFrame {
    NSArray<NSString *> *history = nil;
    NSString *round = nil;
    uint64_t frame = 0;
    @synchronized (self) {
        if (!_gameSynchronized || !_hasPreparedHostFrame) return;
        frame = _networkFrame;
        [self appendHostTickFrame:frame
                         hostMask:_preparedHostMask
                        guestMask:_preparedGuestMask];
        _hasPreparedHostFrame = NO;
        _networkFrame += 1;
        for (NSNumber *key in [_guestInputByFrame.allKeys copy]) {
            if (key.unsignedLongLongValue < _networkFrame) {
                [_guestInputByFrame removeObjectForKey:key];
            }
        }
        history = [_hostTickHistory copy];
        round = [_roundIdentifier copy];
    }

    NSDictionary *message = @{ @"type": @"tick", @"history": (history ?: @[]),
                               @"round": (round ?: @"") };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        if (!self.isConnected) return;
        [self sendMessage:message toAddress:&peer length:length];
    });
    (void)frame;
}

- (BOOL)consumeGuestFrameWithHostMask:(uint32_t *)hostMask
                            guestMask:(uint32_t *)guestMask {
    @synchronized (self) {
        if (!_gameSynchronized || self.role != NESLANRoleGuest) return NO;
        NSString *entry = _hostFramesByNumber[@(_networkFrame)];
        if (entry.length == 0) return NO;
        NSArray<NSString *> *parts = [entry componentsSeparatedByString:@":"];
        if (parts.count != 2) return NO;
        if (hostMask) *hostMask = (uint32_t)strtoul(parts[0].UTF8String, NULL, 10);
        if (guestMask) *guestMask = (uint32_t)strtoul(parts[1].UTF8String, NULL, 10);
        [_hostFramesByNumber removeObjectForKey:@(_networkFrame)];
        _networkFrame += 1;
        return YES;
    }
}

- (void)configureGameIdentifier:(NSString *)gameIdentifier title:(NSString *)title {
    NSString *nextIdentifier = [gameIdentifier copy] ?: @"";
    // 批次五十六：更新 currentGameIdentifier/currentGameTitle（getter 读这两个 ivar）。
    _gameIdentifier = nextIdentifier;
    _gameTitle = [title copy] ?: @"NES 游戏";
    _inLobby = NO;
    _lobbyRoundIdentifier = nil;
    _gameRetrySuppressedRound = nil;
    BOOL shouldReadyForRemoteGame = (self.role == NESLANRoleGuest && _remoteGameAwaitingOpen);
    // 每次从菜单打开播放器都是新一局，同一款游戏重开也必须从第 0 帧重新对齐。
    if (self.role == NESLANRoleHost) {
        _roundIdentifier = [[NSUUID UUID] UUIDString];
        _readyRoundIdentifier = nil;
    } else if (_roundIdentifier.length == 0) {
        _roundIdentifier = [[NSUUID UUID] UUIDString];
    }
    if (self.role == NESLANRoleGuest) {
        _readyRoundIdentifier = shouldReadyForRemoteGame ? [_roundIdentifier copy] : nil;
        _remoteGameAwaitingOpen = NO;
    }
    [self resetSynchronizationState];
    [self sendHello];
    if (self.connected) {
        if (self.role == NESLANRoleHost) {
            [self sendCurrentGameToPeer];
            [self setStatus:@"已选择游戏，等待玩家2准备" connected:YES role:NESLANRoleHost];
        } else {
            if (_readyRoundIdentifier.length > 0) {
                [self sendReadyToPeer];
                [self setStatus:@"正在打开玩家1选择的游戏" connected:YES role:NESLANRoleGuest];
            } else {
                [self setStatus:@"已进入游戏，等待玩家1选择房间游戏" connected:YES role:NESLANRoleGuest];
            }
        }
    }
}

// 批次五十六：回大厅的本地状态重置（本地发起与收到对方 back_to_lobby 共用）。
// 保持连接与角色，只清同步状态、round 与当前游戏；记住退出时的 round，
// 防止房主心跳自愈把旧 round 的 game 重发过来把玩家2又拉回旧局。
- (void)applyBackToLobbyState {
    _lobbyRoundIdentifier = [_roundIdentifier copy] ?: _lobbyRoundIdentifier;
    [self resetSynchronizationState];
    _roundIdentifier = nil;
    _readyRoundIdentifier = nil;
    _remoteRoundIdentifier = nil;
    _remoteGameIdentifier = nil;
    _remoteGameAwaitingOpen = NO;
    _gameIdentifier = @"";
    _gameTitle = @"";
    _gameRetrySuppressedRound = nil;
    _inLobby = YES;
    if (self.connected) {
        NSString *status = self.role == NESLANRoleHost
            ? @"已回大厅，选择游戏后开始"
            : @"已回大厅，等待房主选择游戏";
        [self setStatus:status connected:YES role:self.role];
    }
}

- (void)requestReset {
    // 批次五十六：房主直接以当前游戏开新 round；玩家2发 reset_request 由房主开新 round。
    // 双方靠 onRoundWillStart 复位核心，玩家2靠 onRemoteGame 重载游戏。
    if (self.role == NESLANRoleHost) {
        if (_gameIdentifier.length > 0) {
            [self configureGameIdentifier:_gameIdentifier title:_gameTitle];
        }
    } else if (self.role == NESLANRoleGuest && self.connected) {
        [self sendControlEvent:@"reset_request" payload:@{}];
    }
}

- (void)backToLobby {
    // 批次五十六：重置同步状态、通知对方，保持连接与角色；菜单层负责退回大厅界面。
    BOOL wasConnected = self.connected;
    [self applyBackToLobbyState];
    if (wasConnected) [self sendControlEvent:@"back_to_lobby" payload:@{}];
}

- (void)dissolveRoom {
    // 批次五十六：发 room_closed 后延时约 0.3 秒再 stop，确保包发出；
    // 对方旧版不识 room_closed 时，stop 发出的 leave 也能让对方断开。
    if (!self.connected || !_hasPeer) {
        [self stop];
        return;
    }
    [self sendControlEvent:@"room_closed" payload:@{}];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self stop];
        [self setStatus:@"房间已解散" connected:NO role:NESLANRoleNone];
    });
}

- (void)notifyPauseState:(BOOL)paused {
    [self sendControlEvent:@"pause_state" payload:@{ @"paused": @(paused) }];
}

- (void)notifySpeedIndex:(NSInteger)speedIndex {
    [self sendControlEvent:@"speed_index" payload:@{ @"index": @(speedIndex) }];
}

- (void)notifyBackground:(BOOL)background {
    [self sendControlEvent:(background ? @"background" : @"foreground") payload:@{}];
}

- (void)reportGameMissing:(NSString *)identifier {
    [self sendControlEvent:@"game_missing" payload:@{ @"identifier": identifier ?: @"" }];
    if (self.connected) {
        [self setStatus:@"本地缺少房主选择的游戏，已通知房主" connected:YES role:self.role];
    }
}

// 批次五十六：控制消息发送。type=control、event、payload、唯一 id；对方回 control_ack 带 id，
// 未 ack 每 0.5 秒重发直到 ack 或断开连接。整包超 60KB 时把 payload 的 JSON 分片
// （chunkIndex/chunkCount/chunkData 为 base64 片段），接收方重组后才广播；ack 按片确认，
// 重发只发未 ack 的片。对方 proto<3 时不发（旧版不回 ack、新功能不可用）。
- (void)sendControlEvent:(NSString *)event payload:(NSDictionary *)payload {
    if (event.length == 0 || !self.connected || !_hasPeer) return;
    if (_peerProtocolVersion > 0 && _peerProtocolVersion < kNESLANProtocolVersion) return;
    NSDictionary *safePayload = [payload isKindOfClass:[NSDictionary class]] ? payload : @{};
    NSString *identifier = [[NSUUID UUID] UUIDString];
    NSDictionary *single = @{ @"type": @"control", @"event": event,
                              @"payload": safePayload, @"id": identifier,
                              @"proto": @(kNESLANProtocolVersion) };
    NSData *singleData = [NSJSONSerialization dataWithJSONObject:single options:0 error:nil];
    if (!singleData) return;

    NSMutableDictionary<NSNumber *, NSDictionary *> *messages = [NSMutableDictionary dictionary];
    if (singleData.length <= kNESLANControlSinglePacketLimit) {
        messages[@0] = single;
    } else {
        NSData *payloadData = [NSJSONSerialization dataWithJSONObject:safePayload options:0 error:nil];
        if (!payloadData) return;
        NSUInteger chunkCount = (payloadData.length + kNESLANControlChunkRawSize - 1) /
            kNESLANControlChunkRawSize;
        if (chunkCount == 0 || chunkCount > kNESLANControlMaxChunks) return;
        for (NSUInteger index = 0; index < chunkCount; index++) {
            NSUInteger offset = index * kNESLANControlChunkRawSize;
            NSUInteger length = MIN(kNESLANControlChunkRawSize, payloadData.length - offset);
            NSData *chunk = [payloadData subdataWithRange:NSMakeRange(offset, length)];
            messages[@(index)] = @{ @"type": @"control", @"event": event,
                                    @"payload": @{}, @"id": identifier,
                                    @"chunkIndex": @(index), @"chunkCount": @(chunkCount),
                                    @"chunkData": [chunk base64EncodedStringWithOptions:0],
                                    @"proto": @(kNESLANProtocolVersion) };
        }
    }

    @synchronized (self) {
        _pendingControlMessages[identifier] =
            [@{ @"messages": messages } mutableCopy];
    }
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    NSArray<NSDictionary *> *initialMessages = messages.allValues;
    dispatch_async(_ioQueue, ^{
        for (NSDictionary *message in initialMessages) {
            [self sendMessage:message toAddress:&peer length:length];
        }
        [self scheduleControlResendIfNeeded];
    });
}

// 批次五十六：控制消息重发循环（只在 _ioQueue 上调度，同一时间只跑一个）。
- (void)scheduleControlResendIfNeeded {
    if (_controlResendScheduled) return;
    _controlResendScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kNESLANControlResendInterval * NSEC_PER_SEC)),
                   _ioQueue, ^{
        [self resendPendingControlMessages];
    });
}

- (void)resendPendingControlMessages {
    if (!self.connected || !_hasPeer) {
        [self clearPendingControlMessages];
        _controlResendScheduled = NO;
        return;
    }
    NSMutableArray<NSDictionary *> *messages = [NSMutableArray array];
    @synchronized (self) {
        for (NSMutableDictionary *entry in _pendingControlMessages.allValues) {
            [messages addObjectsFromArray:[entry[@"messages"] allValues]];
        }
    }
    if (messages.count == 0) {
        _controlResendScheduled = NO;
        return;
    }
    for (NSDictionary *message in messages) {
        [self sendMessage:message toAddress:&_peerAddress length:_peerAddressLength];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kNESLANControlResendInterval * NSEC_PER_SEC)),
                   _ioQueue, ^{
        [self resendPendingControlMessages];
    });
}

// 批次五十六：收到 control_ack 后移除对应片，全部 ack 后移除整条待确认消息。
- (void)handleControlAck:(NSDictionary *)message {
    NSString *identifier = [message[@"id"] isKindOfClass:[NSString class]] ? message[@"id"] : @"";
    if (identifier.length == 0) return;
    NSNumber *chunkIndex = [message[@"chunkIndex"] isKindOfClass:[NSNumber class]]
        ? message[@"chunkIndex"] : @0;
    @synchronized (self) {
        NSMutableDictionary *entry = _pendingControlMessages[identifier];
        [entry[@"messages"] removeObjectForKey:chunkIndex];
        if ([entry[@"messages"] count] == 0) {
            [_pendingControlMessages removeObjectForKey:identifier];
        }
    }
}

// 批次五十六：记录已处理控制 id（调用方需持有 @synchronized），只保留最近若干个。
- (void)rememberReceivedControlIDLocked:(NSString *)identifier {
    [_receivedControlIDs addObject:identifier];
    while (_receivedControlIDs.count > kNESLANControlDedupLimit) {
        [_receivedControlIDs removeObjectAtIndex:0];
    }
}

// 批次五十六：控制事件分发。先做协议层内部处理，再经通知广播给菜单/播放器层；
// room_closed 按约定先广播再 stop。存档快照类事件（save_snapshot_*、load_snapshot_request）
// 只透传广播，由上层处理。
- (void)dispatchControlEvent:(NSString *)event payload:(NSDictionary *)payload {
    if ([event isEqualToString:@"room_closed"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:NESLANControlEventNotification
                              object:self
                            userInfo:@{ @"event": event, @"payload": payload }];
            [self stop];
            [self setStatus:@"房主已解散房间" connected:NO role:NESLANRoleNone];
        });
        return;
    }
    if ([event isEqualToString:@"reset_request"] && self.role == NESLANRoleHost &&
        _gameIdentifier.length > 0) {
        [self configureGameIdentifier:_gameIdentifier title:_gameTitle];
    } else if ([event isEqualToString:@"back_to_lobby"]) {
        [self applyBackToLobbyState];
    } else if ([event isEqualToString:@"sync_request"] && self.role == NESLANRoleHost) {
        [self resendCurrentGameThrottled];
    } else if ([event isEqualToString:@"game_missing"] && self.role == NESLANRoleHost) {
        NSString *identifier = [payload[@"identifier"] isKindOfClass:[NSString class]]
            ? payload[@"identifier"] : @"";
        if (identifier.length > 0 && [identifier isEqualToString:_gameIdentifier]) {
            // 玩家2缺这款游戏，停止本 round 的 game 重发，等房主换游戏开新 round。
            _gameRetrySuppressedRound = [_roundIdentifier copy];
        }
        if (self.connected) {
            [self setStatus:@"玩家2缺少该游戏，请选择其他游戏" connected:YES role:self.role];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:NESLANControlEventNotification
                          object:self
                        userInfo:@{ @"event": event, @"payload": payload }];
    });
}

// 批次五十六：接收控制消息。先回 control_ack（分片带 chunkIndex），再按 id 去重，
// 重复只回 ack 不重复广播；分片齐了重组 payload 后才广播。
- (void)handleControlMessage:(NSDictionary *)message
                 fromAddress:(const struct sockaddr_storage *)address
                      length:(socklen_t)length {
    NSString *event = [message[@"event"] isKindOfClass:[NSString class]] ? message[@"event"] : @"";
    NSString *identifier = [message[@"id"] isKindOfClass:[NSString class]] ? message[@"id"] : @"";
    if (event.length == 0 || identifier.length == 0) return;
    NSNumber *chunkIndexNumber = [message[@"chunkIndex"] isKindOfClass:[NSNumber class]]
        ? message[@"chunkIndex"] : nil;
    NSNumber *chunkCountNumber = [message[@"chunkCount"] isKindOfClass:[NSNumber class]]
        ? message[@"chunkCount"] : nil;
    BOOL chunked = (chunkIndexNumber != nil && chunkCountNumber != nil);

    NSMutableDictionary *ack = [@{ @"type": @"control_ack", @"id": identifier,
                                   @"proto": @(kNESLANProtocolVersion) } mutableCopy];
    if (chunked) ack[@"chunkIndex"] = chunkIndexNumber;
    [self sendMessage:ack toAddress:address length:length];

    @synchronized (self) {
        if ([_receivedControlIDs containsObject:identifier]) return;
    }

    if (!chunked) {
        NSDictionary *payload = [message[@"payload"] isKindOfClass:[NSDictionary class]]
            ? message[@"payload"] : @{};
        @synchronized (self) { [self rememberReceivedControlIDLocked:identifier]; }
        [self dispatchControlEvent:event payload:payload];
        return;
    }

    NSInteger chunkIndex = chunkIndexNumber.integerValue;
    NSInteger chunkCount = chunkCountNumber.integerValue;
    NSString *chunkText = [message[@"chunkData"] isKindOfClass:[NSString class]]
        ? message[@"chunkData"] : @"";
    NSData *chunkData = [[NSData alloc] initWithBase64EncodedString:chunkText options:0];
    if (chunkCount <= 0 || chunkCount > (NSInteger)kNESLANControlMaxChunks ||
        chunkIndex < 0 || chunkIndex >= chunkCount || !chunkData) {
        return;
    }

    NSDictionary *completePayload = nil;
    BOOL complete = NO;
    @synchronized (self) {
        NSMutableDictionary *assembly = _controlChunkAssemblies[identifier];
        if (!assembly) {
            assembly = [@{ @"event": event, @"chunkCount": @(chunkCount),
                           @"chunks": [NSMutableDictionary dictionary] } mutableCopy];
            _controlChunkAssemblies[identifier] = assembly;
            [_controlChunkAssemblyOrder addObject:identifier];
            // 未完成重组只保留最近若干个，防止异常分片长期占内存。
            while (_controlChunkAssemblyOrder.count > kNESLANControlChunkAssemblyLimit) {
                NSString *oldest = _controlChunkAssemblyOrder.firstObject;
                [_controlChunkAssemblyOrder removeObjectAtIndex:0];
                [_controlChunkAssemblies removeObjectForKey:oldest];
            }
        }
        if ([assembly[@"chunkCount"] integerValue] != chunkCount ||
            ![assembly[@"event"] isEqualToString:event]) {
            return;
        }
        NSMutableDictionary<NSNumber *, NSData *> *chunks = assembly[@"chunks"];
        if (!chunks[@(chunkIndex)]) chunks[@(chunkIndex)] = chunkData;
        if ((NSInteger)chunks.count == chunkCount) {
            NSMutableData *joined = [NSMutableData data];
            for (NSInteger index = 0; index < chunkCount; index++) {
                [joined appendData:chunks[@(index)]];
            }
            id parsed = [NSJSONSerialization JSONObjectWithData:joined options:0 error:nil];
            completePayload = [parsed isKindOfClass:[NSDictionary class]] ? parsed : @{};
            [_controlChunkAssemblies removeObjectForKey:identifier];
            [_controlChunkAssemblyOrder removeObject:identifier];
            [self rememberReceivedControlIDLocked:identifier];
            complete = YES;
        }
    }
    if (complete) [self dispatchControlEvent:event payload:completePayload ?: @{}];
}

// 批次五十六：房主自愈重发当前 game，1 秒节流，避免心跳/sync_request 造成消息风暴。
- (void)resendCurrentGameThrottled {
    if (self.role != NESLANRoleHost || !self.connected || _inLobby ||
        _gameIdentifier.length == 0 ||
        [_gameRetrySuppressedRound isEqualToString:_roundIdentifier]) {
        return;
    }
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (now - _lastGameResendTime < kNESLANHealThrottleInterval) return;
    _lastGameResendTime = now;
    [self sendCurrentGameToPeer];
}

// 批次五十六：心跳自愈对齐。玩家2发现房主 round 与本地不一致且房主已选游戏时发
// sync_request；房主发现玩家2 round 不一致且本地已选游戏未同步时重发 game。均 1 秒节流。
- (void)handleHeartbeatMessage:(NSDictionary *)message {
    if (!self.connected || _inLobby) return;
    NSString *peerRound = [message[@"round"] isKindOfClass:[NSString class]]
        ? message[@"round"] : @"";
    NSString *peerGame = [message[@"game"] isKindOfClass:[NSString class]]
        ? message[@"game"] : @"";
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (self.role == NESLANRoleGuest) {
        if (peerGame.length > 0 && peerRound.length > 0 &&
            ![peerRound isEqualToString:_roundIdentifier ?: @""] &&
            now - _lastSyncRequestTime >= kNESLANHealThrottleInterval) {
            _lastSyncRequestTime = now;
            [self sendControlEvent:@"sync_request"
                           payload:@{ @"round": peerRound, @"game": peerGame }];
        }
    } else if (self.role == NESLANRoleHost) {
        if (_gameIdentifier.length > 0 && !self.gameSynchronized &&
            ![peerRound isEqualToString:_roundIdentifier ?: @""]) {
            [self resendCurrentGameThrottled];
        }
    }
}

- (void)handleDatagram:(NSData *)data
          fromAddress:(const struct sockaddr_storage *)address
               length:(socklen_t)length {
    NSDictionary *message = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![message isKindOfClass:[NSDictionary class]]) return;
    NSString *protocol = [message[@"protocol"] isKindOfClass:[NSString class]]
        ? message[@"protocol"] : @"";
    BOOL isControlProtocol = [protocol isEqualToString:kNESLANControlProtocol];
    BOOL isSyncProtocol = [protocol isEqualToString:kNESLANSyncProtocol];
    if (!isControlProtocol && !isSyncProtocol) return;
    NSString *type = [message[@"type"] isKindOfClass:[NSString class]] ? message[@"type"] : @"";
    BOOL isHandshake = [type isEqualToString:@"discover"] ||
        [type isEqualToString:@"room"] ||
        [type isEqualToString:@"join"] ||
        [type isEqualToString:@"join_ack"];
    if (isControlProtocol && !isHandshake) return;

    if ([type isEqualToString:@"discover"] && self.role == NESLANRoleHost) {
        if (_hasPeer && self.connected && !NESLANAddressEqual(&_peerAddress, address)) return;
        if (!_hasSeenDiscoveries) {
            _hasSeenDiscoveries = YES;
            [self setStatus:@"房间已创建，已收到玩家搜索" connected:NO role:NESLANRoleHost];
        }
        NSString *name = UIDevice.currentDevice.name.length ? UIDevice.currentDevice.name : @"NES 房间";
        NSDictionary *room = @{ @"type": @"room", @"name": name,
                                @"port": @(kNESLANPort),
                                @"sync": @(kNESLANSyncVersion),
                                @"heartbeat": @YES,
                                @"proto": @(kNESLANProtocolVersion) };
        if (![self sendMessage:room protocol:protocol toAddress:address length:length]) {
            [self setStatus:[NSString stringWithFormat:@"收到搜索，但房间信息回复失败（errno %d）", errno]
                  connected:NO role:NESLANRoleHost];
        }
        return;
    }

    if ([type isEqualToString:@"room"] && self.role == NESLANRoleGuest && !_connectionPending && !self.connected) {
        NSInteger syncVersion = [message[@"sync"] integerValue];
        if (isControlProtocol && syncVersion < kNESLANSyncVersion) {
            _hasSeenIncompatibleRoom = YES;
            if (!_hasSeenRoom) {
                [self setStatus:@"发现旧版房间，但版本不兼容，请将两台设备升级到同一版本"
                      connected:NO role:NESLANRoleGuest];
            }
            return;
        }
        NSString *host = NESLANAddressString(address);
        if (host.length == 0) return;
        _hasSeenRoom = YES;
        NESLANRoom *room = [[NESLANRoom alloc] init];
        room.name = [message[@"name"] isKindOfClass:[NSString class]] && [message[@"name"] length]
            ? message[@"name"] : @"NES 房间";
        uint16_t port = [message[@"port"] unsignedShortValue] ?: kNESLANPort;
        room.identifier = [NSString stringWithFormat:@"%@:%u", host, port];
        room.endpoint = @{ @"host": host, @"port": @(port),
                           @"proto": @([message[@"proto"] integerValue]) };
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.role != NESLANRoleGuest || self.connected) return;
            self->_roomMap[room.identifier] = room;
            self.rooms = self->_roomMap.allValues;
            self.statusText = [NSString stringWithFormat:@"已发现 %lu 个房间",
                                                        (unsigned long)self->_roomMap.count];
            [self notifyState];
        });
        return;
    }

    if ([type isEqualToString:@"join"] && self.role == NESLANRoleHost) {
        NSInteger syncVersion = [message[@"sync"] integerValue];
        if (isControlProtocol && syncVersion < kNESLANSyncVersion) {
            [self sendMessage:@{ @"type": @"leave" } protocol:protocol
                    toAddress:address length:length];
            [self setStatus:@"无法连接：另一台设备版本过旧，请升级后再试"
                  connected:NO role:NESLANRoleHost];
            return;
        }
        if (_hasPeer && !NESLANAddressEqual(&_peerAddress, address)) return;
        BOOL startingLink = !_linkActive;
        if (!_hasPeer) {
            memcpy(&_peerAddress, address, length);
            _peerAddressLength = length;
            _hasPeer = YES;
        }
        _linkActive = YES;
        _heartbeatEnabled = [message[@"heartbeat"] boolValue];
        _lastPeerActivity = CFAbsoluteTimeGetCurrent();
        _connectionPending = YES;
        // 批次五十六：记录玩家2协议版本，旧版不带 proto 按 2 推断。
        [self recordPeerProtocolVersion:[message[@"proto"] integerValue]];
        NSDictionary *ack = @{ @"type": @"join_ack",
                               @"sync": @(kNESLANSyncVersion),
                               @"heartbeat": @(_heartbeatEnabled),
                               @"proto": @(kNESLANProtocolVersion) };
        [self sendMessage:ack protocol:protocol toAddress:address length:length];
        _connectionPending = NO;
        [self setStatus:@"已连接，加载同一款游戏后开始" connected:YES role:NESLANRoleHost];
        if (startingLink) [self beginHeartbeat];
        [self sendHello];
        [self sendCurrentGameToPeer];
        return;
    }

    if ([type isEqualToString:@"join_ack"] && self.role == NESLANRoleGuest && _connectionPending) {
        NSInteger syncVersion = [message[@"sync"] integerValue];
        if (isControlProtocol && syncVersion < kNESLANSyncVersion) {
            _connectionPending = NO;
            ++_joinGeneration;
            [self sendMessage:@{ @"type": @"leave" } protocol:protocol
                    toAddress:&_peerAddress length:_peerAddressLength];
            [self setStatus:@"无法连接：房间版本过旧，请将两台设备升级到同一版本"
                  connected:NO role:NESLANRoleGuest];
            return;
        }
        _connectionPending = NO;
        ++_joinGeneration;
        BOOL startingLink = !_linkActive;
        _linkActive = YES;
        _heartbeatEnabled = [message[@"heartbeat"] boolValue];
        _lastPeerActivity = CFAbsoluteTimeGetCurrent();
        // 批次五十六：记录房主协议版本，旧版不带 proto 按 2 推断。
        [self recordPeerProtocolVersion:[message[@"proto"] integerValue]];
        [self setStatus:@"已连接，加载同一款游戏后开始" connected:YES role:NESLANRoleGuest];
        if (startingLink) [self beginHeartbeat];
        [self sendHello];
        if (_gameIdentifier.length > 0) [self sendReadyToPeer];
        return;
    }

    if (!_hasPeer || !NESLANAddressEqual(&_peerAddress, address)) return;
    _lastPeerActivity = CFAbsoluteTimeGetCurrent();
    // 批次五十六：hello/game/ready/心跳带 proto，记录对方版本；旧版不带 proto 按 2 推断。
    if (message[@"proto"]) {
        [self recordPeerProtocolVersion:[message[@"proto"] integerValue]];
    } else if ([type isEqualToString:@"hello"] || [type isEqualToString:@"game"] ||
               [type isEqualToString:@"ready"] || [type isEqualToString:@"ping"] ||
               [type isEqualToString:@"pong"]) {
        [self recordPeerProtocolVersion:2];
    }
    if ([type isEqualToString:@"ping"]) {
        [self sendMessage:[self heartbeatMessageWithType:@"pong"]
                toAddress:address length:length];
        [self handleHeartbeatMessage:message];
        return;
    }
    if ([type isEqualToString:@"pong"]) {
        [self handleHeartbeatMessage:message];
        return;
    }
    if ([type isEqualToString:@"control"] && self.connected) {
        [self handleControlMessage:message fromAddress:address length:length];
        return;
    }
    if ([type isEqualToString:@"control_ack"]) {
        [self handleControlAck:message];
        return;
    }
    if ([type isEqualToString:@"leave"]) {
        _linkActive = NO;
        _heartbeatEnabled = NO;
        _connectionGeneration += 1;
        _hasPeer = NO;
        _peerAddressLength = 0;
        // 批次五十六：断开连接后停止控制消息重发。
        [self clearPendingControlMessages];
        _peerProtocolVersion = 0;
        _remoteGameIdentifier = nil;
        _remoteRoundIdentifier = nil;
        if (self.role == NESLANRoleHost) {
            [self setStatus:@"玩家已离开，等待加入" connected:NO role:NESLANRoleHost];
        } else {
            [self setStatus:@"连接已断开" connected:NO role:NESLANRoleGuest];
        }
    } else if ([type isEqualToString:@"hello"]) {
        NSString *game = [message[@"game"] isKindOfClass:[NSString class]] ? message[@"game"] : @"";
        _remoteGameIdentifier = game;
        if (self.connected) {
            NSString *status = (_gameIdentifier.length && [_gameIdentifier isEqualToString:game])
                ? @"已连接，双方游戏一致" : @"已连接，加载同一款游戏后开始";
            [self setStatus:status connected:YES role:self.role];
            if (self.role == NESLANRoleGuest && _gameIdentifier.length > 0 &&
                [_gameIdentifier isEqualToString:game]) {
                [self sendReadyToPeer];
            }
        }
    } else if ([type isEqualToString:@"game"] && self.role == NESLANRoleGuest && self.connected) {
        NSString *game = [message[@"game"] isKindOfClass:[NSString class]] ? message[@"game"] : @"";
        NSString *title = [message[@"title"] isKindOfClass:[NSString class]] ? message[@"title"] : @"NES 游戏";
        NSString *round = [message[@"round"] isKindOfClass:[NSString class]] ? message[@"round"] : @"";
        _remoteGameIdentifier = game;
        if (game.length == 0 || round.length == 0) return;
        // 批次五十六：已回大厅时忽略旧 round 的 game 重发，避免被拉回旧局；新 round 正常接受。
        if (_inLobby && [round isEqualToString:_lobbyRoundIdentifier]) return;
        BOOL newRound = ![round isEqualToString:_remoteRoundIdentifier];
        if (!newRound) {
            if ([_readyRoundIdentifier isEqualToString:round] &&
                [_gameIdentifier isEqualToString:game]) {
                [self sendReadyToPeer];
            }
            return;
        }

        _remoteRoundIdentifier = [round copy];
        _roundIdentifier = [round copy];
        _readyRoundIdentifier = nil;
        _inLobby = NO;
        _lobbyRoundIdentifier = nil;
        [self resetSynchronizationState];
        _remoteGameAwaitingOpen = YES;
        [self setStatus:[NSString stringWithFormat:@"玩家1选择：%@", title]
              connected:YES role:NESLANRoleGuest];
        void (^block)(NSString *, NSString *) = self.onRemoteGame;
        if (block) {
            dispatch_async(dispatch_get_main_queue(), ^{ block(game, title); });
        }
    } else if ([type isEqualToString:@"ready"] && self.role == NESLANRoleHost && self.connected) {
        NSString *game = [message[@"game"] isKindOfClass:[NSString class]] ? message[@"game"] : @"";
        NSString *round = [message[@"round"] isKindOfClass:[NSString class]] ? message[@"round"] : @"";
        _remoteGameIdentifier = game;
        if (_gameIdentifier.length == 0 || ![_gameIdentifier isEqualToString:game] ||
            round.length == 0 || ![round isEqualToString:_roundIdentifier]) {
            [self setStatus:@"玩家2打开了不一致的游戏，请重新选择" connected:YES role:NESLANRoleHost];
            return;
        }
        if (!self.gameSynchronized) [self beginGameSynchronization];
        if (self.connected) {
            [self sendMessage:@{ @"type": @"start", @"round": _roundIdentifier,
                                 @"proto": @(kNESLANProtocolVersion) }
                    toAddress:address length:length];
        }
    } else if ([type isEqualToString:@"start"] && self.role == NESLANRoleGuest && self.connected) {
        NSString *round = [message[@"round"] isKindOfClass:[NSString class]] ? message[@"round"] : @"";
        if (![round isEqualToString:_roundIdentifier]) return;
        if (!self.gameSynchronized) [self beginGameSynchronization];
    } else if ([type isEqualToString:@"inputs"] && self.role == NESLANRoleHost && self.connected) {
        NSString *round = [message[@"round"] isKindOfClass:[NSString class]] ? message[@"round"] : @"";
        if (![round isEqualToString:_roundIdentifier]) return;
        uint64_t ack = [message[@"ack"] unsignedLongLongValue];
        NSArray *history = [message[@"history"] isKindOfClass:[NSArray class]] ? message[@"history"] : @[];
        uint32_t latestMask = 0;
        uint64_t latestFrame = 0;
        @synchronized (self) {
            if (!_gameSynchronized) return;
            _peerAckFrame = MAX(_peerAckFrame, ack);
            _remotePaused = [message[@"paused"] boolValue];
            for (id raw in history) {
                if (![raw isKindOfClass:[NSString class]]) continue;
                NSArray<NSString *> *parts = [(NSString *)raw componentsSeparatedByString:@":"];
                if (parts.count != 2) continue;
                uint64_t frame = strtoull(parts[0].UTF8String, NULL, 10);
                if (frame < _networkFrame || frame > _networkFrame + 128) continue;
                uint32_t mask = (uint32_t)strtoul(parts[1].UTF8String, NULL, 10);
                _guestInputByFrame[@(frame)] = @(mask);
                latestFrame = frame;
                latestMask = mask;
            }
        }
        if (latestFrame > 0) {
            self.remoteButtonMask = latestMask;
            void (^block)(uint32_t, uint64_t) = self.onRemoteInput;
            if (block) dispatch_async(dispatch_get_main_queue(), ^{ block(latestMask, latestFrame); });
        }
    } else if ([type isEqualToString:@"tick"] && self.role == NESLANRoleGuest && self.connected) {
        NSString *round = [message[@"round"] isKindOfClass:[NSString class]] ? message[@"round"] : @"";
        if (![round isEqualToString:_roundIdentifier]) return;
        if (!self.gameSynchronized) [self beginGameSynchronization];
        NSArray *history = [message[@"history"] isKindOfClass:[NSArray class]] ? message[@"history"] : @[];
        @synchronized (self) {
            if (!_gameSynchronized) return;
            for (id raw in history) {
                if (![raw isKindOfClass:[NSString class]]) continue;
                NSArray<NSString *> *parts = [(NSString *)raw componentsSeparatedByString:@":"];
                if (parts.count != 3) continue;
                uint64_t frame = strtoull(parts[0].UTF8String, NULL, 10);
                if (frame < _networkFrame || frame > _networkFrame + 128) continue;
                NSString *entry = [NSString stringWithFormat:@"%@:%@", parts[1], parts[2]];
                _hostFramesByNumber[@(frame)] = entry;
            }
        }
    } else if ([type isEqualToString:@"input"]) {
        uint32_t mask = [message[@"mask"] unsignedIntValue];
        uint64_t frame = [message[@"frame"] unsignedLongLongValue];
        self.remoteButtonMask = mask;
        void (^block)(uint32_t, uint64_t) = self.onRemoteInput;
        if (block) dispatch_async(dispatch_get_main_queue(), ^{ block(mask, frame); });
    }
}

@end
