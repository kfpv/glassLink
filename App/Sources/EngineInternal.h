// Private interface shared by the IMLEngine implementation files.
// Engine.m: lifecycle, reports, color state and app-facing C helpers.
// EngineTransport.m: socket I/O, wire sample format and delta tile layout.
// EngineReceiver.m, EngineSender.m, EngineCapture.m, EngineProRes.m,
// EngineBenchmark.m: IMLEngine categories for each pipeline role.
#pragma once
#import "Engine.h"
#import "VirtualDisplay.h"
#import "SourceTiming.h"
#import "PresentationClock.h"
#import "LiveCadence.h"
#import "P010Pack.h"
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#define htobe64 OSSwapHostToBigInt64
#define be64toh OSSwapBigToHostInt64
#import <CoreImage/CoreImage.h>
#include <dlfcn.h>
#include <ifaddrs.h>
#include <net/if_media.h>
#include <sys/ioctl.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/uio.h>

// The handshake is fixed length and validated before allocating frame memory.
// Scalars are big endian; IEEE timestamps are carried as nanoseconds.
typedef struct {
  uint32_t magic, version, width, height, fps, bits, bytes, flags;
  char code[32];
} SessionHeader;
typedef struct {
  uint64_t sequence, time;
} FrameHeader;
typedef struct {
  uint32_t width, height, bits, full444;
} ShaderParams;

// Small hot helpers stay inline in every implementation file.
static inline double clockNow(void) {
  return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()));
}
static inline size_t frameBytes(NSInteger w, NSInteger h, NSInteger bits) {
  return w * h * 3 / 2 * (bits == 10 ? 5 : 4) / 4;
}
// 256px tile geometry shared by delta sender gather + receiver composite.
// Tiles are byte-column aligned in both planes; chroma rows are halved.
static inline void deltaTileGeometry(NSUInteger tile, NSInteger w, NSInteger h,
                                     size_t *x0, size_t *yRow0, size_t *yRows,
                                     size_t *tileWidth, size_t *uvRow0,
                                     size_t *uvRows) {
  NSUInteger perRow = ((NSUInteger)w + 255) / 256;
  NSUInteger tx = tile % perRow, ty = tile / perRow;
  *x0 = tx * 256;
  *yRow0 = ty * 256;
  *yRows = MIN((size_t)256, (size_t)h - *yRow0);
  *tileWidth = MIN((size_t)256, (size_t)w - *x0);
  *uvRow0 = ty * 128;
  *uvRows = *yRows / 2;
}
static inline unsigned wireSample(const uint8_t *b, size_t index, int bits) {
  if (bits == 8)
    return b[index];
  size_t offset = index / 4 * 5, k = index % 4;
  return ((b[offset + k] | b[offset + k + 1] << 8) >> (k * 2)) & 1023;
}

// Internal to the app binary; kept out of the export table.
#pragma GCC visibility push(hidden)
// Engine.m
double cpuNow(void);
double threadCpuNow(void);
CFStringRef colorSpaceName(NSString *name);
NSArray<NSString *> *videoCodecs(void);
uint32_t videoCodecIndex(NSString *name);
BOOL valid(IMLConfig *c);
NSString *payloadFingerprint(const void *data, size_t size);
void add(NSMutableDictionary *stats, NSString *key, double value);

// EngineTransport.m
int transfer(int fd, void *memory, size_t size, BOOL writing);
int transferGathered(int fd, struct iovec *vectors, int count);
int sendSurfaceGathered(int fd, CVPixelBufferRef pixel, struct iovec *prefix, int prefixCount);
BOOL compositeTiles(const uint8_t *stream, size_t length, const uint8_t *map, NSUInteger tiles,
                    NSInteger w, NSInteger h, int bits, uint8_t *yBase, size_t yStride,
                    uint8_t *uvBase, size_t uvStride);
size_t compactTiles(uint8_t *dest, const uint8_t *y, size_t yStride, const uint8_t *uv,
                    size_t uvStride, const uint8_t *map, NSUInteger tiles, NSInteger w,
                    NSInteger h, int bits);
int sendPlanesTilesGathered(int fd, struct iovec *prefix, int prefixCount, const uint8_t *base,
                            size_t yStride, const uint8_t *uv, size_t uvStride, const uint8_t *map,
                            NSUInteger tiles, NSInteger w, NSInteger h, int bits);
int sendPackedTilesGathered(int fd, struct iovec *prefix, int count, const uint8_t *base,
                            const uint8_t *map, NSUInteger tiles, NSInteger w, NSInteger h, int bits);
