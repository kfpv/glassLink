#import "ReceiverVolumeModes.h"
#import <CoreAudio/CoreAudio.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <errno.h>
#import <signal.h>
#import <unistd.h>
#import <math.h>

static AudioDeviceID builtInOutput(void) {
    AudioObjectPropertyAddress p = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &p, 0, NULL, &size) || size > 65536) return 0;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &p, 0, NULL, &size, data.mutableBytes)) return 0;
    const AudioDeviceID *ids = data.bytes;
    for (UInt32 i = 0; i < size/sizeof(*ids); ++i) {
        p = (AudioObjectPropertyAddress){kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, 0};
        UInt32 type = 0, n = sizeof(type);
        if (AudioObjectGetPropertyData(ids[i], &p, 0, NULL, &n, &type) || type != kAudioDeviceTransportTypeBuiltIn) continue;
        p = (AudioObjectPropertyAddress){kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput, 0}; n = 0;
        if (!AudioObjectGetPropertyDataSize(ids[i], &p, 0, NULL, &n) && n) return ids[i];
    }
    return 0;
}
static NSDictionary *levels(AudioDeviceID device) {
    if (!device) return nil;
    NSMutableArray *channels = [NSMutableArray new];
    for (UInt32 element = 0; element <= 2; ++element) {
        AudioObjectPropertyAddress p = {kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, element};
        Float32 value = 0; UInt32 size = sizeof(value);
        if (AudioObjectHasProperty(device, &p) && !AudioObjectGetPropertyData(device, &p, 0, NULL, &size, &value) && isfinite(value)) {
            [channels addObject:@{@"element": @(element), @"value": @(value)}];
            if (!element) break;
        }
    }
    if (!channels.count) return nil;
    AudioObjectPropertyAddress p = {kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, 0};
    UInt32 muted = 0, size = sizeof(muted);
    BOOL hasMute = AudioObjectHasProperty(device, &p);
    if (hasMute && AudioObjectGetPropertyData(device, &p, 0, NULL, &size, &muted)) return nil;
    double average = 0; for (NSDictionary *row in channels) average += [row[@"value"] doubleValue];
    return @{@"channels": channels, @"volume": @(average/channels.count), @"muted": @(muted != 0), @"has_mute": @(hasMute)};
}
static BOOL applyLevels(AudioDeviceID device, NSDictionary *row) {
    NSArray *channels = row[@"channels"];
    if (![channels isKindOfClass:NSArray.class] || !channels.count) return NO;
    for (NSDictionary *channel in channels) {
        UInt32 element = [channel[@"element"] unsignedIntValue];
        Float32 value = [channel[@"value"] floatValue];
        if (element > 2 || !isfinite(value) || value < 0 || value > 1) return NO;
        AudioObjectPropertyAddress p = {kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, element};
        if (AudioObjectSetPropertyData(device, &p, 0, NULL, sizeof(value), &value)) return NO;
    }
    AudioObjectPropertyAddress p = {kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, 0};
    UInt32 muted = [row[@"muted"] boolValue];
    return !AudioObjectHasProperty(device, &p) || !AudioObjectSetPropertyData(device, &p, 0, NULL, sizeof(muted), &muted);
}
static NSURL *stateURL(void) {
    return [NSFileManager.defaultManager.homeDirectoryForCurrentUser URLByAppendingPathComponent:@"Library/Application Support/glassLink/volume-modes.json"];
}
static int lockState(void) {
    NSURL *url = stateURL();
    if (![NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil]) return -1;
    int fd = open([[url.path stringByAppendingString:@".lock"] fileSystemRepresentation], O_CREAT|O_RDWR|O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    if (flock(fd, LOCK_EX)) { close(fd); return -1; }
    return fd;
}
static NSMutableDictionary *readState(void) {
    NSData *data = [NSData dataWithContentsOfURL:stateURL()];
    if (!data) return [NSMutableDictionary new];
    id row = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    return [row isKindOfClass:NSMutableDictionary.class] ? row : nil;
}
static BOOL saveState(NSDictionary *row) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil];
    if (!data || ![data writeToURL:stateURL() options:NSDataWritingAtomic error:nil]) return NO;
    chmod(stateURL().fileSystemRepresentation, 0600); return YES;
}
NSDictionary *IMLReceiverVolumeModeState(void) {
    int fd = lockState(); if (fd < 0) return @{@"error": @"Cannot lock volume state"};
    NSDictionary *state = readState(); close(fd);
    NSMutableDictionary *result = state ? [state mutableCopy] : [NSMutableDictionary new];
    NSDictionary *hardware = levels(builtInOutput()); if (hardware) result[@"hardware"] = hardware;
    return result;
}
BOOL IMLReceiverSetCastingVolume(double volume, BOOL muted) {
    if (!isfinite(volume) || volume < 0 || volume > 1) return NO;
    int fd = lockState(); if (fd < 0) return NO;
    NSMutableDictionary *state = readState();
    if (![state[@"active"] isEqual:@"casting"]) { close(fd); return NO; }
    AudioDeviceID device = builtInOutput(); NSDictionary *before = levels(device);
    if (!before) { close(fd); return NO; }
    NSMutableDictionary *next = [before mutableCopy]; NSMutableArray *channels = [NSMutableArray new];
    for (NSDictionary *channel in before[@"channels"]) [channels addObject:@{@"element":channel[@"element"], @"value":@(volume)}];
    next[@"channels"] = channels; next[@"volume"] = @(volume); next[@"muted"] = @(muted);
    BOOL ok = applyLevels(device, next);
    if (ok) { state[@"modes"][@"casting"] = [levels(device) mutableCopy]; ok = saveState(state); }
    if (!ok) applyLevels(device, before);
    close(fd); return ok;
}
static NSDictionary *transition(NSString *mode, BOOL onlyBluetoothOwner, BOOL onlyDeadBluetoothOwner, BOOL onlyDisplayAudio) {
    if (![@[@"desktop", @"bluetooth", @"glasslink", @"casting"] containsObject:mode]) return @{@"error": @"Unknown volume mode"};
    int fd = lockState(); if (fd < 0) return @{@"error": @"Cannot lock volume state"};
    AudioDeviceID device = builtInOutput(); NSDictionary *before = levels(device);
    if (!before) { close(fd); return @{@"error": @"Cannot read built-in output volume"}; }
    NSMutableDictionary *state = readState();
    if (!state) { close(fd); return @{@"error": @"Invalid saved volume state"}; }
    NSString *active = state[@"active"] ?: @"desktop";
    if (([mode isEqual:@"bluetooth"] && [@[@"glasslink", @"casting"] containsObject:active]) || ([mode isEqual:@"casting"] && [active isEqual:@"glasslink"])) { close(fd); return @{@"error": @"The display or casting session has speaker priority"}; }
    if (onlyDisplayAudio && ![active isEqual:@"glasslink"]) { close(fd); return @{@"changed": @NO}; }
    if (onlyDeadBluetoothOwner) {
        pid_t owner = [state[@"owner_pid"] intValue];
        if (![active isEqual:@"bluetooth"] || (owner > 0 && (kill(owner,0) == 0 || errno != ESRCH))) { close(fd); return @{@"changed":@NO}; }
    }
    BOOL ownBluetooth = [active isEqual:@"bluetooth"] && [state[@"owner_pid"] intValue] == getpid();
    if (onlyBluetoothOwner && !ownBluetooth) { close(fd); return @{@"changed": @NO}; }
    NSMutableDictionary *modes = [state[@"modes"] mutableCopy] ?: [NSMutableDictionary new];
    if ([active isEqual:mode] && ![mode isEqual:@"bluetooth"]) { modes[mode] = before; }
    else {
        if ([mode isEqual:@"bluetooth"] && [active isEqual:@"bluetooth"] && !ownBluetooth) {
            pid_t owner = [state[@"owner_pid"] intValue];
            if (owner > 0 && kill(owner, 0) == 0) { close(fd); return @{@"error": @"Bluetooth volume already owned"}; }
        } else modes[active] = before;
        NSDictionary *next = modes[mode];
        if (!next && [@[@"bluetooth", @"casting"] containsObject:mode]) {
            NSMutableArray *channels = [NSMutableArray new];
            for (NSDictionary *channel in before[@"channels"]) [channels addObject:@{@"element": channel[@"element"], @"value": @0.35}];
            next = @{@"channels": channels, @"volume": @0.35, @"muted": @NO, @"has_mute": before[@"has_mute"]};
        }
        if (!next) next = modes[@"desktop"] ?: before;
        // Snapshot before changing hardware so a later run can recover state.
        state[@"modes"] = modes;
        if (!saveState(state) || !applyLevels(device, next)) { applyLevels(device, before); close(fd); return @{@"error": @"Cannot apply volume mode"}; }
        modes[mode] = levels(device) ?: next;
    }
    state[@"modes"] = modes; state[@"active"] = mode;
    state[@"owner_pid"] = [mode isEqual:@"bluetooth"] ? @(getpid()) : @0;
    BOOL saved = saveState(state); close(fd);
    if (!saved) { applyLevels(device, before); return @{@"error": @"Cannot save volume mode"}; }
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:@"dev.kfpv.glasslink.volume-mode-changed" object:mode userInfo:nil deliverImmediately:YES];
    return @{@"mode": mode, @"hardware": levels(device) ?: @{}, @"changed": @YES};
}
NSDictionary *IMLReceiverLeaveDisplayAudio(void) { return transition(@"desktop", NO, NO, YES); }
NSDictionary *IMLReceiverEnterVolumeMode(NSString *mode) { return transition(mode, NO, NO, NO); }
void IMLReceiverRecoverIdleVolume(void) {
    NSDictionary *state = IMLReceiverVolumeModeState();
    pid_t owner = [state[@"owner_pid"] intValue];
    if ([state[@"active"] isEqual:@"bluetooth"] && (owner <= 0 || (kill(owner,0) != 0 && errno == ESRCH))) transition(@"desktop", NO, YES, NO);
}

