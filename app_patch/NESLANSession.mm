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
    return self;
}

- (uint32_t)remoteButtonMask {
    @synchronized (self) { return _remoteButtonMask; }
}

- (void)setRemoteButtonMask:(uint32_t)mask {
    @synchronized (self) { _remoteButtonMask = mask; }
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
        self.statusText = status ?: @"未连接";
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
        NSString *status = role == NESLANRoleHost
            ? @"玩家连接超时，等待重新加入"
            : @"连接超时，请重新搜索房间";
        [self setStatus:status connected:NO role:role];
        return;
    }
    [self sendMessage:@{ @"type": @"ping" }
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
                                    @"heartbeat": @YES };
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
                            @"heartbeat": @YES };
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
                               @"title": _gameTitle ?: @"NES 游戏" };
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
                               @"round": _roundIdentifier };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        [self sendMessage:message toAddress:&peer length:length];
    });
}

- (void)retryCurrentGameRound:(NSString *)round attempts:(NSInteger)attempts {
    if (attempts <= 0 || self.role != NESLANRoleHost || !self.connected ||
        ![_roundIdentifier isEqualToString:round] || self.gameSynchronized) {
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   _ioQueue, ^{
        if (self.role != NESLANRoleHost || !self.connected ||
            ![self->_roundIdentifier isEqualToString:round] || self.gameSynchronized) {
            return;
        }
        [self sendCurrentGameToPeer];
        [self retryCurrentGameRound:round attempts:attempts - 1];
    });
}

- (void)sendReadyToPeer {
    if (self.role != NESLANRoleGuest || _gameIdentifier.length == 0 ||
        _readyRoundIdentifier.length == 0 || !_hasPeer) return;
    NSDictionary *message = @{ @"type": @"ready", @"game": _gameIdentifier,
                               @"round": _readyRoundIdentifier };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        [self sendMessage:message toAddress:&peer length:length];
    });
}

- (void)beginGameSynchronization {
    if (!self.connected || !_hasPeer) return;
    [self resetSynchronizationState];
    @synchronized (self) {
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
    _gameIdentifier = nextIdentifier;
    _gameTitle = [title copy] ?: @"NES 游戏";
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
            [self retryCurrentGameRound:[_roundIdentifier copy] attempts:20];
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
                                @"heartbeat": @YES };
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
        room.endpoint = @{ @"host": host, @"port": @(port) };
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
        NSDictionary *ack = @{ @"type": @"join_ack",
                               @"sync": @(kNESLANSyncVersion),
                               @"heartbeat": @(_heartbeatEnabled) };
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
        [self setStatus:@"已连接，加载同一款游戏后开始" connected:YES role:NESLANRoleGuest];
        if (startingLink) [self beginHeartbeat];
        [self sendHello];
        if (_gameIdentifier.length > 0) [self sendReadyToPeer];
        return;
    }

    if (!_hasPeer || !NESLANAddressEqual(&_peerAddress, address)) return;
    _lastPeerActivity = CFAbsoluteTimeGetCurrent();
    if ([type isEqualToString:@"ping"]) {
        [self sendMessage:@{ @"type": @"pong" } toAddress:address length:length];
        return;
    }
    if ([type isEqualToString:@"pong"]) return;
    if ([type isEqualToString:@"leave"]) {
        _linkActive = NO;
        _heartbeatEnabled = NO;
        _connectionGeneration += 1;
        _hasPeer = NO;
        _peerAddressLength = 0;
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
        [self sendMessage:@{ @"type": @"start", @"round": _roundIdentifier }
                toAddress:address length:length];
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
