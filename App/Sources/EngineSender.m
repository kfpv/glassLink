#import "EngineInternal.h"

@implementation IMLEngine (Sender)
- (void)send:(IMLConfig *)configuration {
  self.config = configuration;
  [self configureQueueQoS];
  _stats[@"_profile"] = @(configuration.profile);
  if (configuration.tracePath.length)
    _stats[@"_trace"] = [NSMutableArray new];
  _start = clockNow();
  _cpuStart = cpuNow();
  if (!valid(configuration) || configuration.pairingCode.length > 31) {
    [self finish:@"Invalid configuration"];
    return;
  }
  if(![configuration.videoCodec isEqual:@"raw"]){
    if(configuration.synthetic || configuration.fps!=60 || ![configuration.colorSpace isEqual:@"srgb"]){[self finish:@"ProRes currently requires captured SDR sRGB at 60 Hz"];return;}
    configuration.deltaMethod=@"off"; configuration.receiveAcknowledgment=YES;
    configuration.fullRange=NO; configuration.captureDepth=5; configuration.captureRate=-1;
    if(configuration.bits==10 && [configuration.captureFormat isEqual:@"auto"])configuration.captureFormat=@"rgb10";
    if(configuration.bits==8 && [configuration.captureFormat isEqual:@"auto"] && ([configuration.videoCodec isEqual:@"prores4444"] || [configuration.videoCodec isEqual:@"prores4444XQ"]))configuration.captureFormat=@"bgra";
    configuration.yuvMatrix=[configuration.captureFormat isEqual:@"p010"]?@"rec601":@"rec709";
  }
  if (!configuration.synthetic) {
    if (!IMLScreenPermission()) {
      [self finish:@"Screen Recording permission is required. Run permissions "
                   @"--request."];
      return;
    }
    [self beginCapture];
    return;
  }
  dispatch_async(self.workQueue, ^{
    [self runSender];
  });
}
- (BOOL)scopeSocket:(int)fd destination:(struct in_addr)address {
  int index = bindNetwork(fd, address, self.config.networkInterface);
  if (index < 0) { [self finish:@"Cannot bind network interface"]; return NO; }
  char name[IF_NAMESIZE];
  _transportInterface = index && if_indextoname((unsigned)index, name)
      ? [NSString stringWithUTF8String:name] : @"system route";
  return YES;
}
- (BOOL)scopeSocket:(int)fd address:(struct sockaddr_storage *)address {
  if (address->ss_family == AF_INET)
    return [self scopeSocket:fd destination:((struct sockaddr_in *)address)->sin_addr];
  struct sockaddr_in6 *a = (void *)address;
  unsigned index = a->sin6_scope_id;
  if (!index && [self.config.bindAddress containsString:@"%"])
    index = if_nametoindex([[self.config.bindAddress componentsSeparatedByString:@"%"].lastObject UTF8String]);
  if (!index && IN6_IS_ADDR_V4MAPPED(&a->sin6_addr))
    index = if_nametoindex("bridge0");
  if (![self.config.networkInterface isEqual:@"auto"])
    index = if_nametoindex(self.config.networkInterface.UTF8String);
  unsigned inherited = 0; socklen_t optionLength = sizeof(inherited);
  getsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &inherited, &optionLength);
  if (!index || (inherited != index && setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, sizeof(index)))) {
    [self finish:[NSString stringWithFormat:@"Cannot scope IPv6 interface (%u, inherited %u, errno %d)", index, inherited, errno]]; return NO;
  }
  char name[IF_NAMESIZE];
  _transportInterface = if_indextoname(index, name) ? [NSString stringWithUTF8String:name] : @"unknown";
  return YES;
}
- (BOOL)connect {
  IMLConfig *c = self.config;
  struct sockaddr_storage a; socklen_t addressLength = 0;
  if (!socketAddress(c.host, c.port, &a, &addressLength)) {
    [self finish:@"Invalid IP address or missing IPv6 interface scope"]; return NO;
  }
  _socket = socket(a.ss_family, SOCK_STREAM, 0);
  socketOptions(_socket, (int)c.socketBuffer);
  if (![self scopeSocket:_socket address:&a]) return NO;
  int flags = fcntl(_socket, F_GETFL, 0);
  fcntl(_socket, F_SETFL, flags | O_NONBLOCK);
  int result = connect(_socket, (void *)&a, addressLength);
  if (result && errno == EINPROGRESS) {
    double deadline = clockNow() + 8;
    while (!_stopped && clockNow() < deadline) {
      struct pollfd event = {_socket, POLLOUT, 0};
      int ready = poll(&event, 1, 200);
      if (ready < 0 && errno == EINTR) continue;
      if (ready) {
        int error = 0;
        socklen_t length = sizeof(error);
        result = getsockopt(_socket, SOL_SOCKET, SO_ERROR, &error, &length) || error;
        break;
      }
    }
  }
  fcntl(_socket, F_SETFL, flags);
  if (result || _stopped) {
    [self finish:_stopped ? nil : @"Connection failed"];
    return NO;
  }
  if (c.profile || c.reportPath.length) {
    int value = 0; socklen_t length = sizeof(value);
    if (!getsockopt(_socket, IPPROTO_TCP, TCP_MAXSEG, &value, &length))
      _stats[@"send_tcp_maxseg_bytes"] = @(value);
    length = sizeof(value);
    if (!getsockopt(_socket, SOL_SOCKET, SO_SNDBUF, &value, &length))
      _stats[@"send_socket_buffer_bytes"] = @(value);
    length = sizeof(value);
    if (!getsockopt(_socket, SOL_SOCKET, SO_RCVBUF, &value, &length))
      _stats[@"send_receive_buffer_bytes"] = @(value);
  }
  SessionHeader h = {htonl(0x494d4c31),
                     htonl(![c.videoCodec isEqual:@"raw"] ? 7 : ![c.deltaMethod isEqual:@"off"] ? 6 : (c.receiveAcknowledgment ? 5 : [c.colorSpace isEqual:@"display-p3"] ? 4 : [c.yuvMatrix isEqual:@"rec601"] ? 3 : (c.fullRange || c.mirrorGamma || c.presentationFeedback || c.presentationOverride || [c.colorSpace isEqual:@"srgb"]) ? 2 : 1)),
                     htonl(c.width),
                     htonl(c.height),
                     htonl(c.fps),
                     htonl(c.bits),
                     htonl(frameBytes(c.width, c.height, c.bits)),
                     htonl((videoCodecIndex(c.videoCodec)<<28) | c.inflight | (c.receiveAcknowledgment ? 33554432 : 0) | (c.synthetic ? 65536 : 0) | (c.fullRange ? 131072 : 0) | (c.mirrorGamma ? 262144 : 0) | (c.presentationFeedback ? 524288 : 0) | ([c.colorSpace isEqual:@"srgb"] ? 4194304 : 0) | ([c.colorSpace isEqual:@"display-p3"] ? 16777216 : 0) | ([c.yuvMatrix isEqual:@"rec601"] ? 8388608 : 0) | (c.presentationOverride ? (c.displaySync ? 1048576 : 2097152) : 0)),
                     {0}};
  strlcpy(h.code, c.pairingCode.UTF8String, 32);
  if (transfer(_socket, &h, sizeof(h), YES)) {
    [self finish:@"Handshake write failed"];
    return NO;
  }
  return YES;
}
- (BOOL)sendGammaIfChanged {
  CGDirectDisplayID display = self.config.captureDisplayID ?: self.virtualDisplay.displayID;
  if (!self.config.mirrorGamma || !display || clockNow() - _lastGammaPoll < 1)
    return YES;
  _lastGammaPoll = clockNow();
  uint32_t capacity = CGDisplayGammaTableCapacity(display);
  if (capacity < 2 || capacity > 65536) return YES;
  NSMutableData *storage = [NSMutableData dataWithLength:capacity * 3 * sizeof(float)];
  float *r = storage.mutableBytes, *g = r + capacity, *b = g + capacity;
  uint32_t count = 0;
  if (CGGetDisplayTransferByTable(display, capacity, r, g, b, &count) != kCGErrorSuccess || count < 2)
    return YES;
  NSMutableData *data = [NSMutableData dataWithLength:1024 * 3 * sizeof(uint32_t)];
  uint32_t *payload = data.mutableBytes;
  float *channels[] = {r, g, b};
  for (int i = 0; i < 1024; i++) {
    float position = i * (count - 1) / 1023.f;
    uint32_t low = (uint32_t)position, high = MIN(low + 1, count - 1);
    for (int channel = 0; channel < 3; channel++) {
      float value = channels[channel][low] + (position - low) * (channels[channel][high] - channels[channel][low]);
      if (!isfinite(value)) return YES;
      value = fmaxf(0, fminf(1, value));
      uint32_t bits; memcpy(&bits, &value, sizeof(bits));
      payload[i * 3 + channel] = htonl(bits);
    }
  }
  if ([_lastGammaPayload isEqualToData:data]) return YES;
  FrameHeader header = {htobe64(UINT64_MAX - 1), 0};
  if (transfer(_socket, &header, sizeof(header), YES) || transfer(_socket, data.mutableBytes, data.length, YES))
    return NO;
  _lastGammaPayload = data;
  @synchronized(_stats) {
    _stats[@"_gamma_endpoint"] = @[@(r[count-1]), @(g[count-1]), @(b[count-1])];
    if (self.config.profile) _stats[@"_gamma_fingerprint"] = payloadFingerprint(data.bytes, data.length);
  }
  _gammaUpdates++;
  return YES;
}
- (void)readAcknowledgements {
  IMLConfig *c=self.config;
          @autoreleasepool {
            while (!self->_stopped) {
              uint64_t reply;
              if (transfer(self->_socket, &reply, 8, NO)) {
                [self stop];
                break;
              }
              NSUInteger seq = be64toh(reply);
              if (seq == UINT64_MAX)
                continue;
              double end = clockNow();
              if (c.presentationFeedback && (seq & (1ULL<<63))) {
                seq &= ~(1ULL<<63);
                [self->_credit lock];
                NSNumber *origin = self->_presentationOrigins[@(seq)];
                NSNumber *sourceOrigin = self->_presentationSources[@(seq)];
                [self->_presentationOrigins removeObjectForKey:@(seq)];
                [self->_presentationSources removeObjectForKey:@(seq)];
                [self->_credit unlock];
                if (origin) {
                  [self recordLiveOrigin:origin.doubleValue at:end];
                  if(![c.videoCodec isEqual:@"raw"] && self->_liveCount==1)[self status:@"Connected"];
                  if (seq>=30) add(self->_stats,@"capture_to_present_feedback",(end-origin.doubleValue)*1000);
                }
                if (sourceOrigin && c.profile && seq>=30)
                  add(self->_stats,@"source_submit_to_present_feedback",(end-sourceOrigin.doubleValue)*1000);
                continue;
              }
              [self->_credit lock];
              NSNumber *t = self->_sendTimes[@(seq)];
              if (!t) {
                self->_stopped = YES;
              } else {
                if (seq >= 30)
                  add(self->_stats, c.receiveAcknowledgment ? @"frame_to_receive_ack" : @"frame_to_render_ack",
                      (end - t.doubleValue) * 1000);
                if (self->_sendSources[@(seq)] && seq >= 30)
                  add(self->_stats, c.receiveAcknowledgment ? @"source_submit_to_receive_ack" : @"source_submit_to_render_ack",
                      (end - [self->_sendSources[@(seq)] doubleValue]) * 1000);
                [self->_sendSources removeObjectForKey:@(seq)];
                [self->_sendTimes removeObjectForKey:@(seq)];
                self->_completed++;
                if (self->_completed == 1 && ([c.videoCodec isEqual:@"raw"] || !c.presentationFeedback)) [self status:@"Connected"];
                [self cadence:@"acknowledged" time:end];
                if (self->_completed == 31)
                  self->_measuredFirst = end;
                self->_lastComplete = end;
                self->_outstanding--;
              }
              [self->_credit broadcast];
              [self->_credit unlock];
            }
          }
}
- (void)runSender {
  if(![self.config.videoCodec isEqual:@"raw"]){[self runProResSender];return;}
  @autoreleasepool {
    if (![self connect])
      return;
    IMLConfig *c = self.config;
    size_t bytes = frameBytes(c.width, c.height, c.bits);
    NSArray<NSData *> *patterns = c.synthetic ? makePatterns(c, 8) : nil;
    dispatch_group_t acknowledgements = dispatch_group_create();
    dispatch_group_async(acknowledgements, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0), ^{ [self readAcknowledgements]; });
    _start = clockNow();
    _cpuStart = cpuNow();
    NSMutableArray<id<MTLBuffer>> *outputs = [NSMutableArray new];
    BOOL direct = !c.synthetic && [c.packMethod isEqual:@"direct"];
    BOOL gpuTileCompaction = getenv("GLASSLINK_GPU_COMPACT") && c.bits == 10 &&
        [c.packMethod isEqual:@"metal-integer"] && !c.synthetic;
    // v6 delta framing (length + tile bitmap per frame) + tile diffing.
    // tileCount is always valid (pack: needs a map); v6 gates the framing.
    BOOL deltaV6 = ![c.deltaMethod isEqual:@"off"];
    BOOL adaptiveDelta = [c.deltaMethod isEqual:@"adaptive"] || getenv("GLASSLINK_DELTA_ADAPTIVE");
    NSUInteger deltaTiles = ((NSUInteger)c.width + 255) / 256 *
                            (((NSUInteger)c.height + 255) / 256);
    // Optional experimental file-backed buffers. macOS sendfile still copies
    // into mbufs; this is not a registered-buffer DMA transport.
    int ringFd = -1;
    void *ringMap = NULL;
    size_t ringStride = 0;
    BOOL useSendfile = NO;
    if (!c.synthetic && !direct) {
      long page = sysconf(_SC_PAGESIZE);
      if (getenv("GLASSLINK_EXPERIMENT_SENDFILE") && page > 0 && !(page & (page - 1))) {
        ringStride = (bytes + (size_t)page - 1) & ~((size_t)page - 1);
        NSString *template = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"glasslink-ring-XXXXXX"];
        char *path = strdup(template.UTF8String);
        ringFd = path ? mkstemp(path) : -1;
        if (path) {
          unlink(path);
          free(path);
        }
        if (ringFd >= 0 && ftruncate(ringFd, (off_t)(ringStride * 2))) {
          close(ringFd);
          ringFd = -1;
        }
        if (ringFd >= 0) {
          ringMap = mmap(NULL, ringStride * 2, PROT_READ | PROT_WRITE,
                         MAP_SHARED, ringFd, 0);
          if (ringMap == MAP_FAILED)
            ringMap = NULL;
        }
        if (ringMap) {
          for (int i = 0; i < 2; i++) {
            id<MTLBuffer> b = [self.device
                newBufferWithBytesNoCopy:(uint8_t *)ringMap + (size_t)i * ringStride
                                  length:ringStride
                                 options:MTLResourceStorageModeShared
                             deallocator:^(void *p, NSUInteger l) {
                               (void)p;
                               (void)l;
                             }];
            if (b)
              [outputs addObject:b];
            else
              break;
          }
          useSendfile = outputs.count == 2;
        }
        if (!useSendfile) {
          [outputs removeAllObjects];
          if (ringMap) {
            munmap(ringMap, ringStride * 2);
            ringMap = NULL;
          }
          if (ringFd >= 0) {
            close(ringFd);
            ringFd = -1;
          }
        }
      }
      if (!useSendfile) {
        for (int i = 0; i < 2; i++) {
          id<MTLBuffer> b = [self.device newBufferWithLength:bytes
                                                     options:MTLResourceStorageModeShared];
          if (b)
            [outputs addObject:b];
          else
            break;
        }
      }
      if (outputs.count != 2) {
        [self finish:@"Pack buffer allocation failed"];
        return;
      }
    }
    NSMutableData *compactStorage = !gpuTileCompaction && (adaptiveDelta || getenv("GLASSLINK_DELTA_COMPACT"))
        ? [NSMutableData dataWithLength:bytes] : nil;
    NSMutableArray<NSDictionary *> *ready = [NSMutableArray new];
    __block BOOL preparationDone = NO;
    // Previous consumed capture for tile diffing (retained IOSurface ref;
    // basis is last consumed, which equals last transmitted in order).
    __block CVPixelBufferRef prevPixel = NULL;
    dispatch_group_t preparation = dispatch_group_create();
    dispatch_group_async(
        preparation, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0),
        ^{
          @autoreleasepool {
            double next = self->_start;
            NSUInteger denseCooldown = 0;
            while (!self->_stopped &&
                   (c.frameLimit == 0 ||
                    self->_sequence < (NSUInteger)c.frameLimit)) {
              @autoreleasepool {
                // Oversampled capture must not oversample the wire profile.
                // Wait before choosing the latest sample, keeping it fresh.
                BOOL paceCapture = !c.synthetic && (c.captureRate < 0 || c.captureRate > c.fps || c.fps < 60);
                // Focused benchmark only: let a known 60-Hz external fixture's
                // capture events drive transfer, without a second host timer.
                if (c.externalSource && c.animate && c.fps == 60 &&
                    getenv("GLASSLINK_CAPTURE_EVENT_PACING")) paceCapture = NO;
                if (paceCapture) {
                  double pause = next - clockNow();
                  if (pause > 0) usleep((useconds_t)(pause * 1e6));
                }
                [self->_credit lock];
                while (self->_outstanding >= (NSUInteger)c.inflight &&
                       !self->_stopped)
                  [self->_credit wait];
                if (self->_stopped) {
                  [self->_credit unlock];
                  break;
                }
                CMSampleBufferRef sample = NULL;
                double arrival = 0, sourceSubmit = 0;
                if (!c.synthetic) {
                  while (!self->_latest && !self->_stopped)
                    [self->_credit wait];
                  if (self->_stopped) {
                    [self->_credit unlock];
                    break;
                  }
                  sample = self->_latest;
                  arrival = self->_latestArrival;
                  sourceSubmit = self->_latestSourceSubmit;
                  self->_latest = NULL;
                  // A changing external fixture must start from a fresh sample.
                  // Capture may precede socket/GPU startup; keep cold backlog
                  // out of its measured sequence without relaxing later guards.
                  if (c.externalSource && c.animate && self->_sequence==0 &&
                      clockNow()-arrival>2./c.fps) {
                    @synchronized(self->_stats) {
                      self->_stats[@"benchmark_startup_discarded"]=@([self->_stats[@"benchmark_startup_discarded"] unsignedIntegerValue]+1);
                      self->_stats[@"benchmark_startup_maximum_age_ms"]=@(MAX([self->_stats[@"benchmark_startup_maximum_age_ms"] doubleValue],(clockNow()-arrival)*1000));
                    }
                    CFRelease(sample);
                    [self->_credit unlock];
                    continue;
                  }
                }
                // Keep an absolute cadence; relative sleeps accumulate wakeup
                // lateness and turn a nominal 30 fps profile into ~29 fps.
                if (paceCapture) next = MAX(next + 1. / c.fps, clockNow());
                NSUInteger sequence = self->_sequence++;
                self->_outstanding++;
                [self->_credit unlock];
                if (c.synthetic) {
                  double pause = next - clockNow();
                  if (pause > 0)
                    usleep((useconds_t)(pause * 1e6));
                  next = MAX(next + 1. / c.fps, clockNow());
                }
                double begin = clockNow();
                double captureOrigin = sample ? CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) : begin;
                const void *payload = NULL;
                id<MTLBuffer> output =
                    (c.synthetic || direct) ? nil : outputs[sequence % 2];
                // Delta tile map for this frame (all-ones when not diffing).
                // Wired to the writer through the ready queue; the writer
                // sends exactly the packed subset.
                uint8_t tileMap[1024];
                BOOL tileFull = YES, wireCompacted = NO;
                BOOL nativeMarkerValid = NO;
                unsigned nativeMarker = 0;
                if (deltaTiles > sizeof(tileMap)) {
                  CFRelease(sample);
                  [self stop];
                  break;
                }
                memset(tileMap, 1, deltaTiles);
                if (c.synthetic)
                  payload = patterns[sequence % 8].bytes;
                else {
                  double p = clockNow();
                    CVPixelBufferRef currentPixel =
                        CMSampleBufferGetImageBuffer(sample);
                    // Tile diff against the previously consumed capture.
                    // First frame, keyframes (every 300), non-planar captures
                    // and dense changes all fall back to full frames.
                    BOOL skipDenseDiff = adaptiveDelta && denseCooldown > 0;
                    if (skipDenseDiff) denseCooldown--;
                    if (deltaV6 && !skipDenseDiff && prevPixel &&
                        CVPixelBufferIsPlanar(currentPixel) &&
                        CVPixelBufferGetPixelFormatType(currentPixel) ==
                            CVPixelBufferGetPixelFormatType(prevPixel) &&
                        (sequence % 300) != 0) {
                      if (!self.differ) {
                        NSError *differError = nil;
                        self.differ = [self.device
                            newComputePipelineStateWithFunction:
                                [self.library newFunctionWithName:@"tileDiff"]
                                                          error:&differError];
                        if (!self.differ) {
                          CFRelease(sample);
                          [self stop];
                          break;
                        }
                      }
                      NSUInteger blocks = ((NSUInteger)c.width + 15) / 16 *
                                          (((NSUInteger)c.height + 15) / 16);
                      if (!self.diffFlags)
                        self.diffFlags = [self.device
                            newBufferWithLength:(blocks + 1) * 4
                                        options:MTLResourceStorageModeShared];
                      CVMetalTextureRef curY = NULL, curUV = NULL, prevY = NULL,
                                        prevUV = NULL;
                      MTLPixelFormat yFormat =
                          c.bits == 10 ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
                      MTLPixelFormat uvFormat =
                          c.bits == 10 ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;
                      CVReturn r0 = CVMetalTextureCacheCreateTextureFromImage(
                          NULL, _textureCache, currentPixel, NULL, yFormat,
                          c.width, c.height, 0, &curY);
                      CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(
                          NULL, _textureCache, currentPixel, NULL, uvFormat,
                          c.width / 2, c.height / 2, 1, &curUV);
                      CVReturn r2 = CVMetalTextureCacheCreateTextureFromImage(
                          NULL, _textureCache, prevPixel, NULL, yFormat,
                          c.width, c.height, 0, &prevY);
                      CVReturn r3 = CVMetalTextureCacheCreateTextureFromImage(
                          NULL, _textureCache, prevPixel, NULL, uvFormat,
                          c.width / 2, c.height / 2, 1, &prevUV);
                      if (!r0 && !r1 && !r2 && !r3 && curY && curUV && prevY &&
                          prevUV && self.diffFlags) {
                        double diffStart = clockNow();
                        ((uint32_t *)self.diffFlags.contents)[blocks] = 0;
                        id<MTLCommandBuffer> dcb = [self.gpuQueue commandBuffer];
                        ShaderParams probeParams = {(uint32_t)c.width, (uint32_t)c.height,
                                                    (uint32_t)c.bits, 0};
                        if (adaptiveDelta || getenv("GLASSLINK_DELTA_DENSE_PROBE")) {
                          if (!self.denseProbe) self.denseProbe = [self.device
                              newComputePipelineStateWithFunction:[self.library
                              newFunctionWithName:@"tileDenseProbe"] error:nil];
                          id<MTLComputeCommandEncoder> pe = [dcb computeCommandEncoder];
                          [pe setComputePipelineState:self.denseProbe];
                          [pe setTexture:CVMetalTextureGetTexture(curY) atIndex:0];
                          [pe setTexture:CVMetalTextureGetTexture(curUV) atIndex:1];
                          [pe setTexture:CVMetalTextureGetTexture(prevY) atIndex:2];
                          [pe setTexture:CVMetalTextureGetTexture(prevUV) atIndex:3];
                          [pe setBuffer:self.diffFlags offset:blocks*4 atIndex:0];
                          [pe setBytes:&probeParams length:sizeof(probeParams) atIndex:1];
                          [pe dispatchThreads:MTLSizeMake(deltaTiles,1,1)
                              threadsPerThreadgroup:MTLSizeMake(64,1,1)];
                          [pe endEncoding];
                        }
                        id<MTLComputeCommandEncoder> de =
                            [dcb computeCommandEncoder];
                        ShaderParams dp = {(uint32_t)c.width, (uint32_t)c.height,
                                           (uint32_t)c.bits, 0};
                        [de setComputePipelineState:self.differ];
                        [de setTexture:CVMetalTextureGetTexture(curY) atIndex:0];
                        [de setTexture:CVMetalTextureGetTexture(curUV) atIndex:1];
                        [de setTexture:CVMetalTextureGetTexture(prevY) atIndex:2];
                        [de setTexture:CVMetalTextureGetTexture(prevUV) atIndex:3];
                        [de setBuffer:self.diffFlags offset:0 atIndex:0];
                        [de setBytes:&dp length:sizeof(dp) atIndex:1];
                        [de dispatchThreads:MTLSizeMake(blocks, 1, 1)
                            threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
                        [de endEncoding];
                        [dcb commit];
                        [dcb waitUntilCompleted];
                        if (dcb.status != MTLCommandBufferStatusError) {
                          if (sequence >= 30)
                            add(self->_stats, @"pack_diff",
                                (clockNow() - diffStart) * 1000);
                          // Fold 16px blocks into 256px tiles on the CPU.
                          NSUInteger perRow =
                              ((NSUInteger)c.width + 255) / 256;
                          NSUInteger blockRow = ((NSUInteger)c.width + 15) / 16;
                          NSUInteger blockRows =
                              (((NSUInteger)c.height + 15) / 16);
                          memset(tileMap, 0, deltaTiles);
                          NSUInteger changed = 0;
                          uint32_t *flags = self.diffFlags.contents;
                          for (NSUInteger b = 0, n = blockRow * blockRows;
                               b < n; b++) {
                            if (!flags[b])
                              continue;
                            NSUInteger t = (b / blockRow / 16) * perRow +
                                           (b % blockRow) / 16;
                            if (t < deltaTiles && !tileMap[t]) {
                              tileMap[t] = 1;
                              changed++;
                            }
                          }
                          double frac = (double)changed / (double)deltaTiles;
                          if (sequence >= 30)
                            add(self->_stats, @"delta_changed_frac", frac);
                          // Dense changes ride the full-frame fast path.
                          if (frac <= 0.7)
                            tileFull = NO;
                          else {
                            memset(tileMap, 1, deltaTiles);
                            if (adaptiveDelta) denseCooldown = c.deltaCooldownFrames;
                          }
                        }
                      }
                      if (curY)
                        CFRelease(curY);
                      if (curUV)
                        CFRelease(curUV);
                      if (prevY)
                        CFRelease(prevY);
                      if (prevUV)
                        CFRelease(prevUV);
                    }
                  if (direct) {
                    CVPixelBufferRef pixel =
                        CMSampleBufferGetImageBuffer(sample);
                    double lockStart = clockNow();
                    if (CVPixelBufferLockBaseAddress(
                            pixel, kCVPixelBufferLock_ReadOnly)) {
                      CFRelease(sample);
                      [self stop];
                      break;
                    }
                    if (sequence >= 30)
                      add(self->_stats, @"capture_surface_lock",
                          (clockNow() - lockStart) * 1000);
                    payload = CVPixelBufferGetBaseAddressOfPlane(pixel, 0);
                  } else {
                    wireCompacted = gpuTileCompaction && deltaV6 && !tileFull;
                    if (![self pack:CMSampleBufferGetImageBuffer(sample)
                                     output:output
                                      tiles:tileMap
                                      count:deltaTiles
                                    compact:wireCompacted]) {
                      CFRelease(sample);
                      [self stop];
                      break;
                    }
                  }
                  if (deltaV6) {
                    if (prevPixel) CFRelease(prevPixel);
                    prevPixel = CVPixelBufferRetain(CMSampleBufferGetImageBuffer(sample));
                  }
                  if (sequence >= 30)
                    add(self->_stats, @"capture_pts_to_pack",
                        (p -
                         CMTimeGetSeconds(
                             CMSampleBufferGetPresentationTimeStamp(sample))) *
                            1000);
                  // Selective packing leaves clean tiles stale in alternating
                  // outputs. Benchmark markers must come from the current
                  // capture, not bytes that were deliberately never refreshed.
                  if (c.animate && c.profile && c.bits == 10 &&
                      [c.captureFormat isEqual:@"p010"]) {
                    CVPixelBufferRef pixel=CMSampleBufferGetImageBuffer(sample);
                    if (!CVPixelBufferLockBaseAddress(pixel,kCVPixelBufferLock_ReadOnly)) {
                      const uint16_t *row=(const uint16_t *)((const uint8_t *)
                          CVPixelBufferGetBaseAddressOfPlane(pixel,0)+(c.height/2+16)*
                          CVPixelBufferGetBytesPerRowOfPlane(pixel,0));
                      for(unsigned bit=0;bit<16;bit++)
                        if ((row[108+bit*16]>>6)>512) nativeMarker|=1u<<bit;
                      nativeMarkerValid=YES;
                      CVPixelBufferUnlockBaseAddress(pixel,kCVPixelBufferLock_ReadOnly);
                    }
                  }
                  if (!direct) {
                    if (c.profile && sequence >= 30 && arrival > 0)
                      add(self->_stats, @"capture_surface_held", (clockNow()-arrival)*1000);
                    CFRelease(sample);
                    sample = NULL;
                    payload = output.contents;
                  }
                  if (c.animate && c.profile) {
                    const uint8_t *b = payload;
                    unsigned frameID = nativeMarkerValid ? nativeMarker : 0;
                    if (!nativeMarkerValid) for (int bit = 0; bit < 16; bit++)
                      if (wireSample(
                              b,
                              (c.height / 2 + 16) *
                                      (direct
                                           ? CVPixelBufferGetBytesPerRowOfPlane(
                                                 CMSampleBufferGetImageBuffer(
                                                     sample),
                                                 0)
                                           : c.width) +
                                  108 + bit * 16,
                              (int)c.bits) > (c.bits == 10 ? 512 : 128))
                        frameID |= 1 << bit;
                    self->_lastObservedSourceID = frameID;
                    if (c.externalSource) {
                      unsigned delta = (frameID - (unsigned)self->_lastSourceID) & 65535;
                      if (sequence >= 30 && self->_externalMarkerSamples > 0) {
                        if (delta == 0) self->_steadySourceDuplicates++;
                        else if (delta <= 8) {
                          self->_steadySourceSkipped += delta-1;
                          if (self->_steadySourceUnique > 0)
                            add(self->_stats, @"unique_source_dequeue_interval", (begin-self->_steadySourceLast)*1000);
                          else self->_steadySourceFirst = begin;
                          self->_steadySourceLast = begin;
                          self->_steadySourceUnique++;
                        }
                      }
                      if (self->_externalMarkerSamples == 0 || (delta > 0 && delta <= 8)) {
                        self->_sourceUnique++;
                        [self cadence:@"unique_source_sent" time:arrival];
                        if (!self->_sourceFirst) self->_sourceFirst = arrival;
                        self->_sourceLast = arrival;
                      } else if (delta > 8) {
                        self->_externalMarkerInvalid++;
                        NSMutableArray *events=self->_stats[@"_external_marker_events"];
                        if(!events) self->_stats[@"_external_marker_events"]=events=[NSMutableArray new];
                        if(events.count<8)[events addObject:@{@"sequence":@(sequence),@"previous":@(self->_lastSourceID),@"current":@(frameID),@"delta":@(delta),@"capture_arrival":@(arrival),@"prep_begin":@(begin),@"observed":@(clockNow())}];
                      }
                      self->_externalMarkerSamples++; self->_lastSourceID = frameID;
                    }
                    double t = atomic_load(&self->_sourceTimes[frameID % 4096]), gpuEnd = 0;
                    if (self.sourceTiming) [self.sourceTiming read:frameID submit:&t gpuEnd:&gpuEnd];
                    if (t > 0 && arrival >= t && arrival - t < 1) {
                      sourceSubmit = t;
                      if (!c.externalSource && sequence >= 30) {
                        unsigned delta = (frameID-(unsigned)self->_lastSourceID)&65535;
                        if (delta == 0) self->_steadySourceDuplicates++;
                        else if (delta <= 8) {
                          self->_steadySourceSkipped += delta-1;
                          if (self->_steadySourceUnique > 0)
                            add(self->_stats,@"unique_source_dequeue_interval",(arrival-self->_steadySourceLast)*1000);
                          else self->_steadySourceFirst = arrival;
                          self->_steadySourceLast = arrival; self->_steadySourceUnique++;
                        }
                      }
                      if (frameID != self->_lastSourceID) {
                        self->_lastSourceID = frameID;
                        self->_sourceUnique++;
                        [self cadence:@"unique_source_sent" time:t];
                        if (!self->_sourceFirst)
                          self->_sourceFirst = t;
                        self->_sourceLast = t;
                      }
                      if (sequence >= 30)
                        add(self->_stats, @"source_submit_to_capture_callback",
                            (arrival - t) * 1000);
                      if (sequence >= 30 && captureOrigin >= t)
                        add(self->_stats,@"source_submit_to_capture_pts",(captureOrigin-t)*1000);
                      if (sequence >= 30 && gpuEnd >= t && arrival >= gpuEnd) {
                        add(self->_stats,@"source_gpu_done_to_capture_callback",(arrival-gpuEnd)*1000);
                        if (captureOrigin >= gpuEnd)
                          add(self->_stats,@"source_gpu_done_to_capture_pts",(captureOrigin-gpuEnd)*1000);
                      }
                    }
                    if (c.bits == 10 && tileFull && !self->_wireGradient &&
                        sequence >= 30 && (sourceSubmit > 0 || c.externalSource) && c.width >= 1536) {
                      [self recordGradient:b];
                    }
                  }
                }
                [self->_credit lock];
                self->_sendTimes[@(sequence)] = @(begin);
                if (c.presentationFeedback) {
                  self->_presentationOrigins[@(sequence)] = @(captureOrigin > 0 ? captureOrigin : begin);
                  if (sourceSubmit > 0) self->_presentationSources[@(sequence)] = @(sourceSubmit);
                  if (sequence >= 256) {
                    [self->_presentationOrigins removeObjectForKey:@(sequence-256)];
                    [self->_presentationSources removeObjectForKey:@(sequence-256)];
                  }
                }
                if (sourceSubmit > 0)
                  self->_sendSources[@(sequence)] = @(sourceSubmit);
                if (arrival > 0 && sequence >= 30)
                  add(self->_stats, @"capture_callback_to_dequeue",
                      (begin - arrival) * 1000);
                [self->_credit unlock];
                double readyTime = clockNow();
                if(c.animate && c.profile && sequence<4) {
                  NSMutableArray *startup=self->_stats[@"_startup_sender_frames"];
                  if(!startup)self->_stats[@"_startup_sender_frames"]=startup=[NSMutableArray new];
                  [startup addObject:@{@"sequence":@(sequence),@"marker":@(self->_lastObservedSourceID),@"arrival":@(arrival),@"begin":@(begin),@"ready":@(readyTime),@"prep_ms":@((readyTime-begin)*1000),@"wire_compact":@(wireCompacted)}];
                }
                [self->_credit lock];
                NSMutableDictionary *prepared = [@{
                  @"sequence" : @(sequence),
                  @"begin" : @(begin),
                  @"ready" : @(readyTime),
                  @"captureArrival" : @(arrival),
                  @"payload" : [NSValue valueWithPointer:payload],
                  // Delta tile bitmap + full flag (all-ones when not diffing).
                  @"tiles" : [NSData dataWithBytes:tileMap length:deltaTiles],
                  @"full" : @(tileFull),
                  @"wireCompact" : @(wireCompacted)
                } mutableCopy];
                if (sample)
                  prepared[@"sample"] = CFBridgingRelease(sample);
                [ready addObject:prepared];
                [self->_credit broadcast];
                while (!c.overlap && self->_produced <= sequence &&
                       !self->_stopped)
                  [self->_credit wait];
                [self->_credit unlock];
              }
            }
            [self->_credit lock];
            preparationDone = YES;
            [self->_credit broadcast];
            [self->_credit unlock];
          }
        });
    while (!_stopped) {
      @autoreleasepool {
        if (![self sendGammaIfChanged]) { [self stop]; break; }
        [_credit lock];
        while (!ready.count && !preparationDone && !_stopped) {
          if (![_credit waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:2]])
            break;
        }
        if (_stopped || (!ready.count && preparationDone)) {
          [_credit unlock];
          break;
        }
        if (!ready.count) {
          [_credit unlock];
          FrameHeader heartbeat = {htobe64(UINT64_MAX),
                                   htobe64((uint64_t)(clockNow() * 1e9))};
          if (transfer(_socket, &heartbeat, sizeof(heartbeat), YES)) {
            [self stop];
            break;
          }
          _heartbeats++;
          continue;
        }
        NSDictionary *frame = ready.firstObject;
        [ready removeObjectAtIndex:0];
        [_credit unlock];
        NSUInteger sequence = [frame[@"sequence"] unsignedIntegerValue];
        double begin = [frame[@"begin"] doubleValue], sendStart = clockNow();
        const void *payload = [frame[@"payload"] pointerValue];
        CMSampleBufferRef sample = (__bridge CMSampleBufferRef)frame[@"sample"];
        if (sequence >= 30)
          add(_stats, @"packed_wait_for_write",
              (sendStart - [frame[@"ready"] doubleValue]) * 1000);
        FrameHeader h = {htobe64(sequence), htobe64((uint64_t)(begin * 1e9))};
        double writeCPUStart = c.profile ? threadCpuNow() : NAN;
        // v6 delta framing: header + u64 payload length + tile bitmap, then
        // tile payload. Skeleton sends all-ones bitmaps with full payloads
        // (behaviorally identical to fixed framing); real subsetting lands
        // with the differ.
        NSData *tileData = frame[@"tiles"];
        const uint8_t *tileBits = tileData.bytes;
        BOOL tileFull = !deltaV6 || [frame[@"full"] boolValue];
        // Tile payload bytes: full frames carry the whole frame, partials
        // carry only changed runs (see sendPackedTilesGathered).
        size_t tileBytes = bytes;
        if (deltaV6 && !tileFull && tileData.length == deltaTiles) {
          tileBytes = 0;
          for (NSUInteger t = 0; t < deltaTiles; t++) {
            if (!tileBits[t])
              continue;
            size_t x0, yRow0, yRows, tileW, uvRow0, uvRows;
            deltaTileGeometry(t, c.width, c.height, &x0, &yRow0, &yRows,
                              &tileW, &uvRow0, &uvRows);
            (void)x0;
            (void)yRow0;
            (void)uvRow0;
            tileBytes += (yRows + uvRows) *
                (c.bits == 10 ? tileW / 4 * 5 : tileW);
          }
        }
        uint64_t deltaLen = 0;
        struct iovec deltaPrefix[3];
        int deltaPrefixCount = 0;
        if (deltaV6) {
          if (deltaTiles > 1024 || tileData.length != deltaTiles) {
            [self stop];
            break;
          }
          deltaLen = htobe64((uint64_t)(deltaTiles + tileBytes));
          deltaPrefix[0] = (struct iovec){&h, sizeof(h)};
          deltaPrefix[1] = (struct iovec){&deltaLen, sizeof(deltaLen)};
          deltaPrefix[2] = (struct iovec){(void *)tileBits, deltaTiles};
          deltaPrefixCount = 3;
        }
        int failure;
        if (deltaV6 && !tileFull && [frame[@"wireCompact"] boolValue]) {
          struct iovec v[4]={deltaPrefix[0],deltaPrefix[1],deltaPrefix[2],
                            {(void *)payload,tileBytes}};
          failure=transferGathered(_socket,v,4);
          if(!failure) @synchronized(_stats) {
            _stats[@"delta_partial_frames"]=@([_stats[@"delta_partial_frames"] intValue]+1);
            _stats[@"delta_gpu_compact_frames"]=@([_stats[@"delta_gpu_compact_frames"] intValue]+1);
          }
        } else if (deltaV6 && !tileFull && compactStorage) {
          double compactStart=clockNow();
          const uint8_t *y=payload, *uv;
          size_t yStride=c.bits==10?(size_t)c.width/4*5:c.width, uvStride=yStride;
          if(sample) {
            CVPixelBufferRef pixel=CMSampleBufferGetImageBuffer(sample);
            y=CVPixelBufferGetBaseAddressOfPlane(pixel,0);
            uv=CVPixelBufferGetBaseAddressOfPlane(pixel,1);
            yStride=CVPixelBufferGetBytesPerRowOfPlane(pixel,0);
            uvStride=CVPixelBufferGetBytesPerRowOfPlane(pixel,1);
          } else uv=y+yStride*c.height;
          size_t used=compactTiles(compactStorage.mutableBytes,y,yStride,uv,uvStride,
              tileBits,deltaTiles,c.width,c.height,(int)c.bits);
          if(sequence>=30)add(_stats,@"delta_compact_cpu",(clockNow()-compactStart)*1000);
          struct iovec v[4]={deltaPrefix[0],deltaPrefix[1],deltaPrefix[2],
                            {compactStorage.mutableBytes,used}};
          failure=used==tileBytes?transferGathered(_socket,v,4):-1;
          if(!failure) @synchronized(_stats) {
            _stats[@"delta_partial_frames"]=@([_stats[@"delta_partial_frames"] intValue]+1);
          }
        } else if (sample) {
          if (deltaV6 && !tileFull) {
            CVPixelBufferRef pixel = CMSampleBufferGetImageBuffer(sample);
            failure = sendPlanesTilesGathered(_socket, deltaPrefix, deltaPrefixCount,
                CVPixelBufferGetBaseAddressOfPlane(pixel, 0),
                CVPixelBufferGetBytesPerRowOfPlane(pixel, 0),
                CVPixelBufferGetBaseAddressOfPlane(pixel, 1),
                CVPixelBufferGetBytesPerRowOfPlane(pixel, 1),
                tileBits, deltaTiles, c.width, c.height, 8);
            if (!failure) @synchronized(_stats) {
              _stats[@"delta_partial_frames"] =
                  @([_stats[@"delta_partial_frames"] intValue] + 1);
            }
          } else if (deltaV6)
            failure = sendSurfaceGathered(_socket, CMSampleBufferGetImageBuffer(sample),
                                          deltaPrefix, deltaPrefixCount);
          else {
            struct iovec v[1] = {{&h, sizeof(h)}};
            failure = sendSurfaceGathered(_socket, CMSampleBufferGetImageBuffer(sample), v, 1);
          }
        }
        else if (deltaV6 && !tileFull) {
          // Changed tiles gather straight from the packed buffer: no copy,
          // syscalls proportional to changed runs, never the full frame.
          double gatherStart = clockNow();
          failure = sendPackedTilesGathered(
              _socket, deltaPrefix, deltaPrefixCount, payload, tileBits,
              deltaTiles, c.width, c.height, (int)c.bits);
          if (!failure) {
            if (sequence >= 30)
              add(_stats, @"send_tile_gather", (clockNow() - gatherStart) * 1000);
            @synchronized(_stats) {
              _stats[@"delta_partial_frames"] =
                  @([_stats[@"delta_partial_frames"] intValue] + 1);
            }
          }
        } else if (useSendfile && tileFull) {
          // Experimental file-backed send. macOS copies file data into mbufs.
          // Partial frames gather from the same bytes instead (below).
          // Any failure resumes as a normal copy from the same bytes.
          double sendfileStart = clockNow();
          failure = transfer(_socket, &h, sizeof(h), YES);
          BOOL prefixSent = !failure && !deltaV6;
          if (!failure && deltaV6) {
            uint8_t prefix[8 + 1024];
            if (deltaTiles > 1024)
              failure = -1;
            else {
              memcpy(prefix, &deltaLen, 8);
              memcpy(prefix + 8, tileBits, deltaTiles);
              failure = transfer(_socket, prefix, 8 + deltaTiles, YES);
              prefixSent = !failure;
            }
          }
          size_t sentBytes = 0;
          while (!failure && sentBytes < bytes) {
            off_t chunk = (off_t)(bytes - sentBytes);
            off_t offset = (off_t)((sequence % 2) * ringStride + sentBytes);
            int result = sendfile(ringFd, _socket, offset, &chunk, NULL, 0);
            if (chunk > 0) sentBytes += (size_t)chunk;
            if (result && errno == EINTR) continue;
            if (result || chunk <= 0) failure = -1;
          }
          if (failure && sentBytes < bytes && prefixSent) {
            @synchronized(_stats) {
              _stats[@"send_sendfile_fallbacks"] =
                  @([_stats[@"send_sendfile_fallbacks"] intValue] + 1);
            }
            // Prefix (header [+ v6 length/bitmap]) already fully sent, so a
            // payload tail keeps framing exact.
            failure = transfer(_socket, (uint8_t *)payload + sentBytes,
                               bytes - sentBytes, YES);
          }
          if (!failure && sequence >= 30)
            add(_stats, @"send_sendfile", (clockNow() - sendfileStart) * 1000);
        } else if (deltaV6) {
          struct iovec v[4] = {{&h, sizeof(h)},
                               {&deltaLen, sizeof(deltaLen)},
                               {(void *)tileBits, deltaTiles},
                               {(void *)payload, bytes}};
          failure = transferGathered(_socket, v, 4);
        } else {
          struct iovec v[2] = {{&h, sizeof(h)}, {(void *)payload, bytes}};
          failure = transferGathered(_socket, v, 2);
        }
        if (sample) {
          CVPixelBufferUnlockBaseAddress(CMSampleBufferGetImageBuffer(sample),
                                         kCVPixelBufferLock_ReadOnly);
          if (c.profile && sequence >= 30)
            add(_stats, @"capture_surface_held", (clockNow()-[frame[@"captureArrival"] doubleValue])*1000);
        }
        if (failure) {
          [self stop];
          break;
        }
        _wirePayloadBytes += tileBytes;
        if (deltaV6 && tileFull) {
          @synchronized(_stats) {
            _stats[@"delta_full_frames"] =
                @([_stats[@"delta_full_frames"] intValue] + 1);
          }
        }
        if (sequence >= 30) {
          add(_stats, @"socket_write", (clockNow() - sendStart) * 1000);
          if (c.profile) {
            double writeCPU = threadCpuNow() - writeCPUStart;
            if (isfinite(writeCPU) && writeCPU >= 0)
              add(_stats, @"socket_write_thread_cpu", writeCPU * 1000);
          }
        }
        [_credit lock];
        _produced++;
        [_credit broadcast];
        [_credit unlock];
      }
    }
    dispatch_group_wait(preparation, DISPATCH_TIME_FOREVER);
    if (prevPixel) {
      CFRelease(prevPixel);
      prevPixel = NULL;
    }
    for (NSDictionary *frame in ready) {
      CMSampleBufferRef sample = (__bridge CMSampleBufferRef)frame[@"sample"];
      if (sample)
        CVPixelBufferUnlockBaseAddress(CMSampleBufferGetImageBuffer(sample),
                                       kCVPixelBufferLock_ReadOnly);
    }
    [_credit lock];
    while (_outstanding && !_stopped)
      [_credit wait];
    [_credit unlock];
    // Payloads are never touched after this point (writer done, preparation
    // joined, acks drained or stopped), so the sendfile ring can go away.
    if (ringMap) {
      munmap(ringMap, ringStride * 2);
      ringMap = NULL;
    }
    if (ringFd >= 0) {
      close(ringFd);
      ringFd = -1;
    }
    [self markEnd];
    [self stop];
    dispatch_group_wait(acknowledgements, DISPATCH_TIME_FOREVER);
    [self
        finish:_completed == 0
                   ? @"No acknowledged frames"
                   : (c.frameLimit > 0 && _completed < (NSUInteger)c.frameLimit
                          ? @"Stream ended before requested frame count"
                          : nil)];
  }
}
- (void)recordGradient:(const uint8_t *)bytes {
  if (_wireGradient || self.config.width < 1536 || self.config.bits != 10)
    return;
  int seen[1024] = {0};
  unsigned levels = 0;
  NSMutableArray *samples = [NSMutableArray new];
  for (unsigned x = 0; x < 1024; x++) {
    unsigned code = wireSample(bytes,
        (self.config.height / 2 - 80) * self.config.width + 512 + x, 10);
    [samples addObject:@(code)];
    if (!seen[code]) { seen[code] = 1; levels++; }
  }
  _wireGrayLevels = levels;
  _wireGradient = samples;
}
// DMA fallback: padded receiver IOSurface filled from linear wire staging by
// the GPU copy engine. One bulk recv plus one blit replaces thousands of
// per-row recvs; no CPU row loop. No pixel lock needed (no CPU access).
- (BOOL)uploadStaging:(id<MTLBuffer>)staging toSurface:(CVPixelBufferRef)surface {
  NSInteger w = self.config.width, h = self.config.height;
  if (!staging || !surface || w <= 0 || h <= 0) return NO;
  CVMetalTextureRef y = NULL, uv = NULL;
  CVReturn a = CVMetalTextureCacheCreateTextureFromImage(
      NULL, _textureCache, surface, NULL, MTLPixelFormatR8Unorm, w, h, 0, &y);
  CVReturn b = CVMetalTextureCacheCreateTextureFromImage(
      NULL, _textureCache, surface, NULL, MTLPixelFormatRG8Unorm,
      w / 2, h / 2, 1, &uv);
  if (a || b || !y || !uv) {
    if (y) CFRelease(y);
    if (uv) CFRelease(uv);
    return NO;
  }
  id<MTLCommandBuffer> cb = [self.gpuQueue commandBuffer];
  if (!cb) { CFRelease(y); CFRelease(uv); return NO; }
  id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
  if (!e) { CFRelease(y); CFRelease(uv); return NO; }
  [e copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:(NSUInteger)w
      sourceBytesPerImage:(NSUInteger)(w * h) sourceSize:MTLSizeMake(w, h, 1)
      toTexture:CVMetalTextureGetTexture(y) destinationSlice:0
      destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
  [e copyFromBuffer:staging sourceOffset:(NSUInteger)(w * h)
      sourceBytesPerRow:(NSUInteger)w sourceBytesPerImage:(NSUInteger)(w * h / 2)
      sourceSize:MTLSizeMake(w / 2, h / 2, 1)
      toTexture:CVMetalTextureGetTexture(uv) destinationSlice:0
      destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
  [e endEncoding];
  [cb commit];
  [cb waitUntilCompleted];
  CFRelease(y);
  CFRelease(uv);
  return cb.status != MTLCommandBufferStatusError;
}
- (BOOL)pack:(CVPixelBufferRef)pixel
         output:(id<MTLBuffer>)output
          tiles:(const uint8_t *)tiles
          count:(NSUInteger)tileCount {
  return [self pack:pixel output:output tiles:tiles count:tileCount compact:NO];
}
- (BOOL)pack:(CVPixelBufferRef)pixel
         output:(id<MTLBuffer>)output
          tiles:(const uint8_t *)tiles
          count:(NSUInteger)tileCount
        compact:(BOOL)compactPayload {
  if (!pixel || !output)
    return NO;
  OSType format = CVPixelBufferGetPixelFormatType(pixel);
  BOOL ten = self.config.bits == 10;
  BOOL p010 = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
  BOOL linear = format == kCVPixelFormatType_64RGBAHalf;
  BOOL rgb = format == kCVPixelFormatType_ARGB2101010LEPacked ||
             format == kCVPixelFormatType_32BGRA || linear;
  if (format != (ten ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
                     : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) &&
      !rgb && !(ten && p010) && !(self.config.bits == 8 && format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) {
    [self status:@"Capture format does not match requested depth"];
    return NO;
  }
  // CLI experiment: release native P010 promptly without GPU packing.
  // Tiled: only changed tiles are (re)packed; the rest stays stale (never sent).
  if ([self.config.packMethod isEqual:@"cpu"] && ten && p010) {
    double start = clockNow();
    if (CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly)) return NO;
    double locked = clockNow();
    uint8_t *destination = output.contents;
    NSUInteger perRow = ((NSUInteger)self.config.width + 255) / 256;
    for (size_t plane=0; plane<2; plane++) {
      const uint8_t *base=CVPixelBufferGetBaseAddressOfPlane(pixel,plane);
      size_t rows=CVPixelBufferGetHeightOfPlane(pixel,plane), stride=CVPixelBufferGetBytesPerRowOfPlane(pixel,plane);
      // Chroma row r covers luma rows 2r..2r+1, hence tile row r/128.
      size_t outPlaneBase = plane ? (size_t)self.config.width * (size_t)self.config.height / 4 * 5 : 0;
      for (size_t row=0; row<rows; row++) {
        NSUInteger ty = plane ? row / 128 : row / 256;
        for (NSUInteger tx = 0; tx < perRow; tx++) {
          NSUInteger t = ty * perRow + tx;
          if (t >= tileCount || !tiles[t])
            continue;
          size_t x0 = tx * 256;
          size_t tileW = MIN((size_t)256, (size_t)self.config.width - x0);
          size_t outOff = outPlaneBase + (row * (size_t)self.config.width) / 4 * 5 + x0 / 4 * 5;
          IMLP010Pack((const uint16_t *)(base+row*stride) + x0, destination + outOff, tileW);
        }
      }
    }
    double packed = clockNow();
    CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    if (_sequence >= 30) {
      add(_stats,@"pack_surface_lock",(locked-start)*1000);
      add(_stats,@"pack_cpu_compute",(packed-locked)*1000);
      add(_stats,@"pack_surface_unlock",(clockNow()-packed)*1000);
      add(_stats,@"pack_cpu_wall",(clockNow()-start)*1000);
    }
    return YES;
  }
  BOOL integerP010 = [self.config.packMethod isEqual:@"metal-integer"];
  if (integerP010 && !p010) return NO;
  if (compactPayload && (!integerP010 || !ten || tileCount>1024 || tileCount!=(NSUInteger)(((self.config.width+255)/256)*((self.config.height+255)/256)))) return NO;
  CVMetalTextureRef y = NULL, uv = NULL;
  size_t uw = rgb ? 0 : CVPixelBufferGetWidthOfPlane(pixel, 1),
         uh = rgb ? 0 : CVPixelBufferGetHeightOfPlane(pixel, 1);
  MTLPixelFormat yp =
      rgb ? (linear ? MTLPixelFormatRGBA16Float
                     : (ten ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm))
          : (ten ? (integerP010 ? MTLPixelFormatR16Uint : MTLPixelFormatR16Unorm) : MTLPixelFormatR8Unorm);
  CVReturn a = CVMetalTextureCacheCreateTextureFromImage(
      NULL, _textureCache, pixel, NULL, yp, self.config.width,
      self.config.height, 0, &y);
  CVReturn b = rgb ? 0
                   : CVMetalTextureCacheCreateTextureFromImage(
                         NULL, _textureCache, pixel, NULL,
                         ten ? (integerP010 ? MTLPixelFormatRG16Uint : MTLPixelFormatRG16Unorm) : MTLPixelFormatRG8Unorm,
                         uw, uh, 1, &uv);
  if (a || b) {
    if (y)
      CFRelease(y);
    if (uv)
      CFRelease(uv);
    return NO;
  }
  if ([self.config.packMethod isEqual:@"cpu"]) {
    if (ten || rgb) {
      if (y)
        CFRelease(y);
      if (uv)
        CFRelease(uv);
      return NO;
    }
    double start = clockNow();
    CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    uint8_t *out = output.contents;
    NSUInteger perRow8 = ((NSUInteger)self.config.width + 255) / 256;
    for (int plane = 0; plane < 2; plane++) {
      uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane);
      size_t rows = CVPixelBufferGetHeightOfPlane(pixel, plane),
             pitch = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane);
      size_t outPlaneBase = plane ? (size_t)self.config.width * (size_t)self.config.height : 0;
      size_t divisor = plane ? 128 : 256;
      for (size_t row = 0; row < rows; row++) {
        NSUInteger ty = row / divisor;
        for (NSUInteger tx = 0; tx < perRow8; tx++) {
          NSUInteger t = ty * perRow8 + tx;
          if (t >= tileCount || !tiles[t])
            continue;
          size_t x0 = tx * 256;
          size_t tileW = MIN((size_t)256, (size_t)self.config.width - x0);
          memcpy(out + outPlaneBase + row * self.config.width + x0,
                 base + row * pitch + x0, tileW);
        }
      }
    }
    CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    if (_sequence >= 30)
      add(_stats, @"pack_cpu_wall", (clockNow() - start) * 1000);
    CFRelease(y);
    CFRelease(uv);
    return YES;
  }
  double start = clockNow();
  id<MTLCommandBuffer> cb = [self.gpuQueue commandBuffer];
  id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
  ShaderParams p = {(uint32_t)self.config.width, (uint32_t)self.config.height,
                    (uint32_t)self.config.bits, (linear ? 3u : (rgb ? 2u : (ten && !p010 ? 1u : 0u))) | (ten && rgb && self.config.fullRange ? 8u : 0u)};
  if (integerP010 && !self.p010IntegerPacker) {
    NSError *error = nil;
    self.p010IntegerPacker = [self.device newComputePipelineStateWithFunction:
      [self.library newFunctionWithName:@"packP010Integer"] error:&error];
    if (!self.p010IntegerPacker) { [e endEncoding]; CFRelease(y); CFRelease(uv); return NO; }
  }
  uint32_t offsets[1024];
  if (compactPayload) {
    size_t used=0;
    for (NSUInteger t=0;t<tileCount;t++) {
      offsets[t]=(uint32_t)used;
      if(!tiles[t])continue;
      size_t x,row,rows,width,ur,uvRows;
      deltaTileGeometry(t,self.config.width,self.config.height,&x,&row,&rows,&width,&ur,&uvRows);
      used+=(rows+uvRows)*width/4*5;
    }
    if(used>output.length) { [e endEncoding];CFRelease(y);CFRelease(uv);return NO; }
    if(!self.p010CompactPacker) self.p010CompactPacker=[self.device newComputePipelineStateWithFunction:[self.library newFunctionWithName:@"packP010Compact"] error:nil];
    if(!self.p010CompactPacker) { [e endEncoding];CFRelease(y);CFRelease(uv);return NO; }
  }
  [e setComputePipelineState:compactPayload ? self.p010CompactPacker : integerP010 ? self.p010IntegerPacker : self.packer];
  [e setTexture:CVMetalTextureGetTexture(y) atIndex:0];
  if (uv)
    [e setTexture:CVMetalTextureGetTexture(uv) atIndex:1];
  [e setBuffer:output offset:0 atIndex:0];
  [e setBytes:&p length:sizeof(p) atIndex:1];
  [e setBytes:tiles length:tileCount atIndex:2];
  if(compactPayload)[e setBytes:offsets length:tileCount*4 atIndex:3];
  [e dispatchThreads:MTLSizeMake(self.config.width * self.config.height * 3 / 8,
                                 1, 1)
      threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
  [e endEncoding];
  [cb commit];
  [cb waitUntilCompleted];
  if (_sequence >= 30) {
    add(_stats, @"pack_gpu", (cb.GPUEndTime - cb.GPUStartTime) * 1000);
    add(_stats, @"pack_wall", (clockNow() - start) * 1000);
  }
  CFRelease(y);
  if (uv)
    CFRelease(uv);
  return cb.status != MTLCommandBufferStatusError;
}
@end
