#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSDictionary *IMLReceiverLeaveDisplayAudio(void);
NSDictionary *IMLReceiverEnterVolumeMode(NSString *mode);
FOUNDATION_EXPORT NSDictionary *IMLReceiverVolumeModeState(void);
FOUNDATION_EXPORT void IMLReceiverRecoverIdleVolume(void);
FOUNDATION_EXPORT BOOL IMLReceiverSetCastingVolume(double volume, BOOL muted);

@interface IMLReceiverVolumeModes : NSObject
@property(copy) void (^onVolumeChanged)(uint8_t volume);
- (NSDictionary *)startBluetooth;
- (void)stopBluetooth;
- (BOOL)ownsBluetooth;
- (uint8_t)absoluteVolume;
- (BOOL)setAbsoluteVolume:(uint8_t)volume;
@end
