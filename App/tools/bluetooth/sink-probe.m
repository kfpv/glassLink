// Standalone built-in-radio experiment. No persistent SDP records.
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <signal.h>
#import <sys/stat.h>
#import <objc/runtime.h>
#import "SBCSink.h"
#import "LivePCMPlayback.h"
#import "AVRCPVolume.h"
#import "ReceiverVolumeModes.h"
extern int IOBluetoothPreferenceGetDiscoverableState(void);
extern void IOBluetoothPreferenceSetDiscoverableState(int state);
@protocol IMLServiceManager
@property(readonly) NSInteger state;
@property(readonly) BOOL discoverable;
- (void)addService:(CBUUID *)uuid;
- (void)removeService:(CBUUID *)uuid;
- (void)setServiceAddedHandler:(void (^)(NSData *, NSInteger))callback;
- (id)getLocalSDPDatabase;
- (NSArray *)retrievePairedPeersWithOptions:(NSDictionary *)options;
- (void)connectPeer:(id)peer options:(NSDictionary *)options;
@end
@protocol IMLSourcePeer
@property(readonly) NSInteger state;
@end
@protocol IMLServiceCoordinator
+ (id<IMLServiceCoordinator>)sharedInstance;
@property(readonly) id<IMLServiceManager> classicManager;
- (id<IMLSourcePeer>)peerForAddressString:(NSString *)address;
@end

