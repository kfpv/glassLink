#import "AVRCPVolume.h"
#import "ReceiverVolumeModes.h"
#import <IOBluetooth/IOBluetooth.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <objc/runtime.h>
@protocol IMLVolumePeer
@property(copy) void (^connectL2CAPCallback)(CBL2CAPChannel *, NSInteger);
@property(readonly) NSString *addressString;
@end
@protocol IMLVolumeManager
@property(copy) void (^connectCallback)(id<IMLVolumePeer>, NSInteger);
- (void)forEachClassicPeer:(void (^)(id<IMLVolumePeer>))callback;
- (NSArray *)retrievePairedPeersWithOptions:(NSDictionary *)options;
@end
@protocol IMLVolumeCoordinator
+ (id<IMLVolumeCoordinator>)sharedInstance;
@property(readonly) id<IMLVolumeManager> classicManager;
@end
// Bluetooth AVRCP 1.6.3 sections 6.7.2, 6.13 and AVCTP single-packet framing.
// Only amplifier volume is advertised. No playback, metadata or browsing claims.
static NSData *uuid(uint16_t value) {
    uint8_t b[] = {0,0,value>>8,value,0,0,0x10,0,0x80,0,0,0x80,0x5f,0x9b,0x34,0xfb};
    return [NSData dataWithBytes:b length:16];
}
static NSData *shortUUID(uint16_t v) { uint8_t b[] = {v>>8,v}; return [NSData dataWithBytes:b length:2]; }
static NSDictionary *u16(uint16_t v) { return @{@"DataElementType":@1,@"DataElementSize":@2,@"DataElementValue":@(v)}; }
static void logEvent(NSString *event, NSDictionary *fields) {
    NSMutableDictionary *row = [fields mutableCopy]; row[@"event"] = event; row[@"time"] = @(NSDate.date.timeIntervalSince1970);
    row[@"pid"] = @(NSProcessInfo.processInfo.processIdentifier); row[@"uptime"] = @(NSProcessInfo.processInfo.systemUptime);
    puts([[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:row options:0 error:nil] encoding:NSUTF8StringEncoding].UTF8String); fflush(stdout);
}
@interface IMLAVRCPVolume () <IOBluetoothL2CAPChannelDelegate, NSStreamDelegate>
@property IMLReceiverVolumeModes *volumes;
@property IOBluetoothSDPServiceRecord *record;
@property IOBluetoothUserNotification *notification;
@property IOBluetoothL2CAPChannel *channel;
@property CBL2CAPChannel *classicChannel;
@property NSMutableData *incoming;
@property NSMutableData *pending;
@property NSMutableArray<IMLAVRCPVolume *> *sessions;
@property id<IMLVolumeManager> manager;
@property(copy) void (^previousConnect)(id<IMLVolumePeer>, NSInteger);
@property NSMapTable *previousChannels;
@property NSMapTable *channelHooks;
@property(copy) void (^connectHook)(id<IMLVolumePeer>, NSInteger);
@property NSString *diagnosticID;
@property BOOL closing;
@property NSTimeInterval nextConnectAttempt;
@property NSInteger notificationLabel;
@property uint8_t lastVolume;
@property(copy) uint8_t (^readVolume)(void);
@property(copy) BOOL (^writeVolume)(uint8_t);
@property NSMutableArray<NSData *> *testReplies;
- (id)wrappedCallback:(id)callback peer:(id<IMLVolumePeer>)peer;
@end
static __weak IMLAVRCPVolume *callbackOwner;
static IMP previousSetter;
static Method callbackSetter;
static void setVolumeCallback(id peer, SEL selector, id callback) {
    IMLAVRCPVolume *owner = callbackOwner;
    id wrapped = owner ? [owner wrappedCallback:callback peer:peer] : callback;
    ((void (*)(id,SEL,id))previousSetter)(peer,selector,wrapped);
}
@implementation IMLAVRCPVolume
- (void)trace:(NSString *)event fields:(NSDictionary *)fields {
    NSMutableDictionary *row = [fields mutableCopy];
    row[@"session"] = self.diagnosticID ?: @"uninitialized";
    row[@"classic"] = @(self.classicChannel != nil); row[@"legacy"] = @(self.channel != nil);
    logEvent(event, row);
}
- (instancetype)initWithVolumes:(IMLReceiverVolumeModes *)volumes {
    if ((self = [super init])) {
        self.diagnosticID = NSUUID.UUID.UUIDString;
        self.volumes = volumes; self.notificationLabel = -1;
        __weak IMLAVRCPVolume *weak = self;
        self.readVolume = ^uint8_t { return weak.volumes.absoluteVolume; };
        self.writeVolume = ^BOOL(uint8_t v) { return [weak.volumes setAbsoluteVolume:v]; };

    }
    return self;
}
- (BOOL)publish {
    NSDictionary *attributes = @{
      @"0001 - ServiceClassIDList": @[uuid(0x110c)],
      @"0004 - ProtocolDescriptorList": @[@[shortUUID(0x0100),u16(23)],@[shortUUID(0x0017),u16(0x0104)]],
      @"0005 - BrowseGroupList": @[shortUUID(0x1002)],
      @"0009 - BluetoothProfileDescriptorList": @[@[shortUUID(0x110e),u16(0x0106)]],
      @"0100 - ServiceName": @"glassLink speaker volume",
      @"0311 - SupportedFeatures": u16(2),
      @"LocalAttributes": @{@"Persistent":@NO}};
    self.record = [IOBluetoothSDPServiceRecord publishedServiceRecordWithDictionary:attributes];
    BluetoothL2CAPPSM psm = 0;
    if (!self.record || [self.record getL2CAPPSM:&psm] || psm != 23) { [self close]; return NO; }
    self.notification = [IOBluetoothL2CAPChannel registerForChannelOpenNotifications:self selector:@selector(opened:channel:) withPSM:23 direction:kIOBluetoothUserNotificationChannelDirectionIncoming];
    self.sessions = [NSMutableArray new];
    __weak IMLAVRCPVolume *weak = self;
    self.volumes.onVolumeChanged = ^(uint8_t v) {
        [weak volumeChanged:v];
        for (IMLAVRCPVolume *session in [weak.sessions copy]) [session volumeChanged:v];
    };
    [self trace:@"avrcp_published" fields:@{@"psm":@(psm),@"listener":@(self.notification != nil)}];
    return self.notification != nil;
}
- (id)wrappedCallback:(id)callback peer:(id<IMLVolumePeer>)peer {
    @synchronized (self) {
        if (self.closing) return callback;
        id hook = [self.channelHooks objectForKey:peer];
        if (hook && callback == hook) return hook;
        callback = [callback copy];
        void (^previous)(CBL2CAPChannel *, NSInteger) = callback;
        [self.previousChannels setObject:callback ?: NSNull.null forKey:peer];
        __weak IMLAVRCPVolume *weak = self;
        __weak id<IMLVolumePeer> weakPeer = peer;
        hook = [^(CBL2CAPChannel *channel, NSInteger result) {
            IMLAVRCPVolume *self = weak;
            [self trace:@"avrcp_classic_callback" fields:@{@"psm":@(channel.PSM),@"result":@(result)}];
            if (self && !result && channel.PSM == 25 && self.onClassicAudio) {
                NSString *address = weakPeer.addressString;
                void (^acceptAudio)(void) = ^{ if (!self.closing) self.onClassicAudio(channel, address); };
                if (NSThread.isMainThread) acceptAudio(); else dispatch_async(dispatch_get_main_queue(), acceptAudio);
            } else if (self && !result && channel.PSM == 23) {
                void (^accept)(void) = ^{
                    IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:weakPeer.addressString];
                    if (!device.isPaired) { [self trace:@"avrcp_unpaired_rejected" fields:@{@"has_peer":@(weakPeer != nil),@"address_length":@(weakPeer.addressString.length)}]; [channel.inputStream close]; [channel.outputStream close]; return; }
                    [self acceptClassic:channel];
                };
                if (NSThread.isMainThread) accept(); else dispatch_async(dispatch_get_main_queue(), accept);
            } else if (previous) previous(channel,result);
        } copy];
        [self.channelHooks setObject:hook forKey:peer]; return hook;
    }
}
- (void)installClassicHooks {
    if (self.manager) return;
    // The Ventura IOBluetooth bridge replaces each peer callback during SDP
    // discovery. Wrap its setter within this receiver process so that volume
    // sockets cannot land in the gap. All other sockets retain the bridge's
    // latest callback. Restore the original implementation on shutdown.
    Class peerClass = NSClassFromString(@"CBClassicPeer");
    callbackSetter = class_getInstanceMethod(peerClass, @selector(setConnectL2CAPCallback:));
    if (!callbackSetter || method_getNumberOfArguments(callbackSetter) != 3 || callbackOwner) return;
    self.previousChannels = [NSMapTable weakToStrongObjectsMapTable];
    self.channelHooks = [NSMapTable weakToStrongObjectsMapTable];
    previousSetter = method_getImplementation(callbackSetter); callbackOwner = self;
    method_setImplementation(callbackSetter, (IMP)setVolumeCallback);
    Class<IMLVolumeCoordinator> cls = NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator");
    self.manager = [cls sharedInstance].classicManager;
    self.previousConnect = self.manager.connectCallback;
    void (^previous)(id<IMLVolumePeer>, NSInteger) = self.previousConnect;
    __weak IMLAVRCPVolume *weak = self;
    self.connectHook = ^(id<IMLVolumePeer> peer, NSInteger result) {
        if (previous) previous(peer,result);
        if (!result && weak) peer.connectL2CAPCallback = peer.connectL2CAPCallback;
    };
    self.manager.connectCallback = self.connectHook;
    [self.manager retrievePairedPeersWithOptions:nil];
    [self.manager forEachClassicPeer:^(id<IMLVolumePeer> peer) { peer.connectL2CAPCallback = peer.connectL2CAPCallback; }];
}
- (void)pruneClosedSessions {
    for (IMLAVRCPVolume *session in [self.sessions copy]) {
        if (session.closing || !session.classicChannel || session.classicChannel.inputStream.streamStatus == NSStreamStatusClosed || session.classicChannel.inputStream.streamStatus == NSStreamStatusError) {
            [session close]; [self.sessions removeObject:session];
        }
    }
}
- (void)acceptClassic:(CBL2CAPChannel *)channel {
    // A Mac's native controller and a diagnostic control client can open
    // separate channels. Bound simultaneous sessions and give each its own label.
    if (self.closing) { [channel.inputStream close]; [channel.outputStream close]; return; }
    [self pruneClosedSessions];
    if (self.sessions.count >= 3) { [channel.inputStream close]; [channel.outputStream close]; return; }
    IMLAVRCPVolume *session = [[IMLAVRCPVolume alloc] initWithVolumes:self.volumes];
    session.classicChannel = channel; session.incoming = [NSMutableData new]; session.pending = [NSMutableData new];
    [self.sessions addObject:session];
    for (NSStream *stream in @[channel.inputStream,channel.outputStream]) {
        stream.delegate = session; [stream scheduleInRunLoop:NSRunLoop.mainRunLoop forMode:NSDefaultRunLoopMode]; [stream open];
    }
    [self trace:@"avrcp_connected" fields:@{@"transport":@"classic"}];
}
- (void)connectToSource:(NSString *)address {
    // The audio source need not initiate AVCTP. Open the control transport
    // after AVDTP OPEN rather than waiting indefinitely for the phone.
    [self pruneClosedSessions];
    if (self.closing || self.channel || self.sessions.count || !address.length || NSDate.date.timeIntervalSince1970 < self.nextConnectAttempt) return;
    IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:address];
    if (!device.isPaired || !device.isConnected) return;
    self.nextConnectAttempt = NSDate.date.timeIntervalSince1970 + 5;
    IOBluetoothL2CAPChannel *channel = nil;
    IOReturn status = [device openL2CAPChannelAsync:&channel withPSM:23 delegate:self];
    if (!status) self.channel = channel;
    [self trace:@"avrcp_connect_requested" fields:@{@"status":@(status)}];
}
- (void)closeLegacyChannel:(IOBluetoothL2CAPChannel *)channel reason:(NSString *)reason {
    if (!channel) return;
    [self trace:@"avrcp_close_requested" fields:@{@"cid":@(channel.localChannelID),
        @"remote_cid":@(channel.remoteChannelID), @"psm":@(channel.PSM), @"reason":reason}];
    [channel closeChannel];
}
- (void)l2capChannelOpenComplete:(IOBluetoothL2CAPChannel *)channel status:(IOReturn)status {
    [self trace:@"avrcp_connect_complete" fields:@{@"status":@(status),@"psm":@(channel.PSM),@"cid":@(channel.localChannelID)}];
    if (channel && channel.PSM != 23) {
        [self trace:@"avrcp_misrouted_open" fields:@{@"psm":@(channel.PSM)}];
        // Another audio channel can arrive through the bridge's shared callback.
        // Never claim it or close the phone's audio transport here.
        if (self.channel == channel) self.channel = nil;
        return;
    }
    if (status) {
        [channel setDelegate:nil]; [self closeLegacyChannel:channel reason:@"open_failed"];
        if (self.channel == channel) self.channel = nil;
        return;
    }
    self.channel = channel; self.notificationLabel = -1;
    [self trace:@"avrcp_connected" fields:@{@"transport":@"outgoing"}];
}
- (void)flush {
    while (self.pending.length && self.classicChannel.outputStream.hasSpaceAvailable) {
        NSInteger count = [self.classicChannel.outputStream write:self.pending.bytes maxLength:self.pending.length];
        if (count <= 0) break;
        [self.pending replaceBytesInRange:NSMakeRange(0,(NSUInteger)count) withBytes:NULL length:0];
    }
}
- (void)stream:(NSStream *)stream handleEvent:(NSStreamEvent)event {
    [self trace:@"avrcp_stream_event" fields:@{@"code":@(event),@"input":@(stream == self.classicChannel.inputStream)}];
    if (event == NSStreamEventHasSpaceAvailable) { [self flush]; return; }
    if (event == NSStreamEventEndEncountered || event == NSStreamEventErrorOccurred) {
        [self trace:@"avrcp_disconnected" fields:@{@"stream_event":@(event),@"error_code":@(stream.streamError.code),@"error_domain":stream.streamError.domain ?: @""}]; [self close]; return;
    }
    if (event != NSStreamEventHasBytesAvailable || stream != self.classicChannel.inputStream) return;
    uint8_t bytes[512]; NSInteger count = [self.classicChannel.inputStream read:bytes maxLength:sizeof(bytes)];
    if (count <= 0) return;
    [self trace:@"avrcp_received" fields:@{@"bytes":@(count)}];
    [self.incoming appendBytes:bytes length:(NSUInteger)count];
    if (self.incoming.length > 1024) { [self close]; return; }
    while (self.incoming.length >= 6) {
        const uint8_t *p = self.incoming.bytes; size_t size = 0;
        if ((p[0]&15) || p[1] != 0x11 || p[2] != 0x0e) { [self.incoming setLength:0]; break; }
        if (p[5] == 0) {
            if (self.incoming.length < 13) break;
            size = 13+((size_t)p[11]<<8)+p[12];
        } else if (p[5] == 0x30 || p[5] == 0x31) size = 11;
        else { [self.incoming setLength:0]; break; }
        if (size > 512) { [self close]; return; }
        if (self.incoming.length < size) break;
        [self process:[self.incoming subdataWithRange:NSMakeRange(0,size)]];
        [self.incoming replaceBytesInRange:NSMakeRange(0,size) withBytes:NULL length:0];
    }
}
- (void)opened:(IOBluetoothUserNotification *)notification channel:(IOBluetoothL2CAPChannel *)channel {
    (void)notification;
    if (!channel.device.isPaired || self.channel) { [self trace:@"avrcp_rejected" fields:@{@"paired":@(channel.device.isPaired),@"busy":@(self.channel != nil)}]; [self closeLegacyChannel:channel reason:@"incoming_rejected"]; return; }
    self.channel = channel; self.notificationLabel = -1; [channel setDelegate:self];
    [self trace:@"avrcp_connected" fields:@{}];
}
- (void)send:(NSData *)data {
    if (self.testReplies) { [self.testReplies addObject:data]; return; }
    if (self.classicChannel) {
        if (self.pending.length+data.length > 4096) { [self close]; return; }
        [self.pending appendData:data]; [self flush]; return;
    }
    if (!self.channel || data.length > self.channel.outgoingMTU) return;
    IOReturn status = [self.channel writeSync:(void *)data.bytes length:(UInt16)data.length];
    if (status) [self trace:@"avrcp_write_failed" fields:@{@"status":@(status)}];
}
- (void)reply:(uint8_t)label code:(uint8_t)code pdu:(uint8_t)pdu parameters:(NSData *)parameters {
    [self trace:@"avrcp_reply" fields:@{@"label":@(label),@"code":@(code),@"pdu":@(pdu),@"parameter_bytes":@(parameters.length)}];
    uint8_t header[] = {(uint8_t)((label<<4)|2),0x11,0x0e,code,0x48,0,0,0x19,0x58,pdu,0,(uint8_t)(parameters.length>>8),(uint8_t)parameters.length};
    NSMutableData *data = [NSMutableData dataWithBytes:header length:sizeof(header)]; [data appendData:parameters]; [self send:data];
}
- (void)volumeChanged:(uint8_t)volume {
    if (self.closing) return;
    if (volume == self.lastVolume) return;
    self.lastVolume = volume;
    if (self.notificationLabel < 0) return;
    uint8_t params[] = {0x0d,volume}; uint8_t label = (uint8_t)self.notificationLabel;
    self.notificationLabel = -1;
    [self reply:label code:0x0d pdu:0x31 parameters:[NSData dataWithBytes:params length:2]];
    [self trace:@"avrcp_local_volume" fields:@{@"volume":@(volume)}];
}
- (void)process:(NSData *)data {
    const uint8_t *p = data.bytes; size_t n = data.length;
    // Ignore fragmented packets, responses and other profile IDs.
    if (n < 6 || n > 512 || (p[0]&15) || p[1] != 0x11 || p[2] != 0x0e) return;
    uint8_t label = p[0]>>4;
    [self trace:@"avrcp_command" fields:@{@"label":@(label), @"ctype":@(p[3]), @"opcode":@(p[5]),
        @"pdu":@(n >= 13 && p[5] == 0 ? p[9] : -1), @"bytes":@(n)}];
    if (p[5] == 0x30 && n == 11 && p[3] == 1) {
        // AV/C UNIT INFO, used by some controllers before vendor commands.
        uint8_t response[] = {(uint8_t)((label<<4)|2),0x11,0x0e,0x0c,0xff,0x30,7,0x48,0,0x19,0x58};
        [self send:[NSData dataWithBytes:response length:sizeof(response)]]; return;
    }
    if (p[5] == 0x31 && n == 11 && p[3] == 1) {
        uint8_t response[] = {(uint8_t)((label<<4)|2),0x11,0x0e,0x0c,0xff,0x31,7,0x48,0xff,0xff,0xff};
        [self send:[NSData dataWithBytes:response length:sizeof(response)]]; return;
    }
    if (p[5] != 0 || n < 13 || p[4] != 0x48 || p[6] || p[7] != 0x19 || p[8] != 0x58 || p[10]
        || (((size_t)p[11]<<8)|p[12]) != n-13) return;
    uint8_t pdu = p[9], error = 0; NSData *params = nil; uint8_t code = 0x0c;
    if (pdu == 0x10 && p[3] == 1 && n == 14) {
        if (p[13] == 3) { uint8_t b[] = {3,1,0x0d}; params = [NSData dataWithBytes:b length:3]; }
        else if (p[13] == 2) { uint8_t b[] = {2,1,0,0x19,0x58}; params = [NSData dataWithBytes:b length:5]; }
        else error = 1;
    } else if (pdu == 0x50 && p[3] == 0 && n == 14 && !(p[13]&0x80)) {
        if (!self.writeVolume(p[13])) error = 3;
        else {
            uint8_t volume = self.readVolume(); self.lastVolume = volume;
            params = [NSData dataWithBytes:&volume length:1]; code = 9;
            [self trace:@"avrcp_remote_volume" fields:@{@"volume":@(volume)}];
        }
    } else if (pdu == 0x31 && p[3] == 3 && n == 18 && p[13] == 0x0d) {
        self.notificationLabel = label; self.lastVolume = self.readVolume();
        uint8_t b[] = {0x0d,self.lastVolume}; params = [NSData dataWithBytes:b length:2]; code = 0x0f;
    } else error = pdu == 0x10 || pdu == 0x50 || pdu == 0x31 ? 1 : 0;
    if (!params) { params = [NSData dataWithBytes:&error length:1]; code = 0x0a; }
    [self reply:label code:code pdu:pdu parameters:params];
}
- (void)l2capChannelData:(IOBluetoothL2CAPChannel *)channel data:(void *)data length:(size_t)length {
    if (channel == self.channel) [self process:[NSData dataWithBytes:data length:length]];
}
- (void)l2capChannelClosed:(IOBluetoothL2CAPChannel *)channel {
    if (channel == self.channel) { [channel setDelegate:nil]; self.channel = nil; self.notificationLabel = -1; [self trace:@"avrcp_disconnected" fields:@{}]; }
}
- (void)close {
    if (!self.closing) [self trace:@"avrcp_local_close" fields:@{}];
    self.closing = YES; self.notificationLabel = -1;
    if (self.manager) {
        callbackOwner = nil;
        if (method_getImplementation(callbackSetter) == (IMP)setVolumeCallback) method_setImplementation(callbackSetter, previousSetter);
        if (self.manager.connectCallback == self.connectHook) self.manager.connectCallback = self.previousConnect;
        for (id<IMLVolumePeer> peer in self.channelHooks) {
            if (peer.connectL2CAPCallback == [self.channelHooks objectForKey:peer]) {
                id original = [self.previousChannels objectForKey:peer];
                peer.connectL2CAPCallback = original == NSNull.null ? nil : original;
            }
        }
        self.manager = nil; self.connectHook = nil; self.previousConnect = nil;
        self.previousChannels = nil; self.channelHooks = nil;
    }
    for (IMLAVRCPVolume *session in [self.sessions copy]) [session close]; [self.sessions removeAllObjects];
    if (self.classicChannel) [self trace:@"avrcp_stream_close_requested" fields:@{@"psm":@(self.classicChannel.PSM)}];
    for (NSStream *stream in @[self.classicChannel.inputStream ?: (id)NSNull.null,self.classicChannel.outputStream ?: (id)NSNull.null]) {
        if ((id)stream == NSNull.null) continue;
        stream.delegate = nil; [stream close]; [stream removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSDefaultRunLoopMode];
    }
    self.classicChannel = nil; self.incoming = nil; self.pending = nil;
    [self.notification unregister]; self.notification = nil;
    [self.channel setDelegate:nil]; [self closeLegacyChannel:self.channel reason:@"session_cleanup"]; self.channel = nil;
    if (self.record) { [self.record removeServiceRecord]; self.record = nil; self.volumes.onVolumeChanged = nil; }
}
+ (BOOL)runProtocolSelfTest {
    IMLAVRCPVolume *test = [[self alloc] initWithVolumes:nil]; test.testReplies = [NSMutableArray new];
    __block uint8_t level = 44; test.readVolume = ^uint8_t { return level; };
    test.writeVolume = ^BOOL(uint8_t value) { level = value; return YES; };
    uint8_t set[] = {0x70,0x11,0x0e,0,0x48,0,0,0x19,0x58,0x50,0,0,1,63};
    for (size_t i=0; i<sizeof(set); ++i) [test process:[NSData dataWithBytes:set length:i]];
    if (test.testReplies.count) return NO;
    [test process:[NSData dataWithBytes:set length:sizeof(set)]];
    const uint8_t *reply = test.testReplies.lastObject.bytes;
    if (test.testReplies.count != 1 || level != 63 || reply[0] != 0x72 || reply[3] != 9 || reply[13] != 63) return NO;
    uint8_t reg[] = {0x20,0x11,0x0e,3,0x48,0,0,0x19,0x58,0x31,0,0,5,0x0d,0,0,0,0};
    [test process:[NSData dataWithBytes:reg length:sizeof(reg)]];
    reply = test.testReplies.lastObject.bytes;
    if (reply[3] != 0x0f || reply[14] != 63) return NO;
    [test volumeChanged:63]; if (test.testReplies.count != 2) return NO;
    [test volumeChanged:32]; reply = test.testReplies.lastObject.bytes;
    if (test.testReplies.count != 3 || reply[0] != 0x22 || reply[3] != 0x0d || reply[14] != 32) return NO;
    [test volumeChanged:31]; if (test.testReplies.count != 3) return NO;
    set[13] = 255; [test process:[NSData dataWithBytes:set length:sizeof(set)]];
    reply = test.testReplies.lastObject.bytes;
    if (level != 63 || reply[3] != 0x0a) return NO;
    // A disconnected classic session must not block the next outgoing connection
    // or emit a notification using a label from its previous phone connection.
    IMLAVRCPVolume *owner = [[self alloc] initWithVolumes:nil];
    owner.sessions = [NSMutableArray arrayWithObject:test];
    [test close]; [owner pruneClosedSessions];
    NSUInteger replies = test.testReplies.count;
    [test volumeChanged:88];
    return owner.sessions.count == 0 && test.notificationLabel == -1 && test.testReplies.count == replies;
}
- (void)dealloc { [self close]; }
@end
