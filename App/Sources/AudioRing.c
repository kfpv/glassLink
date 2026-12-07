#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#define CAPACITY 8192
typedef struct {
  float samples[CAPACITY*2];
  _Atomic uint64_t read, write, underrun, rendered;
  _Atomic uint32_t maxQueued, maxPull;
  uint32_t limit, prefill;
  int primed;
} Ring;
void *IMLAudioRingCreateConfigured(uint32_t limit, uint32_t prefill) {
  if (!limit || limit>CAPACITY || !prefill || prefill>limit) return NULL;
  Ring *ring = calloc(1,sizeof(Ring));
  if (ring) { ring->limit = limit; ring->prefill = prefill; }
  return ring;
}
void IMLAudioRingDestroy(void *pointer) { free(pointer); }
uint32_t IMLAudioRingWrite(void *pointer, const void *pcm, uint32_t frames) {
  Ring *ring=pointer;
  uint64_t write=atomic_load_explicit(&ring->write,memory_order_relaxed);
  uint64_t read=atomic_load_explicit(&ring->read,memory_order_acquire);
  uint64_t queued=write-read;
  if (frames > ring->limit || queued+frames > ring->limit) return 0;
  const float *samples=pcm;
  for (uint32_t i=0;i<frames;i++) {
    uint32_t slot=(uint32_t)((write+i)%CAPACITY)*2;
    ring->samples[slot]=samples[2*i]; ring->samples[slot+1]=samples[2*i+1];
  }
  uint32_t previous=atomic_load_explicit(&ring->maxQueued,memory_order_relaxed);
  if (queued+frames>previous) atomic_store_explicit(&ring->maxQueued,(uint32_t)(queued+frames),memory_order_relaxed);
  atomic_store_explicit(&ring->write,write+frames,memory_order_release);
  return frames;
}
uint32_t IMLAudioRingRead(void *pointer, float *left, float *right, uint32_t frames) {
  Ring *ring=pointer;
  uint64_t read=atomic_load_explicit(&ring->read,memory_order_relaxed);
  uint64_t write=atomic_load_explicit(&ring->write,memory_order_acquire);
  uint32_t available=(uint32_t)(write-read);
  uint32_t maximum=atomic_load_explicit(&ring->maxPull,memory_order_relaxed);
  if(frames>maximum) atomic_store_explicit(&ring->maxPull,frames,memory_order_relaxed);
  if (!ring->primed && available>=ring->prefill) ring->primed=1;
  uint32_t take=ring->primed ? (available<frames?available:frames) : 0;
  for(uint32_t i=0;i<take;i++) {
    uint32_t slot=(uint32_t)((read+i)%CAPACITY)*2;
    left[i]=ring->samples[slot]; right[i]=ring->samples[slot+1];
  }
  if(take<frames) {
    memset(left+take,0,(frames-take)*sizeof(float)); memset(right+take,0,(frames-take)*sizeof(float));
    if(ring->primed) {
      atomic_fetch_add_explicit(&ring->underrun,frames-take,memory_order_relaxed);
      ring->primed=0; // Refill after starvation instead of stuttering on every new packet.
    }
  }
  atomic_fetch_add_explicit(&ring->rendered,take,memory_order_relaxed);
  atomic_store_explicit(&ring->read,read+take,memory_order_release);
  return take;
}
uint64_t IMLAudioRingStat(void *pointer, uint32_t key) {
  Ring *ring=pointer;
  switch(key) {
    case 0:return atomic_load_explicit(&ring->write,memory_order_acquire)-atomic_load_explicit(&ring->read,memory_order_acquire);
    case 1:return atomic_load_explicit(&ring->maxQueued,memory_order_relaxed);
    case 2:return atomic_load_explicit(&ring->underrun,memory_order_relaxed);
    case 3:return atomic_load_explicit(&ring->rendered,memory_order_relaxed);
    case 4:return atomic_load_explicit(&ring->maxPull,memory_order_relaxed);
  }
  return 0;
}