static volatile sig_atomic_t stopped;
static void stop(int sig) { (void)sig; stopped = 1; }
static void event(NSString *name, NSDictionary *fields) {
  NSMutableDictionary *row = [fields mutableCopy]; row[@"event"] = name;
  row[@"time"] = @([[NSDate date] timeIntervalSince1970]);
  row[@"pid"] = @(NSProcessInfo.processInfo.processIdentifier); row[@"uptime"] = @(NSProcessInfo.processInfo.systemUptime);
  NSData *json = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil];
  puts([[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String); fflush(stdout);
}
static NSData *uuid16(uint16_t value) {
  // Equivalent full Bluetooth-base UUID. Ventura's SDP publication preflight
  // crashes bluetoothd when short service UUIDs reach its local search path.
  uint8_t bytes[] = {0, 0, value >> 8, value & 255, 0, 0, 0x10, 0,
    0x80, 0, 0, 0x80, 0x5f, 0x9b, 0x34, 0xfb};
  return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}
static NSData *shortUUID(uint16_t value) { uint8_t bytes[] = {value >> 8, value & 255}; return [NSData dataWithBytes:bytes length:2]; }
static NSDictionary *sdpUInt16(uint16_t value) { return @{@"DataElementType": @1, @"DataElementSize": @2, @"DataElementValue": @(value)}; }

@interface SinkProbe : NSObject <IOBluetoothL2CAPChannelDelegate>
@property IOBluetoothSDPServiceRecord *service;
@property IOBluetoothUserNotification *notification;
@property IOBluetoothUserNotification *nativeNotification;
@property NSMutableArray<IOBluetoothL2CAPChannel *> *channels;
@property IOBluetoothL2CAPChannel *signaling;
@property IMLSBCSink *audioSink;
@property IOBluetoothL2CAPChannel *outgoing;
@end
@implementation SinkProbe
- (void)l2capChannelOpenComplete:(IOBluetoothL2CAPChannel *)channel status:(IOReturn)status {
  event(@"source_connect_complete", @{@"status": @(status), @"channel": @(channel != nil)});
  if (status == 0 && channel) [self.audioSink opened:channel];
}
- (void)opened:(IOBluetoothUserNotification *)notification channel:(IOBluetoothL2CAPChannel *)channel {
  (void)notification;
  if (self.audioSink) { [self.audioSink opened:channel]; return; }
  [self.channels addObject:channel]; [channel setDelegate:self];
  if (!self.signaling) self.signaling = channel;
  event(@"channel_open", @{@"psm": @(channel.PSM), @"incoming": @([channel isIncoming]), @"mtu": @(channel.incomingMTU)});
}
- (void)l2capChannelData:(IOBluetoothL2CAPChannel *)channel data:(void *)data length:(size_t)length {
  (void)channel;
  const uint8_t *b = data;
  // Only log protocol header fields, never media bytes or Bluetooth addresses.
  event(@"packet", @{@"length": @(length), @"packet_type": @(length ? (b[0] >> 2) & 3 : -1),
    @"message_type": @(length ? b[0] & 3 : -1), @"signal": @(length > 1 ? b[1] & 63 : -1)});
  if (channel != self.signaling || length < 2 || (b[0] & 15) != 0) return;
  // Discovery/capability probe only. Reject configuration until a playback
  // backend is available, rather than pretending silent audio is a speaker.
  uint8_t signal = b[1] & 63;
  uint8_t reply[16] = {(b[0] & 0xf0) | 2, signal}; size_t size = 2;
  if (signal == 1 && length == 2) { reply[size++] = 1 << 2; reply[size++] = 1 << 3; }
  else if ((signal == 2 || signal == 12) && length == 3 && b[2] == (1 << 2)) {
    const uint8_t caps[] = {1, 0, 7, 6, 0, 0, 0x33, 0x15, 2, 53};
    memcpy(reply+size, caps, sizeof(caps)); size += sizeof(caps);
  } else {
    reply[0] = (b[0] & 0xf0) | 3;
    if (signal == 3 || signal == 5) reply[size++] = 7;
    reply[size++] = 0x31; // BAD_STATE: this probe has no playback backend yet.
  }
  IOReturn result = [channel writeSync:reply length:(UInt16)size];
  event(@"response", @{@"signal": @(signal), @"message_type": @(reply[0] & 3), @"status": @(result)});
}
- (void)l2capChannelClosed:(IOBluetoothL2CAPChannel *)channel {
  event(@"channel_closed", @{}); [self.channels removeObject:channel];
  if (channel == self.signaling) self.signaling = nil;
}
@end

// The Classic link can be up before bluetoothd learns the Audio Source
// UUID-to-PSM mapping it needs to route an incoming AVDTP channel.
static BluetoothL2CAPPSM audioSourcePSM(IOBluetoothDevice *device) {
  IOBluetoothSDPServiceRecord *record = [device getServiceRecordForUUID:[IOBluetoothSDPUUID uuid16:0x110a]];
  BluetoothL2CAPPSM psm = 0;
  return record && [record getL2CAPPSM:&psm] == 0 ? psm : 0;
}

int main(void) { @autoreleasepool {
  NSArray<NSString *> *args = [[NSProcessInfo processInfo] arguments];
  if ([args containsObject:@"--pcm-buffer-selftest"]) { BOOL passed = [IMLLivePCMPlayback runBufferSelfTest]; event(@"pcm_buffer_selftest", @{@"passed":@(passed)}); return passed ? 0 : 5; }
  if ([args containsObject:@"--playback-selftest"]) return [[IMLSBCSink new] runGeneratedSelfTest] ? 0 : 5;
  if ([args containsObject:@"--api-info"]) {
    // Read runtime metadata only; do not construct or call private objects.
    for (NSString *name in @[@"CBClassicManager", @"CBController", @"CBManager"]) {
      Class cls = NSClassFromString(name); unsigned count = 0;
      Method *methods = class_copyMethodList(cls, &count);
      NSMutableArray *names = [NSMutableArray new];
      for (unsigned i = 0; i < count; i++) {
        NSString *selector = NSStringFromSelector(method_getName(methods[i]));
        if ([selector rangeOfString:@"audio" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [selector rangeOfString:@"service" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [selector rangeOfString:@"l2cap" options:NSCaseInsensitiveSearch].location != NSNotFound)
          [names addObject:selector];
      }
      free(methods); event(@"api_metadata", @{@"class": name, @"present": @(cls != Nil), @"selectors": names});
    }
    return 0;
  }
  if ([args containsObject:@"--avrcp-selftest"]) {
    BOOL passed = [IMLAVRCPVolume runProtocolSelfTest]; event(@"avrcp_selftest", @{@"passed":@(passed)}); return passed ? 0 : 1;
  }
  if ([args containsObject:@"--help"]) {
    puts("sink-probe [--publish | --listen-only] [--psm N] [--speaker-class] [--discoverable] [--seconds N] [--receive-audio] [--prime-source ADDRESS] [--connect-source ADDRESS] [--register-classic-service] [--avrcp] [--prime-paired]\n"
      "sink-probe --validate [--psm N] | --api-info\n"
      "sink-probe --playback-selftest | --avrcp-selftest\n"
      "Default: inspect controller only. --receive-audio enables SBC and built-in speaker playback.\n"
      "--connect-source is an experimental outgoing signaling attempt to an already paired source.\n"
      "Native A2DP must first be disabled temporarily with the root diagnostic helper."); return 0;
  }
  double seconds = 30;
  NSUInteger index = [args indexOfObject:@"--seconds"];
  if (index != NSNotFound && index+1 < args.count) seconds = [args[index+1] doubleValue];
  if (!(seconds > 0 && seconds <= 86400)) return 2;
  uint16_t requestedPSM = 25;
  index = [args indexOfObject:@"--psm"];
  if (index != NSNotFound && index+1 < args.count) requestedPSM = (uint16_t)strtoul(args[index+1].UTF8String, NULL, 0);
  if (!(requestedPSM & 1) || (requestedPSM & 0x100)) return 2;
  BOOL audio = [args containsObject:@"--receive-audio"];
  if (audio && (requestedPSM != 25 || ![args containsObject:@"--publish"])) return 2;
  NSString *sourceAddress = nil;
  index = [args indexOfObject:@"--connect-source"];
  if (index != NSNotFound) {
    if (!audio || index+1 >= args.count) return 2;
    sourceAddress = args[index+1];
  }
  NSString *primeAddress = nil;
  index = [args indexOfObject:@"--prime-source"];
  if (index != NSNotFound) {
    if (!audio || index+1 >= args.count || sourceAddress) return 2;
    primeAddress = args[index+1];
  }
  NSDictionary *record = @{
    @"0001 - ServiceClassIDList": @[uuid16(0x110B)],
    @"0004 - ProtocolDescriptorList": @[@[shortUUID(0x0100), sdpUInt16(requestedPSM)], @[shortUUID(0x0019), sdpUInt16(0x0103)]],
    @"0005 - BrowseGroupList": @[shortUUID(0x1002)],
    @"0009 - BluetoothProfileDescriptorList": @[@[shortUUID(0x110D), sdpUInt16(0x0103)]],
    @"0100 - ServiceName": @"glassLink Speakers Prototype",
    @"0311 - SupportedFeatures": sdpUInt16(1),
    @"LocalAttributes": @{@"Persistent": @NO}
  };
  if ([args containsObject:@"--validate"]) {
    NSMutableDictionary *attributes = [NSMutableDictionary new];
    for (NSString *key in record) {
      if ([key isEqualToString:@"LocalAttributes"]) continue;
      unsigned int attribute = 0; [[NSScanner scannerWithString:key] scanHexInt:&attribute];
      IOBluetoothSDPDataElement *element = [IOBluetoothSDPDataElement withElementValue:record[key]];
      if (!element) { event(@"invalid_element", @{@"key": key}); return 5; }
      attributes[@(attribute)] = element;
    }
    IOBluetoothSDPServiceRecord *parsed = [IOBluetoothSDPServiceRecord withServiceDictionary:attributes device:nil];
    BluetoothL2CAPPSM parsedPSM = 0;
    IOReturn result = [parsed getL2CAPPSM:&parsedPSM];
    IOBluetoothSDPDataElement *classes = [parsed getAttributeDataElement:1];
    IOBluetoothSDPDataElement *first = classes.getArrayValue.firstObject;
    BOOL valid = parsed && result == 0 && parsedPSM == requestedPSM && [parsed matchesUUID16:0x110B]
      && first.getSize == 16 && [parsed.getServiceName isEqualToString:@"glassLink Speakers Prototype"];
    event(@"record_validated", @{@"valid": @(valid), @"psm": @(parsedPSM), @"uuid_bytes": @(first.getSize)});
    return valid ? 0 : 5;
  }
  IOBluetoothHostController *controller = [IOBluetoothHostController defaultController];
  if ([args containsObject:@"--publish"]) {
    NSDate *ready = [NSDate dateWithTimeIntervalSinceNow:10];
    while ((!controller || controller.powerState != kBluetoothHCIPowerStateON) && ready.timeIntervalSinceNow > 0) {
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.1]];
      controller = [IOBluetoothHostController defaultController];
    }
  }
  if (!controller || controller.powerState != kBluetoothHCIPowerStateON) { event(@"controller_unavailable", @{}); return 3; }
  event(@"controller", @{@"name": controller.nameAsString ?: @"", @"powered": @(controller.powerState), @"class": @([controller classOfDevice])});
  if (![args containsObject:@"--publish"] && ![args containsObject:@"--listen-only"]) return 0;
  if (!primeAddress && [args containsObject:@"--prime-paired"]) {
    NSURL *sourceURL = [NSFileManager.defaultManager.homeDirectoryForCurrentUser URLByAppendingPathComponent:@"Library/Application Support/glassLink/bluetooth-source.json"];
    NSData *sourceData = [NSData dataWithContentsOfURL:sourceURL];
    id source = sourceData ? [NSJSONSerialization JSONObjectWithData:sourceData options:0 error:nil] : nil;
    NSString *last = [source isKindOfClass:NSDictionary.class] && [source[@"address"] isKindOfClass:NSString.class] ? source[@"address"] : nil;
    if (last.length == 17 && [IOBluetoothDevice deviceWithAddressString:last].isPaired) primeAddress = last;
    NSArray *paired = IOBluetoothDevice.pairedDevices;
    for (IOBluetoothDevice *device in paired) {
      if (!primeAddress && (device.classOfDevice >> 8 & 31) == 2) { primeAddress = device.addressString; break; }
    }
    if (!primeAddress) for (IOBluetoothDevice *device in paired) {
      if ([device getServiceRecordForUUID:[IOBluetoothSDPUUID uuid16:0x110A]]) { primeAddress = device.addressString; break; }
    }
  }
  SinkProbe *probe = [SinkProbe new]; probe.channels = [NSMutableArray new];
  IMLReceiverVolumeModes *volumeModes = [IMLReceiverVolumeModes new];
  IMLAVRCPVolume *remoteVolume = nil;
  if ([args containsObject:@"--avrcp"]) {
    remoteVolume = [[IMLAVRCPVolume alloc] initWithVolumes:volumeModes];
    if (![remoteVolume publish]) { event(@"avrcp_publish_failed", @{}); return 6; }
  }
  __block NSString *activeSource = nil;
  if (audio) {
    probe.audioSink = [IMLSBCSink new];
    probe.audioSink.beginSession = ^BOOL(NSString *address) {
      if ([@[@"glasslink", @"casting"] containsObject:IMLReceiverVolumeModeState()[@"active"]]) return NO;
      NSDictionary *result = [volumeModes startBluetooth];
      event(@"bluetooth_volume_mode", result);
      if (!result[@"error"]) { activeSource = address; }
      if (!result[@"error"] && address.length) {
        NSURL *url = [NSFileManager.defaultManager.homeDirectoryForCurrentUser URLByAppendingPathComponent:@"Library/Application Support/glassLink/bluetooth-source.json"];
        NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"address":address} options:0 error:nil];
        if ([data writeToURL:url options:NSDataWritingAtomic error:nil]) chmod(url.fileSystemRepresentation,0600);
      }
      return result[@"error"] == nil;
    };
    probe.audioSink.endSession = ^{ activeSource = nil; [volumeModes stopBluetooth]; };
  }
  BluetoothL2CAPPSM psm = requestedPSM; IOReturn status = 0;
  if ([args containsObject:@"--publish"]) {
    probe.service = [IOBluetoothSDPServiceRecord publishedServiceRecordWithDictionary:record];
    if (!probe.service) { event(@"publish_failed", @{}); return 4; }
    status = [probe.service getL2CAPPSM:&psm];
  }
  event(probe.service ? @"service_published" : @"listen_only", @{@"requested_psm": @(requestedPSM), @"assigned_psm": @(psm), @"status": @(status), @"standard_psm": @(psm == 25)});
  probe.notification = [IOBluetoothL2CAPChannel registerForChannelOpenNotifications:probe selector:@selector(opened:channel:) withPSM:psm direction:kIOBluetoothUserNotificationChannelDirectionIncoming];
  event(@"listener", @{@"registered": @(probe.notification != nil)});
  Class<IMLServiceCoordinator> coordinatorClass = NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator");
  id<IMLServiceManager> serviceManager = [coordinatorClass sharedInstance].classicManager;
  NSDate *managerDeadline = [NSDate dateWithTimeIntervalSinceNow:3];
  while (serviceManager && serviceManager.state != CBManagerStatePoweredOn && managerDeadline.timeIntervalSinceNow > 0)
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
  CBUUID *classicUUID = nil;
  if ([args containsObject:@"--register-classic-service"]) {
    Class<IMLServiceCoordinator> cls = NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator");
    serviceManager = [cls sharedInstance].classicManager;
    classicUUID = [CBUUID UUIDWithData:uuid16(0x110B)];
    [serviceManager setServiceAddedHandler:^(NSData *uuid, NSInteger result) {
      event(@"classic_service_registered", @{@"status": @(result), @"uuid_bytes": @(uuid.length)});
    }];
    [serviceManager addService:classicUUID];
    event(@"classic_service_requested", @{});
  }
  if (psm != 25) {
    probe.nativeNotification = [IOBluetoothL2CAPChannel registerForChannelOpenNotifications:probe selector:@selector(opened:channel:) withPSM:25 direction:kIOBluetoothUserNotificationChannelDirectionIncoming];
    event(@"native_port_listener", @{@"registered": @(probe.nativeNotification != nil)});
  }
  BluetoothClassOfDevice original = [controller classOfDevice];
  BOOL changeClass = [args containsObject:@"--speaker-class"];
  if (changeClass) event(@"speaker_class", @{@"status": @([controller setClassOfDevice:0x240414 forTimeInterval:120])});
  BOOL discoverable = [args containsObject:@"--discoverable"];
  // Ventura's legacy preference getter can stay zero after the daemon turns
  // discovery on. Use the live Classic manager state for verification/restore.
  int previousDiscoverable = serviceManager ? serviceManager.discoverable : IOBluetoothPreferenceGetDiscoverableState();
  if (discoverable) {
    IOBluetoothPreferenceSetDiscoverableState(1); event(@"discoverable_requested", @{@"previous": @(previousDiscoverable)});
    NSDate *ready = [NSDate dateWithTimeIntervalSinceNow:2];
    while (!(serviceManager ? serviceManager.discoverable : IOBluetoothPreferenceGetDiscoverableState()) && ready.timeIntervalSinceNow > 0)
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
  }
  signal(SIGINT, stop); signal(SIGTERM, stop);
  IOBluetoothDevice *primeDevice = nil;
  id<IMLSourcePeer> primePeer = nil;
  if (remoteVolume && audio && !sourceAddress) {
    IMLSBCSink *sink = probe.audioSink;
    remoteVolume.onClassicAudio = ^(CBL2CAPChannel *channel, NSString *address) {
      [sink openedClassic:channel address:address];
    };
  }
  [remoteVolume installClassicHooks];
  NSDate *primeDeadline = nil;
  BOOL primeResolved = !primeAddress;
  NSMutableDictionary<NSString *,NSDate *> *sourceAttempts = [NSMutableDictionary new];
  NSDate *nextPairScan = [NSDate dateWithTimeIntervalSinceNow:5];
  if (primeAddress) {
    sourceAttempts[primeAddress] = NSDate.date;
    primeDevice = [IOBluetoothDevice deviceWithAddressString:primeAddress];
    if (!primeDevice.isPaired) { event(@"source_not_paired", @{}); stopped = 1; }
    else {
      Class<IMLServiceCoordinator> cls = NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator");
      id<IMLServiceCoordinator> coordinator = [cls sharedInstance];
      serviceManager = coordinator.classicManager;
      [serviceManager retrievePairedPeersWithOptions:nil];
      primePeer = [coordinator peerForAddressString:[[primeAddress stringByReplacingOccurrencesOfString:@"-" withString:@":"] uppercaseString]];
      if (primePeer) {
        [serviceManager connectPeer:primePeer options:@{@"kCBOptionServicesKey": @[[CBUUID UUIDWithString:@"110A"]]}];
        primeDeadline = [NSDate dateWithTimeIntervalSinceNow:30];
        event(@"source_discovery_requested", @{});
      } else { event(@"source_peer_unavailable", @{}); primeResolved = YES; }
    }
  }
  if (sourceAddress) {
    IOBluetoothDevice *source = [IOBluetoothDevice deviceWithAddressString:sourceAddress];
    if (!source.isPaired) { event(@"source_not_paired", @{}); stopped = 1; }
    else {
      IOBluetoothL2CAPChannel *channel = nil;
      IOReturn result = [source openL2CAPChannelAsync:&channel withPSM:25 delegate:probe];
      probe.outgoing = channel;
      event(@"source_connect_requested", @{@"status": @(result), @"channel": @(channel != nil)});
    }
  }
  [remoteVolume installClassicHooks];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
  event(@"receiver_ready", @{@"expires_at": @(deadline.timeIntervalSince1970),
    @"discoverable": @(serviceManager ? serviceManager.discoverable : IOBluetoothPreferenceGetDiscoverableState())});
  NSDate *nextClass = [NSDate dateWithTimeIntervalSinceNow:90];
  NSDate *nextStats = [NSDate dateWithTimeIntervalSinceNow:1];
  NSTimeInterval lastLoopAt = NSProcessInfo.processInfo.systemUptime, longestLoop = 0;
  while (!stopped && deadline.timeIntervalSinceNow > 0) @autoreleasepool {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.1]];
    NSTimeInterval loopAt = NSProcessInfo.processInfo.systemUptime;
    longestLoop = MAX(longestLoop, loopAt - lastLoopAt);
    lastLoopAt = loopAt;
    if ([args containsObject:@"--prime-paired"] && primeResolved && !volumeModes.ownsBluetooth && !probe.audioSink.hasSignalingChannel && nextPairScan.timeIntervalSinceNow <= 0) {
      nextPairScan = [NSDate dateWithTimeIntervalSinceNow:5];
      for (IOBluetoothDevice *device in IOBluetoothDevice.pairedDevices) {
        NSString *address = device.addressString;
        if (!device.isPaired || (device.classOfDevice >> 8 & 31) != 2 || !address.length
          || (primeAddress.length && [[address stringByReplacingOccurrencesOfString:@"-" withString:@":"] caseInsensitiveCompare:[primeAddress stringByReplacingOccurrencesOfString:@"-" withString:@":"]] != NSOrderedSame)
          ) continue;
        BOOL connected = device.isConnected;
        if (connected && audioSourcePSM(device) == 25) continue;
        // Retry a missing mapping on a live link. Back off when the phone is away.
        NSTimeInterval retryInterval = connected ? 45 : 300;
        if (sourceAttempts[address] && -sourceAttempts[address].timeIntervalSinceNow < retryInterval) continue;
        sourceAttempts[address] = NSDate.date;
        primeDevice = device;
        primePeer = [[coordinatorClass sharedInstance] peerForAddressString:[[address stringByReplacingOccurrencesOfString:@"-" withString:@":"] uppercaseString]];
        if (!primePeer) continue;
        [serviceManager connectPeer:primePeer options:@{@"kCBOptionServicesKey":@[[CBUUID UUIDWithString:@"110A"]]}];
        primeDeadline = [NSDate dateWithTimeIntervalSinceNow:30]; primeResolved = NO;
        event(@"source_discovery_requested", @{@"already_connected": @(connected)}); break;
      }
    }
    if (!primeResolved) {
      BluetoothL2CAPPSM sourcePSM = audioSourcePSM(primeDevice);
      BOOL ready = primePeer.state == 2 && sourcePSM == 25;
      if (ready || primeDeadline.timeIntervalSinceNow <= 0) {
        event(@"source_discovery_finished", @{@"ready": @(ready), @"psm": @(sourcePSM), @"link_state": @(primePeer.state)});
        primeResolved = YES;
      }
    }
    if (changeClass && nextClass.timeIntervalSinceNow <= 0) {
      event(@"speaker_class_renewed", @{@"status": @([controller setClassOfDevice:0x240414 forTimeInterval:120])});
      nextClass = [NSDate dateWithTimeIntervalSinceNow:90];
    }
    if (audio && nextStats.timeIntervalSinceNow <= 0) {
      [remoteVolume installClassicHooks];
      // The legacy bridge has one peer-level open callback. Do not start a
      // volume open while the phone is still opening its audio transport.
      if (volumeModes.ownsBluetooth && activeSource.length && probe.audioSink.readyForVolumeConnection) [remoteVolume connectToSource:activeSource];
      if ([@[@"glasslink", @"casting"] containsObject:IMLReceiverVolumeModeState()[@"active"]]) {
        event(@"glasslink_took_audio", @{}); stopped = 1;
      }
      NSMutableDictionary *stats = [probe.audioSink.statistics mutableCopy];
      [stats addEntriesFromDictionary:probe.audioSink.takeTimingWindow];
      // The loop normally waits about 100 ms. Longer intervals include
      // callback work, maintenance, and any time the thread was descheduled.
      stats[@"receiver_loop_max_ms"] = @(longestLoop*1000);
      longestLoop = 0;
      event(@"audio_statistics", stats);
      nextStats = [NSDate dateWithTimeIntervalSinceNow:1];
    }
  }
  if (audio) { event(@"final_audio_statistics", probe.audioSink.statistics); [probe.audioSink close]; }
  [remoteVolume close];
  [volumeModes stopBluetooth];
  [probe.notification unregister];
  [probe.nativeNotification unregister];
  if (classicUUID) { [serviceManager removeService:classicUUID]; [serviceManager setServiceAddedHandler:nil]; }
  [probe.outgoing setDelegate:nil]; [probe.outgoing closeChannel];
  for (IOBluetoothL2CAPChannel *channel in [probe.channels copy]) { [channel setDelegate:nil]; [channel closeChannel]; }
  if (probe.service) event(@"service_removed", @{@"status": @([probe.service removeServiceRecord])});
  if (changeClass) event(@"class_restored", @{@"status": @([controller setClassOfDevice:original forTimeInterval:30])});
  if (discoverable) { IOBluetoothPreferenceSetDiscoverableState(previousDiscoverable); event(@"discoverable_restored", @{@"requested": @(previousDiscoverable)}); }
  return 0;
}}
