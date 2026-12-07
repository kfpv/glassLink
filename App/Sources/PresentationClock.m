#import "PresentationClock.h"
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <math.h>

@interface IMLPresentationClock () {
  CVDisplayLinkRef _link;
  _Atomic uint64_t _nextTick, _period;
  double _secondsPerTick;
}
- (void)recordOutput:(const CVTimeStamp *)output;
@end

static CVReturn tick(CVDisplayLinkRef link, const CVTimeStamp *now,
                     const CVTimeStamp *output, CVOptionFlags input,
                     CVOptionFlags *flags, void *context) {
  (void)link; (void)now; (void)input; (void)flags;
  [(__bridge IMLPresentationClock *)context recordOutput:output];
  return kCVReturnSuccess;
}
@implementation IMLPresentationClock
- (instancetype)initWithDisplay:(CGDirectDisplayID)display leadMilliseconds:(double)lead {
  if (!(self = [super init])) return nil;
  if (!isfinite(lead) || lead < 0 || lead > 15) return nil;
  _leadMilliseconds = lead;
  mach_timebase_info_data_t info; mach_timebase_info(&info);
  _secondsPerTick = info.numer / (double)info.denom / 1e9;
  atomic_init(&_nextTick, 0); atomic_init(&_period, 0);
  if (CVDisplayLinkCreateWithCGDisplay(display, &_link) != kCVReturnSuccess) return nil;
  if (CVDisplayLinkSetOutputCallback(_link, tick, (__bridge void *)self) != kCVReturnSuccess
      || CVDisplayLinkStart(_link) != kCVReturnSuccess) return nil;
  return self;
}
- (void)recordOutput:(const CVTimeStamp *)output {
  if ((output->flags & kCVTimeStampHostTimeValid) && output->videoTimeScale > 0
      && output->videoRefreshPeriod > 0) {
    double period = output->videoRefreshPeriod / (double)output->videoTimeScale;
    if (period > .004 && period < .1) {
      atomic_store(&_period, (uint64_t)(period / _secondsPerTick));
      atomic_store(&_nextTick, output->hostTime);
    }
  }
}
- (double)waitBeforeCommit {
  uint64_t period = atomic_load(&_period), next = atomic_load(&_nextTick);
  if (!period || !next) return 0;
  uint64_t lead = (uint64_t)(_leadMilliseconds / 1000 / _secondsPerTick);
  uint64_t now = mach_absolute_time();
  // Stop stale clocks from imposing an arbitrary wait after display sleep.
  if (lead >= period || (next < now && now-next > period*3)) return 0;
  uint64_t deadline = next > lead ? next-lead : 0;
  if (deadline < now) deadline += ((now-deadline)/period+1)*period;
  if (deadline-now > period) return 0;
  mach_wait_until(deadline);
  return (mach_absolute_time()-now)*_secondsPerTick*1000;
}
- (void)stop {
  if (_link) { CVDisplayLinkStop(_link); CVDisplayLinkRelease(_link); _link = NULL; }
}
- (void)dealloc { [self stop]; }
@end
