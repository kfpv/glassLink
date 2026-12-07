#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface IMLBluetoothDiscovery : NSObject
@property(readonly) NSInteger remainingSeconds;
@property(readonly) BOOL requested;
@property(readonly) BOOL discoverable;
- (BOOL)start;
- (void)stop;
@end
NS_ASSUME_NONNULL_END
