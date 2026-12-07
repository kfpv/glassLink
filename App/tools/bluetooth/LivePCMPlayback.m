#import "LivePCMPlayback.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <os/lock.h>

enum {
    PCMStartupMS = 272,
    PCMMaxRecoveryMS = 342,
    PCMCapacityBytes = 48000 * 4 * 600 / 1000,
};

static size_t pcmBytesForMS(unsigned rate, unsigned milliseconds) {
    return ((rate * milliseconds + 999) / 1000) * 4;
}

@interface IMLLivePCMPlayback () {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[3];
    os_unfair_lock _lock;
    uint8_t _ring[PCMCapacityBytes];
    size_t _read, _available, _maximum;
    uint64_t _received, _rendered, _dropped, _underruns;
    unsigned _rate;
    size_t _targetBytes;
    BOOL _rebuffering;
    uint64_t _rebufferCount;
    NSTimeInterval _lastPCMAt, _lastOutputAt, _outputGap;
    NSTimeInterval _lastUnderrunAt, _pcmAgeAtUnderrun, _outputGapAtUnderrun;
    size_t _shortfallAtUnderrun;
    BOOL _started;
    BOOL _running;
    OSStatus _startStatus;
}
- (void)returned:(AudioQueueBufferRef)buffer;
@end
static void output(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    (void)queue; [(__bridge IMLLivePCMPlayback *)context returned:buffer];
}
@implementation IMLLivePCMPlayback
- (instancetype)init { if ((self = [super init])) _lock = OS_UNFAIR_LOCK_INIT; return self; }
- (size_t)copyPCM:(void *)destination capacity:(size_t)capacity {
    os_unfair_lock_lock(&_lock);
    // Keep the output queue alive, but accumulate a real cushion after a gap.
    // Consuming every new packet immediately would perpetuate the underrun.
    if (_rebuffering && _available >= _targetBytes) _rebuffering = NO;
    size_t count = _rebuffering ? 0 : MIN(_available, capacity);
    size_t first = MIN(count, sizeof(_ring)-_read);
    memcpy(destination, _ring+_read, first);
    memcpy((uint8_t *)destination+first, _ring, count-first);
    _read = (_read+count)%sizeof(_ring); _available -= count;
    if (count < capacity && !_rebuffering) {
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        _lastUnderrunAt = now;
        _pcmAgeAtUnderrun = _lastPCMAt ? now - _lastPCMAt : 0;
        _outputGapAtUnderrun = _outputGap;
        _shortfallAtUnderrun = (capacity-count)/4;
        ++_underruns; ++_rebufferCount; _rebuffering = YES;
        _targetBytes = MIN(pcmBytesForMS(_rate, PCMMaxRecoveryMS), _targetBytes + pcmBytesForMS(_rate, 40));
    }
    os_unfair_lock_unlock(&_lock);
    memset((uint8_t *)destination+count, 0, capacity-count);
    return count;
}
- (BOOL)fill:(AudioQueueBufferRef)buffer {
    size_t count = [self copyPCM:buffer->mAudioData capacity:buffer->mAudioDataBytesCapacity];
    buffer->mAudioDataByteSize = buffer->mAudioDataBytesCapacity;
    buffer->mUserData = (void *)(uintptr_t)(count/4);
    return AudioQueueEnqueueBuffer(_queue, buffer, 0, NULL) == 0;
}
- (void)returned:(AudioQueueBufferRef)buffer {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_lock(&_lock);
    _outputGap = _lastOutputAt ? now - _lastOutputAt : 0;
    _lastOutputAt = now;
    _rendered += (uintptr_t)buffer->mUserData;
    os_unfair_lock_unlock(&_lock);
    [self fill:buffer];
}
- (BOOL)startWithRate:(unsigned)rate error:(NSString **)error {
    if (_queue || (rate != 44100 && rate != 48000)) return NO;
    _rate = rate; _targetBytes = pcmBytesForMS(rate, PCMStartupMS);
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 size = 0; AudioDeviceID chosen = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) || size > 16384) return NO;
    NSMutableData *devices = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, devices.mutableBytes)) return NO;
    const AudioDeviceID *ids = devices.bytes;
    for (unsigned i = 0; i < size/sizeof(AudioDeviceID); ++i) {
        AudioObjectPropertyAddress transport = {kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, 0};
        UInt32 kind = 0, n = sizeof(kind);
        if (AudioObjectGetPropertyData(ids[i], &transport, 0, NULL, &n, &kind) || kind != kAudioDeviceTransportTypeBuiltIn) continue;
        AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0}; n = 0;
        if (!AudioObjectGetPropertyDataSize(ids[i], &streams, 0, NULL, &n) && n) { chosen = ids[i]; break; }
    }
    if (!chosen) { if (error) *error = @"No built-in output"; return NO; }
    AudioObjectPropertyAddress uidAddress = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, 0};
    CFStringRef uid = NULL; UInt32 n = sizeof(uid);
    if (AudioObjectGetPropertyData(chosen, &uidAddress, 0, NULL, &n, &uid) || !uid) return NO;
    AudioStreamBasicDescription format = {rate, kAudioFormatLinearPCM,
        kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    OSStatus status = AudioQueueNewOutput(&format, output, (__bridge void *)self, NULL, NULL, 0, &_queue);
    if (!status) status = AudioQueueSetProperty(_queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
    CFRelease(uid);
    if (!status) status = AudioQueueSetParameter(_queue, kAudioQueueParam_Volume, 1.0f);
    for (unsigned i = 0; !status && i < 3; ++i) status = AudioQueueAllocateBuffer(_queue, 2048, &_buffers[i]);
    if (status) { if (error) *error = [NSString stringWithFormat:@"AudioQueue status %d", (int)status]; [self close]; return NO; }
    return YES;
}
- (void)appendPCM:(const void *)bytes length:(size_t)length {
    if (!_queue || !length || length % 4 || length > sizeof(_ring)) return;
    BOOL start = [self bufferPCM:bytes length:length];
    if (start) {
        for (unsigned i = 0; i < 3; ++i) [self fill:_buffers[i]];
        OSStatus status = AudioQueueStart(_queue, NULL);
        os_unfair_lock_lock(&_lock); _startStatus = status; _running = status == 0; os_unfair_lock_unlock(&_lock);
    }
}
- (BOOL)bufferPCM:(const void *)bytes length:(size_t)length {
    os_unfair_lock_lock(&_lock);
    _lastPCMAt = NSProcessInfo.processInfo.systemUptime;
    _received += length/4;
    if (_available+length > sizeof(_ring)) {
        size_t drop = _available+length-sizeof(_ring); _read = (_read+drop)%sizeof(_ring);
        _available -= drop; _dropped += drop/4;
    }
    size_t write = (_read+_available)%sizeof(_ring), first = MIN(length, sizeof(_ring)-write);
    memcpy(_ring+write, bytes, first); memcpy(_ring, (const uint8_t *)bytes+first, length-first);
    _available += length; _maximum = MAX(_maximum, _available);
    BOOL start = !_started && _available >= _targetBytes;
    if (start) _started = YES;
    os_unfair_lock_unlock(&_lock);
    return start;
}

- (NSDictionary *)statistics {
    os_unfair_lock_lock(&_lock);
    uint64_t received = _received, rendered = _rendered, dropped = _dropped, underruns = _underruns, recoveries = _rebufferCount;
    size_t available = _available, maximum = _maximum, shortfall = _shortfallAtUnderrun;
    size_t targetMS = _rate ? _targetBytes * 1000 / (4 * _rate) : 0;
    BOOL running = _running, rebuffering = _rebuffering;
    OSStatus status = _startStatus;
    NSTimeInterval underrunAt = _lastUnderrunAt, pcmAge = _pcmAgeAtUnderrun, outputGap = _outputGapAtUnderrun;
    os_unfair_lock_unlock(&_lock);
    return @{@"last_underrun_uptime": @(underrunAt), @"pcm_age_at_underrun_ms": @(pcmAge*1000),
        @"output_callback_gap_at_underrun_ms": @(outputGap*1000), @"underrun_shortfall_frames": @(shortfall),
        @"pcm_received_frames": @(received), @"pcm_rendered_frames": @(rendered),
        @"pcm_dropped_frames": @(dropped), @"playback_underruns": @(underruns),
        @"rebuffer_count": @(recoveries), @"rebuffering": @(rebuffering),
        @"target_buffer_ms": @(targetMS),
        @"pcm_buffered_frames": @(available/4), @"maximum_buffered_frames": @(maximum/4),
        @"playback_started": @(running), @"queue_start_status": @(status)};
}
// Pure ring-buffer regression check: no device, Bluetooth connection or sound.
+ (BOOL)runBufferSelfTest {
    IMLLivePCMPlayback *p = [self new]; p->_rate = 48000; p->_targetBytes = pcmBytesForMS(p->_rate, PCMStartupMS);
    uint8_t input[PCMCapacityBytes], output[2048]; memset(input, 0x5a, sizeof(input));
    if ([p bufferPCM:input length:51456]) return NO;
    if (![p bufferPCM:input length:768]) return NO;
    for (unsigned i = 0; i < 25; ++i) if ([p copyPCM:output capacity:2048] != 2048 || output[0] != 0x5a) return NO;
    if ([p copyPCM:output capacity:2048] != 1024 || !p->_rebuffering || p->_underruns != 1 || p->_targetBytes != 59904) return NO;
    [p bufferPCM:input length:57856];
    if ([p copyPCM:output capacity:2048] || output[0] || p->_available != 57856 || p->_underruns != 1) return NO;
    [p bufferPCM:input length:2048];
    if ([p copyPCM:output capacity:2048] != 2048 || p->_rebuffering || output[0] != 0x5a) return NO;
    [p bufferPCM:input length:sizeof(input)];
    return p->_available == sizeof(input) && p->_dropped == 14464 && p->_rebufferCount == 1;
}
- (void)close { if (_queue) { AudioQueueDispose(_queue, true); _queue = NULL; } }
- (void)dealloc { [self close]; }
@end
