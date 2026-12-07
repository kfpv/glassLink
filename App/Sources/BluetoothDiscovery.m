#import "BluetoothDiscovery.h"
#import <IOBluetooth/IOBluetooth.h>
#import <CoreBluetooth/CoreBluetooth.h>
extern void IOBluetoothPreferenceSetDiscoverableState(int state);
@protocol IMLDiscoveryManager <NSObject>
@property(readonly) NSInteger state;
@property(readonly) BOOL discoverable;
@end
@protocol IMLDiscoveryCoordinator <NSObject>
+ (id<IMLDiscoveryCoordinator>)sharedInstance;
@property(readonly) id<IMLDiscoveryManager> classicManager;
@end
@interface IMLBluetoothDiscovery ()
@property id<IMLDiscoveryManager> manager;
@property NSDate *deadline;
@property NSTimer *timer;
@property BOOL previous;
@end
@implementation IMLBluetoothDiscovery
- (BOOL)start {
    if (!self.manager) {
        Class<IMLDiscoveryCoordinator> cls = NSClassFromString(@"IOBluetoothCoreBluetoothCoordinator");
        if (![(id)cls respondsToSelector:@selector(sharedInstance)]) return NO;
        id<IMLDiscoveryCoordinator> coordinator = [cls sharedInstance];
        if (![coordinator respondsToSelector:@selector(classicManager)]) return NO;
        self.manager = coordinator.classicManager;
    }
    if (![self.manager respondsToSelector:@selector(discoverable)] || self.manager.state != CBManagerStatePoweredOn) return NO;
    if (!self.deadline) self.previous = self.manager.discoverable;
    IOBluetoothPreferenceSetDiscoverableState(1);
    self.deadline = [NSDate dateWithTimeIntervalSinceNow:300];
    [self.timer invalidate];
    __weak IMLBluetoothDiscovery *weak = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        IMLBluetoothDiscovery *self = weak;
        if (!self || self.deadline.timeIntervalSinceNow <= 0) { [self stop]; [timer invalidate]; }
        else if (self.manager.state == CBManagerStatePoweredOn && !self.manager.discoverable) IOBluetoothPreferenceSetDiscoverableState(1);
    }];
    return YES;
}
- (NSInteger)remainingSeconds { return self.deadline ? MAX(0, (NSInteger)ceil(self.deadline.timeIntervalSinceNow)) : 0; }
- (BOOL)requested { return self.deadline != nil; }
- (BOOL)discoverable { return self.manager && self.manager.discoverable; }
- (void)stop {
    if (self.deadline) IOBluetoothPreferenceSetDiscoverableState(self.previous);
    self.deadline = nil; [self.timer invalidate]; self.timer = nil;
}
- (void)dealloc { [self stop]; }
@end