void socketOptions(int fd, int size);
int bindNetwork(int fd, struct in_addr destination, NSString *requested);
BOOL socketAddress(NSString *text, NSInteger port, struct sockaddr_storage *storage, socklen_t *length);
NSArray<NSData *> *makePatterns(IMLConfig *c, int count);
#pragma GCC visibility pop

@interface IMLDisplayWindow : NSWindow
@end
@interface IMLDisplayView : NSView
+ (NSCursor *)blankCursor;
@property BOOL showsCursor;
@end

@interface IMLEngine () {
  NSCondition *_credit;
  NSUInteger _outstanding, _produced, _completed, _dropped, _sequence;
  uint64_t _wirePayloadBytes;
  atomic_bool _stopped;
  BOOL _finished;
  double _end, _cpuEnd, _firstComplete, _measuredFirst, _lastComplete;
  NSUInteger _presented;
  double _firstPresented, _lastPresented;
  NSNumber *_screenshotVerified;
  CFTypeRef _legacyCapture;
  NSNumber *_rampVerified;
  NSDictionary *_capturedRenderProbe;
  NSNumber *_changingFramesVerified;
  NSNumber *_unpackVerified;
  CGDirectDisplayID _hiddenCursorDisplay, _cursorDisplay;
  IOPMAssertionID _systemAwake, _displayAwake, _userActive;
  _Atomic(double) _sourceTimes[4096];
  atomic_uint _sourceFrame;
  NSUInteger _captureDistinct;
  int _socket, _listener;
  double _cpuStart, _start;
  NSInteger _effectiveCaptureRate;
  OSType _actualCaptureFormat;
  NSUInteger _wireGrayLevels;
  NSArray *_wireGradient;
  NSUInteger _sourceUnique, _lastSourceID, _lastObservedSourceID;
  NSUInteger _externalMarkerSamples, _externalMarkerInvalid;
  NSUInteger _steadySourceUnique, _steadySourceDuplicates, _steadySourceSkipped;
  double _steadySourceFirst, _steadySourceLast;
  double _sourceFirst, _sourceLast;
  NSDictionary *_captureDisplay;
  NSDictionary *_captureColor;
  NSDictionary *_sourcePrecision;
  NSString *_transportInterface;
  atomic_bool _sourceBusy;
  NSUInteger _captureCount;
  double _lastCapture, _lastSourcePresent;
  long _peakRSSAtEnd;
  NSUInteger _heartbeats;
  NSUInteger _gammaUpdates;
  BOOL _inspectedCapture;
  double _lastGammaPoll;
  NSData *_lastGammaPayload;
  NSUInteger _sourceScreenAttempts;
  NSMutableDictionary *_stats;
  NSMutableDictionary<NSNumber *, NSNumber *> *_sendTimes;
  NSMutableDictionary<NSNumber *, NSNumber *> *_presentationOrigins;
  NSMutableDictionary<NSNumber *, NSNumber *> *_presentationSources;
  double _liveLatency[4096], _liveStamp[4096], _liveActiveStamp[4096];
  IMLActivityClock _liveActivityClock;
  double _liveMaximum, _liveMaximumStamp;
  double _liveCaptureStamp[4096];
  double _livePresentedStamp[4096];
  NSUInteger _livePresentedIndex, _livePresentedCount;
  NSUInteger _liveCaptureIndex, _liveCaptureCount;
  NSUInteger _liveIndex, _liveCount;
  NSObject *_liveLock;
  CMSampleBufferRef _latest;
  IMLProResEncodedFrame *_pendingProRes;
  IMLProResFrame *_cachedProResFrame;
  BOOL _hasProResSequence;
  uint64_t _highestProResSequence;
  CVPixelBufferRef _dirtyVerificationPixel;
  id<MTLComputePipelineState> _dirtyVerifyFullPipeline, _dirtyVerifyMaskedPipeline;
  uint8_t _dirtyVerificationCandidates[1024];
  NSUInteger _dirtyVerificationSequence;
  BOOL _dirtyVerificationPendingInvalid;
  double _latestArrival, _latestSourceSubmit;
  NSMutableDictionary<NSNumber *, NSNumber *> *_sendSources;
  CVMetalTextureCacheRef _textureCache;
  CVPixelBufferRef _cachedReceiverSurface;
  id<MTLBuffer> _cachedReceiverHost, _cachedReceiverGPU;
  // DMA staging: single linear buffer reused across frames by the receiver
  // network thread (padded-surface bulk recv). Touched serially; the blit
  // completes before reuse.
  id<MTLBuffer> _surfaceStaging;
  // Delta persistent frame: every v6 frame composites into these; rendering
  // always reads the persistent buffers, never rotating slots.
  id<MTLBuffer> _deltaHost, _deltaGpu;
  CVPixelBufferRef _deltaSurface;
  BOOL _deltaInitialized;
  // Delta per-slot staging (network writes, render reads+composites).
  // Non-surface: packed wire bytes; surface: linear wire bytes.
  NSMutableArray<id<MTLBuffer>> *_deltaSlotsHost, *_deltaSlotsGpu, *_deltaStagings;
  NSMutableArray *_deltaSlotSurfaces;
}
@property IMLConfig *config;
@property NSWindow *displayWindow;
@property CAMetalLayer *layer;
@property id<MTLDevice> device;
@property id<MTLCommandQueue> gpuQueue;
@property id<MTLLibrary> library;
@property id<MTLRenderPipelineState> renderer;
@property id<MTLComputePipelineState> packer, p010IntegerPacker, p010CompactPacker, markerPipeline, unpacker;
@property id<MTLBuffer> markerOutput, prepareOutput;
// Tile differ state (delta transport).
@property id<MTLComputePipelineState> differ, denseProbe;
@property id<MTLBuffer> diffFlags;
@property IMLSourceTiming *sourceTiming;
@property IMLPresentationClock *presentationClock;
@property id<MTLBuffer> gammaBuffer;
@property (atomic, strong) id<MTLBuffer> nativeColorBuffer;
@property (atomic, strong) dispatch_queue_t receiverRenderQueue;
@property (atomic, strong) dispatch_group_t receiverPresentations;
@property SCStream *capture;
@property IMLVirtualDisplay *virtualDisplay;
@property dispatch_queue_t workQueue;
@property dispatch_queue_t captureQueue;
@property BOOL transportOnly;
@property NSString *localStage;
@property NSWindow *sourceWindow;
@property CAMetalLayer *sourceLayer;
@property id<MTLRenderPipelineState> sourcePipeline;
@property id<MTLCommandQueue> sourceGPUQueue;
@property dispatch_source_t animationTimer;
@property id sourceDisplayLink;
@property dispatch_queue_t sourceQueue;
@property NSMutableDictionary<NSNumber *, NSArray *> *receiveTextures, *unpackTextures;
@property dispatch_queue_t replyQueue;
- (void)configureQueueQoS;
- (void)holdAwake:(BOOL)display;
- (void)status:(NSString *)message;
- (void)cadence:(NSString *)stage time:(double)time;
- (void)markEnd;
- (void)recordLiveOrigin:(double)origin at:(double)now;
- (void)finish:(NSString *)error;
- (void)redrawReceiverFrame;
@end

