#import "EngineInternal.h"

double cpuNow(void) {
  struct rusage r;
  getrusage(RUSAGE_SELF, &r);
  return r.ru_utime.tv_sec + r.ru_utime.tv_usec / 1e6 + r.ru_stime.tv_sec +
         r.ru_stime.tv_usec / 1e6;
}
// CPU charged to this thread, unlike wall time spent blocked in a socket.
// Profiling only; excludes parallel network-driver and GPU work.
double threadCpuNow(void) {
  struct timespec t;
  if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)) return NAN;
  return t.tv_sec + t.tv_nsec / 1e9;
}
static double pct(NSArray<NSNumber *> *values, double percentile) {
  NSArray *s = [values sortedArrayUsingSelector:@selector(compare:)];
  return s.count ? [s[(NSUInteger)((s.count - 1) * percentile)] doubleValue]
                 : 0;
}
CFStringRef colorSpaceName(NSString *name) {
  if ([name isEqual:@"display-p3"]) return kCGColorSpaceDisplayP3;
  return [name isEqual:@"srgb"] ? kCGColorSpaceSRGB : kCGColorSpaceITUR_709;
}
NSArray<NSString *> *videoCodecs(void) {
  return @[@"raw",@"proresProxy",@"proresLT",@"prores422",@"proresHQ",@"prores4444",@"prores4444XQ"];
}
uint32_t videoCodecIndex(NSString *name) {
  NSUInteger index=[videoCodecs() indexOfObject:name]; return index==NSNotFound ? UINT32_MAX : (uint32_t)index;
}
BOOL valid(IMLConfig *c) {
  return videoCodecIndex(c.videoCodec)!=UINT32_MAX && c.width >= 640 && c.width <= 5120 && c.height >= 360 &&
         c.height <= 2880 && c.width % 8 == 0 && c.height % 2 == 0 &&
         c.fps >= 1 && c.fps <= 60 && (c.bits == 8 || c.bits == 10) &&
         (!c.fullRange || c.bits == 10 || (c.bits == 8 && [c.captureFormat isEqual:@"auto"])) &&
         c.port > 0 && c.port < 65536 && c.frameLimit >= 0 &&
         c.frameLimit <= 1000000 && c.inflight >= 1 && c.inflight <= 2 &&
         c.socketBuffer >= 65536 && c.socketBuffer <= 8 * 1024 * 1024 &&
         c.drawables >= 2 && c.drawables <= 3 && c.captureDepth >= 1 &&
         c.captureDepth <= 8 && c.captureRate >= -1 && c.captureRate <= 240;
}
NSString *payloadFingerprint(const void *data, size_t size) {
  const uint8_t *bytes = data;
  uint64_t hash = 14695981039346656037ULL;
  for (size_t i = 0; i < size; i++) hash = (hash ^ bytes[i]) * 1099511628211ULL;
  return [NSString stringWithFormat:@"%016llx", (unsigned long long)hash];
}
void add(NSMutableDictionary *stats, NSString *key, double value) {
  @synchronized(stats) {
    // Bounded slow-stage history survives between UI refreshes, without pixels.
    if (value >= 50 && ([key isEqual:@"drawable_acquire"] || [key isEqual:@"redraw_drawable_acquire"] ||
        [key isEqual:@"render_queue"] || [key isEqual:@"socket_write"] ||
        [key isEqual:@"capture_callback_to_dequeue"] ||
        [key isEqual:@"capture_to_present_feedback"])) {
      NSMutableArray *events = stats[@"_slow_stages"];
      if (!events) stats[@"_slow_stages"] = events = [NSMutableArray new];
      if (events.count == 64) [events removeObjectAtIndex:0];
      [events addObject:@{@"time":@(clockNow()), @"wall_time":@(NSDate.date.timeIntervalSince1970), @"stage":key, @"ms":@(value)}];
    }
    if (![stats[@"_profile"] boolValue])
      return;
    NSMutableArray *a = stats[key];
    if (!a) {
      a = [NSMutableArray new];
      stats[key] = a;
    }
    if (a.count < 10000)
      [a addObject:@(value)];
    NSMutableArray *trace = stats[@"_trace"];
    if (trace && trace.count < 100000)
      [trace addObject:[NSString stringWithFormat:@"%.9f,%@,%.6f\n", clockNow(),
                                                  key, value]];
  }
}

