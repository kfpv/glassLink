#import <Foundation/Foundation.h>
#import <CoreMediaIO/CoreMediaIO.h>
#import <CoreVideo/CoreVideo.h>
#import <mach/mach_time.h>

@class LinkCamera;
@interface LinkStream : NSObject <CMIOExtensionStreamSource>
@property CMIOExtensionStream *stream;
@property NSArray<CMIOExtensionStreamFormat *> *formats;
@property(copy) NSSet<CMIOExtensionProperty> *availableProperties;
@property BOOL sink;
@property NSInteger clients;
@property CMIOExtensionClient *sinkClient;
@property(weak) LinkCamera *camera;
- (instancetype)initSink:(BOOL)sink camera:(LinkCamera *)camera;
@end
@interface LinkCamera : NSObject <CMIOExtensionDeviceSource>
@property CMIOExtensionDevice *device;
@property(copy) NSSet<CMIOExtensionProperty> *availableProperties;
@property LinkStream *source;
@property LinkStream *sink;
@property dispatch_source_t timer;
@property dispatch_queue_t queue;
@property CMSampleBufferRef latest;
@property double receivedAt;
@property CVPixelBufferRef black;
@property BOOL consuming;
- (void)tick;
@end
@implementation LinkStream
- (instancetype)initSink:(BOOL)sink camera:(LinkCamera *)camera {
  if((self=[super init])) {
    self.sink=sink; self.camera=camera;
    CMFormatDescriptionRef description=NULL;
    CMVideoFormatDescriptionCreate(NULL,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,1280,720,NULL,&description);
    CMIOExtensionStreamFormat *format=[CMIOExtensionStreamFormat streamFormatWithFormatDescription:description maxFrameDuration:CMTimeMake(1,30) minFrameDuration:CMTimeMake(1,30) validFrameDurations:nil];
    CFRelease(description);self.formats=@[format];
    NSMutableSet *properties=[NSMutableSet setWithObjects:CMIOExtensionPropertyStreamActiveFormatIndex,CMIOExtensionPropertyStreamFrameDuration,nil];
    if(sink)[properties addObjectsFromArray:@[CMIOExtensionPropertyStreamSinkBufferQueueSize,CMIOExtensionPropertyStreamSinkBuffersRequiredForStartup,CMIOExtensionPropertyStreamSinkBufferUnderrunCount,CMIOExtensionPropertyStreamSinkEndOfData]];
    self.availableProperties=properties;
    self.stream=[CMIOExtensionStream streamWithLocalizedName:sink?@"glassLink Camera Input":@"glassLink Camera" streamID:[[NSUUID alloc]initWithUUIDString:sink?@"F92CD7EC-B3DF-4FCA-9198-7D8FEAC87743":@"97B61E11-14B5-4BD0-8524-A835D390D385"] direction:sink?CMIOExtensionStreamDirectionSink:CMIOExtensionStreamDirectionSource clockType:CMIOExtensionStreamClockTypeHostTime source:self];
  }return self;
}
- (CMIOExtensionStreamProperties *)streamPropertiesForProperties:(NSSet *)properties error:(NSError **)error {
  (void)properties;(void)error;CMIOExtensionStreamProperties *p=[[CMIOExtensionStreamProperties alloc]initWithDictionary:@{}];
  p.activeFormatIndex=@0;p.frameDuration=(__bridge_transfer NSDictionary *)CMTimeCopyAsDictionary(CMTimeMake(1,30),NULL);
  if(self.sink){p.sinkBufferQueueSize=@3;p.sinkBuffersRequiredForStartup=@1;p.sinkBufferUnderrunCount=@0;p.sinkEndOfData=@0;}return p;
}
- (BOOL)setStreamProperties:(CMIOExtensionStreamProperties *)properties error:(NSError **)error {
  if(properties.activeFormatIndex&&properties.activeFormatIndex.integerValue!=0){if(error)*error=[NSError errorWithDomain:@"glassLink" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Only 720p30 is supported"}];return NO;}return YES;
}
- (BOOL)authorizedToStartStreamForClient:(CMIOExtensionClient *)client {
  if(self.sink&&self.clients>0&&self.sinkClient!=client)return NO;
  if(self.sink)self.sinkClient=client;return YES;
}
- (BOOL)startStreamAndReturnError:(NSError **)error {(void)error;self.clients++;return YES;}
- (BOOL)stopStreamAndReturnError:(NSError **)error {
  (void)error;self.clients=MAX(0,self.clients-1);
  if(self.sink&&self.clients==0){self.sinkClient=nil;if(self.camera.latest){CFRelease(self.camera.latest);self.camera.latest=NULL;}self.camera.receivedAt=0;}return YES;
}
@end
@implementation LinkCamera
- (instancetype)init {
  if((self=[super init])) {
    self.queue=dispatch_queue_create("dev.kfpv.glasslink.camera.extension",DISPATCH_QUEUE_SERIAL);
    self.availableProperties=[NSSet setWithObjects:CMIOExtensionPropertyDeviceModel,CMIOExtensionPropertyDeviceTransportType,nil];
    self.device=[CMIOExtensionDevice deviceWithLocalizedName:@"glassLink Camera" deviceID:[[NSUUID alloc]initWithUUIDString:@"5FBD47AB-05FD-4135-9BCF-3944400DB2C4"] legacyDeviceID:@"dev.kfpv.glasslink.camera" source:self];
    self.source=[[LinkStream alloc]initSink:NO camera:self];self.sink=[[LinkStream alloc]initSink:YES camera:self];
    NSError *error=nil;[self.device addStream:self.source.stream error:&error];[self.device addStream:self.sink.stream error:&error];
    if(error){NSLog(@"Camera configuration: %@",error);return nil;}
    CVPixelBufferRef black=NULL;CVPixelBufferCreate(NULL,1280,720,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,(__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{}},&black);
    self.black=black;CVPixelBufferLockBaseAddress(black,0);
    memset(CVPixelBufferGetBaseAddressOfPlane(black,0),16,CVPixelBufferGetBytesPerRowOfPlane(black,0)*720);
    memset(CVPixelBufferGetBaseAddressOfPlane(black,1),128,CVPixelBufferGetBytesPerRowOfPlane(black,1)*360);CVPixelBufferUnlockBaseAddress(black,0);
    self.timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,self.queue);
    dispatch_source_set_timer(self.timer,dispatch_time(DISPATCH_TIME_NOW,0),NSEC_PER_SEC/30,NSEC_PER_MSEC);
    __weak LinkCamera *weak=self;dispatch_source_set_event_handler(self.timer,^{[weak tick];});dispatch_resume(self.timer);
  }return self;
}
- (CMIOExtensionDeviceProperties *)devicePropertiesForProperties:(NSSet *)properties error:(NSError **)error {
  (void)properties;(void)error;CMIOExtensionDeviceProperties *p=[[CMIOExtensionDeviceProperties alloc]initWithDictionary:@{}];p.model=@"glassLink 720p Camera";p.transportType=@(kAudioDeviceTransportTypeVirtual);return p;
}
- (BOOL)setDeviceProperties:(CMIOExtensionDeviceProperties *)properties error:(NSError **)error {(void)properties;(void)error;return YES;}
- (void)tick {
  CMIOExtensionClient *client=self.sink.sinkClient;
  if(client&&self.sink.clients>0&&!self.consuming) {
    self.consuming=YES;
    [self.sink.stream consumeSampleBufferFromClient:client completionHandler:^(CMSampleBufferRef buffer,uint64_t sequence,CMIOExtensionStreamDiscontinuityFlags flags,BOOL more,NSError *error) {
      (void)more;(void)flags;(void)error;
      if(buffer)CFRetain(buffer);
      dispatch_async(self.queue,^{
        self.consuming=NO;
        if(buffer&&self.sink.sinkClient==client&&self.sink.clients>0) {
          if(self.latest)CFRelease(self.latest);self.latest=(CMSampleBufferRef)CFRetain(buffer);self.receivedAt=NSProcessInfo.processInfo.systemUptime;
          CMIOExtensionScheduledOutput *output=[CMIOExtensionScheduledOutput scheduledOutputWithSequenceNumber:sequence hostTimeInNanoseconds:(uint64_t)(self.receivedAt*1e9)];
          [self.sink.stream notifyScheduledOutputChanged:output];
        }
        if(buffer)CFRelease(buffer);
      });
    }];
  }
  if(self.source.clients==0)return;
  double now=NSProcessInfo.processInfo.systemUptime;
  CVPixelBufferRef pixels=self.latest&&now-self.receivedAt<0.5?CMSampleBufferGetImageBuffer(self.latest):self.black;
  CMVideoFormatDescriptionRef format=NULL;CMVideoFormatDescriptionCreateForImageBuffer(NULL,pixels,&format);
  CMSampleTimingInfo timing={CMTimeMake(1,30),CMTimeMakeWithSeconds(now,1000000000),kCMTimeInvalid};CMSampleBufferRef sample=NULL;
  CMSampleBufferCreateReadyWithImageBuffer(NULL,pixels,format,&timing,&sample);
  if(sample){[self.source.stream sendSampleBuffer:sample discontinuity:CMIOExtensionStreamDiscontinuityFlagNone hostTimeInNanoseconds:(uint64_t)(now*1e9)];CFRelease(sample);}CFRelease(format);
}
- (void)dealloc {if(_latest)CFRelease(_latest);if(_black)CFRelease(_black);}
@end
@interface LinkProvider : NSObject <CMIOExtensionProviderSource>
@property CMIOExtensionProvider *provider;
@property LinkCamera *camera;
@property(copy) NSSet<CMIOExtensionProperty> *availableProperties;
@end
@implementation LinkProvider
- (instancetype)init {
  if((self=[super init])){self.availableProperties=[NSSet setWithObject:CMIOExtensionPropertyProviderManufacturer];self.camera=[LinkCamera new];self.provider=[CMIOExtensionProvider providerWithSource:self clientQueue:self.camera.queue];NSError *error=nil;[self.provider addDevice:self.camera.device error:&error];if(error)return nil;}return self;
}
- (BOOL)connectClient:(CMIOExtensionClient *)client error:(NSError **)error {(void)client;(void)error;return YES;}
- (void)disconnectClient:(CMIOExtensionClient *)client {(void)client;}
- (CMIOExtensionProviderProperties *)providerPropertiesForProperties:(NSSet *)properties error:(NSError **)error {(void)properties;(void)error;CMIOExtensionProviderProperties *p=[[CMIOExtensionProviderProperties alloc]initWithDictionary:@{}];p.manufacturer=@"glassLink";return p;}
- (BOOL)setProviderProperties:(CMIOExtensionProviderProperties *)properties error:(NSError **)error {(void)properties;(void)error;return YES;}
@end
int main(void) {
  @autoreleasepool {LinkProvider *provider=[LinkProvider new];if(!provider)return 1;[CMIOExtensionProvider startServiceWithProvider:provider.provider];CFRunLoopRun();}
  return 0;
}
