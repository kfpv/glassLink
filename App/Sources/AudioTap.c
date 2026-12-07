#include "AudioTap.h"
#include <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#define TAP_CAPACITY 16384
typedef struct {dispatch_source_t source;void (*callback)(void *),(*releaseContext)(void *);void *context;} Notification;
static void notify(void *pointer){Notification *n=pointer;n->callback(n->context);}
static void cancelled(void *pointer){Notification *n=pointer;if(n->releaseContext)n->releaseContext(n->context);free(n);}
typedef struct {
  AudioDeviceID device;
  AudioDeviceIOProcID proc;
  Notification *notification;uint32_t notificationThreshold;
  uint64_t pcm[TAP_CAPACITY];
  _Atomic uint64_t read,write,frames,dropped,callbacks,maximumGapTicks;
  uint64_t previousTicks;
} Tap;
static OSStatus capture(AudioDeviceID device,const AudioTimeStamp *now,
 const AudioBufferList *input,const AudioTimeStamp *inputTime,
 AudioBufferList *output,const AudioTimeStamp *outputTime,void *context) {
  (void)device;(void)now;(void)inputTime;(void)output;(void)outputTime;
  Tap *tap=context;
  uint64_t ticks=mach_absolute_time();
  if(tap->previousTicks) {
    uint64_t gap=ticks-tap->previousTicks;
    if(gap>atomic_load_explicit(&tap->maximumGapTicks,memory_order_relaxed))atomic_store_explicit(&tap->maximumGapTicks,gap,memory_order_relaxed);
  }
  tap->previousTicks=ticks;atomic_fetch_add_explicit(&tap->callbacks,1,memory_order_relaxed);
  if(!input||input->mNumberBuffers!=1||input->mBuffers[0].mNumberChannels!=2||!input->mBuffers[0].mData||input->mBuffers[0].mDataByteSize%8)return noErr;
  uint32_t count=input->mBuffers[0].mDataByteSize/8;
  uint64_t write=atomic_load_explicit(&tap->write,memory_order_relaxed),read=atomic_load_explicit(&tap->read,memory_order_acquire);
  if(write-read+count>TAP_CAPACITY){atomic_fetch_add_explicit(&tap->dropped,count,memory_order_relaxed);return noErr;}
  for(uint32_t i=0;i<count;i++)memcpy(&tap->pcm[(write+i)%TAP_CAPACITY],(const char*)input->mBuffers[0].mData+i*8,8);
  atomic_fetch_add_explicit(&tap->frames,count,memory_order_relaxed);
  atomic_store_explicit(&tap->write,write+count,memory_order_release);
  if(tap->notification&&write+count-read>=tap->notificationThreshold)
    dispatch_source_merge_data(tap->notification->source,1);
  return noErr;
}
static void cancelNotification(Notification *n){if(!n)return;dispatch_source_cancel(n->source);dispatch_release(n->source);}
static void *createTap(uint32_t device,int32_t *status,Notification *notification,uint32_t threshold){
  Tap *tap=calloc(1,sizeof(Tap));if(!tap){cancelNotification(notification);if(status)*status=kAudioHardwareUnspecifiedError;return NULL;}
  tap->device=device;tap->notification=notification;tap->notificationThreshold=threshold;
  OSStatus result=AudioDeviceCreateIOProcID(device,capture,tap,&tap->proc);
  if(!result)result=AudioDeviceStart(device,tap->proc);
  if(status)*status=result;
  if(result){if(tap->proc)AudioDeviceDestroyIOProcID(device,tap->proc);cancelNotification(notification);free(tap);return NULL;}
  return tap;
}
void *IMLAudioTapCreate(uint32_t device,int32_t *status){return createTap(device,status,NULL,0);}
void *IMLAudioTapCreateNotifying(uint32_t device,dispatch_queue_t queue,
  void (*callback)(void *),void (*releaseContext)(void *),void *context,uint32_t threshold,int32_t *status){
  Notification *n=queue&&callback&&threshold>0&&threshold<=TAP_CAPACITY?calloc(1,sizeof(Notification)):NULL;
  if(!n){if(releaseContext)releaseContext(context);if(status)*status=kAudioHardwareUnspecifiedError;return NULL;}
  n->source=dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD,0,0,queue);
  if(!n->source){free(n);if(releaseContext)releaseContext(context);if(status)*status=kAudioHardwareUnspecifiedError;return NULL;}
  n->callback=callback;n->releaseContext=releaseContext;n->context=context;
  dispatch_set_context(n->source,n);dispatch_source_set_event_handler_f(n->source,notify);
  dispatch_source_set_cancel_handler_f(n->source,cancelled);dispatch_resume(n->source);
  return createTap(device,status,n,threshold);
}
void IMLAudioTapDestroy(void *pointer) {
  if(!pointer)return;Tap *tap=pointer;
  AudioDeviceStop(tap->device,tap->proc);AudioDeviceDestroyIOProcID(tap->device,tap->proc);cancelNotification(tap->notification);free(tap);
}
uint32_t IMLAudioTapRead(void *pointer,void *pcm,uint32_t capacityFrames) {
  if(!pointer||!pcm)return 0;Tap *tap=pointer;
  uint64_t read=atomic_load_explicit(&tap->read,memory_order_relaxed),write=atomic_load_explicit(&tap->write,memory_order_acquire);
  uint32_t count=(uint32_t)(write-read);if(count>capacityFrames)count=capacityFrames;
  for(uint32_t i=0;i<count;i++)memcpy((char*)pcm+i*8,&tap->pcm[(read+i)%TAP_CAPACITY],8);
  atomic_store_explicit(&tap->read,read+count,memory_order_release);return count;
}
uint64_t IMLAudioTapStat(void *pointer,uint32_t key) {
  if(!pointer)return 0;Tap *tap=pointer;
  switch(key){
    case 0:return atomic_load(&tap->write)-atomic_load(&tap->read);
    case 1:return atomic_load(&tap->frames);
    case 2:return atomic_load(&tap->dropped);
    case 3:return atomic_load(&tap->callbacks);
    case 4:{mach_timebase_info_data_t t;mach_timebase_info(&t);return atomic_load(&tap->maximumGapTicks)*t.numer/t.denom;}
  }return 0;
}
