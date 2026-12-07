#import "EngineInternal.h"

// CGDisplayStream may recycle a retained IOSurface unless its use count is
// raised. Attach the lease to the pixel buffer, so every asynchronous sample
// and GPU pixel-buffer reference keeps the producer surface unavailable.
@interface IMLLegacySurfaceLease : NSObject {
  IOSurfaceRef _surface;
}
- (instancetype)initWithSurface:(IOSurfaceRef)surface;
@end
@implementation IMLLegacySurfaceLease
- (instancetype)initWithSurface:(IOSurfaceRef)surface {
  if ((self = [super init])) {
    _surface = (IOSurfaceRef)CFRetain(surface);
    IOSurfaceIncrementUseCount(_surface);
  }
  return self;
}
- (void)dealloc {
  IOSurfaceDecrementUseCount(_surface);
  CFRelease(_surface);
}
@end

@implementation IMLEngine (Capture)
- (void)startAnimation {
  NSScreen *sourceScreen = nil;
  for (NSScreen *s in NSScreen.screens)
    if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] ==
        (self.config.captureDisplayID ?: self.virtualDisplay.displayID))
      sourceScreen = s;
  if (!sourceScreen) {
    if (_sourceScreenAttempts++ < 30 && !_stopped) {
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                     dispatch_get_main_queue(), ^{
                       [self startAnimation];
                     });
      return;
    }
    [self finish:@"Synthetic source display unavailable"];
    return;
  }
  self.sourceWindow =
      [[IMLDisplayWindow alloc] initWithContentRect:sourceScreen.frame
                                  styleMask:NSWindowStyleMaskBorderless
                                    backing:NSBackingStoreBuffered
                                      defer:NO
                                     screen:sourceScreen];
  if ([self.localStage isEqual:@"source"]) {
    _start = clockNow();
    _cpuStart = cpuNow();
  }
  self.sourceWindow.releasedWhenClosed = NO;
  self.sourceWindow.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
  self.sourceWindow.sharingType = NSWindowSharingReadOnly;
  self.sourceWindow.ignoresMouseEvents = YES;
  // Keep the fixture above ordinary apps restored onto this virtual desktop.
  // It stays below menu-bar/system UI and remains eligible for display capture.
  self.sourceWindow.level = NSFloatingWindowLevel;
  [self.sourceWindow setFrame:sourceScreen.frame display:YES];
  [self status:[NSString
                   stringWithFormat:@"Source screen %@, window %@",
                                    NSStringFromRect(sourceScreen.frame),
                                    NSStringFromRect(self.sourceWindow.frame)]];
  CAMetalLayer * (^makeLayer)(NSWindow *, BOOL) = ^(NSWindow *w, BOOL small) {
    // Borderless command-line windows need an explicit content view. Rendering
    // a detached Metal layer still completes GPU work but never reaches capture.
    w.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, w.frame.size.width, w.frame.size.height)];
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = self.device;
    l.opaque = YES;
    BOOL linear = [self.config.captureFormat hasPrefix:@"linear"];
    l.pixelFormat = linear ? MTLPixelFormatRGBA16Float
                         : (self.config.bits == 10 ? MTLPixelFormatBGR10A2Unorm
                                                  : MTLPixelFormatBGRA8Unorm);
    l.wantsExtendedDynamicRangeContent = linear;
    l.framebufferOnly = !(self.config.profile && self.config.bits == 10);
    l.maximumDrawableCount = 3;
    l.displaySyncEnabled = !self.config.sourceImmediate;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(
        linear ? kCGColorSpaceExtendedLinearSRGB : colorSpaceName(self.config.sourceColorSpace));
    l.colorspace = space;
    CGColorSpaceRelease(space);
    w.contentView.layer = l;
    w.contentView.wantsLayer = YES;
    l.frame = w.contentView.bounds;
    l.contentsScale = MAX(1, sourceScreen.backingScaleFactor);
    l.drawableSize = small ? CGSizeMake(1920, 1080)
                           : CGSizeMake(self.config.width, self.config.height);
    [w orderFrontRegardless];
    [CATransaction flush];
    [self status:[NSString stringWithFormat:@"Source view %@, layer %@, scale %.1f, attached %d",
       NSStringFromRect(w.contentView.bounds), NSStringFromRect(l.frame), l.contentsScale, w.contentView.layer == l]];
    return l;
  };
  self.sourceLayer = makeLayer(self.sourceWindow, NO);
  [NSApp unhide:nil];
  [self.sourceWindow makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];
  [CATransaction flush];
  NSError *error = nil;
  MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
  p.vertexFunction = [self.library newFunctionWithName:@"vertexMain"];
  p.fragmentFunction = [self.library newFunctionWithName:@"noiseFragment"];
  p.colorAttachments[0].pixelFormat = self.sourceLayer.pixelFormat;
  self.sourcePipeline =
      [self.device newRenderPipelineStateWithDescriptor:p error:&error];
  if (!self.sourcePipeline) {
    [self finish:error.description];
    return;
  }
  self.sourceGPUQueue = [self.device newCommandQueue];
  self.sourceQueue = dispatch_queue_create(
      "glasslink.source",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                              QOS_CLASS_USER_INTERACTIVE, 0));
  if ([self.config.sourceClock isEqual:@"displaylink"]) {
    if (@available(macOS 14.0, *)) {
      CADisplayLink *link =
          [sourceScreen displayLinkWithTarget:self
                                     selector:@selector(sourceTick:)];
      link.preferredFrameRateRange = CAFrameRateRangeMake(
          self.config.sourceFPS ?: self.config.fps,
          self.config.sourceFPS ?: self.config.fps,
          self.config.sourceFPS ?: self.config.fps);
      self.sourceDisplayLink = link;
      [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
      return;
    }
  }
  self.animationTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                               self.sourceQueue);
  dispatch_source_set_timer(self.animationTimer,
                            dispatch_time(DISPATCH_TIME_NOW, 0),
                            NSEC_PER_SEC / (self.config.sourceFPS ?: self.config.fps), NSEC_PER_MSEC);
  __weak IMLEngine *weakSelf = self;
  dispatch_source_set_event_handler(self.animationTimer, ^{
    [weakSelf drawSource];
  });
  dispatch_resume(self.animationTimer);
}
- (void)sourceTick:(id)sender {
  if (_stopped || atomic_exchange(&_sourceBusy, YES))
    return;
  dispatch_async(self.sourceQueue, ^{
    [self drawSource];
    atomic_store(&self->_sourceBusy, NO);
  });
}
- (void)drawSource {
  if (_stopped)
    return;
  if ([self.localStage isEqual:@"source"] && self.config.frameLimit > 0 &&
      _sourceFrame >= (NSUInteger)self.config.frameLimit)
    return;
  @autoreleasepool {
    double sourceBegin = clockNow();
    uint32_t frame = (uint32_t)++self->_sourceFrame;
    [self cadence:@"source_submitted" time:clockNow()];
    atomic_store(&self->_sourceTimes[frame % 4096], clockNow());
    [self.sourceTiming submitted:frame at:clockNow()];
    id<MTLCommandBuffer> cb = [self.sourceGPUQueue commandBuffer];
    if (self.sourceTiming) {
      IMLSourceTiming *timing = self.sourceTiming;
      [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        [timing completed:frame at:completed.GPUEndTime];
      }];
    }
    ShaderParams params = {(uint32_t)self.config.width,
                           (uint32_t)self.config.height,
                           (uint32_t)self.config.bits,
                           [self.config.captureFormat hasPrefix:@"linear"] ? 3 : [self.config.sourcePattern isEqual:@"ramp"] ? 4 : [self.config.sourcePattern isEqual:@"colors"] ? 5 : [self.config.sourcePattern isEqual:@"sparse"] ? 6 : [self.config.sourcePattern isEqual:@"mixed"] ? 7 : [self.config.sourcePattern isEqual:@"burst"] ? 8 : [self.config.sourcePattern isEqual:@"fade"] ? 9 : [self.config.sourcePattern isEqual:@"scroll"] ? 10 : [self.config.sourcePattern isEqual:@"tiny"] ? 11 : [self.config.sourcePattern isEqual:@"chroma"] ? 12 : 0};
    for (CAMetalLayer *l in @[ self.sourceLayer ]) {
      double drawableBegin = clockNow();
      id<CAMetalDrawable> d = [l nextDrawable];
      double drawableReady = clockNow();
      if (frame >= 30 && self.config.profile)
        add(self->_stats, @"source_drawable_wait", (drawableReady - drawableBegin) * 1000);
      if (!d)
        continue;
      MTLRenderPassDescriptor *r =
          [MTLRenderPassDescriptor renderPassDescriptor];
      r.colorAttachments[0].texture = d.texture;
      r.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      r.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:r];
      [e setRenderPipelineState:self.sourcePipeline];
      [e setFragmentBytes:&frame length:sizeof(frame) atIndex:0];
      [e setFragmentBytes:&params length:sizeof(params) atIndex:1];
      [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [e endEncoding];
      // One source readback validates the known ramp before WindowServer capture.
      // Keep it outside the measured frames and never read back every source frame.
      if (frame == 16 && self.config.profile && self.config.bits == 10 &&
          self.config.width >= 1536) {
        BOOL linear = l.pixelFormat == MTLPixelFormatRGBA16Float;
        NSUInteger bytesPerPixel = linear ? 8 : 4;
        id<MTLBuffer> probe = [self.device newBufferWithLength:1024 * bytesPerPixel
                                                 options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:d.texture sourceSlice:0 sourceLevel:0
                 sourceOrigin:MTLOriginMake(512, self.config.height / 2 - 80, 0)
                   sourceSize:MTLSizeMake(1024, 1, 1) toBuffer:probe
            destinationOffset:0 destinationBytesPerRow:1024 * bytesPerPixel
       destinationBytesPerImage:1024 * bytesPerPixel];
        [blit endEncoding];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
          unsigned maxError = 0, distinct = 0;
          BOOL seen[1024] = {0};
          for (unsigned x = 0; x < 1024; x++) {
            double value;
            if (linear) {
              value = ((const _Float16 *)probe.contents)[x * 4];
              value = value < .018 ? value * 4.5 : 1.099 * pow(value, .45) - .099;
            } else
              value = (((const uint32_t *)probe.contents)[x] & 1023) / 1023.;
            unsigned code = (unsigned)llround(fmin(1, fmax(0, value)) * 1023);
            maxError = MAX(maxError, (unsigned)abs((int)code - (int)x));
            if (!seen[code]) { seen[code] = YES; distinct++; }
          }
          @synchronized(self->_stats) {
            self->_sourcePrecision = @{@"distinct_levels": @(distinct),
                @"max_error_10bit_codes": @(maxError),
                @"verified": @(completed.status == MTLCommandBufferStatusCompleted &&
                               distinct >= 1000 && maxError <= 1)};
          }
        }];
      }
      if (l == self.sourceLayer && self.config.profile) {
        [d addPresentedHandler:^(id<MTLDrawable> presented) {
          double t = presented.presentedTime;
          [self cadence:@"source_presented" time:t];
          @synchronized(self->_stats) {
            if (t > 0 && self->_lastSourcePresent > 0 && frame >= 30)
              add(self->_stats, @"source_present_interval",
                  (t - self->_lastSourcePresent) * 1000);
            if (t > 0)
              self->_lastSourcePresent = t;
          }
        }];
      }
      [cb presentDrawable:d];
      if (frame >= 30 && self.config.profile)
        add(self->_stats, @"source_encode_submission", (clockNow() - drawableReady) * 1000);
    }
    if (frame >= 30) {
      add(self->_stats, @"source_draw_submission",
          (clockNow() - sourceBegin) * 1000);
      [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        add(self->_stats, @"source_gpu",
            (completed.GPUEndTime - completed.GPUStartTime) * 1000);
      }];
    }
    if ([self.localStage isEqual:@"source"]) {
      [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        double t = clockNow();
        self->_completed++;
        if (self->_completed == 31)
          self->_measuredFirst = t;
        self->_lastComplete = t;
        if (self->_completed >= (NSUInteger)self.config.frameLimit) {
          [self markEnd];
          dispatch_async(dispatch_get_main_queue(), ^{
            if (self.config.screenshotPath.length) {
              [CATransaction flush];
              self->_screenshotVerified = @([self screenshot]);
              if (!self->_screenshotVerified.boolValue) {
                [self finish:@"Synthetic source on-screen screenshot verification failed"]; return;
              }
            }
            [self finish:completed.error.description];
          });
        }
      }];
    }
    [cb commit];
  }
}
- (void)beginCapture {
  [self holdAwake:NO];
  if (self.config.sourceTimingFile.length) {
    self.sourceTiming = [[IMLSourceTiming alloc] initWithPath:self.config.sourceTimingFile
        writer:[self.localStage isEqual:@"source"]];
    if (!self.sourceTiming) { [self finish:@"Source timing metadata file unavailable or invalid"]; return; }
  }
  if (![self setupGPU:NO])
    return;
  if (!self.virtualDisplay && !self.config.captureDisplayID) {
  IMLVirtualDescriptor *d =
      [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  if (!d) {
    [self finish:@"This OS does not support virtual displays"];
    return;
  }
  d.name = @"glassLink";
  d.maxPixelsWide = (uint32_t)self.config.width;
  d.maxPixelsHigh = (uint32_t)self.config.height;
  d.sizeInMillimeters = CGSizeMake(596, 335);
  d.queue = dispatch_get_main_queue();
  d.vendorID = 0xeeee;
  d.productID = 0x6101;
  d.serialNum = 0x1a4c0001;
  d.serialNumber = 0x1a4c0001;
  d.whitePoint = NSMakePoint(.3127, .329);
  d.redPrimary = NSMakePoint(.64, .33);
  d.greenPrimary = NSMakePoint(.30, .60);
  d.bluePrimary = NSMakePoint(.15, .06);
  if ([self.config.colorSpace isEqual:@"display-p3"]) {
    d.productID = 0x6102; d.serialNum = 0x1a4c0002; d.serialNumber = 0x1a4c0002;
    d.redPrimary = NSMakePoint(.68, .32);
    d.greenPrimary = NSMakePoint(.265, .69);
  }
  self.virtualDisplay =
      [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  IMLVirtualSettings *s = [NSClassFromString(@"CGVirtualDisplaySettings") new];
  s.hiDPI = YES;
  id mode = [NSClassFromString(@"CGVirtualDisplayMode") alloc];
  if (self.config.virtualTransferFunction >= 0) {
    SEL method = @selector(initWithWidth:height:refreshRate:transferFunction:);
    NSMethodSignature *signature = [mode methodSignatureForSelector:method];
    if (!signature || signature.numberOfArguments != 6 || strcmp([signature getArgumentTypeAtIndex:5],@encode(uint32_t))) {
      [self finish:@"This OS does not expose the tested virtual transfer-function ABI"]; return;
    }
    mode = [mode initWithWidth:(uint32_t)self.config.width/2 height:(uint32_t)self.config.height/2
        refreshRate:(self.config.virtualRefreshHz ?: self.config.fps) transferFunction:(uint32_t)self.config.virtualTransferFunction];
  } else {
    mode = [mode initWithWidth:(uint32_t)self.config.width/2 height:(uint32_t)self.config.height/2 refreshRate:(self.config.virtualRefreshHz ?: self.config.fps)];
  }
  if (!mode) { [self finish:@"Virtual mode experiment was rejected"]; return; }
  s.modes = @[mode];
  if (!self.virtualDisplay || ![self.virtualDisplay applySettings:s]) {
    [self finish:@"Virtual display creation failed"];
    return;
  }
  }
  if ([self.localStage isEqual:@"source"]) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
                     self->_start = clockNow();
                     self->_cpuStart = cpuNow();
                     [self startAnimation];
                   });
    return;
  }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                 dispatch_get_main_queue(), ^{
                   if (self.config.animate && !self.config.externalSource && self.config.sourceWarmup > 0) {
                     [self startAnimation];
                     dispatch_after(
                         dispatch_time(DISPATCH_TIME_NOW,
                                       self.config.sourceWarmup * NSEC_PER_SEC),
                         dispatch_get_main_queue(), ^{
                           [self configureCapture];
                         });
                   } else
                     [self configureCapture];
                 });
}
// Explicit experimental fallback. This API is obsolete on modern macOS;
// resolve dynamically, never replace ScreenCaptureKit silently.
- (void)startLegacyCapture {
  typedef void (^FrameHandler)(int,uint64_t,IOSurfaceRef,CFTypeRef);
  typedef CFTypeRef (*CreateLegacy)(uint32_t,size_t,size_t,int32_t,CFDictionaryRef,dispatch_queue_t,FrameHandler);
  typedef int (*StartLegacy)(CFTypeRef);
  CreateLegacy create = dlsym(RTLD_DEFAULT,"CGDisplayStreamCreateWithDispatchQueue");
  StartLegacy start = dlsym(RTLD_DEFAULT,"CGDisplayStreamStart");
  StartLegacy stop = dlsym(RTLD_DEFAULT,"CGDisplayStreamStop");
  CFStringRef *minimum = dlsym(RTLD_DEFAULT,"kCGDisplayStreamMinimumFrameTime");
  CFStringRef *depth = dlsym(RTLD_DEFAULT,"kCGDisplayStreamQueueDepth");
  CFStringRef *matrix = dlsym(RTLD_DEFAULT,"kCGDisplayStreamYCbCrMatrix");
  CFStringRef *colorSpace = dlsym(RTLD_DEFAULT,"kCGDisplayStreamColorSpace");
  CFStringRef *showCursor = dlsym(RTLD_DEFAULT,"kCGDisplayStreamShowCursor");
  if (!create || !start || !stop || !minimum || !depth || !matrix || !showCursor) { [self finish:@"Legacy display capture is unavailable on this OS"]; return; }
  if (self.config.bits == 10 && ![self.config.captureFormat isEqual:@"rgb10"]) { [self finish:@"Legacy 10-bit capture requires rgb10"]; return; }
  uint32_t display = self.config.captureDisplayID ?: self.virtualDisplay.displayID;
  _effectiveCaptureRate = self.config.captureRate ?: self.config.fps*2;
  NSMutableDictionary *properties = [@{(__bridge id)*minimum:@(_effectiveCaptureRate<0 ? 0 : 1./_effectiveCaptureRate),
    (__bridge id)*depth:@(self.config.captureDepth),(__bridge id)*showCursor:@YES,(__bridge id)*matrix:(id)kCGDisplayStreamYCbCrMatrix_ITU_R_709_2} mutableCopy];
  if (colorSpace) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(colorSpaceName(self.config.colorSpace));
    if (space) { properties[(__bridge id)*colorSpace] = (__bridge id)space; CGColorSpaceRelease(space); }
  }
  OSType format = self.config.bits == 10 ? kCVPixelFormatType_ARGB2101010LEPacked :
    (self.config.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
  _captureDisplay = @{@"display_id":@(display),@"capture_backend":@"displaystream",@"obsolete_api":@YES};
  __weak IMLEngine *weakSelf = self;
  __block CFTypeRef streamLifetime = NULL;
  dispatch_queue_t callbackQueue = self.captureQueue;
  _legacyCapture = create(display,self.config.width,self.config.height,format,(__bridge CFDictionaryRef)properties,self.captureQueue,
    ^(int status,uint64_t time,IOSurfaceRef surface,CFTypeRef update) {
      if (status == 3) {
        // Releasing the stream also destroys its callback and captured __block
        // storage. Clear ownership first, then release after this callback exits.
        CFTypeRef stoppedStream = streamLifetime;
        streamLifetime = NULL;
        if (stoppedStream) dispatch_async(callbackQueue, ^{ CFRelease(stoppedStream); });
        return;
      }
      (void)update; IMLEngine *self = weakSelf; if (!self || self->_stopped || status!=0 || !surface) return;
      CVPixelBufferRef pixel = NULL; CMVideoFormatDescriptionRef description = NULL; CMSampleBufferRef sample = NULL;
      if (CVPixelBufferCreateWithIOSurface(NULL,surface,NULL,&pixel)!=kCVReturnSuccess) { [self finish:@"Legacy capture surface mapping failed"]; return; }
      IMLLegacySurfaceLease *lease = [[IMLLegacySurfaceLease alloc] initWithSurface:surface];
      // CFArray owns the Objective-C lease through standard retain callbacks.
      CVBufferSetAttachment(pixel,CFSTR("dev.kfpv.glasslink.legacy-surface-lease"),
          (__bridge CFArrayRef)@[lease],kCVAttachmentMode_ShouldNotPropagate);
      CVBufferSetAttachment(pixel,kCVImageBufferYCbCrMatrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
      CVBufferSetAttachment(pixel,kCVImageBufferColorPrimariesKey,kCVImageBufferColorPrimaries_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
      CVBufferSetAttachment(pixel,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_ITU_R_709_2,kCVAttachmentMode_ShouldPropagate);
      CMSampleTimingInfo timing = {kCMTimeInvalid,time ? CMClockMakeHostTimeFromSystemUnits(time) : CMClockGetTime(CMClockGetHostTimeClock()),kCMTimeInvalid};
      OSStatus result = CMVideoFormatDescriptionCreateForImageBuffer(NULL,pixel,&description);
      if (!result) result = CMSampleBufferCreateReadyWithImageBuffer(NULL,pixel,description,&timing,&sample);
      if (!result) [self processSample:sample type:SCStreamOutputTypeScreen];
      else [self finish:@"Legacy capture sample creation failed"];
      if (sample) CFRelease(sample); if (description) CFRelease(description); CFRelease(pixel);
    });
  streamLifetime = _legacyCapture;
  if (!_legacyCapture || start(_legacyCapture)) {
    if (_legacyCapture) { CFRelease(_legacyCapture); _legacyCapture = NULL; streamLifetime = NULL; }
    [self finish:@"Legacy capture could not start on this display"]; return;
  }
  [self status:@"Legacy capture started"];
  if (self.config.animate && !self.config.externalSource && !self.sourceWindow) [self startAnimation];
  if (![self.localStage isEqual:@"capture"] && ![self.localStage isEqual:@"prepare"])
    dispatch_async(self.workQueue, ^{ [self runSender]; });
}
- (void)configureCapture {
  if (_stopped) return;
  if ([self.config.captureBackend isEqual:@"displaystream"]) { [self startLegacyCapture]; return; }
  [SCShareableContent
      getShareableContentExcludingDesktopWindows:NO
                             onScreenWindowsOnly:NO
                               completionHandler:^(SCShareableContent *content,
                                                   NSError *error) {
                                 if (error) {
                                   [self finish:error.description];
                                   return;
                                 }
                                 SCDisplay *display = nil;
                                 for (SCDisplay *d in content.displays)
                                   if (d.displayID ==
                                       (self.config.captureDisplayID ?: self.virtualDisplay.displayID))
                                     display = d;
                                 if (!display) {
                                   [self finish:@"Virtual display not "
                                                @"available to capture"];
                                   return;
                                 }
                                 CGDisplayModeRef mode =
                                     CGDisplayCopyDisplayMode(
                                         display.displayID);
                                 NSMutableDictionary *info = [@{
                                   @"capture_display_width" : @(display.width),
                                   @"capture_display_height" :
                                       @(display.height),
                                   @"capture_display_frame" : NSStringFromRect(display.frame),
                                   @"capture_cg_bounds" : NSStringFromRect(CGDisplayBounds(display.displayID)),
                                   @"mode_width" :
                                       @(CGDisplayModeGetWidth(mode)),
                                   @"mode_height" :
                                       @(CGDisplayModeGetHeight(mode)),
                                   @"mode_pixel_width" :
                                       @(CGDisplayModeGetPixelWidth(mode)),
                                   @"mode_pixel_height" :
                                       @(CGDisplayModeGetPixelHeight(mode)),
                                   @"mode_refresh_hz" :
                                       @(CGDisplayModeGetRefreshRate(mode))
                                 } mutableCopy];
                                 CFStringRef (*encoding)(CGDisplayModeRef) =
                                     dlsym(RTLD_DEFAULT,
                                           "CGDisplayModeCopyPixelEncodin"
                                           "g");
                                 if (encoding) {
                                   CFStringRef value = encoding(mode);
                                   if (value)
                                     info[@"mode_pixel_encoding"] =
                                         CFBridgingRelease(value);
                                 }
                                 if (mode)
                                   CGDisplayModeRelease(mode);
                                 self->_captureDisplay = info;
                                 SCStreamConfiguration *c =
                                     [SCStreamConfiguration new];
                                 c.width = self.config.width;
                                 c.height = self.config.height;
                                 self->_effectiveCaptureRate =
                                     self.config.captureRate
                                         ?: MIN(120, self.config.fps * 2);
                                 c.minimumFrameInterval = CMTimeMake(
                                     1, (int32_t)self->_effectiveCaptureRate);
                                 if (self.config.captureRate == -1)
                                   c.minimumFrameInterval = kCMTimeZero;
                                 c.queueDepth = self.config.captureDepth;
                                 c.pixelFormat =
                                     self.config.bits == 10
                                         ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
                                         : (self.config.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
                                 if ([self.config.captureFormat isEqual:@"p010"])
                                   c.pixelFormat = self.config.fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
                                 if ([self.config.captureFormat
                                         isEqual:@"rgb10"])
                                   c.pixelFormat =
                                       kCVPixelFormatType_ARGB2101010LEPacked;
                                 if ([self.config.captureFormat
                                         isEqual:@"bgra"])
                                   c.pixelFormat = kCVPixelFormatType_32BGRA;
                                 // Explicit sRGB conversion on packed RGB10 merges
                                 // shadow codes on this calibrated virtual display.
                                 // Native RGB10 preserves all 1024 source levels.
                                 if ([self.config.videoCodec isEqual:@"raw"] || ![self.config.captureFormat isEqual:@"rgb10"])
                                   c.colorSpaceName = colorSpaceName(self.config.colorSpace);
                                 // Color space and YCbCr matrix are separate. The
                                 // renderer uses Rec.709 coefficients at both depths.
                                 CFStringRef *rec709Matrix = dlsym(RTLD_DEFAULT, "kCGDisplayStreamYCbCrMatrix_ITU_R_709_2");
                                 if (rec709Matrix) c.colorMatrix = *rec709Matrix;
                                 if ([self.config.captureFormat hasPrefix:@"linear"]) {
                                   c.pixelFormat = kCVPixelFormatType_64RGBAHalf;
                                   c.colorSpaceName = kCGColorSpaceExtendedLinearSRGB;
                                   if (![self.config.captureFormat isEqual:@"linear"]) {
                                     if (@available(macOS 15.0, *))
                                       c.captureDynamicRange = [self.config.captureFormat isEqual:@"linear-canonical"]
                                           ? SCCaptureDynamicRangeHDRCanonicalDisplay
                                           : SCCaptureDynamicRangeHDRLocalDisplay;
                                     else {
                                       [self finish:@"HDR capture requires macOS 15 or newer"];
                                       return;
                                     }
                                   }
                                 }
                                 c.colorMatrix =
                                     kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
                                 c.showsCursor = YES;
                                 c.capturesAudio = self.config.audioEnabled;
                                 if (c.capturesAudio) {
                                   c.sampleRate = 48000; c.channelCount = 2;
                                   c.excludesCurrentProcessAudio = YES;
                                 }
                                 if (@available(macOS 14.0, *))
                                   c.captureResolution =
                                       SCCaptureResolutionBest;
                                 SCContentFilter *f = [self.config.captureFilter isEqual:@"applications"]
                                     ? [[SCContentFilter alloc] initWithDisplay:display excludingApplications:@[] exceptingWindows:@[]]
                                     : [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
                                 info[@"filter"] = self.config.captureFilter;
                                 info[@"source_window_in_shareable_content"] = @NO;
                                 for (SCWindow *window in content.windows)
                                   if (window.windowID == self.sourceWindow.windowNumber) {
                                     info[@"source_window_in_shareable_content"] = @YES;
                                     info[@"source_window_frame"] = NSStringFromRect(window.frame);
                                   }
                                 self.capture =
                                     [[SCStream alloc] initWithFilter:f
                                                        configuration:c
                                                             delegate:self];
                                 NSError *outputError = nil;
                                 if (![self.capture
                                            addStreamOutput:self
                                                       type:
                                                           SCStreamOutputTypeScreen
                                         sampleHandlerQueue:self.captureQueue
                                                      error:&outputError]) {
                                   [self finish:outputError.description];
                                   return;
                                 }
                                 if (c.capturesAudio && ![self.capture addStreamOutput:self
                                     type:SCStreamOutputTypeAudio
                                     sampleHandlerQueue:dispatch_queue_create("glasslink.audio.capture", DISPATCH_QUEUE_SERIAL)
                                     error:&outputError]) {
                                   [self finish:outputError.description]; return;
                                 }
                                 [self.capture
                                     startCaptureWithCompletionHandler:^(
                                         NSError *error) {
                                       if (error)
                                         [self finish:error.description];
                                       else {
                                         [self status:@"Capture started"];
                                         dispatch_async(
                                             dispatch_get_main_queue(), ^{
                                               if (self.config.animate && !self.config.externalSource &&
                                                   !self.sourceWindow)
                                                 [self startAnimation];
                                             });
                                         if (![self.localStage isEqual:@"capture"] &&
                                             ![self.localStage isEqual:@"prepare"])
                                           dispatch_async(self.workQueue, ^{
                                             [self runSender];
                                           });
                                       }
                                     }];
                               }];
}
- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sample
                   ofType:(SCStreamOutputType)type {
  [self processSample:sample type:type];
}
// Deliberately slow, isolated correctness probe. Never enabled by the GUI.
// Compare every pixel using the production shader, then ask whether capture
// metadata's candidate tiles included every changed block.
- (void)verifyDirtyMetadata:(CVPixelBufferRef)pixel info:(NSDictionary *)info {
  if (!pixel || !CVPixelBufferIsPlanar(pixel)) return;
  if (!_dirtyVerificationPixel) { _dirtyVerificationPixel=CVPixelBufferRetain(pixel); return; }
  NSUInteger w=CVPixelBufferGetWidth(pixel), h=CVPixelBufferGetHeight(pixel);
  NSUInteger bw=(w+15)/16, bh=(h+15)/16, cols=(w+255)/256, tiles=cols*((h+255)/256);
  BOOL compatible=CVPixelBufferGetWidth(_dirtyVerificationPixel)==w && CVPixelBufferGetHeight(_dirtyVerificationPixel)==h &&
    CVPixelBufferGetPixelFormatType(pixel)==CVPixelBufferGetPixelFormatType(_dirtyVerificationPixel);
  NSMutableDictionary *result=_stats[@"_dirty_verification"];
  if (!result) _stats[@"_dirty_verification"]=result=[@{@"stride":@(self.config.dirtyVerifyStride),@"pairs":@0,@"missing_metadata":@0,@"changed_blocks":@0,@"outside_candidate_blocks":@0,@"candidate_tiles":@0,@"total_tiles":@0} mutableCopy];
  NSArray *rects=info[SCStreamFrameInfoDirtyRects];
  BOOL valid=[rects isKindOfClass:NSArray.class] && tiles<=1024 && compatible;
  uint8_t candidates[1024]={0};
  if (valid) for (id item in rects) {
    CGRect r = CGRectZero; BOOL parsed=NO;
    if ([item isKindOfClass:NSDictionary.class]) parsed=CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)item,&r);
    else if ([item isKindOfClass:NSValue.class] && !strcmp([item objCType],@encode(CGRect))) { [item getValue:&r size:sizeof(r)]; parsed=YES; }
    if (!parsed || !isfinite(r.origin.x) || !isfinite(r.origin.y) || !isfinite(r.size.width) || !isfinite(r.size.height) || r.size.width<0 || r.size.height<0) { valid=NO; break; }
    if (CGRectIsEmpty(r)) continue;
    // Conservative border covers YUV subsampling/conversion at damage edges.
    NSInteger x0=MAX(0,(NSInteger)floor((CGRectGetMinX(r)-4)/256)), y0=MAX(0,(NSInteger)floor((CGRectGetMinY(r)-4)/256));
    NSInteger x1=MIN((NSInteger)cols-1,(NSInteger)floor((CGRectGetMaxX(r)+4)/256)), y1=MIN((NSInteger)((h+255)/256)-1,(NSInteger)floor((CGRectGetMaxY(r)+4)/256));
    for (NSInteger y=y0;y<=y1;y++) for (NSInteger x=x0;x<=x1;x++) candidates[y*cols+x]=1;
  }
  if (!valid) _dirtyVerificationPendingInvalid=YES;
  else for (NSUInteger t=0;t<tiles;t++) _dirtyVerificationCandidates[t] |= candidates[t];
  if (++_dirtyVerificationSequence % MAX(1,self.config.dirtyVerifyStride)) return;
  memcpy(candidates,_dirtyVerificationCandidates,sizeof(candidates));
  valid=valid && !_dirtyVerificationPendingInvalid;
  memset(_dirtyVerificationCandidates,0,sizeof(_dirtyVerificationCandidates));
  _dirtyVerificationPendingInvalid=NO;
  if (!valid) result[@"missing_metadata"]=@([result[@"missing_metadata"] unsignedIntegerValue]+1);
  else {
    NSError *error=nil;
    if (!_dirtyVerifyFullPipeline) _dirtyVerifyFullPipeline=[self.device newComputePipelineStateWithFunction:[self.library newFunctionWithName:@"tileDiff"] error:&error];
    if (!_dirtyVerifyMaskedPipeline) _dirtyVerifyMaskedPipeline=[self.device newComputePipelineStateWithFunction:[self.library newFunctionWithName:@"tileDiffMasked"] error:&error];
    id<MTLBuffer>flags=[self.device newBufferWithLength:(bw*bh+1)*4 options:MTLResourceStorageModeShared];
    id<MTLBuffer>maskedFlags=[self.device newBufferWithLength:(bw*bh+1)*4 options:MTLResourceStorageModeShared];
    CVMetalTextureRef textures[4]={NULL,NULL,NULL,NULL}; BOOL ok=_dirtyVerifyFullPipeline && _dirtyVerifyMaskedPipeline && flags && maskedFlags;
    for (int i=0;i<4;i++) {
      BOOL uv=i%2, ten=CVPixelBufferGetPixelFormatType(pixel)==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || CVPixelBufferGetPixelFormatType(pixel)==kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
      MTLPixelFormat f=ten?(uv?MTLPixelFormatRG16Unorm:MTLPixelFormatR16Unorm):(uv?MTLPixelFormatRG8Unorm:MTLPixelFormatR8Unorm);
      if (CVMetalTextureCacheCreateTextureFromImage(NULL,_textureCache,i<2?pixel:_dirtyVerificationPixel,NULL,f,uv?w/2:w,uv?h/2:h,uv?1:0,&textures[i])) ok=NO;
    }
    if (ok) {
      BOOL completed=YES;
      // Alternate order, using the same retained pair and candidate mask.
      // GPU timestamps exclude setup/allocation; wall timestamps include submit/wait.
      for (NSUInteger pass=0;pass<2;pass++) {
        BOOL masked=([result[@"pairs"] unsignedIntegerValue]%2) ? pass==0 : pass==1;
        id<MTLBuffer>target=masked?maskedFlags:flags;
        ((uint32_t*)target.contents)[bw*bh]=0;
        double wall=clockNow();
        id<MTLCommandBuffer>cb=[self.gpuQueue commandBuffer];id<MTLComputeCommandEncoder>e=[cb computeCommandEncoder];
        [e setComputePipelineState:masked?_dirtyVerifyMaskedPipeline:_dirtyVerifyFullPipeline];
        for(int i=0;i<4;i++)[e setTexture:CVMetalTextureGetTexture(textures[i]) atIndex:i];
        ShaderParams params={(uint32_t)w,(uint32_t)h,(uint32_t)self.config.bits,0};
        [e setBuffer:target offset:0 atIndex:0];[e setBytes:&params length:sizeof(params) atIndex:1];
        if(masked)[e setBytes:candidates length:tiles atIndex:2];
        [e dispatchThreads:MTLSizeMake(bw*bh,1,1) threadsPerThreadgroup:MTLSizeMake(256,1,1)];[e endEncoding];[cb commit];[cb waitUntilCompleted];
        if (cb.status!=MTLCommandBufferStatusCompleted) { completed=NO; result[@"error"]=cb.error.description ?: @"GPU comparison failed"; break; }
        add(_stats,masked?@"dirty_verify_masked_wall":@"dirty_verify_full_wall",(clockNow()-wall)*1000);
        add(_stats,masked?@"dirty_verify_masked_gpu":@"dirty_verify_full_gpu",(cb.GPUEndTime-cb.GPUStartTime)*1000);
      }
      if (completed) {
        NSUInteger changed=0, outside=0, candidateCount=0, mismatches=0;
        uint32_t *v=flags.contents,*masked=maskedFlags.contents;
        for (NSUInteger b=0;b<bw*bh;b++) {
          if(v[b]!=masked[b])mismatches++;
          if (v[b]) { changed++; if (!candidates[(b/bw/16)*cols+(b%bw/16)]) outside++; }
        }
        for (NSUInteger t=0;t<tiles;t++) candidateCount+=candidates[t];
        for (NSString *key in @[@"pairs",@"changed_blocks",@"outside_candidate_blocks",@"candidate_tiles",@"total_tiles",@"masked_mismatch_blocks"]) {
          NSUInteger n=[key isEqual:@"pairs"]?1:[key isEqual:@"changed_blocks"]?changed:[key isEqual:@"outside_candidate_blocks"]?outside:[key isEqual:@"candidate_tiles"]?candidateCount:[key isEqual:@"masked_mismatch_blocks"]?mismatches:tiles;
          result[key]=@([result[key] unsignedIntegerValue]+n);
        }
      }
    } else result[@"error"]=error.description ?: @"Texture comparison setup failed";
    for (int i=0;i<4;i++) if(textures[i])CFRelease(textures[i]);
  }
  CVPixelBufferRelease(_dirtyVerificationPixel);_dirtyVerificationPixel=CVPixelBufferRetain(pixel);
}
- (void)processSample:(CMSampleBufferRef)sample type:(SCStreamOutputType)type {
  if (type == SCStreamOutputTypeAudio && CMSampleBufferIsValid(sample) && self.onAudio) {
    const AudioStreamBasicDescription *format = CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sample));
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    if (!format || format->mFormatID != kAudioFormatLinearPCM || !(format->mFormatFlags & kAudioFormatFlagIsFloat) ||
        format->mBitsPerChannel != 32 || format->mSampleRate != 48000 || format->mChannelsPerFrame != 2 || frames <= 0 || frames > 4096) return;
    struct { AudioBufferList list; AudioBuffer extra; } buffers = {0};
    CMBlockBufferRef retained = NULL;
    OSStatus status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, NULL, &buffers.list, sizeof(buffers),
      kCFAllocatorDefault, kCFAllocatorDefault, kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &retained);
    if (!status) {
      NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)frames * 8];
      if (buffers.list.mNumberBuffers == 1 && buffers.list.mBuffers[0].mDataByteSize >= (NSUInteger)frames * 8) {
        memcpy(data.mutableBytes, buffers.list.mBuffers[0].mData, data.length);
        self.onAudio(data);
      } else if (buffers.list.mNumberBuffers == 2 && buffers.list.mBuffers[0].mDataByteSize >= (NSUInteger)frames * 4 && buffers.extra.mDataByteSize >= (NSUInteger)frames * 4) {
        float *left = buffers.list.mBuffers[0].mData, *right = buffers.extra.mData, *out = data.mutableBytes;
        for (CMItemCount i = 0; i < frames; i++) { out[2*i] = left[i]; out[2*i+1] = right[i]; }
        self.onAudio(data);
      }
    }
    if (retained) CFRelease(retained);
    return;
  }
  if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample))
    return;
  if (!_captureColor && CMSampleBufferGetImageBuffer(sample)) {
    CVPixelBufferRef pixel = CMSampleBufferGetImageBuffer(sample);
    NSMutableDictionary *color = [NSMutableDictionary new];
    for (NSString *key in @[
           (id)kCVImageBufferColorPrimariesKey,
           (id)kCVImageBufferTransferFunctionKey,
           (id)kCVImageBufferYCbCrMatrixKey
         ]) {
      CFTypeRef value =
          CVBufferCopyAttachment(pixel, (__bridge CFStringRef)key, NULL);
      if (value)
        color[key] = CFBridgingRelease(value);
    }
    _captureColor = color;
  }
  NSArray *attachments =
      (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, NO);
  if (![self.config.captureBackend isEqual:@"displaystream"] &&
      (!attachments.count || [attachments[0][SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete)) {
    if (attachments.count && [attachments[0][SCStreamFrameInfoStatus] integerValue] == SCFrameStatusIdle)
      @synchronized(_liveLock) { IMLSetCaptureIdle(&_liveActivityClock, clockNow(), 1); }
    return;
  }
  if (self.config.verifyDirtyMetadata) [self verifyDirtyMetadata:CMSampleBufferGetImageBuffer(sample) info:attachments.count?attachments[0]:@{}];
  if (self.config.profile && _captureCount >= 30 && _captureCount < 34 && attachments.count) {
    NSMutableArray *rows = _stats[@"_dirty_metadata"];
    if (!rows) _stats[@"_dirty_metadata"] = rows = [NSMutableArray new];
    NSMutableDictionary *row = [NSMutableDictionary new];
    for (id key in attachments[0]) row[[key description]] = [attachments[0][key] description];
    [rows addObject:row];
  }
  double callbackTime = clockNow();
  double capturePTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample));
  NSNumber *displayTicks = attachments.count ? attachments[0][SCStreamFrameInfoDisplayTime] : nil;
  double displayTime = displayTicks ? CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits(displayTicks.unsignedLongLongValue)) : 0;
  // Preserve signed differences: an SCK presentation timestamp can be in the
  // future at callback time. Dropping those samples biases latency statistics.
  if (self.config.profile && _captureCount >= 30 && capturePTS > 0 && fabs(callbackTime-capturePTS) < 2)
    add(_stats,@"capture_pts_to_callback_signed",(callbackTime-capturePTS)*1000);
  if (self.config.profile && _captureCount >= 30 && displayTime > 0 && fabs(callbackTime-displayTime) < 2)
    add(_stats,@"capture_display_time_to_callback_signed",(callbackTime-displayTime)*1000);
  if (self.config.profile && _captureCount >= 30 && capturePTS > 0 && callbackTime >= capturePTS && callbackTime-capturePTS < 2)
    add(_stats,@"capture_pts_to_callback",(callbackTime-capturePTS)*1000);
  [self cadence:@"captured" time:callbackTime];
  @synchronized(_liveLock) {
    IMLSetCaptureIdle(&_liveActivityClock, callbackTime, 0);
    _liveCaptureStamp[_liveCaptureIndex] = callbackTime;
    _liveCaptureIndex = (_liveCaptureIndex+1)%4096;
    _liveCaptureCount = MIN(4096,_liveCaptureCount+1);
  }
  if (_captureCount++ >= 30 && _lastCapture > 0)
    add(_stats, @"capture_interval", (callbackTime - _lastCapture) * 1000);
  _lastCapture = callbackTime;
  _actualCaptureFormat =
      CVPixelBufferGetPixelFormatType(CMSampleBufferGetImageBuffer(sample));
  if (self.config.captureDisplayID && !_inspectedCapture) {
    _inspectedCapture = YES;
    CVPixelBufferRef pixel = CMSampleBufferGetImageBuffer(sample);
    CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    uint8_t *base = CVPixelBufferIsPlanar(pixel) ? CVPixelBufferGetBaseAddressOfPlane(pixel, 0) : CVPixelBufferGetBaseAddress(pixel);
    size_t pitch = CVPixelBufferIsPlanar(pixel) ? CVPixelBufferGetBytesPerRowOfPlane(pixel, 0) : CVPixelBufferGetBytesPerRow(pixel);
    NSUInteger samples = 0, neutralWhite = 0, distinct = 0;
    BOOL rgb10 = _actualCaptureFormat == kCVPixelFormatType_ARGB2101010LEPacked;
    BOOL rgbaHalf = _actualCaptureFormat == kCVPixelFormatType_64RGBAHalf;
    BOOL tenPlane = CVPixelBufferIsPlanar(pixel) && self.config.bits == 10;
    int seen[1024] = {0}, minimum = (tenPlane || rgb10 || rgbaHalf) ? 1023 : 255, maximum = 0;
    for (int y = 0; y < self.config.height; y += 4)
      for (int x = 0; x < self.config.width; x += 4) {
        uint8_t *p = base + y * pitch + (CVPixelBufferIsPlanar(pixel) ? x : x * (rgbaHalf ? 8 : 4));
        int value = rgbaHalf ? (int)lround(fmin(1,fmax(0,((const _Float16 *)p)[2]))*1023) : tenPlane ? (((uint16_t *)(base + y * pitch))[x] >> 6) : (rgb10 ? (((uint32_t *)(base + y * pitch))[x] & 1023) : p[0]);
        if (!seen[value]++) distinct++;
        minimum = MIN(minimum, value); maximum = MAX(maximum, value);
        if (_actualCaptureFormat == kCVPixelFormatType_32BGRA && p[0] >= 250 && p[1] >= 250 && p[2] >= 250) neutralWhite++;
        samples++;
      }
    CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    @synchronized(_stats) {
      _stats[@"_capture_inspection"] = @{@"sampled_pixels": @(samples), @"sample_component_bits": @(rgbaHalf ? 16 : (tenPlane || rgb10) ? 10 : 8), @"half_float_inspection_quantized_to_10bit":@(rgbaHalf), @"distinct_luma_or_blue_codes": @(distinct), @"minimum_code": @(minimum), @"maximum_code": @(maximum), @"neutral_white_rgb_pixels": @(neutralWhite)};
    }
  }
  double sourceSubmitted = 0;
  if (([self.localStage isEqual:@"capture"] || [self.localStage isEqual:@"prepare"]) && self.config.animate &&
      self.config.profile && ![self.config.markerMethod isEqual:@"off"]) {
    CVPixelBufferRef pixel = CMSampleBufferGetImageBuffer(sample);
    double probeStart = clockNow();
    BOOL ten = self.config.bits == 10;
    unsigned frameID = 0;
    uint32_t gray[1024] = {0};
    if ([self.config.markerMethod isEqual:@"gpu"]) {
      CVMetalTextureRef y = NULL;
      CVReturn r = CVMetalTextureCacheCreateTextureFromImage(
          NULL, _textureCache, pixel, NULL,
          ten ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm,
          self.config.width, self.config.height, 0, &y);
      if (r) {
        [self finish:@"Marker texture creation failed"];
        return;
      }
      id<MTLCommandBuffer> cb = [self.gpuQueue commandBuffer];
      id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
      ShaderParams params = {(uint32_t)self.config.width,
                             (uint32_t)self.config.height,
                             (uint32_t)self.config.bits, 0};
      [e setComputePipelineState:self.markerPipeline];
      [e setTexture:CVMetalTextureGetTexture(y) atIndex:0];
      [e setBuffer:self.markerOutput offset:0 atIndex:0];
      [e setBytes:&params length:sizeof(params) atIndex:1];
      [e dispatchThreads:MTLSizeMake(1024, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
      [e endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      uint32_t *values = self.markerOutput.contents;
      frameID = values[0];
      memcpy(gray, values + 1, sizeof(gray));
      CFRelease(y);
    } else {
      CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
      BOOL rgb10 = _actualCaptureFormat == kCVPixelFormatType_ARGB2101010LEPacked;
      BOOL bgra = _actualCaptureFormat == kCVPixelFormatType_32BGRA;
      BOOL rgbaHalf = _actualCaptureFormat == kCVPixelFormatType_64RGBAHalf;
      BOOL packedRGB = rgb10 || bgra || rgbaHalf;
      size_t stride = packedRGB ? CVPixelBufferGetBytesPerRow(pixel) : CVPixelBufferGetBytesPerRowOfPlane(pixel, 0);
      uint8_t *base = packedRGB ? CVPixelBufferGetBaseAddress(pixel) : CVPixelBufferGetBaseAddressOfPlane(pixel, 0);
      uint8_t *row = base + (self.config.height / 2 + 16) * stride;
      for (int bit = 0; bit < 16; bit++) {
        int value = rgbaHalf ? (int)lround(fmin(1,fmax(0,((const _Float16 *)row)[(108 + bit * 16)*4]))*(ten ? 1023 : 255)) : rgb10 ? (((uint32_t *)row)[108 + bit * 16] & 1023) : bgra ? row[(108 + bit * 16)*4] : ten ? (((uint16_t *)row)[108 + bit * 16] >> 6)
                        : row[108 + bit * 16];
        if (value > (ten ? 512 : 128))
          frameID |= 1 << bit;
      }
      row = base + (self.config.height / 2 - 80) * stride;
      if (self.config.width >= 1536)
        for (int x = 0; x < 1024; x++)
          gray[x] = rgbaHalf ? (unsigned)lround(fmin(1,fmax(0,((const _Float16 *)row)[(512+x)*4]))*1023) : rgb10 ? (((uint32_t *)row)[512 + x] & 1023) : bgra ? row[(512+x)*4] : ten ? (((uint16_t *)row)[512 + x] >> 6) : row[512 + x];
      if ([self.config.sourcePattern isEqual:@"colors"] && _captureCount >= 30 && frameID > 0 &&
          packedRGB && !rgbaHalf && !_stats[@"_capture_rgb_patches"]) {
        NSMutableArray *patches=[NSMutableArray new];
        for (NSUInteger patch=0;patch<16;patch++) {
          NSUInteger x=(2*patch+1)*self.config.width/32;
          const uint8_t *point=base+(self.config.height/4)*stride+x*4;
          uint32_t word; memcpy(&word,point,sizeof(word));
          double scale=rgb10 ? 1023. : 255.;
          [patches addObject:@[@((rgb10 ? (word>>20)&1023 : point[2])/scale),
                              @((rgb10 ? (word>>10)&1023 : point[1])/scale),
                              @((rgb10 ? word&1023 : point[0])/scale)]];
        }
        _stats[@"_capture_rgb_patches"]=@{@"patches":patches,@"component_bits":@(rgb10 ? 10 : 8),
          @"source_color_space":self.config.sourceColorSpace,@"capture_color_space":self.config.colorSpace,
          @"scope":@"Known synthetic RGB patch centers, before wire conversion and display gamma"};
      }
      if ([self.config.sourcePattern isEqual:@"colors"] && _captureCount >= 30 && frameID > 0 &&
          !_stats[@"_capture_color_patches"] && CVPixelBufferGetPlaneCount(pixel) == 2) {
        double expected[16][3] = {{0,0,0},{.01,.01,.01},{.02,.02,.02},{.04,.04,.04},
          {.08,.08,.08},{.18,.18,.18},{.5,.5,.5},{.75,.75,.75},{1,1,1},
          {1,0,0},{0,1,0},{0,0,1},{0,1,1},{1,0,1},{1,1,0},{.25,.5,.75}};
        if (![self.config.sourceColorSpace isEqual:self.config.colorSpace]) {
          CGColorSpaceRef sourceSpace = CGColorSpaceCreateWithName(colorSpaceName(self.config.sourceColorSpace));
          CGColorSpaceRef destinationSpace = CGColorSpaceCreateWithName(colorSpaceName(self.config.colorSpace));
          for (NSUInteger patch=0; patch<16; patch++) {
            CGFloat components[] = {expected[patch][0],expected[patch][1],expected[patch][2],1};
            CGColorRef source = CGColorCreate(sourceSpace,components);
            CGColorRef converted = CGColorCreateCopyByMatchingToColorSpace(destinationSpace,kCGRenderingIntentRelativeColorimetric,source,NULL);
            if (converted && CGColorGetNumberOfComponents(converted) == 4) {
              const CGFloat *values = CGColorGetComponents(converted);
              for (NSUInteger component=0; component<3; component++) expected[patch][component] = values[component];
            }
            if (converted) CGColorRelease(converted);
            CGColorRelease(source);
          }
          CGColorSpaceRelease(sourceSpace); CGColorSpaceRelease(destinationSpace);
        }
        uint8_t *uvBase = CVPixelBufferGetBaseAddressOfPlane(pixel,1);
        size_t uvPitch = CVPixelBufferGetBytesPerRowOfPlane(pixel,1);
        BOOL full = _actualCaptureFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                    _actualCaptureFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
        double maximumError = 0; NSMutableArray *patches = [NSMutableArray new];
        for (NSUInteger patch = 0; patch < 16; patch++) {
          NSUInteger x = (2*patch+1)*self.config.width/32, y = self.config.height/4;
          uint8_t *yr = base+y*stride, *uvr = uvBase+(y/2)*uvPitch;
          double yc = ten ? ((uint16_t*)yr)[x]>>6 : yr[x];
          double uc = ten ? ((uint16_t*)uvr)[x/2*2]>>6 : uvr[x/2*2];
          double vc = ten ? ((uint16_t*)uvr)[x/2*2+1]>>6 : uvr[x/2*2+1];
          double l = (yc-(full ? 0 : ten ? 64 : 16))/(full ? ten ? 1023. : 255. : ten ? 876. : 219.);
          double u = (uc-(ten ? 512. : 128.))/(full ? ten ? 1023. : 255. : ten ? 896. : 224.);
          double v = (vc-(ten ? 512. : 128.))/(full ? ten ? 1023. : 255. : ten ? 896. : 224.);
          BOOL rec601 = [self.config.yuvMatrix isEqual:@"rec601"];
          double rgb[3] = {l+(rec601 ? 1.402 : 1.5748)*v,l-(rec601 ? .344136 : .1873)*u-(rec601 ? .714136 : .4681)*v,l+(rec601 ? 1.772 : 1.8556)*u};
          for (int component=0; component<3; component++) maximumError = MAX(maximumError,fabs(rgb[component]-expected[patch][component]));
          [patches addObject:@{@"expected_rgb":@[@(expected[patch][0]),@(expected[patch][1]),@(expected[patch][2])],
            @"captured_rgb":@[@(rgb[0]),@(rgb[1]),@(rgb[2])],@"yuv_codes":@[@(yc),@(uc),@(vc)]}];
        }
        _stats[@"_capture_color_patches"] = @{@"patches":patches,@"maximum_encoded_rgb_error":@(maximumError),
          @"full_range":@(full),@"frame_marker":@(frameID),@"matrix":self.config.yuvMatrix,
          @"source_color_space":self.config.sourceColorSpace,@"capture_color_space":self.config.colorSpace,
          @"scope":@"Known on-screen RGB patches to captured YUV, reconstructed with selected production matrix; before display gamma"};
      }
      CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    }
    double sourceTime = atomic_load(&_sourceTimes[frameID % 4096]), gpuEnd = 0;
    if (self.sourceTiming) [self.sourceTiming read:frameID submit:&sourceTime gpuEnd:&gpuEnd];
    // Opt-in benchmark trace, never collected by the normal GUI stream.
    if (self.config.externalSource && self.config.profile && self.config.tracePath.length) {
      if (!_stats[@"_capture_frame_clock"]) _stats[@"_capture_frame_clock"] = [NSMutableArray new];
      NSMutableArray *clock = _stats[@"_capture_frame_clock"];
      if (clock.count < 4096) [clock addObject:@{@"frame":@(frameID),@"callback":@(callbackTime),
        @"pts":@(capturePTS),@"display_time":@(displayTime),@"source_submit":@(sourceTime),@"source_gpu_end":@(gpuEnd)}];
    }
    if (self.config.externalSource) {
      unsigned delta = (frameID - (unsigned)_lastSourceID) & 65535;
      if (_externalMarkerSamples == 0 || (delta > 0 && delta <= 8)) {
        _sourceUnique++;
        if (_sourceFirst == 0) _sourceFirst = callbackTime;
        _sourceLast = callbackTime;
      } else if (delta > 8) { _externalMarkerInvalid++; }
      _externalMarkerSamples++; _lastSourceID = frameID;
    }
    if (sourceTime > 0 && callbackTime - sourceTime >= 0 &&
        callbackTime - sourceTime < 1) {
      // Capture-only fixtures need unique-frame counts too. Callback cadence
      // can exceed the source rate on a higher-refresh virtual display.
      if (!self.config.externalSource) {
        unsigned delta = (frameID - (unsigned)_lastSourceID) & 65535;
        if (_sourceUnique == 0 || (delta > 0 && delta < 32768)) {
          _sourceUnique++;
          if (_sourceFirst == 0) _sourceFirst = callbackTime;
          _sourceLast = callbackTime;
          if (_captureCount >= 30) {
            if (_steadySourceUnique == 0) _steadySourceFirst = callbackTime;
            else _steadySourceSkipped += delta - 1;
            _steadySourceUnique++;
            _steadySourceLast = callbackTime;
          }
        } else if (delta == 0 && _captureCount >= 30) {
          _steadySourceDuplicates++;
        }
        _lastSourceID = frameID;
      }
      sourceSubmitted = sourceTime;
      add(_stats, @"source_submit_to_capture_callback",
          (callbackTime - sourceTime) * 1000);
      if (capturePTS >= sourceTime)
        add(_stats,@"source_submit_to_capture_pts",(capturePTS-sourceTime)*1000);
      if (displayTime >= sourceTime)
        add(_stats,@"source_submit_to_capture_display_time",(displayTime-sourceTime)*1000);
      if (gpuEnd >= sourceTime && callbackTime >= gpuEnd) {
        add(_stats,@"source_gpu_done_to_capture_callback",(callbackTime-gpuEnd)*1000);
        if (capturePTS >= gpuEnd)
          add(_stats,@"source_gpu_done_to_capture_pts",(capturePTS-gpuEnd)*1000);
        if (displayTime >= gpuEnd)
          add(_stats,@"source_gpu_done_to_capture_display_time",(displayTime-gpuEnd)*1000);
      }
    }
    if (!_stats[@"_capture_ramp_probe"] && self.config.width >= 1536 && _captureCount >= 30
        && sourceTime > 0 && callbackTime >= sourceTime && callbackTime-sourceTime < 1) {
      int seen[1024] = {0}, monotonic = 0;
      NSUInteger levels = 0;
      for (int x = 0; x < 1024; x++) {
        int code = MIN(1023, gray[x]);
        if (!seen[code]) {
          seen[code] = 1;
          levels++;
        }
        if (x == 0 || gray[x] >= gray[x - 1])
          monotonic++;
      }
      if (ten && monotonic > 1000 && levels > 256)
        _captureDistinct = levels;
      if (!_stats[@"_capture_ramp_probe"]) {
        NSMutableArray *codes = [NSMutableArray new];
        for (int x = 0; x < 1024; x++) [codes addObject:@(gray[x])];
        _stats[@"_capture_ramp_probe"] = @{@"distinct_levels": @(levels), @"monotonic_samples": @(monotonic),
          @"frame_marker":@(frameID),@"scope":@"Known timed synthetic source after capture warmup",@"codes": codes};
      }
    }
    add(_stats, @"capture_marker_probe", (clockNow() - probeStart) * 1000);
  }
  if ([self.localStage isEqual:@"capture"] || [self.localStage isEqual:@"prepare"]) {
    if ([self.localStage isEqual:@"prepare"]) {
      if ([self.config.packMethod isEqual:@"direct"]) {
        [self finish:@"bench prepare requires --pack metal or cpu"];
        return;
      }
      if (!self.prepareOutput)
        self.prepareOutput = [self.device newBufferWithLength:
            frameBytes(self.config.width, self.config.height, self.config.bits)
            options:MTLResourceStorageModeShared];
      _sequence = _completed;
      NSUInteger prepareTiles = ((self.config.width + 255) / 256) * (((NSUInteger)self.config.height + 255) / 256);
      uint8_t prepareMap[1024];
      memset(prepareMap, 1, MIN(prepareTiles, sizeof(prepareMap)));
      if (![self pack:CMSampleBufferGetImageBuffer(sample)
                       output:self.prepareOutput
                        tiles:prepareMap
                        count:prepareTiles]) {
        [self finish:@"Capture packing failed"];
        return;
      }
      if (_completed >= 30 && self.config.animate)
        [self recordGradient:self.prepareOutput.contents];
    }
    if (_completed == 0) {
      _start = callbackTime;
      _cpuStart = cpuNow();
    }
    _completed++;
    if (_completed == 31)
      _measuredFirst = callbackTime;
    _lastComplete = callbackTime;
    if (_completed >= (NSUInteger)self.config.frameLimit) {
      [self markEnd];
      if (self.config.screenshotPath.length) {
        CVPixelBufferRef pixel = CMSampleBufferGetImageBuffer(sample);
        CIImage *image = [CIImage imageWithCVPixelBuffer:pixel];
        CIContext *context = [CIContext context];
        CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        NSError *error = nil;
        BOOL saved = [context
            writePNGRepresentationOfImage:image
                                    toURL:[NSURL fileURLWithPath:
                                                     self.config.screenshotPath]
                                   format:kCIFormatRGBA8
                               colorSpace:color
                                  options:@{}
                                    error:&error];
        CGColorSpaceRelease(color);
        if (!saved) {
          [self finish:error.description ?: @"Capture screenshot failed"];
          return;
        }
      }
      [self finish:nil];
    }
    return;
  }
  [_credit lock];
  if (!_stopped) {
    if (_latest) {
      CFRelease(_latest);
      _dropped++;
    }
    _latest = (CMSampleBufferRef)CFRetain(sample);
    _latestArrival = callbackTime;
    _latestSourceSubmit = sourceSubmitted;
    // Both preparation and writing wait on this condition with different
    // predicates. A signal may wake only the writer while preparation sleeps.
    [_credit broadcast];
  }
  [_credit unlock];
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  [self finish:error.description];
}
@end
