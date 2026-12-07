#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
NS_ASSUME_NONNULL_BEGIN
// Allocate directly into padded decoder storage; socket reads need no extra copy.
@interface IMLProResPacket : NSObject
- (nullable instancetype)initWithLength:(NSUInteger)length;
@property(readonly) void *mutableBytes;
@property(readonly) NSUInteger length;
@end
// Keep this object alive until the Metal command buffer completes.
@interface IMLProResFrame : NSObject
@property(readonly) NSArray<id<MTLTexture>> *planes;
@property(readonly) NSInteger width, height;
@property(readonly) NSArray<id<MTLSharedEvent>> *events;
@property(readonly) NSArray<NSNumber *> *eventValues;
@property(readonly) BOOL matrix601;
@end
// Serialized decode calls, GPU-only. No automatic CPU fallback.
@interface IMLProResDecoder : NSObject
+ (BOOL)available;
- (nullable instancetype)initWithWidth:(NSInteger)width height:(NSInteger)height error:(NSError **)error;
- (nullable IMLProResFrame *)decode:(IMLProResPacket *)packet error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
