#import <Foundation/Foundation.h>

// Optional benchmark metadata only. No pixels or audio enter this mapping.
@interface IMLSourceTiming : NSObject
- (instancetype)initWithPath:(NSString *)path writer:(BOOL)writer;
- (void)submitted:(uint32_t)frame at:(double)time;
- (void)completed:(uint32_t)frame at:(double)time;
- (BOOL)read:(uint32_t)counter submit:(double *)submit gpuEnd:(double *)gpuEnd;
@end
