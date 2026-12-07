#import <AppKit/AppKit.h>
// Runtime declarations only. CGVirtualDisplay is a private macOS API.
@interface IMLVirtualDescriptor : NSObject
@property CGSize sizeInMillimeters;
@property uint32_t maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum,
    serialNumber;
@property NSPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@property dispatch_queue_t queue;
@property(copy) NSString *name;
@end
@interface IMLVirtualMode : NSObject
- (instancetype)initWithWidth:(uint32_t)width
                       height:(uint32_t)height
                  refreshRate:(double)rate;
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate transferFunction:(uint32_t)function;
@end
@interface IMLVirtualSettings : NSObject
@property uint32_t hiDPI;
@property(copy) NSArray *modes;
@end
@interface IMLVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(IMLVirtualDescriptor *)descriptor;
- (BOOL)applySettings:(IMLVirtualSettings *)settings;
@property(readonly) CGDirectDisplayID displayID;
@end
