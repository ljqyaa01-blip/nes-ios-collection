#import "NESLANSession.h"

#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static const uint16_t kNESLANPort = 42135;
static NSString * const kNESLANProtocol = @"nes-pad-udp-v1";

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
    return self;
}

- (uint32_t)remoteButtonMask {
    @synchronized (self) { return _remoteButtonMask; }
}

- (void)setRemoteButtonMask:(uint32_t)mask {
    @synchronized (self) { _remoteButtonMask = mask; }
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
        if (!connected) self.remoteButtonMask = 0;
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
        self->_scanOffset = 0;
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
            uint8_t buffer[4096];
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
          toAddress:(const struct sockaddr_storage *)address
             length:(socklen_t)length {
    if (_socketFD < 0 || !address || length == 0) return NO;
    NSMutableDictionary *payload = [message mutableCopy];
    payload[@"protocol"] = kNESLANProtocol;
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!data) return NO;
    ssize_t sent = sendto(_socketFD, data.bytes, data.length, 0,
                          (const struct sockaddr *)address, length);
    return sent == (ssize_t)data.length;
}

- (void)sendMessage:(NSDictionary *)message toPeerIfConnected:(BOOL)required {
    if (required && !self.connected) return;
    if (!_hasPeer) return;
    [self sendMessage:message toAddress:&_peerAddress length:_peerAddressLength];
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
        if (![self sendMessage:@{ @"type": @"discover" }
                     toAddress:&storage length:sizeof(address)]) {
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
        NSString *status = failedCount
            ? [NSString stringWithFormat:@"搜索发送失败 %lu 次（errno %d），请检查 LiveContainer 本地网络权限",
                                         (unsigned long)failedCount, lastError]
            : [NSString stringWithFormat:@"搜索中：已探测 %lu / %lu 个地址，尚未发现房间",
                                         (unsigned long)progress, (unsigned long)count];
        if (![self.statusText isEqualToString:status]) {
            [self setStatus:status connected:NO role:NESLANRoleGuest];
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), _ioQueue, ^{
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
    dispatch_async(_ioQueue, ^{ [self sendMessage:@{ @"type": @"join" } toPeerIfConnected:NO]; });
    for (NSUInteger attempt = 1; attempt <= 3; attempt++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(attempt * 0.7 * NSEC_PER_SEC)), _ioQueue, ^{
            if (generation != self->_joinGeneration || !self->_connectionPending) return;
            [self sendMessage:@{ @"type": @"join" } toPeerIfConnected:NO];
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), _ioQueue, ^{
        if (generation != self->_joinGeneration || !self->_connectionPending) return;
        self->_connectionPending = NO;
        [self setStatus:@"连接房间失败，请确认双方在同一 Wi-Fi" connected:NO role:NESLANRoleGuest];
    });
}

- (void)sendHello {
    if (_gameIdentifier.length == 0 || !_hasPeer) return;
    NSDictionary *message = @{ @"type": @"hello", @"game": _gameIdentifier,
                               @"title": _gameTitle ?: @"NES 游戏" };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        [self sendMessage:message toAddress:&peer length:length];
    });
}

- (void)sendInputMask:(uint32_t)mask frame:(uint64_t)frame {
    if (!self.connected || !_hasPeer) return;
    NSDictionary *message = @{ @"type": @"input", @"mask": @(mask), @"frame": @(frame) };
    struct sockaddr_storage peer = _peerAddress;
    socklen_t length = _peerAddressLength;
    dispatch_async(_ioQueue, ^{
        if (!self.isConnected) return;
        [self sendMessage:message toAddress:&peer length:length];
    });
}

- (void)configureGameIdentifier:(NSString *)gameIdentifier title:(NSString *)title {
    _gameIdentifier = [gameIdentifier copy] ?: @"";
    _gameTitle = [title copy] ?: @"NES 游戏";
    [self sendHello];
    if (self.connected) {
        NSString *status = (_remoteGameIdentifier.length && [_gameIdentifier isEqualToString:_remoteGameIdentifier])
            ? @"已连接，双方游戏一致" : @"已连接，加载同一款游戏后开始";
        [self setStatus:status connected:YES role:self.role];
    }
}

- (void)handleDatagram:(NSData *)data
          fromAddress:(const struct sockaddr_storage *)address
               length:(socklen_t)length {
    NSDictionary *message = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![message isKindOfClass:[NSDictionary class]] || ![message[@"protocol"] isEqual:kNESLANProtocol]) return;
    NSString *type = [message[@"type"] isKindOfClass:[NSString class]] ? message[@"type"] : @"";

    if ([type isEqualToString:@"discover"] && self.role == NESLANRoleHost) {
        if (_hasPeer && self.connected && !NESLANAddressEqual(&_peerAddress, address)) return;
        if (!_hasSeenDiscoveries) {
            _hasSeenDiscoveries = YES;
            [self setStatus:@"房间已创建，已收到玩家搜索" connected:NO role:NESLANRoleHost];
        }
        NSString *name = UIDevice.currentDevice.name.length ? UIDevice.currentDevice.name : @"NES 房间";
        if (![self sendMessage:@{ @"type": @"room", @"name": name, @"port": @(kNESLANPort) }
                      toAddress:address length:length]) {
            [self setStatus:[NSString stringWithFormat:@"收到搜索，但房间信息回复失败（errno %d）", errno]
                  connected:NO role:NESLANRoleHost];
        }
        return;
    }

    if ([type isEqualToString:@"room"] && self.role == NESLANRoleGuest && !_connectionPending && !self.connected) {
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
        if (_hasPeer && !NESLANAddressEqual(&_peerAddress, address)) return;
        if (!_hasPeer) {
            memcpy(&_peerAddress, address, length);
            _peerAddressLength = length;
            _hasPeer = YES;
        }
        _connectionPending = YES;
        [self sendMessage:@{ @"type": @"join_ack" } toAddress:address length:length];
        _connectionPending = NO;
        [self setStatus:@"已连接，加载同一款游戏后开始" connected:YES role:NESLANRoleHost];
        [self sendHello];
        return;
    }

    if ([type isEqualToString:@"join_ack"] && self.role == NESLANRoleGuest && _connectionPending) {
        _connectionPending = NO;
        ++_joinGeneration;
        [self setStatus:@"已连接，加载同一款游戏后开始" connected:YES role:NESLANRoleGuest];
        [self sendHello];
        return;
    }

    if (!_hasPeer || !NESLANAddressEqual(&_peerAddress, address)) return;
    if ([type isEqualToString:@"leave"]) {
        _hasPeer = NO;
        _peerAddressLength = 0;
        _remoteGameIdentifier = nil;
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