NSArray<NSString *> *IMLAddresses(void) {
  NSMutableArray *a = [NSMutableArray new];
  struct ifaddrs *interfaces = NULL;
  if (getifaddrs(&interfaces))
    return a;
  for (struct ifaddrs *i = interfaces; i; i = i->ifa_next) {
    if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET ||
        !(i->ifa_flags & 1) || !strcmp(i->ifa_name, "lo0"))
      continue;
    char address[INET_ADDRSTRLEN];
    inet_ntop(AF_INET, &((struct sockaddr_in *)i->ifa_addr)->sin_addr, address,
              sizeof(address));
    [a addObject:[NSString stringWithFormat:@"%s (%s)", address, i->ifa_name]];
  }
  freeifaddrs(interfaces);
  return a;
}
NSString *IMLBridgeIPv6Address(void) {
  // Link-local IPv6 requires no DHCP server. Also check media state because
  // addresses may remain assigned after a physical cable removal.
  int fd = socket(AF_INET6, SOCK_DGRAM, 0);
  struct ifmediareq media = {0};
  strlcpy(media.ifm_name, "bridge0", sizeof(media.ifm_name));
  BOOL active = fd >= 0 && !ioctl(fd, SIOCGIFMEDIA, &media) &&
      (media.ifm_status & IFM_AVALID) && (media.ifm_status & IFM_ACTIVE);
  if (fd >= 0) close(fd);
  if (!active) return nil;
  struct ifaddrs *interfaces = NULL;
  if (getifaddrs(&interfaces)) return nil;
  NSString *result = nil;
  for (struct ifaddrs *i = interfaces; i; i = i->ifa_next) {
    if (strcmp(i->ifa_name, "bridge0") || !i->ifa_addr || i->ifa_addr->sa_family != AF_INET6 || !(i->ifa_flags & IFF_UP)) continue;
    struct sockaddr_in6 *a = (void *)i->ifa_addr;
    if (!IN6_IS_ADDR_LINKLOCAL(&a->sin6_addr)) continue;
    struct in6_addr normalized = a->sin6_addr;
    // Darwin can embed the interface zone in these otherwise-zero link-local
    // address bytes. Publish the address plus an explicit interface name.
    normalized.s6_addr[2] = normalized.s6_addr[3] = 0;
    char text[INET6_ADDRSTRLEN];
    if (inet_ntop(AF_INET6, &normalized, text, sizeof(text)))
      result = [NSString stringWithFormat:@"%s%%bridge0", text];
    break;
  }
  freeifaddrs(interfaces);
  return result;
}
BOOL IMLScreenPermission(void) { return CGPreflightScreenCaptureAccess(); }
void IMLRequestScreenPermission(void) { CGRequestScreenCaptureAccess(); }
// ABI declarations cross-checked against Lunar/DDC/Lunar-Bridging-Header.h.
// These optional private symbols are checked at runtime on each supported OS.
NSDictionary *IMLAutoBrightness(uint32_t display, NSNumber *enabled) {
  CGDirectDisplayID displays[32]; uint32_t count = 0;
  if (!display && !CGGetOnlineDisplayList(32, displays, &count)) {
    for (uint32_t i = 0; i < count; i++)
      if (CGDisplayIsBuiltin(displays[i])) { display = displays[i]; break; }
  }
  static void *framework; static dispatch_once_t once;
  dispatch_once(&once, ^{ framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY); });
  bool (*has)(CGDirectDisplayID) = framework ? dlsym(framework, "DisplayServicesHasAmbientLightCompensation") : NULL;
  int (*get)(CGDirectDisplayID, bool *) = framework ? dlsym(framework, "DisplayServicesAmbientLightCompensationEnabled") : NULL;
  int (*set)(CGDirectDisplayID, bool) = framework ? dlsym(framework, "DisplayServicesEnableAmbientLightCompensation") : NULL;
  bool before = false;
  if (!display || !CGDisplayIsBuiltin(display) || !has || !get || !set || !has(display))
    return @{@"auto_available": @NO};
  int result = get(display, &before);
  if (result) return @{@"auto_available": @NO, @"auto_get_result": @(result)};
  NSMutableDictionary *report = [@{@"auto_available": @YES, @"auto_enabled": @(before)} mutableCopy];
  if (enabled) {
    int written = set(display, enabled.boolValue); bool after = before;
    int verified = get(display, &after);
    report[@"auto_set_result"] = @(written); report[@"auto_verify_result"] = @(verified);
    if (!verified) report[@"auto_enabled"] = @(after);
    if (written || verified || after != enabled.boolValue) report[@"error"] = @"Automatic brightness command failed";
  }
  return report;
}
NSDictionary *IMLBrightness(uint32_t display, NSNumber *value) {
  CGDirectDisplayID displays[32]; uint32_t count = 0;
  if (!display && !CGGetOnlineDisplayList(32, displays, &count)) {
    for (uint32_t i = 0; i < count; i++)
      if (CGDisplayIsBuiltin(displays[i])) { display = displays[i]; break; }
  }
  if (!display || !CGDisplayIsBuiltin(display)) return @{@"error": @"Select a physical built-in display"};
  static void *framework; static dispatch_once_t once;
  dispatch_once(&once, ^{ framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY); });
  int (*get)(CGDirectDisplayID, float *) = framework ? dlsym(framework, "DisplayServicesGetBrightness") : NULL;
  int (*set)(CGDirectDisplayID, float) = framework ? dlsym(framework, "DisplayServicesSetBrightness") : NULL;
  if (!get) return @{@"error": @"DisplayServices brightness API unavailable"};
  float before = 0, after = 0;
  int result = get(display, &before);
  if (result || !isfinite(before)) return @{@"error": @"Cannot read backlight brightness", @"result": @(result)};
  NSMutableDictionary *report = [@{@"display": @(display), @"brightness": @(before), @"set_available": @(set != NULL)} mutableCopy];
  [report addEntriesFromDictionary:IMLAutoBrightness(display, nil)];
  if (value) {
    float requested = value.floatValue;
    if (!set || !isfinite(requested) || requested < 0 || requested > 1) {
      report[@"error"] = @"Brightness must be between 0 and 1 and writable"; return report;
    }
    int written = set(display, requested);
    int verified = get(display, &after);
    report[@"set_result"] = @(written); report[@"verify_result"] = @(verified);
    if (!verified && isfinite(after)) report[@"readback"] = @(after);
    if (written || verified || !isfinite(after)) report[@"error"] = @"Backlight command failed";
  }
  return report;
}
NSDictionary *IMLAudioLevel(BOOL input, NSNumber *value, NSNumber *muted) {
  AudioObjectPropertyAddress deviceProperty = {input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  AudioDeviceID device = 0; UInt32 size = sizeof(device);
  OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &deviceProperty, 0, NULL, &size, &device);
  if (status || !device) return @{@"error": @"No default audio device"};
  AudioObjectPropertyScope scope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput;
  NSMutableArray *levels = [NSMutableArray new]; BOOL writable = NO;
  for (UInt32 element = 0; element <= 2; element++) {
    AudioObjectPropertyAddress property = {kAudioDevicePropertyVolumeScalar, scope, element};
    if (!AudioObjectHasProperty(device, &property)) continue;
    Boolean canSet = false;
    AudioObjectIsPropertySettable(device, &property, &canSet); writable |= canSet;
    if (value) {
      float requested = value.floatValue;
      if (!isfinite(requested) || requested < 0 || requested > 1) return @{@"error": @"Volume must be between 0 and 1"};
      if (!canSet) return @{@"error": @"Hardware volume is not writable"};
      status = AudioObjectSetPropertyData(device, &property, 0, NULL, sizeof(requested), &requested);
      if (status) return @{@"error": @"Hardware volume command failed", @"result": @(status)};
    }
    float level = 0; size = sizeof(level);
    if (!AudioObjectGetPropertyData(device, &property, 0, NULL, &size, &level)) [levels addObject:@(level)];
    if (element == 0) break;
  }
  AudioObjectPropertyAddress mute = {kAudioDevicePropertyMute, scope, kAudioObjectPropertyElementMain};
  UInt32 isMuted = 0; size = sizeof(isMuted); BOOL muteAvailable = AudioObjectHasProperty(device, &mute);
  if (muteAvailable) {
    if (muted) {
      isMuted = muted.boolValue;
      status = AudioObjectSetPropertyData(device, &mute, 0, NULL, sizeof(isMuted), &isMuted);
      if (status) return @{@"error": @"Hardware mute command failed", @"result": @(status)};
    }
    AudioObjectGetPropertyData(device, &mute, 0, NULL, &size, &isMuted);
  }
  float average = 0; for (NSNumber *level in levels) average += level.floatValue;
  if (levels.count) average /= levels.count;
  return @{@"device": @(device), @"input": @(input), @"volume": @(average), @"volume_available": @(levels.count > 0),
    @"volume_writable": @(writable), @"muted": @(isMuted != 0), @"mute_available": @(muteAvailable)};
}

