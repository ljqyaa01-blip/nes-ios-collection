#import "NESLANSession.h"

#import <MultipeerConnectivity/MultipeerConnectivity.h>
#import <UIKit/UIKit.h>

static NSString * const kNESLANServiceType = @"nes-pad";

static NSString *NESLANNetworkErrorMessage(NSError *error, NSString *fallback) {
    if (error.code == -72008 || [error.domain isEqualToString:@"NSNetServicesErrorDomain"]) {
        return @"无法访问本地网络，请在“设置 > 隐私与安全性 > 本地网络”中允许“红白机合集”，然后重新打开双人游戏";
    }
    return error.localizedDescription.length ? error.localizedDescription : fallback;
}

@implementation NESLANRoom
@end

@interface NESLANSession () <MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate>
@property (nonatomic, assign, readwrite) NESLANRole role;
@property (nonatomic, assign, readwrite, getter=isConnected) BOOL connected;
@property (nonatomic, assign, readwrite) NSUInteger localPlayerIndex;
@property (nonatomic, assign, readwrite) uint32_t remoteButtonMask;
@property (nonatomic, copy, readwrite) NSString *statusText;
@property (nonatomic, copy, readwrite) NSArray<NESLANRoom *> *rooms;
@end

@implementation NESLANSession {
    MCSession *_session;
    MCNearbyServiceAdvertiser *_advertiser;
    MCNearbyServiceBrowser *_browser;
    NSMutableDictionary<NSString *, NESLANRoom *> *_roomMap;
    NSString *_gameIdentifier;
    NSString *_gameTitle;
    NSString *_remoteGameIdentifier;
    uint32_t _remoteButtonMask;
    BOOL _connectionPending;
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
    _role = NESLANRoleNone;
    _statusText = @"未连接";
    _rooms = @[];
    _localPlayerIndex = 0;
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

- (void)stopDiscovery {
    [_advertiser stopAdvertisingPeer];
    _advertiser.delegate = nil;
    _advertiser = nil;
    [_browser stopBrowsingForPeers];
    _browser.delegate = nil;
    _browser = nil;
}

- (void)stop {
    [self stopDiscovery];
    [_session disconnect];
    _session.delegate = nil;
    _session = nil;
    [_roomMap removeAllObjects];
    self.rooms = @[];
    _gameIdentifier = @"";
    _remoteGameIdentifier = nil;
    _connectionPending = NO;
    [self setStatus:@"未连接" connected:NO role:NESLANRoleNone];
}

- (void)prepareSession {
    NSString *name = UIDevice.currentDevice.name.length > 0 ? UIDevice.currentDevice.name : @"NES 玩家";
    if (name.length > 32) name = [name substringToIndex:32];
    MCPeerID *peerID = [[MCPeerID alloc] initWithDisplayName:name];
    _session = [[MCSession alloc] initWithPeer:peerID securityIdentity:nil encryptionPreference:MCEncryptionRequired];
    _session.delegate = self;
}

- (void)startHostingWithGameIdentifier:(NSString *)gameIdentifier title:(NSString *)title {
    [self stop];
    _gameIdentifier = [gameIdentifier copy] ?: @"";
    _gameTitle = [title copy] ?: @"NES 游戏";
    self.role = NESLANRoleHost;
    [self prepareSession];
    _advertiser = [[MCNearbyServiceAdvertiser alloc] initWithPeer:_session.myPeerID discoveryInfo:nil serviceType:kNESLANServiceType];
    _advertiser.delegate = self;
    [_advertiser startAdvertisingPeer];
    [self setStatus:@"房间已创建，等待玩家加入" connected:NO role:NESLANRoleHost];
}

- (void)startBrowsing {
    [self stop];
    [self prepareSession];
    _browser = [[MCNearbyServiceBrowser alloc] initWithPeer:_session.myPeerID serviceType:kNESLANServiceType];
    _browser.delegate = self;
    [_browser startBrowsingForPeers];
    [self setStatus:@"正在搜索附近房间" connected:NO role:NESLANRoleGuest];
}

- (void)joinRoom:(NESLANRoom *)room gameIdentifier:(NSString *)gameIdentifier title:(NSString *)title {
    MCPeerID *peer = [room.endpoint isKindOfClass:[MCPeerID class]] ? room.endpoint : nil;
    if (!peer || !_session || !_browser) return;
    _gameIdentifier = [gameIdentifier copy] ?: @"";
    _gameTitle = [title copy] ?: @"NES 游戏";
    self.role = NESLANRoleGuest;
    _connectionPending = YES;
    [self setStatus:@"正在连接房间" connected:NO role:NESLANRoleGuest];
    [_browser invitePeer:peer toSession:_session withContext:nil timeout:20.0];
    [_browser stopBrowsingForPeers];
}

- (void)sendMessage:(NSDictionary *)message toPeers:(NSArray<MCPeerID *> *)peers mode:(MCSessionSendDataMode)mode {
    if (!_session || peers.count == 0) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:nil];
    if (!data) return;
    [_session sendData:data toPeers:peers withMode:mode error:nil];
}

- (void)sendHello {
    if (_gameIdentifier.length == 0 || !_session.connectedPeers.count) return;
    [self sendMessage:@{@"type": @"hello", @"game": _gameIdentifier, @"title": _gameTitle ?: @"NES 游戏"}
               toPeers:_session.connectedPeers mode:MCSessionSendDataReliable];
}

