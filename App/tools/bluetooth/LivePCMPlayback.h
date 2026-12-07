#import <Foundation/Foundation.h>

@interface IMLLivePCMPlayback : NSObject
+ (BOOL)runBufferSelfTest;
- (BOOL)startWithRate:(unsigned)rate error:(NSString **)error;
- (void)appendPCM:(const void *)bytes length:(size_t)length;
- (NSDictionary *)statistics;
- (void)close;
@end