@interface IMLReceiverVolumeModes ()
@property AudioDeviceID device;
@property(copy) AudioObjectPropertyListenerBlock listener;
@property NSMutableArray<NSValue *> *properties;
@property BOOL active;
@end
@implementation IMLReceiverVolumeModes
- (NSDictionary *)startBluetooth {
    if (self.active) return @{@"error": @"Already started"};
    NSDictionary *result = transition(@"bluetooth", NO, NO, NO); if (result[@"error"]) return result;
    self.device = builtInOutput(); self.active = YES; self.properties = [NSMutableArray new];
    __weak IMLReceiverVolumeModes *weak = self;
    self.listener = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        (void)count; (void)addresses; IMLReceiverVolumeModes *self = weak;
        if (!self || !self.active || !self.ownsBluetooth) return;
        int fd = lockState(); if (fd < 0) return;
        NSMutableDictionary *state = readState(); NSDictionary *current = levels(self.device);
        if ([state[@"active"] isEqual:@"bluetooth"] && [state[@"owner_pid"] intValue] == getpid() && current) {
            state[@"modes"][@"bluetooth"] = [current mutableCopy]; saveState(state);
        }
        close(fd);
        if (self.onVolumeChanged) self.onVolumeChanged(self.absoluteVolume);
    };
    for (UInt32 element = 0; element <= 2; ++element) {
        AudioObjectPropertyAddress p = {kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, element};
        if (!AudioObjectHasProperty(self.device, &p)) continue;
        if (!AudioObjectAddPropertyListenerBlock(self.device, &p, dispatch_get_main_queue(), self.listener))
            [self.properties addObject:[NSValue valueWithBytes:&p objCType:@encode(AudioObjectPropertyAddress)]];
        if (!element) break;
    }
    AudioObjectPropertyAddress p = {kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, 0};
    if (AudioObjectHasProperty(self.device, &p) && !AudioObjectAddPropertyListenerBlock(self.device, &p, dispatch_get_main_queue(), self.listener))
        [self.properties addObject:[NSValue valueWithBytes:&p objCType:@encode(AudioObjectPropertyAddress)]];
    return result;
}
- (BOOL)ownsBluetooth {
    NSDictionary *state = IMLReceiverVolumeModeState();
    return self.active && [state[@"active"] isEqual:@"bluetooth"] && [state[@"owner_pid"] intValue] == getpid();
}
- (uint8_t)absoluteVolume {
    NSDictionary *row = self.ownsBluetooth ? levels(self.device) : IMLReceiverVolumeModeState()[@"modes"][@"bluetooth"];
    if (!row) return 44;
    return [row[@"muted"] boolValue] ? 0 : (uint8_t)lrint(fmax(0, fmin(1, [row[@"volume"] doubleValue]))*127);
}
- (BOOL)setAbsoluteVolume:(uint8_t)volume {
    if (volume > 127) return NO;
    BOOL owns = self.ownsBluetooth;
    AudioDeviceID device = owns ? self.device : builtInOutput();
    NSDictionary *current = levels(device); if (!current) return NO;
    NSMutableArray *channels = [NSMutableArray new];
    for (NSDictionary *channel in current[@"channels"]) [channels addObject:@{@"element": channel[@"element"], @"value": @(volume/127.0)}];
    NSDictionary *next = @{@"channels": channels, @"volume": @(volume/127.0), @"muted": @(volume == 0), @"has_mute": current[@"has_mute"]};
    int fd = lockState(); if (fd < 0) return NO;
    NSMutableDictionary *state = readState();
    if (!state || [@[@"glasslink", @"casting"] containsObject:state[@"active"]]) { close(fd); return NO; }
    BOOL stillOwns = [state[@"active"] isEqual:@"bluetooth"] && [state[@"owner_pid"] intValue] == getpid();
    if ([state[@"active"] isEqual:@"bluetooth"] && !stillOwns) { close(fd); return NO; }
    if (!state[@"modes"]) state[@"modes"] = [NSMutableDictionary new];
    if (stillOwns && !applyLevels(device, next)) { applyLevels(device, current); close(fd); return NO; }
    state[@"modes"][@"bluetooth"] = [next mutableCopy];
    BOOL saved = saveState(state);
    if (!saved && stillOwns) applyLevels(device, current);
    close(fd); return saved;
}
- (void)stopBluetooth {
    if (!self.active) return;
    for (NSValue *value in self.properties) {
        AudioObjectPropertyAddress p; [value getValue:&p];
        AudioObjectRemovePropertyListenerBlock(self.device, &p, dispatch_get_main_queue(), self.listener);
    }
    transition(@"desktop", YES, NO, NO); self.active = NO; self.listener = nil; self.properties = nil;
}
- (void)dealloc { [self stopBluetooth]; }
@end
