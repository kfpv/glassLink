#pragma once
#include <stdint.h>
#include <dispatch/dispatch.h>
// All lifecycle and reads are serialized by the caller. Only the C IO callback
// produces samples; it performs no allocation or HAL property calls. Notification
// mode only merges a dispatch event. Callbacks and destruction use the same queue.
void *IMLAudioTapCreate(uint32_t device, int32_t *status);
void IMLAudioTapDestroy(void *tap);
uint32_t IMLAudioTapRead(void *tap, void *pcm, uint32_t capacityFrames);
uint64_t IMLAudioTapStat(void *tap, uint32_t key);

// Takes ownership of context on every path. Cancellation releases it on queue.
// Validation/allocation failure releases it on the calling thread. The callback
// never runs on the IO thread. Create/destroy must use the callback queue.
void *IMLAudioTapCreateNotifying(uint32_t device, dispatch_queue_t queue,
  void (*callback)(void *), void (*releaseContext)(void *), void *context,
  uint32_t thresholdFrames, int32_t *status);