@interface IMLEngine (Receiver)
- (BOOL)setupGPU:(BOOL)render;
- (BOOL)screenshot;
- (BOOL)renderBuffer:(id<MTLBuffer>)hostBuffer gpuBuffer:(id<MTLBuffer>)gpuBuffer
             surface:(CVPixelBufferRef)pixel index:(NSUInteger)frameIndex
       presentations:(dispatch_group_t)presentations;
- (BOOL)renderBuffer:(id<MTLBuffer>)hostBuffer gpuBuffer:(id<MTLBuffer>)gpuBuffer
             surface:(CVPixelBufferRef)pixel prores:(IMLProResFrame *)prores
               index:(NSUInteger)frameIndex presentations:(dispatch_group_t)presentations;
@end

@interface IMLEngine (Sender)
- (BOOL)scopeSocket:(int)fd address:(struct sockaddr_storage *)address;
- (BOOL)connect;
- (BOOL)sendGammaIfChanged;
- (void)readAcknowledgements;
- (void)runSender;
- (void)recordGradient:(const uint8_t *)bytes;
- (BOOL)uploadStaging:(id<MTLBuffer>)staging toSurface:(CVPixelBufferRef)surface;
- (BOOL)pack:(CVPixelBufferRef)pixel output:(id<MTLBuffer>)output
       tiles:(const uint8_t *)tiles count:(NSUInteger)tileCount;
@end

@interface IMLEngine (Capture) <SCStreamOutput, SCStreamDelegate>
- (void)beginCapture;
@end

@interface IMLEngine (ProRes)
- (void)receiveProRes;
- (void)runProResSender;
@end
