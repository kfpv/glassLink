#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>

@class CBL2CAPChannel;

@interface IMLSBCSink : NSObject <IOBluetoothL2CAPChannelDelegate>
@property(copy) BOOL (^beginSession)(NSString *sourceAddress);
@property(copy) void (^endSession)(void);
- (void)openedClassic:(CBL2CAPChannel *)channel address:(NSString *)address;
- (void)opened:(IOBluetoothL2CAPChannel *)channel;
@property(readonly) BOOL hasSignalingChannel;
@property(readonly) BOOL readyForVolumeConnection;
- (NSDictionary *)statistics;
- (NSDictionary *)takeTimingWindow;
- (void)close;
- (BOOL)runGeneratedSelfTest;
@end
