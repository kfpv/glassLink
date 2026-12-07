#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
NS_ASSUME_NONNULL_BEGIN
@interface IMLProResEncodedFrame : NSObject
@property(readonly) CMSampleBufferRef sampleBuffer;
@property(readonly) uint64_t sequence;
@property(readonly) double captureTime, submitTime, completeTime;
@property(readonly) NSUInteger length;
@end
// Hardware-only, two encode credits. Does not copy capture pixels or send data.
// Completion runs on VideoToolbox's callback queue. Retain the output for transport.
@interface IMLProResEncoder : NSObject
+ (NSArray<NSString *> *)hardwareCodecs;
- (nullable instancetype)initWithWidth:(NSInteger)width height:(NSInteger)height
    codec:(NSString *)codec matrix601:(BOOL)matrix601
    completion:(void (^)(IMLProResEncodedFrame * _Nullable, NSError * _Nullable))completion
    error:(NSError **)error;
// Enable only for calibrated sRGB ScreenCaptureKit samples with mislabeled transfer metadata.
@property BOOL normalizeSRGBCaptureMetadata;
// NO with no error means both credits are busy; the newest source can replace pending work.
- (BOOL)submit:(CMSampleBufferRef)sample sequence:(uint64_t)sequence
    captureTime:(double)captureTime error:(NSError **)error;
// Call outside the completion callback, before dropping the encoder.
- (void)invalidate;
- (NSDictionary *)metrics;
@end
NS_ASSUME_NONNULL_END
