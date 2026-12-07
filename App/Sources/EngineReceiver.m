#import "EngineInternal.h"

@implementation IMLEngine (Receiver)
- (BOOL)setupGPU:(BOOL)render {
  if ([self.config.receiverMemory isEqual:@"auto"])
    self.config.receiverMemory = self.config.bits == 8 ? @"iosurface" : @"private";
  self.device = MTLCreateSystemDefaultDevice();
  if (!self.device) {
    [self finish:@"No Metal device in this login session"];
    return NO;
  }
  self.gpuQueue = [self.device newCommandQueue];
  NSString *path = [NSBundle.mainBundle pathForResource:@"Stream"
                                                 ofType:@"metal"];
  if (!path)
    path = @"App/Resources/Stream.metal";
  // CLI profiling can substitute an isolated shader experiment without
  // rebuilding or modifying the installed application bundle.
  const char *testShader = getenv("GLASSLINK_TEST_SHADER_PATH");
  if (self.config.profile && testShader && *testShader) path = @(testShader);
  NSError *error = nil;
  NSString *source = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:&error];
  if (!source) {
    [self finish:error.description];
    return NO;
  }
  self.library = [self.device newLibraryWithSource:source
                                           options:nil
                                             error:&error];
  if (!self.library) {
    [self finish:error.description];
    return NO;
  }
  if (render) {
    NSScreen *screen = self.receiverWindow.screen ?: NSScreen.mainScreen;
    self.displayWindow = self.receiverWindow ?: IMLCreateReceiverWindow(screen);
    self.displayWindow.releasedWhenClosed = NO;
    if (!self.receiverWindow) self.displayWindow.level = NSMainMenuWindowLevel + 1;
    self.displayWindow.ignoresMouseEvents = NO;
    self.displayWindow.title = @"glassLink";
    MTLPixelFormat desiredFormat = (self.config.bits == 10 || self.config.mirrorGamma)
        ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm;
    CAMetalLayer *previous = [self.displayWindow.contentView.layer isKindOfClass:CAMetalLayer.class]
        ? (CAMetalLayer *)self.displayWindow.contentView.layer : nil;
    BOOL reuseLayer = self.config.preserveReceiverFrame && previous
        && previous.device.registryID == self.device.registryID
        && previous.pixelFormat == desiredFormat
        && CGSizeEqualToSize(previous.drawableSize, CGSizeMake(self.config.width,self.config.height));
    self.layer = reuseLayer ? previous : [CAMetalLayer layer];
    if (!reuseLayer) { self.layer.device = self.device; self.layer.pixelFormat = desiredFormat; }
    float identity[1024 * 4];
    for (int i = 0; i < 1024; i++) {
      identity[i * 4] = identity[i * 4 + 1] = identity[i * 4 + 2] = i / 1023.f;
      identity[i * 4 + 3] = 1;
    }
    NSData *previousGamma=self.initialReceiverColorState[@"gamma"];
    self.gammaBuffer = [self.device newBufferWithBytes:previousGamma.length==sizeof(identity) ? previousGamma.bytes : identity
        length:sizeof(identity) options:MTLResourceStorageModeShared];
    float native[16] = {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,0};
    NSData *previousNative=self.initialReceiverColorState[@"native"];
    self.nativeColorBuffer = [self.device newBufferWithBytes:previousNative.length==sizeof(native) ? previousNative.bytes : native
        length:sizeof(native) options:MTLResourceStorageModeShared];
    self.initialReceiverColorState=nil;
    self.layer.framebufferOnly = NO;
    self.layer.opaque = YES;
    self.layer.backgroundColor = NSColor.blackColor.CGColor;
    self.layer.displaySyncEnabled = self.config.displaySync;
    self.layer.presentsWithTransaction = self.config.transactionPresentation;
    self.layer.maximumDrawableCount = self.config.drawables;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(colorSpaceName(self.config.colorSpace));
    self.layer.colorspace = space;
    CGColorSpaceRelease(space);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!reuseLayer) self.displayWindow.contentView = [[IMLDisplayView alloc] initWithFrame:self.displayWindow.contentView.bounds];
    self.displayWindow.contentView.wantsLayer = YES;
    self.displayWindow.contentView.layer = self.layer;
    self.layer.frame = self.displayWindow.contentView.bounds;
    self.layer.contentsScale = screen.backingScaleFactor;
    self.layer.drawableSize = CGSizeMake(self.config.width, self.config.height);
    [CATransaction commit];
    [self focusDisplay];
    CGDirectDisplayID display = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    const char *phase = getenv("GLASSLINK_PRESENT_PHASE_MS");
    if (phase && self.config.displaySync && !self.config.transactionPresentation) {
      char *end = NULL; double lead = strtod(phase, &end);
      if (end != phase && !*end && isfinite(lead) && lead >= 0 && lead <= 15)
        self.presentationClock = [[IMLPresentationClock alloc] initWithDisplay:display leadMilliseconds:lead];
    }
    _cursorDisplay = display;
    if (CGDisplayHideCursor(display) == kCGErrorSuccess)
      _hiddenCursorDisplay = display;
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [self.library newFunctionWithName:@"vertexMain"];
    p.fragmentFunction = [self.library
        newFunctionWithName:![self.config.videoCodec isEqual:@"raw"] ? @"fragmentProRes" : ([self.config.receiverMemory isEqual:@"iosurface"] ||
                             (self.config.bits == 10 && [self.config.renderPath isEqual:@"planar"]))
                                ? @"fragmentNV12"
                                : @"fragmentMain"];
    p.colorAttachments[0].pixelFormat = self.layer.pixelFormat;
    if ([self.config.receiverMemory isEqual:@"iosurface"])
      CVMetalTextureCacheCreate(NULL, NULL, self.device, NULL, &_textureCache);
    self.renderer = [self.device newRenderPipelineStateWithDescriptor:p
                                                                error:&error];
    if (!self.renderer) {
      [self finish:error.description];
      return NO;
    }
  } else {
    self.packer =
        [self.device newComputePipelineStateWithFunction:
                         [self.library newFunctionWithName:@"packCapture"]
                                                   error:&error];
    if (!self.packer) {
      [self finish:error.description];
      return NO;
    }
    CVMetalTextureCacheCreate(NULL, NULL, self.device, NULL, &_textureCache);
    self.markerPipeline =
        [self.device newComputePipelineStateWithFunction:
                         [self.library newFunctionWithName:@"markerProbe"]
                                                   error:&error];
    self.markerOutput =
        [self.device newBufferWithLength:4100
                                 options:MTLResourceStorageModeShared];
  }
  return YES;
}
- (BOOL)screenshot { return [self captureViewerScreenshot:self.config.screenshotPath]; }
- (BOOL)captureViewerScreenshot:(NSString *)path {
  if (!path.length)
    return YES;
  NSWindow *window = self.displayWindow ?: self.sourceWindow;
  if (!window) return NO;
  typedef CGImageRef (*Capture)(CGRect, CGWindowListOption, CGWindowID,
                                CGWindowImageOption);
  Capture capture = dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
  CFArrayRef windows = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
  CGRect bounds = CGRectNull;
  for (NSDictionary *info in (__bridge NSArray *)windows)
    if ([info[(id)kCGWindowNumber] integerValue] ==
        window.windowNumber)
      CGRectMakeWithDictionaryRepresentation(
          (__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &bounds);
  if (windows)
    CFRelease(windows);
  if (CGRectIsNull(bounds) || !capture)
    return NO;
  // Capturing every on-screen window without Screen Recording permission can
  // return only the wallpaper, falsely passing a non-black image test. Capture
  // our visible renderer specifically; independent compositor checks use Cua.
  CGImageRef image = capture(bounds, kCGWindowListOptionIncludingWindow,
                             (CGWindowID)window.windowNumber, kCGWindowImageBestResolution);
  if (!image)
    return NO;
  NSURL *url = [NSURL fileURLWithPath:path];
  CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
      (__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
  BOOL valid = NO;
  if (destination) {
    CGImageDestinationAddImage(destination, image, NULL);
    valid = CGImageDestinationFinalize(destination);
    CFRelease(destination);
  }
  size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
  uint8_t *p = calloc(w * h, 4);
  CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
  CGContextRef context = CGBitmapContextCreate(p, w, h, 8, w * 4, color,
                                               kCGImageAlphaPremultipliedLast |
                                                   kCGBitmapByteOrder32Big);
  CGContextDrawImage(context, CGRectMake(0, 0, w, h), image);
  double sum = 0, sum2 = 0;
  size_t count = 0;
  for (size_t i = 0; i < w * h; i += 64) {
    double v = (p[i * 4] + p[i * 4 + 1] + p[i * 4 + 2]) / 3.;
    sum += v;
    sum2 += v * v;
    count++;
  }
  double variance = sum2 / count - (sum / count) * (sum / count);
  valid = valid && variance > 20 && sum / count > 8;
  CGContextRelease(context);
  CGColorSpaceRelease(color);
  free(p);
  CGImageRelease(image);
  return valid;
}
- (BOOL)renderBuffer:(id<MTLBuffer>)hostBuffer
           gpuBuffer:(id<MTLBuffer>)gpuBuffer
             surface:(CVPixelBufferRef)pixel
               index:(NSUInteger)frameIndex
       presentations:(dispatch_group_t)presentations {
  return [self renderBuffer:hostBuffer gpuBuffer:gpuBuffer surface:pixel prores:nil index:frameIndex presentations:presentations];
}
- (BOOL)renderBuffer:(id<MTLBuffer>)hostBuffer
           gpuBuffer:(id<MTLBuffer>)gpuBuffer
             surface:(CVPixelBufferRef)pixel
              prores:(IMLProResFrame *)prores
               index:(NSUInteger)frameIndex
       presentations:(dispatch_group_t)presentations {
  BOOL reportFrame = frameIndex != NSUIntegerMax;
  id<MTLBuffer> gammaBuffer=self.gammaBuffer, nativeColorBuffer=self.nativeColorBuffer;
  double begin = clockNow();
  size_t bytes =
      frameBytes(self.config.width, self.config.height, self.config.bits);
  id<CAMetalDrawable> drawable = [self.layer nextDrawable];
  double acquired = clockNow();
  if (!drawable) {
    [self finish:@"No drawable"];
    return NO;
  }
  id<MTLCommandBuffer> cb = [self.gpuQueue commandBuffer];
  for(NSUInteger i=0;i<prores.events.count;i++)[cb encodeWaitForEvent:prores.events[i] value:prores.eventValues[i].unsignedLongLongValue];
  if (!prores && !pixel && ![self.config.receiverMemory isEqual:@"shared"]) {
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromBuffer:hostBuffer
             sourceOffset:0
                 toBuffer:gpuBuffer
        destinationOffset:0
                     size:bytes];
    [b endEncoding];
  }
  NSArray *planes = prores.planes;
  BOOL planar = !prores && self.config.bits == 10 && [self.config.renderPath isEqual:@"planar"];
  if (planar) {
    NSNumber *slot = @(frameIndex % 2);
    planes = self.unpackTextures[slot];
    if (!planes) {
      MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
          MTLPixelFormatR16Unorm width:self.config.width height:self.config.height mipmapped:NO];
      d.storageMode = MTLStorageModePrivate;
      d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      id<MTLTexture> y = [self.device newTextureWithDescriptor:d];
      d.pixelFormat = MTLPixelFormatRG16Unorm;
      d.width /= 2; d.height /= 2;
      id<MTLTexture> uv = [self.device newTextureWithDescriptor:d];
      if (!y || !uv) { [self finish:@"Unpack texture allocation failed"]; return NO; }
      planes = @[y, uv];
      self.unpackTextures[slot] = planes;
    }
    if (!self.unpacker) {
      NSError *error = nil;
      self.unpacker = [self.device newComputePipelineStateWithFunction:
          [self.library newFunctionWithName:@"unpack10"] error:&error];
      if (!self.unpacker) { [self finish:error.description]; return NO; }
    }
    id<MTLComputeCommandEncoder> unpack = [cb computeCommandEncoder];
    ShaderParams params = {(uint32_t)self.config.width, (uint32_t)self.config.height, 10, 0};
    [unpack setComputePipelineState:self.unpacker];
    [unpack setBuffer:gpuBuffer offset:0 atIndex:0];
    [unpack setBytes:&params length:sizeof(params) atIndex:1];
    [unpack setTexture:planes[0] atIndex:0];
    [unpack setTexture:planes[1] atIndex:1];
    [unpack dispatchThreads:MTLSizeMake(self.config.width * self.config.height * 3 / 8, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    [unpack endEncoding];
  }
  MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
  p.colorAttachments[0].texture = drawable.texture;
  p.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  p.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
  ShaderParams params = {(uint32_t)self.config.width,
                         (uint32_t)self.config.height,
                         (uint32_t)self.config.bits, (self.config.fullRange ? 1 : 0) | (self.config.mirrorGamma ? 2 : 0) | ([self.config.yuvMatrix isEqual:@"rec601"] ? 4 : 0)};
  [e setRenderPipelineState:self.renderer];
  CVMetalTextureRef yr = NULL, uvr = NULL;
  if (pixel) {
    double mapStart = clockNow();
    NSArray *cached = self.config.cacheTextures
                          ? self.receiveTextures[@((uintptr_t)pixel)]
                          : nil;
    if (cached) {
      yr = (__bridge CVMetalTextureRef)cached[0];
      uvr = (__bridge CVMetalTextureRef)cached[1];
    } else {
      CVReturn a = CVMetalTextureCacheCreateTextureFromImage(
          NULL, self->_textureCache, pixel, NULL, MTLPixelFormatR8Unorm,
          self.config.width, self.config.height, 0, &yr);
      CVReturn b = CVMetalTextureCacheCreateTextureFromImage(
          NULL, self->_textureCache, pixel, NULL, MTLPixelFormatRG8Unorm,
          self.config.width / 2, self.config.height / 2, 1, &uvr);
      if (a || b) {
        if (yr)
          CFRelease(yr);
        if (uvr)
          CFRelease(uvr);
        [self finish:@"IOSurface texture mapping failed"];
        return NO;
      }
      add(self->_stats, @"surface_texture_map", (clockNow() - mapStart) * 1000);
      if (self.config.cacheTextures)
        self.receiveTextures[@((uintptr_t)pixel)] =
            @[ CFBridgingRelease(yr), CFBridgingRelease(uvr) ];
    }
    [e setFragmentTexture:CVMetalTextureGetTexture(yr) atIndex:0];
    [e setFragmentTexture:CVMetalTextureGetTexture(uvr) atIndex:1];
  } else if (planes) {
    [e setFragmentTexture:planes[0] atIndex:0];
    [e setFragmentTexture:planes[1] atIndex:1];
    if(prores)[e setFragmentTexture:planes[2] atIndex:2];
  } else
    [e setFragmentBuffer:gpuBuffer offset:0 atIndex:0];
  [e setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [e setFragmentBuffer:gammaBuffer offset:0 atIndex:2];
  [e setFragmentBuffer:nativeColorBuffer offset:0 atIndex:3];
  [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [e endEncoding];
  id<MTLBuffer> unpackCheck = nil;
  if (planar && self.config.synthetic && frameIndex == 29 && self.config.width >= 1536) {
    unpackCheck = [self.device newBufferWithLength:6144 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> check = [cb blitCommandEncoder];
    [check copyFromTexture:planes[0] sourceSlice:0 sourceLevel:0
        sourceOrigin:MTLOriginMake(512, self.config.height / 2, 0)
        sourceSize:MTLSizeMake(1024, 1, 1) toBuffer:unpackCheck destinationOffset:0
        destinationBytesPerRow:2048 destinationBytesPerImage:2048];
    [check copyFromTexture:planes[1] sourceSlice:0 sourceLevel:0
        sourceOrigin:MTLOriginMake(256, self.config.height / 4, 0)
        sourceSize:MTLSizeMake(1024, 1, 1) toBuffer:unpackCheck destinationOffset:2048
        destinationBytesPerRow:4096 destinationBytesPerImage:4096];
    [check endEncoding];
  }
  id<MTLBuffer> ramp = nil, capturedProbe = nil;
  id<MTLBuffer> frameMarker = nil;
  if (self.config.synthetic && self.config.bits == 8 &&
      self.config.width >= 1536 &&
      (frameIndex == 29 || frameIndex == 59 || frameIndex == 89)) {
    frameMarker =
        [self.device newBufferWithLength:1024
                                 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> check = [cb blitCommandEncoder];
    [check copyFromTexture:drawable.texture
                     sourceSlice:0
                     sourceLevel:0
                    sourceOrigin:MTLOriginMake(1280,
                                               self.config.height / 2 + 16, 0)
                      sourceSize:MTLSizeMake(256, 1, 1)
                        toBuffer:frameMarker
               destinationOffset:0
          destinationBytesPerRow:1024
        destinationBytesPerImage:1024];
    [check endEncoding];
  }
  if (self.config.bits == 10 && self.config.width >= 1138 &&
      self.config.synthetic && frameIndex == 29) {
    ramp = [self.device newBufferWithLength:3584
                                    options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> check = [cb blitCommandEncoder];
    [check copyFromTexture:drawable.texture
                     sourceSlice:0
                     sourceLevel:0
                    sourceOrigin:MTLOriginMake(256, self.config.height / 2 + 16,
                                               0)
                      sourceSize:MTLSizeMake(877, 1, 1)
                        toBuffer:ramp
               destinationOffset:0
          destinationBytesPerRow:3584
        destinationBytesPerImage:3584];
    [check endEncoding];
  }
  if (!prores && self.config.bits == 10 && !self.config.synthetic && self.config.profile &&
      frameIndex == 29 && self.config.width >= 1536) {
    capturedProbe = [self.device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> check = [cb blitCommandEncoder];
    [check copyFromTexture:drawable.texture sourceSlice:0 sourceLevel:0
        sourceOrigin:MTLOriginMake(512, self.config.height / 2 - 80, 0)
        sourceSize:MTLSizeMake(1024,1,1) toBuffer:capturedProbe destinationOffset:0
        destinationBytesPerRow:4096 destinationBytesPerImage:4096];
    [check endEncoding];
  }
  dispatch_group_enter(presentations);
  [drawable addPresentedHandler:^(id<MTLDrawable> d) {
    double t = d.presentedTime;
    BOOL firstPresentation = NO;
    @synchronized(self->_stats) {
      if (reportFrame && t > 0) {
        @synchronized(self->_liveLock) {
          self->_livePresentedStamp[self->_livePresentedIndex] = t;
          self->_livePresentedIndex = (self->_livePresentedIndex+1)%4096;
          self->_livePresentedCount = MIN(4096,self->_livePresentedCount+1);
        }
        [self cadence:@"receiver_presented" time:t];
        if (self->_presented == 0) {
          self->_firstPresented = t; firstPresentation = YES;
        }
        else if (reportFrame && frameIndex >= 30)
          add(self->_stats, @"present_interval",
              (t - self->_lastPresented) * 1000);
        self->_lastPresented = t;
        self->_presented++;
        if (reportFrame && frameIndex >= 30)
          add(self->_stats, @"gpu_done_to_present",
              MAX(0, (t - cb.GPUEndTime) * 1000));
      }
    }
    if (firstPresentation && !self->_stopped) [self status:@"First frame presented"];
    if (reportFrame && self.config.presentationFeedback && t > 0 && !self->_stopped) {
      dispatch_async(self.replyQueue, ^{
        uint64_t feedback = htobe64((1ULL<<63) | (uint64_t)frameIndex);
        if (!self->_stopped && transfer(self->_socket, &feedback, sizeof(feedback), YES)) [self stop];
      });
    }
    dispatch_group_leave(presentations);
  }];
  if (self.config.transactionPresentation) {
    [cb commit]; [cb waitUntilScheduled];
    double presentBegin = clockNow();
    dispatch_sync(dispatch_get_main_queue(), ^{
      [CATransaction begin]; [CATransaction setDisableActions:YES];
      [drawable present]; [CATransaction commit]; [CATransaction flush];
    });
    if (reportFrame && frameIndex >= 30) add(_stats,@"transaction_present_submission",(clockNow()-presentBegin)*1000);
  } else {
    if (self.presentationClock && self.config.displaySync) {
      double wait = [self.presentationClock waitBeforeCommit];
      if (reportFrame && frameIndex >= 30) add(_stats,@"presentation_clock_wait",wait);
    }
    [cb presentDrawable:drawable]; [cb commit];
  }
  [cb waitUntilCompleted];
  if (unpackCheck) {
    const uint16_t *codes = unpackCheck.contents;
    NSUInteger mismatches = 0;
    for (NSUInteger i = 0; i < 3072; i++) {
      NSUInteger wireIndex = i < 1024
          ? self.config.height / 2 * self.config.width + 512 + i
          : self.config.width * self.config.height +
            self.config.height / 4 * self.config.width + 512 + i - 1024;
      unsigned expected = wireSample(hostBuffer.contents, wireIndex, 10);
      unsigned actual = (unsigned)lround(codes[i] * 1023. / 65535.);
      mismatches += actual != expected;
    }
    _unpackVerified = @(mismatches == 0);
    if (mismatches) { [self finish:@"10-bit planar unpack verification failed"]; return NO; }
  }

  if (yr && !self.config.cacheTextures)
    CFRelease(yr);
  if (uvr && !self.config.cacheTextures)
    CFRelease(uvr);
  if (frameMarker) {
    uint8_t *pixels = frameMarker.contents;
    unsigned marker = 0;
    for (int bit = 0; bit < 16; bit++)
      if (self.config.mirrorGamma
              ? ((((uint32_t *)pixels)[8 + bit * 16] >> 20) & 1023) > 512
              : pixels[(8 + bit * 16) * 4] > 128)
        marker |= 1 << bit;
    _changingFramesVerified = @(marker == frameIndex % 8);
    if (!_changingFramesVerified.boolValue) {
      [self finish:@"Changing-frame GPU verification failed"];
      return NO;
    }
  }
  if (capturedProbe) {
    const uint32_t *pixels = capturedProbe.contents;
    unsigned maxError = 0, distinct = 0; BOOL seen[1024] = {0};
    const float *gamma = gammaBuffer.contents;
    const float *native = nativeColorBuffer.contents;
    for (NSUInteger i = 0; i < 1024; i++) {
      NSUInteger x = 512+i, y = self.config.height/2-80;
      NSUInteger chroma = self.config.width*self.config.height+(y/2)*self.config.width+(x/2)*2;
      double l = (wireSample(hostBuffer.contents,y*self.config.width+x,10)-(self.config.fullRange ? 0. : 64.))/(self.config.fullRange ? 1023. : 876.);
      double chromaCodes[2] = {wireSample(hostBuffer.contents,chroma,10),wireSample(hostBuffer.contents,chroma+1,10)};
      if (planar) {
        // The texture path reconstructs chroma bilinearly, unlike the packed
        // nearest-sample path. Reference the actual chroma siting at pixel centers.
        double cx=(x+.5)/2.-.5, cy=(y+.5)/2.-.5;
        NSInteger left=(NSInteger)floor(cx), top=(NSInteger)floor(cy);
        double fx=cx-floor(cx), fy=cy-floor(cy);
        chromaCodes[0]=chromaCodes[1]=0;
        for (int dy=0;dy<2;dy++) for (int dx=0;dx<2;dx++) {
          NSUInteger px=MIN(self.config.width/2-1,MAX(0,left+dx));
          NSUInteger py=MIN(self.config.height/2-1,MAX(0,top+dy));
          NSUInteger offset=self.config.width*self.config.height+py*self.config.width+px*2;
          double weight=(dx?fx:1-fx)*(dy?fy:1-fy);
          for (int c=0;c<2;c++) chromaCodes[c]+=weight*wireSample(hostBuffer.contents,offset+c,10);
        }
      }
      double u = (chromaCodes[0]-512.)/(self.config.fullRange ? 1023. : 896.);
      double v = (chromaCodes[1]-512.)/(self.config.fullRange ? 1023. : 896.);
      BOOL rec601 = [self.config.yuvMatrix isEqual:@"rec601"];
      double channels[3] = {l+(rec601 ? 1.772 : 1.8556)*u,l-(rec601 ? .344136 : .1873)*u-(rec601 ? .714136 : .4681)*v,l+(rec601 ? 1.402 : 1.5748)*v};
      if (native && native[3] != 0) {
        double linear[3];
        for (int c=0;c<3;c++) {
          double v=fmin(1,fmax(0,channels[2-c]));
          linear[c]=v<=.04045 ? v/12.92 : pow((v+.055)/1.055,2.4);
        }
        for (int c=0;c<3;c++) {
          double v=fmin(1,fmax(0,native[c*4]*linear[0]+native[c*4+1]*linear[1]+native[c*4+2]*linear[2]));
          channels[2-c]=v<=.0031308 ? v*12.92 : 1.055*pow(v,1./2.4)-.055;
        }
      }
      for (int channel = 0; channel < 3; channel++) {
        double value = fmin(1,fmax(0,channels[channel]));
        if (self.config.mirrorGamma) {
          double position = value*1023; NSUInteger lo = (NSUInteger)position, hi = MIN(1023,lo+1);
          int component = 2-channel;
          value = gamma[lo*4+component]*(1-(position-lo))+gamma[hi*4+component]*(position-lo);
        }
        unsigned expected = (unsigned)lround(fmin(1,fmax(0,value))*1023);
        unsigned actual = (pixels[i]>>(channel*10))&1023;
        maxError = MAX(maxError,(unsigned)abs((int)actual-(int)expected));
        if (channel == 0 && !seen[actual]) { seen[actual] = YES; distinct++; }
      }
    }
    _capturedRenderProbe = @{@"verified":@(maxError<=2),@"maximum_error_10bit_codes":@(maxError),
        @"distinct_blue_levels":@(distinct),@"samples":@1024};
    if (maxError>2) { [self finish:@"Captured 10-bit wire-to-render verification failed"]; return NO; }
  }
  if (ramp) {
    uint32_t *codes = ramp.contents;
    int mismatches = 0, distinct = 0, seen[1024] = {0};
    for (int x = 0; x < 877; x++) {
      int code = codes[x] & 1023, expected = (int)lround(x * 1023. / 876.);
      if (abs(code - expected) > 1)
        mismatches++;
      if (!seen[code]) {
        seen[code] = 1;
        distinct++;
      }
    }
    _rampVerified = @(mismatches == 0 && distinct > 800);
    if (!_rampVerified.boolValue) {
      [self finish:@"10-bit transport/render ramp verification failed"];
      return NO;
    }
  }
  if (cb.status == MTLCommandBufferStatusError) {
    [self finish:cb.error.description];
    return NO;
  }
  if (reportFrame && frameIndex >= 30) {
    add(self->_stats, @"drawable_acquire", (acquired - begin) * 1000);
    add(self->_stats, @"upload_render_gpu",
        (cb.GPUEndTime - cb.GPUStartTime) * 1000);
    add(self->_stats, @"upload_render_wall", (clockNow() - begin) * 1000);
  }
  if (!reportFrame) add(self->_stats, @"redraw_drawable_acquire", (acquired-begin)*1000);
  return YES;
}

- (BOOL)applyDeltaStaging:(id<MTLBuffer>)staging
                  gpuStaging:(id<MTLBuffer>)gpuStaging
                 fullSurface:(CVPixelBufferRef)fullSurface
                        full:(BOOL)full
                       bitmap:(NSData *)bitmap
                       length:(size_t)length
                         slot:(NSUInteger)slot {
  // Runs on the serial render queue: safe to mutate persistent buffers and
  // swap staging slots. Returns NO on fatal stream error.
  IMLConfig *c = self.config;
  BOOL surfaceMode = [c.receiverMemory isEqual:@"iosurface"];
  const uint8_t *map = bitmap.bytes;
  if (surfaceMode) {
    if (full) {
      if (fullSurface) {
        // Retain before replacing the slot's ARC owner. GPU completion and
        // the three-slot rotation protect the surface before recycling.
        CVPixelBufferRetain(fullSurface);
        _deltaSlotSurfaces[slot] = CFBridgingRelease(_deltaSurface);
        _deltaSurface = fullSurface;
      } else if (![self uploadStaging:staging toSurface:_deltaSurface])
        return NO;
    } else {
      if (!_deltaInitialized)
        return NO;
      double start = clockNow();
      CVPixelBufferLockBaseAddress(_deltaSurface, 0);
      uint8_t *yBase = CVPixelBufferGetBaseAddressOfPlane(_deltaSurface, 0);
      size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(_deltaSurface, 0);
      uint8_t *uvBase = CVPixelBufferGetBaseAddressOfPlane(_deltaSurface, 1);
      size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(_deltaSurface, 1);
      BOOL ok = compositeTiles(staging.contents, length,
                               map, bitmap.length, c.width, c.height, (int)c.bits,
                               yBase, yStride, uvBase, uvStride);
      CVPixelBufferUnlockBaseAddress(_deltaSurface, 0);
      if (!ok)
        return NO;
      add(self->_stats, @"delta_composite", (clockNow() - start) * 1000);
    }
    _deltaInitialized = YES;
    return YES;
  }
  if (full) {
    // Zero-copy full frame: staging becomes persistent and vice versa. Slot
    // ordering (semaphore + serial queue) makes the exchange race-free.
    _deltaSlotsHost[slot] = _deltaHost;
    _deltaSlotsGpu[slot] = _deltaGpu;
    _deltaHost = staging;
    _deltaGpu = gpuStaging;
  } else {
    if (!_deltaInitialized)
      return NO;
    double start = clockNow();
    // Persistent buffers hold packed wire layout: 1 byte/sample at 8-bit,
    // 5 bytes/4 samples at 10-bit. Surface mode is 8-bit only, so direct
    // surface strides below stay sample-indexed.
    size_t rowBytes =
        c.bits == 10 ? (size_t)c.width / 4 * 5 : (size_t)c.width;
    if (!compositeTiles(staging.contents, length,
                        map, bitmap.length, c.width, c.height, (int)c.bits,
                        _deltaHost.contents, rowBytes,
                        (uint8_t *)_deltaHost.contents + rowBytes * (size_t)c.height,
                        rowBytes))
      return NO;
    add(self->_stats, @"delta_composite", (clockNow() - start) * 1000);
  }
  _deltaInitialized = YES;
  return YES;
}
- (void)receive:(IMLConfig *)configuration {
  self.config = configuration;
  [self configureQueueQoS];
  _stats[@"_profile"] = @(configuration.profile);
  if (configuration.tracePath.length)
    _stats[@"_trace"] = [NSMutableArray new];
  _start = clockNow();
  _cpuStart = cpuNow();
  if (!valid(configuration) || configuration.pairingCode.length > 31) {
    [self finish:@"Invalid receiver configuration"];
    return;
  }
  self.transportOnly =
      [NSProcessInfo.processInfo.arguments containsObject:@"--transport-only"];
  dispatch_async(self.workQueue, ^{
    @autoreleasepool {
      struct sockaddr_storage a; socklen_t addressLength = 0;
      if (!socketAddress(configuration.bindAddress, configuration.port, &a, &addressLength)) {
        [self finish:@"Invalid listener address"]; return;
      }
      self->_listener = socket(a.ss_family, SOCK_STREAM, 0);
      int yes = 1;
      setsockopt(self->_listener, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
      if (a.ss_family == AF_INET6) {
        // A scoped dual-stack listener also accepts manual IPv4 connections,
        // while staying restricted to this physical interface.
        struct sockaddr_in6 *v6 = (void *)&a;
        unsigned index = v6->sin6_scope_id;
        int no = 0;
        if (!index || setsockopt(self->_listener, IPPROTO_IPV6, IPV6_BOUND_IF, &index, sizeof(index)) ||
            setsockopt(self->_listener, IPPROTO_IPV6, IPV6_V6ONLY, &no, sizeof(no))) {
          [self finish:@"Cannot scope IPv6 listener"]; return;
        }
        v6->sin6_addr = in6addr_any; v6->sin6_scope_id = 0;
      }
      if (bind(self->_listener, (void *)&a, addressLength) ||
          listen(self->_listener, 1)) {
        [self finish:@"Cannot listen on this address/port"];
        return;
      }
      [self holdAwake:NO];
      [self status:@"Listening"];
      puts("READY");
      fflush(stdout);
      while (!self->_stopped) {
        struct pollfd event = {self->_listener, POLLIN, 0};
        int ready = poll(&event, 1, 200);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || (ready && !(event.revents & POLLIN))) break;
        if (ready) {
          self->_socket = accept(self->_listener, NULL, NULL);
          break;
        }
      }
      close(self->_listener);
      self->_listener = -1;
      if (self->_socket < 0) {
        [self finish:self->_stopped ? nil : @"Accept failed"];
        return;
      }
      socketOptions(self->_socket, (int)configuration.socketBuffer);
      struct sockaddr_storage peer = {0};
      socklen_t peerLength = sizeof(peer);
      if (getpeername(self->_socket, (void *)&peer, &peerLength) ||
          ![self scopeSocket:self->_socket address:&peer]) {
        [self finish:@"Cannot scope peer interface"]; return;
      }
      [self holdAwake:YES];
      SessionHeader h;
      if (transfer(self->_socket, &h, sizeof(h), NO)) {
        [self finish:@"Handshake failed"];
        return;
      }
      if (ntohl(h.magic) != 0x494d4c31 || (ntohl(h.version) != 1 && ntohl(h.version) != 2 && ntohl(h.version) != 3 && ntohl(h.version) != 4 && ntohl(h.version) != 5 && ntohl(h.version) != 6 && ntohl(h.version) != 7) ||
          strnlen(h.code, 32) == 32 ||
          strcmp(h.code, configuration.pairingCode.UTF8String)) {
        [self finish:@"Pairing code or protocol does not match"];
        return;
      }
      if(ntohl(h.version)==7){
        uint32_t codec=ntohl(h.flags)>>28;
        if(!codec || codec>=videoCodecs().count){[self finish:@"Invalid compressed codec"];return;}
        configuration.videoCodec=videoCodecs()[codec];
      }else configuration.videoCodec=@"raw";
      configuration.width = ntohl(h.width);
      configuration.height = ntohl(h.height);
      configuration.fps = ntohl(h.fps);
      configuration.bits = ntohl(h.bits);
      configuration.inflight = ntohl(h.flags) & 255;
      configuration.receiveAcknowledgment = ntohl(h.version) >= 5 && (ntohl(h.flags) & 33554432) != 0;
      configuration.synthetic = (ntohl(h.flags) & 65536) != 0;
      configuration.fullRange = ntohl(h.version) >= 2 && (ntohl(h.flags) & 131072) != 0;
      configuration.colorSpace = ntohl(h.version) >= 4 && (ntohl(h.flags) & 16777216) ? @"display-p3" : ntohl(h.version) >= 2 && (ntohl(h.flags) & 4194304) ? @"srgb" : @"rec709";
      configuration.yuvMatrix = ntohl(h.version) >= 3 && (ntohl(h.flags) & 8388608) ? @"rec601" : @"rec709";
      configuration.mirrorGamma = ntohl(h.version) >= 2 && (ntohl(h.flags) & 262144) != 0;
      configuration.presentationFeedback = ntohl(h.version) >= 2 && (ntohl(h.flags) & 524288) != 0;
      uint32_t presentation = ntohl(h.version) >= 2 ? ntohl(h.flags) & (1048576 | 2097152) : 0;
      if (presentation == (1048576 | 2097152)) {
        [self finish:@"Conflicting presentation options"]; return;
      }
      if (presentation) configuration.displaySync = presentation == 1048576;
      if (!valid(configuration) ||
          ntohl(h.bytes) != frameBytes(configuration.width,
                                       configuration.height,
                                       configuration.bits)) {
        [self finish:@"Invalid frame configuration"];
        return;
      }
      BOOL __block ok = YES;
      if (!self.transportOnly)
        dispatch_sync(dispatch_get_main_queue(), ^{
          ok = [self setupGPU:YES];
        });
      if (!ok)
        return;
      [self status:@"Connected"];
      if(ntohl(h.version)==7){[self receiveProRes];return;}
      self->_start = clockNow();
      self->_cpuStart = cpuNow();
      size_t bytes = frameBytes(configuration.width, configuration.height,
                                configuration.bits);
      BOOL surfaceMode = [configuration.receiverMemory isEqual:@"iosurface"];
      // Protocol 6: variable-length delta frames (length + tile bitmap +
      // changed tiles). Older versions use fixed full-frame transfers.
      BOOL deltaFraming = ntohl(h.version) == 6;
      NSUInteger deltaTiles = deltaFraming
          ? (((NSUInteger)configuration.width + 255) / 256 *
             (((NSUInteger)configuration.height + 255) / 256))
          : 0;
      if (surfaceMode && configuration.bits != 8) {
        [self finish:@"IOSurface receive is currently 8-bit only"];
        return;
      }
      CVPixelBufferRef surfaces[3] = {NULL, NULL, NULL};
      // Nil-initialized: delta mode skips these arrays (uses deltaSlots);
      // reading an uninitialized __strong slot would retain garbage.
      id<MTLBuffer> hostBuffers[3] = {nil, nil, nil}, gpuBuffers[3] = {nil, nil, nil};
      void *plain[3] = {NULL, NULL, NULL};
      for (int i = 0; i < 3; i++) {
        if (self.transportOnly)
          plain[i] = malloc(deltaFraming ? deltaTiles + bytes : bytes);
        else if (surfaceMode && !deltaFraming) {
          NSDictionary *attrs = @{
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
            (id)kCVPixelBufferMetalCompatibilityKey : @YES,
            // Request tight rows so the wire fast path (one recv per plane)
            // hits by construction. If the system still pads, the DMA-blit
            // fallback below de-strides on the GPU instead of per-row recvs.
            (id)kCVPixelBufferBytesPerRowAlignmentKey : @1
          };
          CVReturn r = CVPixelBufferCreate(
              NULL, configuration.width, configuration.height,
              configuration.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              (__bridge CFDictionaryRef)attrs, &surfaces[i]);
          if (r) {
            [self finish:@"IOSurface allocation failed"];
            return;
          }
        } else if (!deltaFraming) {
          hostBuffers[i] =
              [self.device newBufferWithLength:bytes
                                       options:MTLResourceStorageModeShared];
          gpuBuffers[i] =
              [configuration.receiverMemory isEqual:@"shared"]
                  ? hostBuffers[i]
                  : [self.device
                        newBufferWithLength:bytes
                                    options:MTLResourceStorageModePrivate];
          if (!hostBuffers[i] || !gpuBuffers[i]) {
            [self finish:@"Frame buffer allocation failed"];
            return;
          }
        }
      }
      if (surfaceMode && !self.transportOnly && !deltaFraming) {
        // Linear wire staging for the padded-surface DMA fallback. Reused
        // serially by the network thread; the blit completes before reuse.
        // (Delta mode uses per-slot _deltaStagings instead.)
        _surfaceStaging = [self.device newBufferWithLength:bytes
                                                   options:MTLResourceStorageModeShared];
        if (!_surfaceStaging) {
          [self finish:@"Surface staging allocation failed"];
          return;
        }
      }
      if (deltaFraming && !self.transportOnly) {
        // Persistent delta frame: every v6 frame composites into these;
        // rendering never reads rotating slots.
        _deltaHost = [self.device newBufferWithLength:bytes
                                              options:MTLResourceStorageModeShared];
        _deltaGpu = [configuration.receiverMemory isEqual:@"shared"]
            ? _deltaHost
            : [self.device newBufferWithLength:bytes
                                       options:MTLResourceStorageModePrivate];
        if (surfaceMode) {
          NSDictionary *deltaAttrs = @{
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
            (id)kCVPixelBufferMetalCompatibilityKey : @YES,
            (id)kCVPixelBufferBytesPerRowAlignmentKey : @1
          };
          if (CVPixelBufferCreate(
                  NULL, configuration.width, configuration.height,
                  configuration.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  (__bridge CFDictionaryRef)deltaAttrs, &_deltaSurface)) {
            [self finish:@"Delta surface allocation failed"];
            return;
          }
        }
        if (!_deltaHost || !_deltaGpu || (surfaceMode && !_deltaSurface)) {
          [self finish:@"Delta buffer allocation failed"];
          return;
        }
        _deltaInitialized = NO;
        if (surfaceMode) {
          if (!getenv("GLASSLINK_DISABLE_DELTA_SURFACE_SWAP")) {
            _deltaSlotSurfaces = [NSMutableArray new];
            NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},
                (id)kCVPixelBufferMetalCompatibilityKey:@YES,
                (id)kCVPixelBufferBytesPerRowAlignmentKey:@1};
            for(int i=0;i<3;i++) {
              CVPixelBufferRef pixel=NULL;
              if(CVPixelBufferCreate(NULL,configuration.width,configuration.height,
                  configuration.fullRange?kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  (__bridge CFDictionaryRef)attrs,&pixel)) {
                [self finish:@"Delta slot surface allocation failed"];return;
              }
              [_deltaSlotSurfaces addObject:CFBridgingRelease(pixel)];
            }
          }
          // Per-slot linear staging for tile streams (padded surfaces cannot
          // be received into directly). The render queue composites staging
          // into the persistent surface; slots protect staging lifetime.
          _deltaStagings = [NSMutableArray new];
          for (int i = 0; i < 3; i++) {
            id<MTLBuffer> staging = [self.device newBufferWithLength:bytes
                                                             options:MTLResourceStorageModeShared];
            if (!staging) {
              [self finish:@"Delta staging allocation failed"];
              return;
            }
            [_deltaStagings addObject:staging];
          }
        } else {
          // Per-slot packed staging doubles as the swap source for full
          // frames (zero-copy: staging becomes persistent and vice versa).
          _deltaSlotsHost = [NSMutableArray new];
          _deltaSlotsGpu = [NSMutableArray new];
          for (int i = 0; i < 3; i++) {
            id<MTLBuffer> staging = [self.device newBufferWithLength:bytes
                                                             options:MTLResourceStorageModeShared];
            id<MTLBuffer> gpuStaging =
                [configuration.receiverMemory isEqual:@"shared"]
                    ? staging
                    : [self.device newBufferWithLength:bytes
                                              options:MTLResourceStorageModePrivate];
            if (!staging || !gpuStaging) {
              [self finish:@"Delta staging allocation failed"];
              return;
            }
            [_deltaSlotsHost addObject:staging];
            [_deltaSlotsGpu addObject:gpuStaging];
          }
        }
      }
      dispatch_queue_t renderQueue =
          dispatch_queue_create("glasslink.render", DISPATCH_QUEUE_SERIAL);
      dispatch_semaphore_t slots =
          dispatch_semaphore_create(configuration.inflight);
      dispatch_group_t group = dispatch_group_create(),
                       presentations = dispatch_group_create();
      self.receiverRenderQueue=renderQueue;
      self.receiverPresentations=presentations;
      NSUInteger index = 0;
      while (!self->_stopped &&
             (configuration.frameLimit == 0 ||
              index < (NSUInteger)configuration.frameLimit)) {
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        FrameHeader f;
        double before = clockNow();
        if (transfer(self->_socket, &f, sizeof(f), NO)) {
          dispatch_semaphore_signal(slots);
          break;
        }
        double headerTime = clockNow();
        uint64_t frameSequence = be64toh(f.sequence);
        if (frameSequence == UINT64_MAX - 1 && configuration.mirrorGamma) {
          uint32_t payload[1024 * 3];
          if (transfer(self->_socket, payload, sizeof(payload), NO)) {
            dispatch_semaphore_signal(slots);
            break;
          }
          float values[1024 * 4];
          BOOL validGamma = YES;
          for (int i = 0; i < 1024; i++) {
            for (int channel = 0; channel < 3; channel++) {
              uint32_t bits = ntohl(payload[i * 3 + channel]);
              float value; memcpy(&value, &bits, sizeof(value));
              if (!isfinite(value) || value < 0 || value > 1) validGamma = NO;
              values[i * 4 + channel] = value;
            }
            values[i * 4 + 3] = 1;
          }
          if (!validGamma) {
            dispatch_semaphore_signal(slots);
            [self finish:@"Invalid display gamma table"]; return;
          }
          const float *gammaValues = values;
          if (!self.transportOnly) dispatch_sync(renderQueue, ^{
            self.gammaBuffer = [self.device newBufferWithBytes:gammaValues length:1024 * 4 * sizeof(float) options:MTLResourceStorageModeShared];
          });
          self->_gammaUpdates++;
          @synchronized(self->_stats) {
            self->_stats[@"_gamma_endpoint"] = @[@(values[4092]), @(values[4093]), @(values[4094])];
            if (configuration.profile) self->_stats[@"_gamma_fingerprint"] = payloadFingerprint(payload, sizeof(payload));
          }
          dispatch_semaphore_signal(slots);
          continue;
        }
        if (frameSequence == UINT64_MAX) {
          uint64_t reply = f.sequence;
          if (transfer(self->_socket, &reply, sizeof(reply), YES)) {
            dispatch_semaphore_signal(slots);
            break;
          }
          self->_heartbeats++;
          dispatch_semaphore_signal(slots);
          continue;
        }
        if (frameSequence != index) {
          dispatch_semaphore_signal(slots);
          [self finish:@"Unexpected frame sequence"];
          return;
        }
        NSUInteger slot = index % 3;
        BOOL failed = NO;
        // Delta (v6) receive state, consumed by the render block below.
        id<MTLBuffer> deltaStaging = nil, deltaGpuStaging = nil;
        NSData *deltaBitmap = nil;
        size_t deltaLength = 0;
        BOOL deltaFull = NO;
        CVPixelBufferRef deltaFullSurface = NULL;
        if (deltaFraming && !self.transportOnly) {
          // Variable-length frame: u64 length, tile bitmap, tile payload.
          // The network thread only receives into per-slot staging; the
          // serial render queue composites into persistent buffers, so the
          // network never races the renderer.
          uint64_t wireLen = 0;
          failed = transfer(self->_socket, &wireLen, sizeof(wireLen), NO) != 0;
          wireLen = be64toh(wireLen);
          if (!failed && (wireLen < deltaTiles || wireLen > deltaTiles + bytes))
            failed = YES;
          uint8_t deltaMap[1024];
          if (!failed && deltaTiles > sizeof(deltaMap))
            failed = YES;
          if (!failed)
            failed = transfer(self->_socket, deltaMap, deltaTiles, NO) != 0;
          NSUInteger ones = 0;
          size_t expectedBytes = 0;
          if (!failed) {
            for (NSUInteger t = 0; t < deltaTiles; t++) {
              if (deltaMap[t] > 1) { failed = YES; break; }
              if (!deltaMap[t]) continue;
              ones++;
              size_t x, y, rows, width, uvY, uvRows;
              deltaTileGeometry(t, configuration.width, configuration.height,
                                &x, &y, &rows, &width, &uvY, &uvRows);
              expectedBytes += (rows + uvRows) *
                  (configuration.bits == 10 ? width / 4 * 5 : width);
            }
            if (wireLen != deltaTiles + expectedBytes) failed = YES;
          }
          // Partial frames require the persistent base; that fail-closed
          // check runs in render order inside applyDeltaStaging:.
          deltaLength = !failed ? (size_t)(wireLen - deltaTiles) : 0;
          if (!failed) {
            if (surfaceMode) {
              deltaStaging = _deltaStagings[slot];
              CVPixelBufferRef pixel = _deltaSlotSurfaces
                  ? (__bridge CVPixelBufferRef)_deltaSlotSurfaces[slot] : NULL;
              if (ones == deltaTiles && pixel &&
                  CVPixelBufferGetBytesPerRowOfPlane(pixel,0)==(size_t)configuration.width &&
                  CVPixelBufferGetBytesPerRowOfPlane(pixel,1)==(size_t)configuration.width) {
                failed = CVPixelBufferLockBaseAddress(pixel,0) != 0;
                if(!failed) {
                  failed = transfer(self->_socket,CVPixelBufferGetBaseAddressOfPlane(pixel,0),configuration.width*configuration.height,NO) != 0 ||
                      transfer(self->_socket,CVPixelBufferGetBaseAddressOfPlane(pixel,1),configuration.width*configuration.height/2,NO) != 0;
                  CVPixelBufferUnlockBaseAddress(pixel,0);
                  if(!failed) deltaFullSurface = pixel;
                }
              } else failed = transfer(self->_socket, deltaStaging.contents, deltaLength, NO) != 0;
            } else {
              deltaStaging = _deltaSlotsHost[slot];
              deltaGpuStaging = _deltaSlotsGpu[slot];
              failed = transfer(self->_socket, deltaStaging.contents, deltaLength, NO) != 0;
            }
          }
          if (!failed) {
            deltaBitmap = [NSData dataWithBytes:deltaMap length:deltaTiles];
            deltaFull = ones == deltaTiles;
          }
        } else {
          void *memory =
              self.transportOnly ? plain[slot] : hostBuffers[slot].contents;
          if (deltaFraming) {
            // Transport-only v6: same framing, payload discarded.
            uint64_t wireLen = 0;
            failed = transfer(self->_socket, &wireLen, sizeof(wireLen), NO) != 0;
            wireLen = be64toh(wireLen);
            if (!failed && (wireLen < deltaTiles || wireLen > deltaTiles + bytes))
              failed = YES;
            if (!failed)
              failed = transfer(self->_socket, memory, (size_t)wireLen, NO) != 0;
          } else if (surfaceMode) {
          size_t strideY = CVPixelBufferGetBytesPerRowOfPlane(surfaces[slot], 0);
          size_t strideUV = CVPixelBufferGetBytesPerRowOfPlane(surfaces[slot], 1);
          if (index == 0) @synchronized(self->_stats) {
            self->_stats[@"receive_surface_stride_y"] = @(strideY);
            self->_stats[@"receive_surface_stride_uv"] = @(strideUV);
            self->_stats[@"receive_surface_tight"] =
                @(strideY == (size_t)configuration.width &&
                  strideUV == (size_t)configuration.width);
          }
          if ((strideY != (size_t)configuration.width ||
               strideUV != (size_t)configuration.width) &&
              _surfaceStaging && !self.transportOnly) {
            // Padded IOSurface: one bulk recv into linear staging plus one GPU
            // DMA de-stride instead of thousands of per-row recvs. No pixel
            // lock needed (no CPU access to the surface).
            double dmaStart = clockNow();
            failed = transfer(self->_socket, _surfaceStaging.contents, bytes, NO) != 0;
            if (!failed && ![self uploadStaging:_surfaceStaging toSurface:surfaces[slot]])
              failed = YES;
            if (!failed && index >= 30)
              add(self->_stats, @"receive_dma_upload", (clockNow() - dmaStart) * 1000);
          } else {
            double lockStart = clockNow();
            CVPixelBufferLockBaseAddress(surfaces[slot], 0);
            if (index >= 30)
              add(self->_stats, @"receive_surface_lock",
                  (clockNow() - lockStart) * 1000);
            for (int plane = 0; plane < 2 && !failed; plane++) {
              uint8_t *base =
                  CVPixelBufferGetBaseAddressOfPlane(surfaces[slot], plane);
              size_t stride = CVPixelBufferGetBytesPerRowOfPlane(surfaces[slot],
                                                                 plane),
                     rows = CVPixelBufferGetHeightOfPlane(surfaces[slot], plane);
              if (stride == (size_t)configuration.width)
                failed = transfer(self->_socket, base, stride * rows, NO) != 0;
              else
                for (size_t y = 0; y < rows && !failed; y++)
                  failed = transfer(self->_socket, base + y * stride,
                                    configuration.width, NO) != 0;
            }
            double unlockStart = clockNow();
            CVPixelBufferUnlockBaseAddress(surfaces[slot], 0);
            if (index >= 30)
              add(self->_stats, @"receive_surface_unlock",
                  (clockNow() - unlockStart) * 1000);
          }
        } else
          failed = transfer(self->_socket, memory, bytes, NO) != 0;
        }
        if (failed) {
          dispatch_semaphore_signal(slots);
          break;
        }
        double received = clockNow();
        uint64_t seq = be64toh(f.sequence);
        NSUInteger frameIndex = index++;
        // Experimental sender credit: receipt owns the payload. The existing
        // receiver slots remain held until GPU completion, preventing reuse.
        if (configuration.receiveAcknowledgment) {
          __block int failure = 0;
          dispatch_sync(self.replyQueue, ^{
            uint64_t packet = htobe64(seq);
            failure = transfer(self->_socket, &packet, sizeof(packet), YES);
          });
          if (failure) { dispatch_semaphore_signal(slots); [self stop]; break; }
        }
        if (frameIndex == 0) {
          self->_start = headerTime;
          self->_cpuStart = cpuNow();
        }
        CVPixelBufferRef surface = surfaces[slot];
        id<MTLBuffer> hostBuffer =
            self.transportOnly || surfaceMode ? nil : hostBuffers[slot];
        id<MTLBuffer> gpuBuffer =
            self.transportOnly || surfaceMode ? nil : gpuBuffers[slot];
        dispatch_group_async(group, renderQueue, ^{
          @autoreleasepool {
            double begin = clockNow();
            if (frameIndex >= 30) {
              add(self->_stats, @"receive", (received - headerTime) * 1000);
              add(self->_stats, @"await_frame", (headerTime - before) * 1000);
              add(self->_stats, @"render_queue", (begin - received) * 1000);
            }
            id<MTLBuffer> renderHost = hostBuffer, renderGpu = gpuBuffer;
            CVPixelBufferRef renderSurface = surface;
            if (deltaFraming && !self.transportOnly) {
              if (![self applyDeltaStaging:deltaStaging
                                gpuStaging:deltaGpuStaging
                               fullSurface:deltaFullSurface
                                      full:deltaFull
                                     bitmap:deltaBitmap
                                     length:deltaLength
                                       slot:slot]) {
                [self finish:@"Delta composite failed"];
                dispatch_semaphore_signal(slots);
                return;
              }
              // A full frame may have swapped staging into persistent;
              // always render the persistent buffers afterwards.
              renderHost = surfaceMode ? nil : self->_deltaHost;
              renderGpu = surfaceMode ? nil : self->_deltaGpu;
              renderSurface = surfaceMode ? self->_deltaSurface : NULL;
            }
            if (!self.transportOnly) {
              if (![self renderBuffer:renderHost
                            gpuBuffer:renderGpu
                              surface:renderSurface
                                index:frameIndex
                        presentations:presentations]) {
                dispatch_semaphore_signal(slots);
                return;
              }
            }
            if (!self.transportOnly) {
              CVPixelBufferRef cacheSurface =
                  (deltaFraming && surfaceMode) ? self->_deltaSurface : surface;
              id<MTLBuffer> cacheHost =
                  (deltaFraming && !surfaceMode) ? self->_deltaHost : hostBuffer;
              id<MTLBuffer> cacheGpu =
                  (deltaFraming && !surfaceMode) ? self->_deltaGpu : gpuBuffer;
              if (cacheSurface) CFRetain(cacheSurface);
              if (self->_cachedReceiverSurface) CFRelease(self->_cachedReceiverSurface);
              self->_cachedReceiverSurface=cacheSurface;
              self->_cachedReceiverHost=cacheHost; self->_cachedReceiverGPU=cacheGpu;
            }
            if (!configuration.receiveAcknowledgment) {
              uint64_t reply = htobe64(seq);
              dispatch_sync(self.replyQueue, ^{
                uint64_t packet = reply;
                if (transfer(self->_socket, &packet, sizeof(packet), YES)) [self stop];
              });
            }
            self->_completed++;
            double done = clockNow();
            if (self->_completed == 1) {
              self->_firstComplete = done;
              if (!self.transportOnly) [self status:@"First frame ready"];
            }
            if (self->_completed == 31)
              self->_measuredFirst = done;
            self->_lastComplete = done;
            dispatch_semaphore_signal(slots);
          }
        });
      }
      dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
      self.receiverRenderQueue=nil;
      dispatch_sync(renderQueue, ^{
        if (self->_cachedReceiverSurface) CFRelease(self->_cachedReceiverSurface);
        self->_cachedReceiverSurface=NULL;
        self->_cachedReceiverHost=nil; self->_cachedReceiverGPU=nil;
        // Owned delta persistent surface (the cached retain above balanced
        // separately). ARC releases the delta buffer arrays.
        if (self->_deltaSurface) { CFRelease(self->_deltaSurface); self->_deltaSurface = NULL; }
        self->_deltaHost = nil; self->_deltaGpu = nil;
        self->_deltaSlotsHost = nil; self->_deltaSlotsGpu = nil; self->_deltaStagings = nil; self->_deltaSlotSurfaces = nil;
      });
      [self markEnd];
      dispatch_group_wait(presentations,
                          dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
      if (!self.transportOnly && configuration.screenshotPath.length) {
        __block BOOL visible = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
          [CATransaction flush];
          [NSApp updateWindows];
        });
        usleep(100000);
        dispatch_sync(dispatch_get_main_queue(), ^{
          visible = [self screenshot];
        });
        self->_screenshotVerified = @(visible);
        if (!visible) {
          [self finish:@"On-screen screenshot verification failed"];
          return;
        }
      }
      for (int i = 0; i < 3; i++) {
        free(plain[i]);
        if (surfaces[i])
          CFRelease(surfaces[i]);
      }
      [self finish:index == 0
                       ? @"No frames received"
                       : (configuration.frameLimit > 0 &&
                                  self->_completed <
                                      (NSUInteger)configuration.frameLimit
                              ? @"Stream ended before requested frame count"
                              : nil)];
    }
  });
}
@end
