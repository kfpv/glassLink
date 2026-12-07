#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

// Optional CLI experiment. Uses the receiver's hardware display clock.
@interface IMLPresentationClock : NSObject
- (instancetype)initWithDisplay:(CGDirectDisplayID)display leadMilliseconds:(double)lead;
- (double)waitBeforeCommit;
- (void)stop;
@property(readonly) double leadMilliseconds;
@end
