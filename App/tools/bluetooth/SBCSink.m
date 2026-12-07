#import "SBCSink.h"
#import "LivePCMPlayback.h"
#import <CoreBluetooth/CoreBluetooth.h>
#include <sbc.h>
#include <math.h>

static void emit(NSString *name, NSDictionary *fields) {
    NSMutableDictionary *row = [fields mutableCopy]; row[@"event"] = name;
    row[@"time"] = @(NSDate.date.timeIntervalSince1970);
    row[@"pid"] = @(NSProcessInfo.processInfo.processIdentifier); row[@"uptime"] = @(NSProcessInfo.processInfo.systemUptime);
    NSData *json = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil];
    puts([[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String); fflush(stdout);
}
// Adapt the Classic stream transport to the receiver's channel operations.
@interface IMLClassicAudioChannel : NSObject <NSStreamDelegate>
@property CBL2CAPChannel *channel;
@property IOBluetoothDevice *device;
@property(weak) id<IOBluetoothL2CAPChannelDelegate> delegate;
@property NSMutableData *pending;
@property BOOL closed;
@property(readonly) BluetoothL2CAPPSM PSM;
@property(readonly) BluetoothL2CAPChannelID localChannelID, remoteChannelID;
@property(readonly) UInt16 incomingMTU;
- (void)start;
- (IOReturn)closeChannel;
@end

@implementation IMLClassicAudioChannel
- (BluetoothL2CAPPSM)PSM { return self.channel.PSM; }
- (BluetoothL2CAPChannelID)localChannelID { return 0; }
- (BluetoothL2CAPChannelID)remoteChannelID { return 0; }
- (UInt16)incomingMTU { return 1024; }
- (void)start {
    self.pending = [NSMutableData new];
    for (NSStream *stream in @[self.channel.inputStream, self.channel.outputStream]) {
        stream.delegate = self;
        [stream scheduleInRunLoop:NSRunLoop.mainRunLoop forMode:NSDefaultRunLoopMode];
        [stream open];
    }
}
- (IOReturn)closeChannel {
    if (self.closed) return kIOReturnSuccess;
    self.closed = YES;
    for (NSStream *stream in @[self.channel.inputStream, self.channel.outputStream]) {
        stream.delegate = nil;
        [stream removeFromRunLoop:NSRunLoop.mainRunLoop forMode:NSDefaultRunLoopMode];
        [stream close];
    }
    return kIOReturnSuccess;
}
- (void)flush {
    while (self.pending.length && self.channel.outputStream.hasSpaceAvailable) {
        NSInteger count = [self.channel.outputStream write:self.pending.bytes maxLength:self.pending.length];
        if (count <= 0) break;
        [self.pending replaceBytesInRange:NSMakeRange(0, (NSUInteger)count) withBytes:NULL length:0];
    }
}
- (IOReturn)writeSync:(void *)bytes length:(UInt16)length {
    if (self.closed || self.pending.length + length > 1024) return kIOReturnNoResources;
    [self.pending appendBytes:bytes length:length];
    [self flush];
    return self.channel.outputStream.streamStatus == NSStreamStatusError ? kIOReturnIOError : kIOReturnSuccess;
}
- (void)stream:(NSStream *)stream handleEvent:(NSStreamEvent)event {
    if (event == NSStreamEventHasSpaceAvailable) [self flush];
    if (event == NSStreamEventHasBytesAvailable && stream == self.channel.inputStream) {
        uint8_t packet[4096];
        NSInteger count = [self.channel.inputStream read:packet maxLength:sizeof(packet)];
        if (count > 0) [self.delegate l2capChannelData:(IOBluetoothL2CAPChannel *)self data:packet length:(size_t)count];
    }
    if (event == NSStreamEventEndEncountered || event == NSStreamEventErrorOccurred) {
        [self closeChannel];
        [self.delegate l2capChannelClosed:(IOBluetoothL2CAPChannel *)self];
    }
}
@end

static const uint8_t capabilities[] = {1, 0, 7, 6, 0, 0, 0x33, 0x15, 2, 53};
@interface IMLSBCSink () {
    sbc_t _decoder;
    BOOL _decoderReady, _configured, _opened, _streaming, _haveSequence, _volumeActive;
    uint16_t _sequence;
    unsigned _rate;
    uint8_t _codec[4];
    uint64_t _packets, _decoded, _errors, _lost;
    NSTimeInterval _lastPacketAt, _maximumPacketGap, _attemptAt, _mediaOpenedAt;
    NSTimeInterval _windowPacketGap, _windowDecodeHandoff, _windowRTPDelay;
    uint32_t _rtpTimestamp;
    unsigned _attempt;
    uint8_t _lastSignal;
}
@property IOBluetoothL2CAPChannel *signaling;
@property IOBluetoothL2CAPChannel *media;
@property NSData *configuration;
@property IMLLivePCMPlayback *player;
@end
@implementation IMLSBCSink
- (BOOL)runGeneratedSelfTest {
    const uint8_t config[] = {1, 0, 7, 6, 0, 0, 0x11, 0x15, 2, 53};
    if (![self configure:config length:sizeof(config)]) return NO;
    self.player = [IMLLivePCMPlayback new]; NSString *error = nil;
    if (![self.player startWithRate:48000 error:&error]) { emit(@"playback_failed", @{@"reason": error ?: @""}); return NO; }
    _streaming = YES; sbc_t encoder;
    if (sbc_init_a2dp(&encoder, 0, _codec, 4)) return NO;
    encoder.endian = SBC_LE; encoder.bitpool = 53;
    NSDate *start = NSDate.date; BOOL encoded = YES;
    for (unsigned packet = 0; packet < 225 && encoded; ++packet) {
        uint8_t rtp[1024] = {0x80, 96, packet >> 8, packet}; unsigned sample = packet*640;
        rtp[4] = sample >> 24; rtp[5] = sample >> 16; rtp[6] = sample >> 8; rtp[7] = sample; rtp[11] = 1; rtp[12] = 5;
        size_t length = 13;
        for (unsigned frame = 0; frame < 5; ++frame) {
            int16_t pcm[256];
            for (unsigned i = 0; i < 128; ++i) {
                unsigned index = sample+frame*128+i;
                double fade = fmin(1.0, fmin(index/480.0, (143999-index)/480.0));
                pcm[2*i] = pcm[2*i+1] = (int16_t)(3276*fade*sin(2*M_PI*440*index/48000.0));
            }
            ssize_t written = 0;
            if (sbc_encode(&encoder, pcm, sizeof(pcm), rtp+length, sizeof(rtp)-length, &written) != sizeof(pcm) || written <= 0) { encoded = NO; break; }
            length += written;
        }
        if (encoded) [self receiveMedia:rtp length:length];
        NSDate *due = [start dateByAddingTimeInterval:(packet+1)*640.0/48000];
        while (due.timeIntervalSinceNow > 0) [[NSRunLoop currentRunLoop] runUntilDate:due];
    }
    sbc_finish(&encoder);
    NSDate *drain = [NSDate dateWithTimeIntervalSinceNow:.4];
    while (drain.timeIntervalSinceNow > 0) [[NSRunLoop currentRunLoop] runUntilDate:drain];
    [self.player close]; NSDictionary *stats = self.statistics;
    BOOL passed = encoded && _decoded == 144000 && !_errors && !_lost &&
        [stats[@"pcm_rendered_frames"] unsignedLongLongValue] == 144000 && ![stats[@"pcm_dropped_frames"] unsignedLongLongValue] &&
        [stats[@"playback_started"] boolValue] && [stats[@"queue_start_status"] intValue] == 0;
    emit(@"sbc_playback_selftest", @{@"passed": @(passed), @"statistics": stats}); [self close]; return passed;
}
- (void)closeChannel:(IOBluetoothL2CAPChannel *)channel reason:(NSString *)reason {
    if (!channel) return;
    emit(@"audio_close_requested", @{@"attempt":@(_attempt), @"cid":@(channel.localChannelID),
        @"remote_cid":@(channel.remoteChannelID), @"psm":@(channel.PSM), @"reason":reason});
    [channel closeChannel];
}
- (void)openedClassic:(CBL2CAPChannel *)channel address:(NSString *)address {
    if (!address.length || !channel.inputStream || !channel.outputStream) return;
    IMLClassicAudioChannel *transport = [IMLClassicAudioChannel new];
    transport.channel = channel;
    transport.device = [IOBluetoothDevice deviceWithAddressString:address];
    [self opened:(IOBluetoothL2CAPChannel *)transport];
    if (!transport.closed) [transport start];
}
- (void)opened:(IOBluetoothL2CAPChannel *)channel {
    if (!channel.device.isPaired || channel.PSM != 25) { [self closeChannel:channel reason:@"unpaired_or_wrong_psm"]; return; }
    if (!self.signaling) { self.signaling = channel; ++_attempt; _attemptAt = NSProcessInfo.processInfo.systemUptime; _lastSignal = 0; }
    else if (_opened && !self.media && [channel.device.addressString isEqualToString:self.signaling.device.addressString]) { self.media = channel; _mediaOpenedAt = NSProcessInfo.processInfo.systemUptime; }
    else { [self closeChannel:channel reason:@"unexpected_extra_channel"]; return; }
    [channel setDelegate:self];
    emit(@"audio_channel_open", @{@"media": @(channel == self.media), @"classic_stream":@([channel isKindOfClass:IMLClassicAudioChannel.class]), @"mtu": @(channel.incomingMTU), @"cid":@(channel.localChannelID), @"remote_cid":@(channel.remoteChannelID), @"attempt":@(_attempt)});
}
- (void)reply:(const uint8_t *)request signal:(uint8_t)signal payload:(const void *)payload length:(NSUInteger)length error:(uint8_t)error {
    uint8_t bytes[128] = {(request[0] & 0xf0) | (error ? 3 : 2), signal}; NSUInteger count = 2;
    if (error) { if (signal == 3 || signal == 5) bytes[count++] = 7; bytes[count++] = error; }
    else if (length && length <= sizeof(bytes)-2) { memcpy(bytes+2, payload, length); count += length; }
    IOReturn result = [self.signaling writeSync:bytes length:(UInt16)count];
    emit(@"audio_signal_response", @{@"attempt":@(_attempt), @"label":@(request[0]>>4), @"signal": @(signal), @"error": @(error), @"write_status": @(result)});
}
- (BOOL)configure:(const uint8_t *)p length:(size_t)length {
    BOOL transport = NO, codec = NO;
    for (size_t i = 0; i+2 <= length;) {
        unsigned type = p[i], size = p[i+1]; i += 2;
        if (size > length-i) return NO;
        if (type == 1 && size == 0 && !transport) transport = YES;
        else if (type == 7 && size == 6 && p[i] == 0 && p[i+1] == 0 && !codec) {
            const uint8_t *c = p+i+2;
            unsigned frequency = c[0] & 0xf0, mode = c[0] & 15;
            if ((frequency != 0x10 && frequency != 0x20) || (mode != 1 && mode != 2) ||
                c[1] != 0x15 || c[2] < 2 || c[3] > 53 || c[2] > c[3]) return NO;
            memcpy(_codec, c, 4); codec = YES;
        } else return NO;
        i += size;
        if (i == length && transport && codec) {
            if (_decoderReady) sbc_finish(&_decoder);
            _decoderReady = sbc_init_a2dp(&_decoder, 0, _codec, sizeof(_codec)) == 0;
            if (!_decoderReady) return NO;
            _decoder.endian = SBC_LE; _rate = (_codec[0] & 0xf0) == 0x10 ? 48000 : 44100;
            self.configuration = [NSData dataWithBytes:p length:length]; _configured = YES;
            emit(@"sbc_configured", @{@"rate": @(_rate), @"channels": @2, @"max_bitpool": @(_codec[3])});
            return YES;
        }
    }
    return NO;
}
- (void)stopPlayback {
    if (self.player) { [self.player close]; emit(@"playback_closed", self.player.statistics); self.player = nil; }
    _streaming = NO; _haveSequence = NO;
}
- (void)receiveMedia:(const uint8_t *)p length:(size_t)length {
    if (!_streaming || !_decoderReady || length < 13 || p[0] >> 6 != 2) { ++_errors; return; }
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval gap = _lastPacketAt ? now - _lastPacketAt : 0;
    _maximumPacketGap = MAX(_maximumPacketGap, gap);
    _windowPacketGap = MAX(_windowPacketGap, gap);
    _lastPacketAt = now;
    ++_packets;
    size_t offset = 12+4*(p[0] & 15);
    if (offset >= length) { ++_errors; return; }
    if (p[0] & 0x10) {
        if (length-offset < 4) { ++_errors; return; }
        size_t words = ((size_t)p[offset+2] << 8) | p[offset+3];
        if (words > (length-offset-4)/4) { ++_errors; return; }
        offset += 4+words*4;
    }
    if (p[0] & 0x20) { unsigned padding = p[length-1]; if (!padding || padding > length-offset) { ++_errors; return; } length -= padding; }
    if (offset >= length || (p[offset] & 0xf0) || !(p[offset] & 15)) { ++_errors; return; } // No SBC fragments advertised.
    unsigned frames = p[offset++] & 15;
    uint16_t sequence = ((uint16_t)p[2] << 8) | p[3];
    if (_haveSequence) { uint16_t missing = sequence-(uint16_t)(_sequence+1); if (missing > 32767) { ++_errors; return; } _lost += missing; }
    uint32_t timestamp = ((uint32_t)p[4]<<24) | ((uint32_t)p[5]<<16) | ((uint32_t)p[6]<<8) | p[7];
    uint32_t advance = timestamp - _rtpTimestamp;
    if (_haveSequence && advance > 0 && advance <= 2*_rate) {
        _windowRTPDelay = MAX(_windowRTPDelay, gap - (double)advance/_rate);
    }
    _rtpTimestamp = timestamp;
    _sequence = sequence; _haveSequence = YES;
    NSTimeInterval decodeStart = NSProcessInfo.processInfo.systemUptime;
    for (unsigned i = 0; i < frames; ++i) {
        if (length-offset < 4 || p[offset] != 0x9c ||
            (p[offset+1] >> 6) != (_rate == 48000 ? SBC_FREQ_48000 : SBC_FREQ_44100) ||
            ((p[offset+1] >> 4) & 3) != SBC_BLK_16 || !(p[offset+1] & 1) || (p[offset+1] & 2) ||
            ((p[offset+1] >> 2) & 3) != ((_codec[0] & 15) == 1 ? SBC_MODE_JOINT_STEREO : SBC_MODE_STEREO) ||
            p[offset+2] < _codec[2] || p[offset+2] > _codec[3]) { ++_errors; return; }
        int16_t pcm[256]; size_t written = 0;
        ssize_t consumed = sbc_decode(&_decoder, p+offset, length-offset, pcm, sizeof(pcm), &written);
        if (consumed <= 0 || (size_t)consumed > length-offset || written != sizeof(pcm)) { ++_errors; return; }
        offset += consumed; _decoded += written/4; [self.player appendPCM:pcm length:written];
    }
    _windowDecodeHandoff = MAX(_windowDecodeHandoff, NSProcessInfo.processInfo.systemUptime - decodeStart);
    if (offset != length) ++_errors;
}
- (void)l2capChannelData:(IOBluetoothL2CAPChannel *)channel data:(void *)data length:(size_t)length {
    const uint8_t *p = data;
    if (channel == self.media) { [self receiveMedia:p length:length]; return; }
    if (channel != self.signaling || length < 2 || length > 128 || (p[0] & 15)) return;
    uint8_t signal = p[1] & 63, error = 0; NSData *payload = nil;
    _lastSignal = signal;
    emit(@"audio_signal", @{@"attempt":@(_attempt), @"label":@(p[0]>>4), @"signal": @(signal), @"length": @(length), @"configured":@(_configured), @"opened":@(_opened), @"streaming":@(_streaming)});
    if (signal == 1 && length == 2) {
        uint8_t endpoints[] = {4 | (_configured ? 2 : 0), 8}; payload = [NSData dataWithBytes:endpoints length:2];
    } else if ((signal == 2 || signal == 12) && length == 3 && p[2] == 4) payload = [NSData dataWithBytes:capabilities length:sizeof(capabilities)];
    else if (signal == 3 && length >= 4 && p[2] == 4 && p[3] >> 2 && !_configured) {
        if (![self configure:p+4 length:length-4]) error = 0x29;
    } else if (signal == 4 && length == 3 && p[2] == 4 && _configured) payload = self.configuration;
    else if (signal == 6 && length == 3 && p[2] == 4 && _configured && !_opened) {
        if (self.beginSession && !self.beginSession(self.signaling.device.addressString)) error = 0x31;
        else { _opened = YES; _volumeActive = YES; }
    }
    else if (signal == 7 && length == 3 && p[2] == 4 && _opened && !_streaming) {
        self.player = [IMLLivePCMPlayback new]; NSString *reason = nil;
        if (![self.player startWithRate:_rate error:&reason]) { error = 0x31; emit(@"playback_failed", @{@"reason": reason ?: @"Output initialization failed"}); self.player = nil; }
        else { _streaming = YES; _lastPacketAt = 0; _maximumPacketGap = 0; emit(@"stream_started", @{@"rate": @(_rate)}); }
    } else if (signal == 9 && length == 3 && p[2] == 4 && _streaming) [self stopPlayback];
    else if ((signal == 8 || signal == 10) && length == 3 && p[2] == 4) {
        [self reply:p signal:signal payload:NULL length:0 error:0];
        [self stopPlayback]; [self.media setDelegate:nil]; [self closeChannel:self.media reason:signal == 8 ? @"peer_avdtp_close" : @"peer_avdtp_abort"]; self.media = nil;
        _opened = NO; _configured = NO; self.configuration = nil;
        if (_volumeActive && self.endSession) self.endSession(); _volumeActive = NO; return;
    } else error = 0x31;
    [self reply:p signal:signal payload:payload.bytes length:payload.length error:error];
}
- (void)l2capChannelClosed:(IOBluetoothL2CAPChannel *)channel {
    emit(@"audio_channel_closed", @{@"media": @(channel == self.media), @"cid":@(channel.localChannelID), @"remote_cid":@(channel.remoteChannelID), @"state":self.statistics});
    if (channel == self.signaling) [self close];
    else if (channel == self.media) {
        [self stopPlayback]; self.media = nil; _opened = NO;
        if (_volumeActive && self.endSession) self.endSession(); _volumeActive = NO;
    }
}
- (BOOL)readyForVolumeConnection { return _opened && self.media && _mediaOpenedAt && NSProcessInfo.processInfo.systemUptime - _mediaOpenedAt >= 1; }
- (BOOL)hasSignalingChannel { return self.signaling != nil; }
- (NSDictionary *)takeTimingWindow {
    NSDictionary *timing = @{@"packet_callback_gap_ms": @(_windowPacketGap*1000),
        @"packet_delay_vs_rtp_ms": @(_windowRTPDelay*1000),
        @"decode_and_enqueue_max_ms": @(_windowDecodeHandoff*1000)};
    _windowPacketGap = _windowRTPDelay = _windowDecodeHandoff = 0;
    return timing;
}
- (NSDictionary *)statistics {
    NSMutableDictionary *stats = self.player ? [self.player.statistics mutableCopy] : [NSMutableDictionary new];
    [stats addEntriesFromDictionary:@{@"attempt":@(_attempt), @"attempt_age_ms":@(_attemptAt ? (NSProcessInfo.processInfo.systemUptime-_attemptAt)*1000 : 0), @"last_signal":@(_lastSignal), @"signaling_open":@(self.signaling != nil), @"media_open":@(self.media != nil), @"configured":@(_configured), @"opened":@(_opened), @"media_packets": @(_packets), @"decoded_frames": @(_decoded), @"media_errors": @(_errors), @"missing_packets": @(_lost), @"maximum_packet_gap_ms": @(_maximumPacketGap * 1000), @"streaming": @(_streaming)}];
    return stats;
}
- (void)close {
    if (self.signaling || self.media) emit(@"audio_local_close", @{@"state":self.statistics});
    [self stopPlayback];
    if (_volumeActive && self.endSession) self.endSession(); _volumeActive = NO;
    [self.media setDelegate:nil]; [self closeChannel:self.media reason:@"session_cleanup"]; self.media = nil;
    [self.signaling setDelegate:nil]; [self closeChannel:self.signaling reason:@"session_cleanup"]; self.signaling = nil;
    if (_decoderReady) { sbc_finish(&_decoder); _decoderReady = NO; }
    _opened = NO; _configured = NO; self.configuration = nil;
}
- (void)dealloc { [self close]; }
@end
