#import "EngineInternal.h"

@implementation IMLEngine (Benchmark)
- (void)benchmark:(NSString *)stage configuration:(IMLConfig *)configuration {
  self.config = configuration;
  [self configureQueueQoS];
  self.localStage = stage;
  _stats[@"_profile"] = @YES;
  if (configuration.tracePath.length)
    _stats[@"_trace"] = [NSMutableArray new];
  _start = clockNow();
  _cpuStart = cpuNow();
  if (!valid(configuration)) {
    [self finish:@"Invalid benchmark configuration"];
    return;
  }
  if (configuration.frameLimit == 0)
    configuration.frameLimit = 120;
  if ([stage isEqual:@"capture"] || [stage isEqual:@"prepare"] || [stage isEqual:@"source"]) {
    if (![stage isEqual:@"source"] && !IMLScreenPermission()) {
      [self finish:@"Screen Recording permission is required"];
      return;
    }
    [self beginCapture];
    return;
  }
  BOOL render = [stage isEqual:@"render"];
  if (!render && ![stage isEqual:@"pack"] && ![stage isEqual:@"upload"] &&
      ![stage isEqual:@"generate"]) {
    [self finish:@"Unknown isolated stage"];
    return;
  }
  if (![self setupGPU:render])
    return;
  dispatch_async(self.workQueue, ^{
    @autoreleasepool {
      IMLConfig *c = configuration;
      size_t bytes = frameBytes(c.width, c.height, c.bits);
      NSArray<NSData *> *patterns = render ? makePatterns(c, 8) : nil;
      id<MTLBuffer> host[2], gpu[2];
      CVPixelBufferRef pixels[2] = {NULL, NULL};
      for (int i = 0; i < 2; i++) {
        host[i] =
            [self.device newBufferWithLength:bytes
                                     options:MTLResourceStorageModeShared];
        gpu[i] = [c.receiverMemory isEqual:@"shared"]
                     ? host[i]
                     : [self.device
                           newBufferWithLength:bytes
                                       options:MTLResourceStorageModePrivate];
        if (!host[i] || !gpu[i]) {
          [self finish:@"Buffer allocation failed"];
          return;
        }
        if ([stage isEqual:@"pack"] ||
            (render && [c.receiverMemory isEqual:@"iosurface"])) {
          BOOL ten = c.bits == 10;
          NSDictionary *attrs = @{
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
            (id)kCVPixelBufferMetalCompatibilityKey : @YES
          };
          CVReturn r = CVPixelBufferCreate(
              NULL, c.width, c.height,
              ten ? ([c.captureFormat isEqual:@"p010"] ? (c.fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) : kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
                  : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              (__bridge CFDictionaryRef)attrs, &pixels[i]);
          if (r) {
            [self finish:@"Synthetic IOSurface allocation failed"];
            return;
          }
          CVPixelBufferLockBaseAddress(pixels[i], 0);
          uint32_t random = 123456789 + i * 9473;
          for (int plane = 0; plane < 2; plane++) {
            uint8_t *base =
                CVPixelBufferGetBaseAddressOfPlane(pixels[i], plane);
            size_t rows = CVPixelBufferGetHeightOfPlane(pixels[i], plane),
                   pitch = CVPixelBufferGetBytesPerRowOfPlane(pixels[i], plane),
                   words = CVPixelBufferGetWidthOfPlane(pixels[i], plane) *
                           (plane ? 2 : 1);
            for (size_t y = 0; y < rows; y++)
              for (size_t x = 0; x < words; x++) {
                random ^= random << 13;
                random ^= random >> 17;
                random ^= random << 5;
                if (ten)
                  ((uint16_t *)(base + y * pitch))[x] = (random & 1023) << 6;
                else
                  base[y * pitch + x] = 16 + random % 220;
              }
          }
          CVPixelBufferUnlockBaseAddress(pixels[i], 0);
        }
      }
      self->_start = clockNow();
      self->_cpuStart = cpuNow();
      double next = self->_start;
      dispatch_group_t presentations = dispatch_group_create();
      for (NSUInteger i = 0; i < (NSUInteger)c.frameLimit && !self->_stopped;
           i++) {
        @autoreleasepool {
          self->_sequence = i;
          NSUInteger slot = i % 2;
          double begin = clockNow();
          if (render) {
            double pause = next - clockNow();
            if (pause > 0)
              usleep((useconds_t)(pause * 1e6));
            next = MAX(next + 1. / c.fps, clockNow());
            if (!pixels[slot])
              memcpy(host[slot].contents, patterns[i % 8].bytes, bytes);
            else {
              CVPixelBufferLockBaseAddress(pixels[slot], 0);
              const uint8_t *source = patterns[i % 8].bytes;
              size_t offset = 0;
              for (int plane = 0; plane < 2; plane++) {
                uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixels[slot], plane);
                size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixels[slot], plane);
                size_t rows = CVPixelBufferGetHeightOfPlane(pixels[slot], plane);
                for (size_t row = 0; row < rows; row++) {
                  memcpy(base + row * stride, source + offset, c.width);
                  offset += c.width;
                }
              }
              CVPixelBufferUnlockBaseAddress(pixels[slot], 0);
            }
            if (![self renderBuffer:host[slot]
                          gpuBuffer:gpu[slot]
                            surface:pixels[slot]
                              index:i
                      presentations:presentations])
              return;
          } else if ([stage isEqual:@"pack"]) {
            NSUInteger benchTiles = ((c.width + 255) / 256) * (((NSUInteger)c.height + 255) / 256);
            uint8_t benchMap[1024];
            memset(benchMap, 1, MIN(benchTiles, sizeof(benchMap)));
            if (![self pack:pixels[slot]
                             output:host[slot]
                              tiles:benchMap
                              count:benchTiles]) {
              [self finish:@"Packing failed"];
              return;
            }
          } else if ([stage isEqual:@"upload"]) {
            id<MTLCommandBuffer> cb = [self.gpuQueue commandBuffer];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromBuffer:host[slot]
                     sourceOffset:0
                         toBuffer:gpu[slot]
                destinationOffset:0
                             size:bytes];
            [b endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (i >= 30)
              add(self->_stats, @"upload_gpu",
                  (cb.GPUEndTime - cb.GPUStartTime) * 1000);
          } else {
            makePatterns(c, 1);
          }
          if (i >= 30)
            add(self->_stats, stage, (clockNow() - begin) * 1000);
          self->_completed++;
          double done = clockNow();
          if (self->_completed == 31)
            self->_measuredFirst = done;
          self->_lastComplete = done;
        }
      }
      [self markEnd];
      dispatch_group_wait(presentations,
                          dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
      if (render && c.screenshotPath.length) {
        __block BOOL verified = NO;
        usleep(100000);
        dispatch_sync(dispatch_get_main_queue(), ^{
          verified = [self screenshot];
        });
        self->_screenshotVerified = @(verified);
        if (!verified) {
          [self finish:@"On-screen screenshot verification failed"];
          return;
        }
      }
      if ([stage isEqual:@"pack"]) {
        NSUInteger slot = (self->_completed - 1) % 2;
        CVPixelBufferRef pixel = pixels[slot];
        CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
        uint8_t *out = host[slot].contents;
        size_t mismatches = 0, total = c.width * c.height * 3 / 2;
        for (size_t i = 0; i < total; i++) {
          int expected = 0, actual = 0;
          if (c.bits == 8) {
            size_t plane = i < (size_t)(c.width * c.height) ? 0 : 1,
                   j = plane ? i - c.width * c.height : i;
            uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane);
            expected = base[j / c.width * stride + j % c.width];
            actual = out[i];
          } else if ([c.captureFormat isEqual:@"p010"]) {
            size_t plane = i < (size_t)(c.width * c.height) ? 0 : 1;
            size_t j = plane ? i-c.width*c.height : i;
            uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane);
            expected = ((uint16_t *)(base+j/c.width*stride))[j%c.width] >> 6;
            actual = wireSample(out, (unsigned)i, 10);
          } else {
            uint8_t *base;
            size_t stride;
            if (i < (size_t)(c.width * c.height)) {
              base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0);
              stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0);
              uint16_t *row = (uint16_t *)(base + i / c.width * stride);
              expected =
                  (int)lroundf(64 + 876 * (row[i % c.width] >> 6) / 1023.f);
            } else {
              size_t j = i - c.width * c.height, x = (j % c.width) / 2 * 2,
                     y = j / c.width * 2, ch = j % 2;
              base = CVPixelBufferGetBaseAddressOfPlane(pixel, 1);
              stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 1);
              uint16_t *a = (uint16_t *)(base + y * stride),
                       *b = (uint16_t *)(base + (y + 1) * stride);
              float average =
                  ((a[x * 2 + ch] >> 6) + (a[(x + 1) * 2 + ch] >> 6) +
                   (b[x * 2 + ch] >> 6) + (b[(x + 1) * 2 + ch] >> 6)) *
                  .25;
              expected = (int)lroundf(512 + 896 * (average - 512) / 1023.f);
              expected = MAX(64, MIN(960, expected));
            }
            size_t offset = i / 4 * 5, k = i % 4;
            actual = ((out[offset + k] | out[offset + k + 1] << 8) >> (k * 2)) &
                     1023;
          }
          if (abs(actual - expected) > (c.bits == 10 && ![c.captureFormat isEqual:@"p010"] ? 1 : 0))
            mismatches++;
        }
        CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
        if (mismatches) {
          [self finish:[NSString
                           stringWithFormat:
                               @"Packing verification failed for %zu samples",
                               mismatches]];
          return;
        }
        self->_rampVerified = @YES;
      }
      for (int i = 0; i < 2; i++)
        if (pixels[i])
          CFRelease(pixels[i]);
      [self finish:nil];
    }
  });
}
@end
