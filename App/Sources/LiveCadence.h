#pragma once
#include <stddef.h>
#include <math.h>

typedef struct {
  size_t samples, gapsOver50ms;
  double fps, ageMilliseconds, maximumGapMilliseconds;
} IMLLiveCadence;

typedef struct { double idleStart, idleSeconds; } IMLActivityClock;
static inline void IMLSetCaptureIdle(IMLActivityClock *clock, double now, int idle) {
  if (idle && !clock->idleStart) clock->idleStart = now;
  if (!idle && clock->idleStart) {
    clock->idleSeconds += fmax(0, now - clock->idleStart);
    clock->idleStart = 0;
  }
}
static inline double IMLActiveTime(IMLActivityClock clock, double now) {
  return now - clock.idleSeconds - (clock.idleStart ? fmax(0, now-clock.idleStart) : 0);
}

// Follow the latest delivered frame, not the UI polling clock. Quiet time does
// not age a valid estimate down. Explicit capture-idle spans are removed by the
// activity clock; unclassified pauses remain in the interval as possible stalls.
static inline double IMLUpdateRate(const double *stamps, size_t capacity,
    size_t count, size_t next, double window, size_t minimumFrames) {
  if (!count) return -1;
  double last = stamps[(next+capacity-1)%capacity], first = last;
  size_t samples = 0;
  for (size_t i=0; i<count; i++) {
    double stamp = stamps[(next+capacity-count+i)%capacity];
    if (last-stamp <= window) { if (!samples) first=stamp; samples++; }
  }
  return samples >= minimumFrames && last > first ? (samples-1)/(last-first) : -1;
}

// Timestamps use the local monotonic clock. Gaps can also mean unchanged content.
static inline IMLLiveCadence IMLMeasureCadence(const double *stamps, size_t capacity,
    size_t count, size_t next, double now, double started, double window) {
  IMLLiveCadence result = {0};
  double previous = 0, last = 0;
  for (size_t i = 0; i < count; i++) {
    double stamp = stamps[(next + capacity - count + i) % capacity];
    if (stamp > now) continue;
    if (now - stamp <= window) {
      result.samples++;
      if (previous > 0) {
        double gap = (stamp - previous) * 1000;
        result.maximumGapMilliseconds = fmax(result.maximumGapMilliseconds, gap);
        result.gapsOver50ms += gap > 50;
      }
    }
    previous = last = stamp;
  }
  double span = fmin(window, fmax(0, now - started));
  result.fps = span > 0 ? result.samples / span : 0;
  result.ageMilliseconds = last > 0 ? fmax(0, now - last) * 1000 : -1;
  return result;
}