@implementation IMLConfig
- (instancetype)init {
  if ((self = [super init])) {
    _host = @"";
    _bindAddress = @"0.0.0.0";
    _pairingCode = @"";
    _reportPath = @"";
    _screenshotPath = @"";
    _inflight = 2;
    _socketBuffer = 4 * 1024 * 1024;
    _receiverMemory = @"auto";
    _packMethod = @"metal";
    _deltaMethod = @"adaptive";
    _deltaCooldownFrames = 1;
    _dirtyVerifyStride = 1;
    _markerMethod = @"gpu";
    _captureFormat = @"auto";
    _videoCodec = @"raw";
    _colorSpace = @"rec709";
    _yuvMatrix = @"rec709";
    _captureFilter = @"windows";
    _renderPath = @"packed";
    _networkInterface = @"auto";
    _virtualTransferFunction = -1;
    _captureRate = 0;
    _captureDepth = 3;
    _streamQoS = @"default"; _captureQoS = @"default";
    _overlap = YES;
    _cacheTextures = YES;
    _sourceClock = @"timer";
    _sourceTimingFile = @"";
    _drawables = 3;
    _tracePath = @"";
    _profile = NO;
    _port = 54330;
    _width = 5120;
    _height = 2880;
    _fps = 60;
    _displaySync = YES;
    _bits = 8;
    _frameLimit = 0;
  }
  return self;
}
@end

@implementation IMLDisplayWindow
- (BOOL)canBecomeKeyWindow { return YES; }
@end

NSWindow *IMLCreateReceiverWindow(NSScreen *screen) {
  NSWindow *window = [[IMLDisplayWindow alloc] initWithContentRect:screen.frame
      styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered
      defer:NO screen:screen];
  window.releasedWhenClosed = NO;
  window.opaque = YES;
  window.backgroundColor = NSColor.blackColor;
  window.title = @"glassLink";
  window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                              NSWindowCollectionBehaviorFullScreenAuxiliary;
  return window;
}

@implementation IMLDisplayView
+ (NSCursor *)blankCursor {
  static NSCursor *cursor; static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:16 pixelsHigh:16
      bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:64 bitsPerPixel:32];
    memset(rep.bitmapData, 0, 1024);
    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
    [image addRepresentation:rep];
    cursor = [[NSCursor alloc] initWithImage:image hotSpot:NSZeroPoint];
  });
  return cursor;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)mouseDown:(NSEvent *)event {
  [self.window makeKeyAndOrderFront:nil];
  [self.window makeFirstResponder:self];
}
- (void)resetCursorRects { if (!self.showsCursor) [self addCursorRect:self.bounds cursor:IMLDisplayView.blankCursor]; }
@end