- (void)updateGameStatus {
    if (!self.connected) return;
    NSString *status = @"已连接，加载同一款游戏后开始";
    if (_gameIdentifier.length && _remoteGameIdentifier.length) {
        status = [_gameIdentifier isEqualToString:_remoteGameIdentifier] ? @"已连接，双方游戏一致" : @"已连接，但双方游戏不一致";
    }
    [self setStatus:status connected:YES role:self.role];
}

- (void)sendInputMask:(uint32_t)mask frame:(uint64_t)frame {
    if (!self.connected || !_session.connectedPeers.count) return;
    [self sendMessage:@{@"type": @"input", @"mask": @(mask), @"frame": @(frame)}
               toPeers:_session.connectedPeers mode:MCSessionSendDataUnreliable];
}

- (void)configureGameIdentifier:(NSString *)gameIdentifier title:(NSString *)title {
    _gameIdentifier = [gameIdentifier copy] ?: @"";
    _gameTitle = [title copy] ?: @"NES 游戏";
    [self sendHello];
    [self updateGameStatus];
}

#pragma mark - MCNearbyServiceAdvertiserDelegate

- (void)advertiser:(MCNearbyServiceAdvertiser *)advertiser didReceiveInvitationFromPeer:(MCPeerID *)peerID
       withContext:(NSData *)context invitationHandler:(void (^)(BOOL, MCSession * _Nullable))invitationHandler {
    BOOL accept = advertiser == _advertiser && self.role == NESLANRoleHost && !_connectionPending && _session.connectedPeers.count == 0;
    if (accept) _connectionPending = YES;
    invitationHandler(accept, accept ? _session : nil);
}

- (void)advertiser:(MCNearbyServiceAdvertiser *)advertiser didNotStartAdvertisingPeer:(NSError *)error {
    if (advertiser != _advertiser) return;
    NSLog(@"[局域网] 创建房间失败 domain=%@ code=%ld error=%@", error.domain, (long)error.code, error);
    [self setStatus:NESLANNetworkErrorMessage(error, @"创建房间失败")
          connected:NO role:NESLANRoleNone];
}

#pragma mark - MCNearbyServiceBrowserDelegate

- (void)browser:(MCNearbyServiceBrowser *)browser foundPeer:(MCPeerID *)peerID withDiscoveryInfo:(NSDictionary<NSString *,NSString *> *)info {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (browser != self->_browser) return;
        NESLANRoom *room = [[NESLANRoom alloc] init];
        room.name = peerID.displayName.length ? peerID.displayName : @"NES 房间";
        room.identifier = [NSString stringWithFormat:@"%@-%lu", room.name, (unsigned long)peerID.hash];
        room.endpoint = peerID;
        self->_roomMap[room.identifier] = room;
        self.rooms = self->_roomMap.allValues;
        [self notifyState];
    });
}

- (void)browser:(MCNearbyServiceBrowser *)browser lostPeer:(MCPeerID *)peerID {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (browser != self->_browser) return;
        for (NSString *key in [self->_roomMap.allKeys copy]) {
            if ([self->_roomMap[key].endpoint isEqual:peerID]) [self->_roomMap removeObjectForKey:key];
        }
        self.rooms = self->_roomMap.allValues;
        [self notifyState];
    });
}

- (void)browser:(MCNearbyServiceBrowser *)browser didNotStartBrowsingForPeers:(NSError *)error {
    if (browser != _browser) return;
    NSLog(@"[局域网] 搜索房间失败 domain=%@ code=%ld error=%@", error.domain, (long)error.code, error);
    [self setStatus:NESLANNetworkErrorMessage(error, @"搜索房间失败")
          connected:NO role:NESLANRoleGuest];
}

#pragma mark - MCSessionDelegate

- (void)session:(MCSession *)session peer:(MCPeerID *)peerID didChangeState:(MCSessionState)state {
    if (session != _session) return;
    if (state == MCSessionStateConnected) {
        _connectionPending = NO;
        [self setStatus:@"已连接，加载同一款游戏后开始" connected:YES role:self.role];
        [self sendHello];
    } else if (state == MCSessionStateNotConnected) {
        _connectionPending = NO;
        _remoteGameIdentifier = nil;
        [self setStatus:self.role == NESLANRoleHost ? @"玩家已离开，等待加入" : @"连接已断开"
              connected:NO role:self.role];
    }
}

- (void)session:(MCSession *)session didReceiveData:(NSData *)data fromPeer:(MCPeerID *)peerID {
    if (session != _session) return;
    NSDictionary *message = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![message isKindOfClass:[NSDictionary class]]) return;
    if ([message[@"type"] isEqual:@"hello"]) {
        NSString *game = [message[@"game"] isKindOfClass:[NSString class]] ? message[@"game"] : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_remoteGameIdentifier = game;
            [self updateGameStatus];
        });
    } else if ([message[@"type"] isEqual:@"input"]) {
        uint32_t mask = [message[@"mask"] unsignedIntValue];
        uint64_t frame = [message[@"frame"] unsignedLongLongValue];
        self.remoteButtonMask = mask;
        void (^block)(uint32_t, uint64_t) = self.onRemoteInput;
        if (block) dispatch_async(dispatch_get_main_queue(), ^{ block(mask, frame); });
    }
}

- (void)session:(MCSession *)session didReceiveStream:(NSInputStream *)stream withName:(NSString *)streamName fromPeer:(MCPeerID *)peerID {}
- (void)session:(MCSession *)session didStartReceivingResourceWithName:(NSString *)resourceName fromPeer:(MCPeerID *)peerID withProgress:(NSProgress *)progress {}
- (void)session:(MCSession *)session didFinishReceivingResourceWithName:(NSString *)resourceName fromPeer:(MCPeerID *)peerID atURL:(NSURL *)localURL withError:(NSError *)error {}

@end
