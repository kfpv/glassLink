#import "ProResEncoder.h"
#import <VideoToolbox/VideoToolbox.h>
static NSError *encoderError(OSStatus status, NSString *operation) {
    return [NSError errorWithDomain:@"dev.kfpv.glasslink.prores.encoder" code:status
        userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"%@ (%d)",operation,(int)status]}];
}
@interface IMLProResEncodeState : NSObject
@property dispatch_semaphore_t credits;
@property NSLock *lock;
@property(copy) void (^completion)(IMLProResEncodedFrame *, NSError *);
@property uint64_t submitted, completed, busy, errors, payload, maximumPayload;
@property double maximumCaptureHoldMs;
@property uint64_t holdsOver33Ms, holdsOver66Ms;
@property double steadyMaximumCaptureHoldMs;
@property uint64_t steadyHoldsOver33Ms, steadyHoldsOver66Ms, steadyBusy;
@property BOOL hardware;
@end
@implementation IMLProResEncodeState
@end
@interface IMLProResInput : NSObject {
@public CMSampleBufferRef sample; uint64_t sequence; double captureTime, submitTime;
}
@property IMLProResEncodeState *state;
@end
@implementation IMLProResInput
- (void)dealloc { if(sample)CFRelease(sample); }
@end
@implementation IMLProResEncodedFrame {
    CMSampleBufferRef _sampleBuffer;
}
@synthesize sequence=_sequence, captureTime=_captureTime, submitTime=_submitTime, completeTime=_completeTime;
- (instancetype)initWithSample:(CMSampleBufferRef)sample input:(IMLProResInput *)input {
    if(!(self=[super init]))return nil;
    _sampleBuffer=(CMSampleBufferRef)CFRetain(sample); _sequence=input->sequence;
    _captureTime=input->captureTime; _submitTime=input->submitTime;
    _completeTime=NSProcessInfo.processInfo.systemUptime;
    return self;
}
- (CMSampleBufferRef)sampleBuffer { return _sampleBuffer; }
- (NSUInteger)length { return CMBlockBufferGetDataLength(CMSampleBufferGetDataBuffer(_sampleBuffer)); }
- (void)dealloc { if(_sampleBuffer)CFRelease(_sampleBuffer); }
@end
static void encoded(void *context, void *source, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    (void)context;(void)flags;
    @autoreleasepool {
        IMLProResInput *input=CFBridgingRelease(source); IMLProResEncodeState *state=input.state;
        IMLProResEncodedFrame *output=nil; NSError *error=nil;
        if(!status && sample && CMSampleBufferDataIsReady(sample) && CMSampleBufferGetDataBuffer(sample)) {
            output=[[IMLProResEncodedFrame alloc]initWithSample:sample input:input];
            if(!output.length || output.length>32*1024*1024) {
                output=nil;error=encoderError(paramErr,@"Invalid encoded packet size");
            }
        }else error=encoderError(status ?: paramErr,@"Encode frame failed");
        double holdMs=(NSProcessInfo.processInfo.systemUptime-input->captureTime)*1000;
        // Free scarce SCK surfaces before invoking transport code.
        if(input->sample){CFRelease(input->sample);input->sample=NULL;}
        [state.lock lock];
        state.maximumCaptureHoldMs=MAX(state.maximumCaptureHoldMs,holdMs);
        if(holdMs>1000.0/30)state.holdsOver33Ms++;
        if(holdMs>1000.0/15)state.holdsOver66Ms++;
        if(input->sequence>=30){
            state.steadyMaximumCaptureHoldMs=MAX(state.steadyMaximumCaptureHoldMs,holdMs);
            if(holdMs>1000.0/30)state.steadyHoldsOver33Ms++;
            if(holdMs>1000.0/15)state.steadyHoldsOver66Ms++;
        }
        if(output){state.completed++;state.payload+=output.length;state.maximumPayload=MAX(state.maximumPayload,output.length);}
        else state.errors++;
        [state.lock unlock];
        dispatch_semaphore_signal(state.credits);
        state.completion(output,error);
    }
}
@implementation IMLProResEncoder {
    VTCompressionSessionRef _session; IMLProResEncodeState *_state; NSLock *_sessionLock;
    NSInteger _width, _height;
}
 + (NSArray<NSString *> *)hardwareCodecs {
    static NSArray *result;static dispatch_once_t once;
    dispatch_once(&once,^{
        NSDictionary *names=@{@(kCMVideoCodecType_AppleProRes422Proxy):@"proresProxy",@(kCMVideoCodecType_AppleProRes422LT):@"proresLT",
            @(kCMVideoCodecType_AppleProRes422):@"prores422",@(kCMVideoCodecType_AppleProRes422HQ):@"proresHQ",
            @(kCMVideoCodecType_AppleProRes4444):@"prores4444",@(kCMVideoCodecType_AppleProRes4444XQ):@"prores4444XQ"};
        CFArrayRef encoders=NULL;NSMutableSet *supported=[NSMutableSet new];
        if(!VTCopyVideoEncoderList(NULL,&encoders) && encoders){
            for(NSDictionary *entry in (__bridge NSArray *)encoders){
                NSString *name=names[entry[(__bridge NSString *)kVTVideoEncoderList_CodecType]];
                if(name && [entry[(__bridge NSString *)kVTVideoEncoderList_IsHardwareAccelerated] boolValue])[supported addObject:name];
            }
        }
        if(encoders)CFRelease(encoders);result=[[supported allObjects] sortedArrayUsingSelector:@selector(compare:)];
    });return result;
}
- (instancetype)initWithWidth:(NSInteger)width height:(NSInteger)height codec:(NSString *)codec
    matrix601:(BOOL)matrix601 completion:(void (^)(IMLProResEncodedFrame *, NSError *))completion error:(NSError **)error {
    if(!(self=[super init]))return nil;
    NSDictionary *codecs=@{@"proresProxy":@(kCMVideoCodecType_AppleProRes422Proxy),
        @"proresLT":@(kCMVideoCodecType_AppleProRes422LT),@"prores422":@(kCMVideoCodecType_AppleProRes422),
        @"proresHQ":@(kCMVideoCodecType_AppleProRes422HQ),@"prores4444":@(kCMVideoCodecType_AppleProRes4444),
        @"prores4444XQ":@(kCMVideoCodecType_AppleProRes4444XQ)};
    if(!codecs[codec] || !completion || width<2 || height<2 || width>5120 || height>2880) {
        if(error)*error=encoderError(paramErr,@"Invalid encoder configuration");return nil;
    }
    _width=width;_height=height;_sessionLock=[NSLock new];_state=[IMLProResEncodeState new];
    _state.lock=[NSLock new];_state.credits=dispatch_semaphore_create(2);_state.completion=completion;
    NSDictionary *spec=@{(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:@YES};
    OSStatus status=VTCompressionSessionCreate(NULL,(int32_t)width,(int32_t)height,[codecs[codec]unsignedIntValue],
        (__bridge CFDictionaryRef)spec,NULL,NULL,encoded,NULL,&_session);
    if(status){if(error)*error=encoderError(status,@"Hardware encoder unavailable");return nil;}
    NSArray *settings=@[
        @[(__bridge id)kVTCompressionPropertyKey_RealTime,@YES],
        @[(__bridge id)kVTCompressionPropertyKey_ExpectedFrameRate,@60],
        @[(__bridge id)kVTCompressionPropertyKey_ColorPrimaries,(__bridge id)kCVImageBufferColorPrimaries_ITU_R_709_2],
        @[(__bridge id)kVTCompressionPropertyKey_TransferFunction,(__bridge id)kCVImageBufferTransferFunction_sRGB],
        @[(__bridge id)kVTCompressionPropertyKey_YCbCrMatrix,(__bridge id)(matrix601?kCVImageBufferYCbCrMatrix_ITU_R_601_4:kCVImageBufferYCbCrMatrix_ITU_R_709_2)]
    ];
    for(NSArray *setting in settings){
        status=VTSessionSetProperty(_session,(__bridge CFStringRef)setting[0],(__bridge CFTypeRef)setting[1]);
        if(status){if(error)*error=encoderError(status,[NSString stringWithFormat:@"Encoder setting %@",setting[0]]);return nil;}
    }
    status=VTCompressionSessionPrepareToEncodeFrames(_session);
    if(status){if(error)*error=encoderError(status,@"Prepare encoder failed");return nil;}
    CFTypeRef hardware=NULL;status=VTSessionCopyProperty(_session,kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,NULL,&hardware);
    _state.hardware=!status && hardware && CFGetTypeID(hardware)==CFBooleanGetTypeID() && CFBooleanGetValue(hardware);
    if(hardware)CFRelease(hardware);
    if(!_state.hardware){if(error)*error=encoderError(status ?: paramErr,@"Hardware encoder was not selected");return nil;}
    return self;
}
- (BOOL)submit:(CMSampleBufferRef)sample sequence:(uint64_t)sequence captureTime:(double)captureTime error:(NSError **)error {
    CVPixelBufferRef pixel=sample?CMSampleBufferGetImageBuffer(sample):NULL;
    CMTime pts=sample?CMSampleBufferGetPresentationTimeStamp(sample):kCMTimeInvalid;
    if(!pixel || CVPixelBufferGetWidth(pixel)!=(size_t)_width || CVPixelBufferGetHeight(pixel)!=(size_t)_height || !CMTIME_IS_NUMERIC(pts)) {
        if(error)*error=encoderError(paramErr,@"Invalid capture sample");return NO;
    }
    [_sessionLock lock];
    if(!_session){[_sessionLock unlock];if(error)*error=encoderError(paramErr,@"Encoder stopped");return NO;}
    if(dispatch_semaphore_wait(_state.credits,DISPATCH_TIME_NOW)){
        [_state.lock lock];_state.busy++;if(_state.submitted>=30)_state.steadyBusy++;[_state.lock unlock];[_sessionLock unlock];return NO;
    }
    IMLProResInput *input=[IMLProResInput new];input.state=_state;input->sample=(CMSampleBufferRef)CFRetain(sample);
    input->sequence=sequence;input->captureTime=captureTime;input->submitTime=NSProcessInfo.processInfo.systemUptime;
    // SCK video-range NV12 can contain sRGB values while carrying a Rec.709
    // transfer tag. VT otherwise converts them again to the requested sRGB.
    if(self.normalizeSRGBCaptureMetadata)
        CVBufferSetAttachment(pixel,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_sRGB,kCVAttachmentMode_ShouldPropagate);
    void *held=(void *)CFBridgingRetain(input);
    OSStatus status=VTCompressionSessionEncodeFrame(_session,pixel,pts,CMTimeMake(1,60),NULL,held,NULL);
    if(status){
        (void)CFBridgingRelease(held);dispatch_semaphore_signal(_state.credits);
        [_state.lock lock];_state.errors++;[_state.lock unlock];
        if(error)*error=encoderError(status,@"Submit encode failed");
    }else{[_state.lock lock];_state.submitted++;[_state.lock unlock];}
    [_sessionLock unlock];return !status;
}
- (void)invalidate {
    [_sessionLock lock];
    if(_session){VTCompressionSessionCompleteFrames(_session,kCMTimeInvalid);VTCompressionSessionInvalidate(_session);CFRelease(_session);_session=NULL;}
    [_sessionLock unlock];
}
- (NSDictionary *)metrics {
    [_state.lock lock];NSDictionary *result=@{@"submitted":@(_state.submitted),@"completed":@(_state.completed),
        @"busy_drops":@(_state.busy),@"errors":@(_state.errors),@"payload_bytes":@(_state.payload),
        @"maximum_frame_bytes":@(_state.maximumPayload),@"hardware":@(_state.hardware),
        @"maximum_capture_hold_ms":@(_state.maximumCaptureHoldMs),
        @"capture_holds_over_33_ms":@(_state.holdsOver33Ms),
        @"capture_holds_over_66_ms":@(_state.holdsOver66Ms),
        @"steady_maximum_capture_hold_ms":@(_state.steadyMaximumCaptureHoldMs),
        @"steady_capture_holds_over_33_ms":@(_state.steadyHoldsOver33Ms),
        @"steady_capture_holds_over_66_ms":@(_state.steadyHoldsOver66Ms),
        @"steady_busy_drops":@(_state.steadyBusy),@"steady_warmup_accepted_frames":@30};[_state.lock unlock];return result;
}
- (void)dealloc { [self invalidate]; }
@end