@implementation IMLEngine
- (instancetype)init {
  if ((self = [super init])) {
    _socket = _listener = -1;
    _credit = [NSCondition new];
    _stats = [NSMutableDictionary new];
    _sendTimes = [NSMutableDictionary new];
    _presentationOrigins = [NSMutableDictionary new];
    _presentationSources = [NSMutableDictionary new];
    _liveLock = [NSObject new];
    _replyQueue = dispatch_queue_create("glasslink.feedback", DISPATCH_QUEUE_SERIAL);
    _sendSources = [NSMutableDictionary new];
    _receiveTextures = [NSMutableDictionary new];
    _unpackTextures = [NSMutableDictionary new];
    _workQueue =
        dispatch_queue_create("glasslink.stream", DISPATCH_QUEUE_SERIAL);
    _captureQueue =
        dispatch_queue_create("glasslink.capture", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}
- (void)configureQueueQoS {
  qos_class_t streamClass = [self.config.streamQoS isEqual:@"interactive"] ? QOS_CLASS_USER_INTERACTIVE
                         : [self.config.streamQoS isEqual:@"initiated"] ? QOS_CLASS_USER_INITIATED : QOS_CLASS_DEFAULT;
  qos_class_t captureClass = [self.config.captureQoS isEqual:@"interactive"] ? QOS_CLASS_USER_INTERACTIVE
                          : [self.config.captureQoS isEqual:@"initiated"] ? QOS_CLASS_USER_INITIATED : QOS_CLASS_DEFAULT;
  self.workQueue = dispatch_queue_create("glasslink.stream", [self.config.streamQoS isEqual:@"default"] ? DISPATCH_QUEUE_SERIAL : dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, streamClass, 0));
  self.captureQueue = dispatch_queue_create("glasslink.capture", [self.config.captureQoS isEqual:@"default"] ? DISPATCH_QUEUE_SERIAL : dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, captureClass, 0));
}
- (void)holdAwake:(BOOL)display {
  if (!_systemAwake)
    IOPMAssertionCreateWithName(kIOPMAssertionTypeNoIdleSleep,
                                kIOPMAssertionLevelOn, CFSTR("glassLink stream"),
                                &_systemAwake);
  if (display && !_userActive)
    IOPMAssertionDeclareUserActivity(CFSTR("glassLink connected"),
                                    kIOPMUserActiveLocal, &_userActive);
  if (display && !_displayAwake)
    IOPMAssertionCreateWithName(kIOPMAssertionTypeNoDisplaySleep,
                                kIOPMAssertionLevelOn,
                                CFSTR("glassLink display"), &_displayAwake);
}
- (void)status:(NSString *)message {
  if (self.onStatus)
    dispatch_async(dispatch_get_main_queue(), ^{
      self.onStatus(message);
    });
}
- (void)cadence:(NSString *)stage time:(double)time {
  if (!self.config.profile || time <= 0)
    return;
  @synchronized(_stats) {
    if (![self->_stats[@"_profile"] boolValue])
      return;
    if (!_stats[@"_cadence"]) {
      _stats[@"_cadence"] = [NSMutableDictionary new];
      _stats[@"_cadence_origin"] = @(time);
    }
    NSInteger index =
        (NSInteger)floor(time - [_stats[@"_cadence_origin"] doubleValue]);
    if (index < 0 || index > 3599)
      return;
    NSMutableArray *bins = _stats[@"_cadence"][stage];
    if (!bins) {
      bins = [NSMutableArray new];
      _stats[@"_cadence"][stage] = bins;
    }
    while (bins.count <= (NSUInteger)index)
      [bins addObject:@0];
    bins[index] = @([bins[index] unsignedIntegerValue] + 1);
  }
}
- (void)markEnd {
  _end = clockNow();
  _cpuEnd = cpuNow();
  struct rusage usage;
  getrusage(RUSAGE_SELF, &usage);
  _peakRSSAtEnd = usage.ru_maxrss;
}
- (void)focusDisplay {
  NSAssert(NSThread.isMainThread, @"Display focus belongs on the main thread");
  if (_stopped || !self.displayWindow) return;
  [NSApp activateIgnoringOtherApps:YES];
  [self.displayWindow makeKeyAndOrderFront:nil];
  [self.displayWindow makeFirstResponder:self.displayWindow.contentView];
  [self.displayWindow invalidateCursorRectsForView:self.displayWindow.contentView];
  [IMLDisplayView.blankCursor set];
}
- (void)setCursorHidden:(BOOL)hidden {
  NSAssert(NSThread.isMainThread, @"Cursor state belongs on the main thread");
  if (_stopped || !_cursorDisplay) return;
  IMLDisplayView *view = (IMLDisplayView *)self.displayWindow.contentView;
  if ([view isKindOfClass:IMLDisplayView.class]) view.showsCursor = !hidden;
  [self.displayWindow invalidateCursorRectsForView:view];
  if (hidden && !_hiddenCursorDisplay) {
    if (CGDisplayHideCursor(_cursorDisplay) == kCGErrorSuccess) _hiddenCursorDisplay = _cursorDisplay;
  } else if (!hidden && _hiddenCursorDisplay) {
    CGDisplayShowCursor(_hiddenCursorDisplay); _hiddenCursorDisplay = 0;
    [NSCursor.arrowCursor set];
  }
}
- (void)recordLiveOrigin:(double)origin at:(double)now {
  double latency = (now-origin)*1000;
  if (origin <= 0 || !isfinite(latency) || latency < 0) return;
  @synchronized(_liveLock) {
    if (latency > _liveMaximum) { _liveMaximum = latency; _liveMaximumStamp = now; }
    _liveLatency[_liveIndex] = latency; _liveStamp[_liveIndex] = now;
    _liveActiveStamp[_liveIndex] = IMLActiveTime(_liveActivityClock, now);
    _liveIndex = (_liveIndex+1)%4096; _liveCount = MIN(4096, _liveCount+1);
  }
}
- (NSDictionary *)liveMetrics {
  double now = clockNow();
  IMLLiveCadence feedback, capture, presentation;
  double sessionMaximum, sessionMaximumStamp;
  double updateFPS; BOOL captureIdle;
  NSMutableArray<NSNumber *> *samples = [NSMutableArray new];
  @synchronized(_liveLock) {
    sessionMaximum = _liveMaximum; sessionMaximumStamp = _liveMaximumStamp;
    feedback = IMLMeasureCadence(_liveStamp, 4096, _liveCount, _liveIndex, now, _start, 30);
    capture = IMLMeasureCadence(_liveCaptureStamp, 4096, _liveCaptureCount, _liveCaptureIndex, now, _start, 30);
    presentation = IMLMeasureCadence(_livePresentedStamp, 4096, _livePresentedCount, _livePresentedIndex, now, _start, 30);
    updateFPS = IMLUpdateRate(_liveActiveStamp, 4096, _liveCount, _liveIndex, 30, 10);
    captureIdle = _liveActivityClock.idleStart > 0;
    for (NSUInteger i=0;i<_liveCount;i++) if (now-_liveStamp[i] <= 30) {
      [samples addObject:@(_liveLatency[i])];
    }
  }
  NSUInteger overwritten; [_credit lock]; overwritten=_dropped; [_credit unlock];
  [samples sortUsingSelector:@selector(compare:)];
  // Keep delta counters available to CLI profiling during long sessions.
  NSNumber *liveFull = @0, *livePartial = @0, *liveFrac = @0;
  NSArray *slowStages;
  @synchronized(_stats) {
    slowStages = [_stats[@"_slow_stages"] copy] ?: @[];
    liveFull = _stats[@"delta_full_frames"] ?: @0;
    livePartial = _stats[@"delta_partial_frames"] ?: @0;
    NSArray *fracs = _stats[@"delta_changed_frac"];
    if ([fracs isKindOfClass:NSArray.class] && fracs.count)
      liveFrac = fracs.lastObject;
  }
  return @{@"samples": @(samples.count), @"window_seconds": @30,
    @"fps_minimum_frames": @10, @"fps_window_active_seconds": @30,
    @"capture_reported_idle": @(captureIdle),
    @"update_fps": updateFPS >= 0 ? @(updateFPS) : NSNull.null,
    @"fps_boundary": @"Presented feedback intervals, excluding explicit capture-idle time; estimate held while quiet",
    @"median_ms": samples.count ? samples[samples.count/2] : NSNull.null,
    @"p95_ms": samples.count ? samples[MIN(samples.count-1,(NSUInteger)ceil(samples.count*.95)-1)] : NSNull.null,
    @"p99_ms": samples.count ? samples[MIN(samples.count-1,(NSUInteger)ceil(samples.count*.99)-1)] : NSNull.null,
    @"max_ms": samples.lastObject ?: NSNull.null,
    @"session_max_ms": @(sessionMaximum),
    @"session_max_age_s": @(sessionMaximumStamp > 0 ? now-sessionMaximumStamp : -1),
    @"delivered_fps": @(feedback.fps),
    @"feedback_age_ms": @(feedback.ageMilliseconds),
    @"feedback_max_gap_ms": @(feedback.maximumGapMilliseconds),
    @"feedback_gaps_over_50ms": @(feedback.gapsOver50ms),
    @"capture_age_ms": @(capture.ageMilliseconds),
    @"capture_max_gap_ms": @(capture.maximumGapMilliseconds),
    @"capture_gaps_over_50ms": @(capture.gapsOver50ms),
    @"receiver_presented_fps": @(presentation.fps),
    @"receiver_presentation_age_ms": @(presentation.ageMilliseconds),
    @"receiver_max_present_gap_ms": @(presentation.maximumGapMilliseconds),
    @"gap_note": @"Capture and feedback gaps also include unchanged content; feedback arrival includes return-network scheduling.",
    @"recent_slow_stages": slowStages,
    @"boundary": @"capture to presentation feedback", @"includes_return_path": @YES,
    @"capture_callback_fps": @(capture.fps),
    @"capture_callback_samples": @(capture.samples), @"capture_overwrites": @(overwritten),
    @"completed": @(_completed), @"delta_full": liveFull,
    @"delta_partial": livePartial, @"delta_last_frac": liveFrac};
}
- (void)stop {
  [_credit lock];
  _stopped = YES;
  [_credit broadcast];
  [_credit unlock];
  if (_socket >= 0)
    shutdown(_socket, SHUT_RDWR);
  if (_listener >= 0)
    shutdown(_listener, SHUT_RDWR);
  if (self.capture)
    [self.capture stopCaptureWithCompletionHandler:^(NSError *error) {
      (void)error;
    }];
  if ([self.localStage isEqual:@"capture"])
    [self finish:nil];
  else if (_socket < 0 && _listener < 0)
    [self finish:nil];
}
- (void)finish:(NSString *)error {
  [_credit lock];
  if (_finished) {
    [_credit unlock];
    return;
  }
  _finished = YES;
  _stopped = YES;
  [_credit broadcast];
  [_credit unlock];
  if (_socket >= 0)
    shutdown(_socket, SHUT_RDWR);
  if (_listener >= 0)
    shutdown(_listener, SHUT_RDWR);
  struct rusage usage;
  getrusage(RUSAGE_SELF, &usage);
  double elapsed = (_end ? _end : clockNow()) - _start;
  NSMutableDictionary *report = [@{
    @"width" : @(self.config.width),
    @"height" : @(self.config.height),
    @"bits" : @(self.config.bits),
    @"video_codec" : self.config.videoCodec,
    @"prores_gpu_event_handoff" : @(getenv("GLASSLINK_PRORES_GPU_EVENT") != NULL),
    @"prores_decode_scope" : getenv("GLASSLINK_PRORES_GPU_EVENT") ? @"CPU submission/export; GPU completion during render" : @"CPU submission through GPU completion",
    @"color_range" : self.config.fullRange ? @"full" : @"video",
    @"presentation" : self.config.transactionPresentation ? @"transaction" : (self.config.displaySync ? @"vsync" : @"immediate"),
    @"presentation_clock_lead_ms" : @(self.presentationClock ? self.presentationClock.leadMilliseconds : -1),
    @"gamma_updates" : @(_gammaUpdates),
    @"mirror_gamma" : @(self.config.mirrorGamma),
    @"render_component_bits" : self.layer ? @((self.config.bits == 10 || self.config.mirrorGamma) ? 10 : 8) : @0,
    @"source_frames_produced" : @(_sourceFrame),
    @"source_clock" : self.config.sourceClock,
    @"source_timing_enabled" : @(self.sourceTiming != nil),
    @"source_fps_requested" : @(self.config.sourceFPS ?: self.config.fps),
    @"pipeline" : self.config.overlap ? @"overlap" : @"serial",
    @"pack_method" : self.config.packMethod,
    @"capture_depth" : @(self.config.captureDepth),
    @"receive_acknowledgment" : @(self.config.receiveAcknowledgment),
    @"stream_qos" : self.config.streamQoS ?: @"default",
    @"capture_qos" : self.config.captureQoS ?: @"default",
    @"capture_rate" : @(_effectiveCaptureRate),
    @"virtual_transfer_function_experiment" : @(self.config.virtualTransferFunction),
    @"virtual_refresh_hz_requested" : @(self.config.virtualRefreshHz ?: self.config.fps),
    @"rgb_color_space" : self.config.colorSpace ?: @"rec709",
    @"yuv_matrix" : self.config.yuvMatrix ?: @"rec709",
    @"capture_backend" : self.config.captureBackend ?: @"screenkit",
    @"delta_dense_cooldown_frames": @(self.config.deltaCooldownFrames),
    @"delta_gpu_compact_requested": @(getenv("GLASSLINK_GPU_COMPACT") != NULL),
    @"delta_gpu_compact_frames": _stats[@"delta_gpu_compact_frames"] ?: @0,
    @"benchmark_startup_discarded": _stats[@"benchmark_startup_discarded"] ?: @0,
    @"benchmark_startup_maximum_age_ms": _stats[@"benchmark_startup_maximum_age_ms"] ?: @0,
    @"capture_pixel_format" : _actualCaptureFormat
        ? [NSString stringWithFormat:@"%c%c%c%c",
                                     (char)(_actualCaptureFormat >> 24),
                                     (char)(_actualCaptureFormat >> 16),
                                     (char)(_actualCaptureFormat >> 8),
                                     (char)_actualCaptureFormat]
        : @"",
    @"source_unique_frames_sent" : @(_sourceUnique),
    @"source_last_observed_marker" : @(_lastObservedSourceID),
    @"source_last_submitted_frame" : @(_sourceFrame),
    @"source_unique_steady_frames" : @(_steadySourceUnique),
    @"source_duplicate_steady_frames" : @(_steadySourceDuplicates),
    @"source_skipped_steady_updates" : @(_steadySourceSkipped),
    @"source_unique_steady_fps" : @(_steadySourceUnique > 1 && _steadySourceLast > _steadySourceFirst
        ? (_steadySourceUnique-1)/(_steadySourceLast-_steadySourceFirst) : 0),
    @"external_marker_samples" : @(_externalMarkerSamples),
    @"external_marker_invalid_transitions" : @(_externalMarkerInvalid),
    @"presentation_feedback_enabled" : @(self.config.presentationFeedback),
    @"source_unique_fps" :
        @(_sourceUnique > 1 && _sourceLast > _sourceFirst
              ? (_sourceUnique - 1) / (_sourceLast - _sourceFirst)
              : 0),
    @"target_fps" : @(self.config.fps),
    @"completed" : @(_completed),
    @"heartbeats" : @(_heartbeats),
    @"dropped_before_send" : @(_dropped),
    @"elapsed_s" : @(elapsed),
    @"completion_fps" : @(elapsed > 0 ? _completed / elapsed : 0),
    @"cpu_ms_per_frame" :
        @(_completed
              ? ((_cpuEnd ? _cpuEnd : cpuNow()) - _cpuStart) * 1000 / _completed
              : 0),
    @"peak_rss_bytes" : @(_peakRSSAtEnd ?: usage.ru_maxrss),
    @"process_cpu_percent_one_core" : @(
        elapsed > 0 ? ((_cpuEnd ?: cpuNow()) - _cpuStart) / elapsed * 100 : 0),
    @"max_inflight" : @(self.config.inflight),
    @"receiver_memory" : self.config.receiverMemory,
    @"render_path" : self.config.renderPath,
    @"transport_interface" : _transportInterface ?: @"",
    @"presented_frames" : @(_presented),
    @"presented_fps" :
        @(_presented > 1 ? (_presented - 1) / (_lastPresented - _firstPresented)
                         : 0),
    @"measured_fps" :
        @(_completed > 31 && _lastComplete > _measuredFirst
              ? (_completed - 31) / (_lastComplete - _measuredFirst)
              : 0),
    @"wire_payload_bytes_sent" : @(_wirePayloadBytes),
    @"delta_method" : self.config.deltaMethod,
    @"wire_bytes_per_frame" :
        @(frameBytes(self.config.width, self.config.height, self.config.bits))
  } mutableCopy];
  if (error)
    report[@"error"] = error;
  if (_captureDistinct)
    report[@"capture_10bit_distinct_levels"] = @(_captureDistinct);
  if (_wireGrayLevels)
    report[@"packed_gradient_distinct_levels"] = @(_wireGrayLevels);
  if (_wireGradient) {
    report[@"packed_gradient_samples"] = _wireGradient;
    unsigned maxError = 0, mismatches = 0, nonmonotonic = 0;
    for (unsigned x = 0; x < 1024; x++) {
      int actual = [_wireGradient[x] intValue];
      int expected = (int)lround(64 + 876 * x / 1023.);
      unsigned error = (unsigned)abs(actual - expected);
      maxError = MAX(maxError, error);
      mismatches += error > 1;
      nonmonotonic += x && actual < [_wireGradient[x - 1] intValue];
    }
    report[@"captured_ramp_precision"] = @{@"max_error_10bit_codes": @(maxError),
        @"mismatches_over_one_code": @(mismatches), @"nonmonotonic_steps": @(nonmonotonic),
        @"verified": @(mismatches == 0 && _wireGrayLevels >= 800)};
  }
  if (_captureDisplay)
    report[@"capture_display"] = _captureDisplay;
  if (_captureColor)
    report[@"capture_color"] = _captureColor;
  if (_stats[@"_dirty_metadata"]) report[@"capture_dirty_metadata"] = _stats[@"_dirty_metadata"];
  if (_stats[@"_dirty_verification"]) report[@"dirty_metadata_verification"] = _stats[@"_dirty_verification"];
  if (_sourcePrecision)
    report[@"source_ramp_precision"] = _sourcePrecision;
  if (_screenshotVerified)
    report[@"screenshot_verified"] = _screenshotVerified;
  @synchronized(_stats) {
    if (_stats[@"_capture_inspection"]) report[@"capture_inspection"] = _stats[@"_capture_inspection"];
    if (_stats[@"_capture_frame_clock"]) report[@"capture_frame_clock"] = _stats[@"_capture_frame_clock"];
    if (_stats[@"_capture_ramp_probe"]) report[@"capture_ramp_probe"] = _stats[@"_capture_ramp_probe"];
    if (_stats[@"_capture_color_patches"]) report[@"capture_color_patches"] = _stats[@"_capture_color_patches"];
    if (_stats[@"_capture_rgb_patches"]) report[@"capture_rgb_patches"] = _stats[@"_capture_rgb_patches"];
    if (_stats[@"_gamma_endpoint"]) report[@"gamma_endpoint"] = _stats[@"_gamma_endpoint"];
    if (_stats[@"_external_marker_events"]) report[@"external_marker_events"]=_stats[@"_external_marker_events"];
    if (_stats[@"_startup_sender_frames"]) report[@"startup_sender_frames"]=_stats[@"_startup_sender_frames"];
    if (_stats[@"_gamma_fingerprint"]) report[@"gamma_payload_fingerprint"] = _stats[@"_gamma_fingerprint"];
  }
  if (_capturedRenderProbe) report[@"captured_render_probe"] = _capturedRenderProbe;
  if (_rampVerified)
    report[[self.localStage isEqual:@"pack"] ? @"packing_verified" : @"ten_bit_ramp_verified"] = _rampVerified;
  if (_changingFramesVerified)
    report[@"changing_frames_verified"] = _changingFramesVerified;
  if (_unpackVerified)
    report[@"unpack_verified"] = _unpackVerified;
  NSMutableDictionary *stages = [NSMutableDictionary new];
  @synchronized(_stats) {
    _stats[@"_profile"] = @NO;
    if (_stats[@"_cadence"])
      report[@"cadence_per_second"] = [NSJSONSerialization
          JSONObjectWithData:[NSJSONSerialization
                                 dataWithJSONObject:_stats[@"_cadence"]
                                            options:0
                                              error:nil]
                     options:0
                       error:nil];
    for (NSString *key in _stats) {
      if ([key hasPrefix:@"_"])
        continue;
      id values = _stats[key];
      if ([values isKindOfClass:NSNumber.class] || [values isKindOfClass:NSDictionary.class]) {
        // Scalar counters (frame counts, stride observations) ride alongside
        // sampled stage timings; the JSON report carries them top-level.
        report[key] = values;
        continue;
      }
      NSArray *samples = (NSArray *)values;
      stages[key] = @{
        @"samples" : @(samples.count),
        @"mean_ms" : @([[samples valueForKeyPath:@"@avg.self"] doubleValue]),
        @"median_ms" : @(pct(samples, .5)),
        @"p95_ms" : @(pct(samples, .95)),
        @"max_ms" : @(pct(samples, 1))
      };
    }
    report[@"stages"] = stages;
    if (self.config.tracePath.length) {
      NSString *csv = [@"host_seconds,stage,duration_ms\n"
          stringByAppendingString:[_stats[@"_trace"]
                                      componentsJoinedByString:@""]
                                      ?: @""];
      [csv writeToFile:self.config.tracePath
            atomically:YES
              encoding:NSUTF8StringEncoding
                 error:nil];
    }
  }
  if (self.config.reportPath.length) {
    NSData *d =
        [NSJSONSerialization dataWithJSONObject:report
                                        options:NSJSONWritingPrettyPrinted
                                          error:nil];
    [d writeToFile:self.config.reportPath atomically:YES];
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    [self.presentationClock stop]; self.presentationClock = nil;
    if (self->_legacyCapture) {
      typedef int (*StopLegacy)(CFTypeRef);
      StopLegacy stop = dlsym(RTLD_DEFAULT,"CGDisplayStreamStop");
      // The stream owns its callback until the stopped event. Releasing here
      // can race a queued producer callback; that event releases the owner.
      if (stop) stop(self->_legacyCapture);
      self->_legacyCapture = NULL;
    }
    if (self.capture)
      [self.capture stopCaptureWithCompletionHandler:^(NSError *e) {
        (void)e;
      }];
    if (self.animationTimer) {
      dispatch_source_cancel(self.animationTimer);
      self.animationTimer = nil;
    }
    if (@available(macOS 14.0, *)) {
      [self.sourceDisplayLink invalidate];
      self.sourceDisplayLink = nil;
    }
    [self.sourceWindow close];

    if (self->_systemAwake) {
      IOPMAssertionRelease(self->_systemAwake);
      self->_systemAwake = 0;
    }
    if (self->_displayAwake) {
      IOPMAssertionRelease(self->_displayAwake);
      self->_displayAwake = 0;
    }
    if (self->_userActive) {
      IOPMAssertionRelease(self->_userActive);
      self->_userActive = 0;
    }
    if (!self.config.keepVirtualDisplay)
      self.virtualDisplay = nil;
    if (self.displayWindow != self.receiverWindow) [self.displayWindow close];
    if (self->_hiddenCursorDisplay) {
      CGDisplayShowCursor(self->_hiddenCursorDisplay);
      self->_hiddenCursorDisplay = 0;
    }
    if (self.onFinish)
      self.onFinish(report);
  });
}
- (BOOL)setNativeColorMatrix:(NSArray<NSNumber *> *)matrix {
  if (matrix.count != 9 || _stopped) return NO;
  float data[16] = {0}; BOOL changed = NO;
  for (NSUInteger i=0;i<9;i++) {
    id number=matrix[i];
    if (![number isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)number)==CFBooleanGetTypeID()) return NO;
    double value=[number doubleValue]; if (!isfinite(value) || fabs(value)>4) return NO;
    data[i/3*4+i%3]=(float)value;
    if (fabs(value-(i%4==0 ? 1. : 0.))>1e-5) changed=YES;
  }
  data[3]=changed ? 1 : 0;
  if (!self.device || !self.layer) {
    NSMutableDictionary *state=[self.initialReceiverColorState mutableCopy] ?: [NSMutableDictionary new];
    state[@"native"]=[NSData dataWithBytes:data length:sizeof(data)];
    self.initialReceiverColorState=state;
    return YES;
  }
  id<MTLBuffer> buffer=[self.device newBufferWithBytes:data length:sizeof(data) options:MTLResourceStorageModeShared];
  if (!buffer) return NO;
  // Swap immutable buffers so an in-flight frame keeps its original transform.
  self.nativeColorBuffer=buffer;
  [self redrawReceiverFrame]; return YES;
}
// Three receive slots with at most two frames in flight keep the last completed
// slot intact. Choose that slot on the serial render queue, never on the caller.
- (void)redrawReceiverFrame {
  dispatch_queue_t queue=self.receiverRenderQueue;
  if (!queue) return;
  dispatch_async(queue, ^{
    @autoreleasepool {
    if (self->_stopped || (!self->_cachedReceiverSurface && !self->_cachedReceiverHost && !self->_cachedProResFrame)) return;
    [self renderBuffer:self->_cachedReceiverHost gpuBuffer:self->_cachedReceiverGPU
        surface:self->_cachedReceiverSurface prores:self->_cachedProResFrame index:NSUIntegerMax
        presentations:self.receiverPresentations];
    }
  });
}
- (NSDictionary<NSString *,NSData *> *)receiverColorState {
  // Transforms are immutable buffers swapped on the main queue. Retain them
  // while copying so a planned restart starts with the same visible color.
  id<MTLBuffer> gamma=self.gammaBuffer, native=self.nativeColorBuffer;
  NSMutableDictionary *state=[NSMutableDictionary new];
  if (gamma.length == 1024*4*sizeof(float)) state[@"gamma"]=[NSData dataWithBytes:gamma.contents length:gamma.length];
  if (native.length == 16*sizeof(float)) state[@"native"]=[NSData dataWithBytes:native.contents length:native.length];
  return state;
}
- (BOOL)nativeColorActive {
  id<MTLBuffer> buffer=self.nativeColorBuffer; return buffer && ((const float *)buffer.contents)[3]!=0;
}
- (NSObject *)virtualDisplayObject { return (NSObject *)self.virtualDisplay; }
- (BOOL)synchronizedPresentation { return self.config.displaySync; }
- (BOOL)setSynchronizedPresentation:(BOOL)enabled {
  NSAssert(NSThread.isMainThread, @"Presentation controls require the main thread");
  if (_stopped || !self.layer || !self.displayWindow) return NO;
  [CATransaction begin]; [CATransaction setDisableActions:YES];
  self.layer.displaySyncEnabled = enabled;
  [CATransaction commit];
  self.config.displaySync = self.layer.displaySyncEnabled;
  return self.config.displaySync == enabled;
}
- (void)setVirtualDisplayObject:(NSObject *)object { self.virtualDisplay = (id)object; }
- (void)dealloc {
  if (_socket >= 0)
    close(_socket);
  if (_listener >= 0)
    close(_listener);
  if (_latest)
    CFRelease(_latest);
  if (_dirtyVerificationPixel) CVPixelBufferRelease(_dirtyVerificationPixel);
  if (_deltaSurface)
    CFRelease(_deltaSurface);
  if (_textureCache)
    CFRelease(_textureCache);
}
@end
