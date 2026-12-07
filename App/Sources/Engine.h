#import <AppKit/AppKit.h>
#import "ReceiverVolumeModes.h"
#import "BluetoothDiscovery.h"
#include "AudioTap.h"
#import "ProResEncoder.h"
#import "ProResDecoder.h"
NS_ASSUME_NONNULL_BEGIN

@interface IMLConfig : NSObject
@property NSString *host;
@property NSString *bindAddress;
@property NSString *pairingCode;
@property NSString *reportPath;
@property NSString *screenshotPath;
@property NSString *receiverMemory;
@property NSString *packMethod;
@property NSString *deltaMethod;
@property NSString *markerMethod;
@property NSString *captureFormat;
@property NSString *captureBackend;
@property NSString *videoCodec;
@property NSString *colorSpace;
@property NSString *yuvMatrix;
@property NSString *captureFilter;
@property NSString *tracePath;
@property NSString *sourceClock;
@property NSString *sourceTimingFile;
@property NSString *sourceColorSpace;
@property NSString *sourcePattern;
@property NSString *renderPath;
@property NSString *networkInterface;
@property NSString *streamQoS;
@property NSString *captureQoS;
@property NSInteger port, width, height, fps, bits, frameLimit, inflight,
    socketBuffer, drawables, deltaCooldownFrames, dirtyVerifyStride, captureRate, captureDepth, sourceWarmup, captureDisplayID, virtualTransferFunction, virtualRefreshHz, sourceFPS;
@property BOOL verifyDirtyMetadata;
@property BOOL receiveAcknowledgment, synthetic, profile, animate, overlap, cacheTextures, keepVirtualDisplay, preserveReceiverFrame, fullRange, displaySync, mirrorGamma, audioEnabled, presentationFeedback, presentationOverride, externalSource, sourceImmediate, transactionPresentation;
@end

@interface IMLEngine : NSObject
@property(nullable, copy) void (^onStatus)(NSString *status);
@property(nullable, copy) void (^onFinish)(NSDictionary *report);
@property(nullable, copy) void (^onAudio)(NSData *samples);
@property(readonly) NSWindow *displayWindow;
// GUI receiver owns this across connections; CLI receivers retain their own window.
@property(nullable) NSWindow *receiverWindow;
@property(nullable, copy) NSDictionary<NSString *, NSData *> *initialReceiverColorState;
- (NSDictionary<NSString *, NSData *> *)receiverColorState;
@property(nullable) NSObject *virtualDisplayObject;
- (void)stop;
- (void)focusDisplay;
/// Receiver: show the pointer while settings are over the stream, hide it again after.
- (void)setCursorHidden:(BOOL)hidden;
- (NSDictionary *)liveMetrics;
- (BOOL)synchronizedPresentation;
- (BOOL)setSynchronizedPresentation:(BOOL)enabled;
- (BOOL)setNativeColorMatrix:(NSArray<NSNumber *> *)matrix;
- (BOOL)nativeColorActive;
@end

// Implemented by the EngineReceiver.m, EngineSender.m and EngineBenchmark.m categories.
@interface IMLEngine (Roles)
- (void)receive:(IMLConfig *)configuration;
- (void)send:(IMLConfig *)configuration;
- (BOOL)captureViewerScreenshot:(NSString *)path;
- (void)benchmark:(NSString *)stage configuration:(IMLConfig *)configuration;
@end

NSDictionary *IMLNativeColorAdaptation(void);
NSWindow *IMLCreateReceiverWindow(NSScreen *screen);
NSArray<NSString *> *IMLAddresses(void);
NSString * _Nullable IMLBridgeIPv6Address(void);
BOOL IMLScreenPermission(void);
void IMLRequestScreenPermission(void);
NSDictionary *IMLAutoBrightness(uint32_t display, NSNumber * _Nullable enabled);
NSDictionary *IMLBrightness(uint32_t display, NSNumber * _Nullable value);
NSDictionary *IMLAudioLevel(BOOL input, NSNumber * _Nullable value, NSNumber * _Nullable muted);
void * _Nullable IMLAudioRingCreateConfigured(uint32_t limit, uint32_t prefill);
void IMLAudioRingDestroy(void *ring);
uint32_t IMLAudioRingWrite(void *ring, const void *pcm, uint32_t frames);
uint32_t IMLAudioRingRead(void *ring, float *left, float *right, uint32_t frames);
uint64_t IMLAudioRingStat(void *ring, uint32_t key);

NS_ASSUME_NONNULL_END
