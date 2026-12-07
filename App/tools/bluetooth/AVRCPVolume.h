#import <Foundation/Foundation.h>
@class IMLReceiverVolumeModes, CBL2CAPChannel;
@interface IMLAVRCPVolume : NSObject
- (instancetype)initWithVolumes:(IMLReceiverVolumeModes *)volumes;
@property(copy) void (^onClassicAudio)(CBL2CAPChannel *, NSString *);
- (BOOL)publish;
- (void)installClassicHooks;
- (void)connectToSource:(NSString *)address;
- (void)close;
+ (BOOL)runProtocolSelfTest;
@end
