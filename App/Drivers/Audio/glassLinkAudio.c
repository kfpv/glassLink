// glassLink's own user-space HAL driver. No network, file IO or allocation in IO callbacks.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>
#include <pthread.h>

enum { DEVICE=2, INPUT=3, OUTPUT=4, OUT_VOLUME=5, OUT_MUTE=6, IN_VOLUME=7, IN_MUTE=8, TAP_DEVICE=9, TAP_INPUT=10 };
enum { PCM_INPUT='imlp', PCM_OUTPUT='imls', ENABLE='imle', STATS='imlt', FEATURES='imlv' };
#define CAPACITY 16384
#define MIC_PREFILL 2880 // 60ms, independent of display and speaker timing.
static AudioServerPlugInHostRef host;
static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *interfacePointer=&interface;
static _Atomic UInt32 references=1, running, publicRunning, enabled, desiredEnabled;
static _Atomic UInt64 configurationSerial, pendingConfiguration;
static _Atomic uint64_t outputWrite,outputRead,micWrite,outputDropped,micUnderrun;
static uint64_t outputPCM[CAPACITY];
static _Atomic uint64_t micPCM[CAPACITY],micTags[CAPACITY];
static _Atomic uint64_t tapPCM[CAPACITY],tapTags[CAPACITY],tapMissing;
#define TAP_DELAY 1024
static _Atomic int64_t micOffset=INT64_MIN, micReadEnd;
static _Atomic int micStarting=1;
static _Atomic uint64_t anchor;
static double ticksPerSample;
static pthread_mutex_t propertyMutex=PTHREAD_MUTEX_INITIALIZER;
static Float32 volumes[2]={1,1};
static UInt32 mutes[2]={0,0};
static AudioStreamBasicDescription format(void) {
  return (AudioStreamBasicDescription){48000,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,8,1,8,2,32,0};
}
static int validID(AudioObjectID id) { return id>=1 && id<=10; }
static int isDevice(AudioObjectID id) { return id==DEVICE || id==TAP_DEVICE; }
static int isStream(AudioObjectID id) { return id==INPUT || id==OUTPUT || id==TAP_INPUT; }
static UInt32 streamMask(const AudioObjectPropertyAddress *a) {
  UInt32 mask=atomic_load(&enabled);
  return a->mScope==kAudioObjectPropertyScopeInput?mask&2:a->mScope==kAudioObjectPropertyScopeOutput?mask&1:mask;
}
static int isControl(AudioObjectID id) { return id>=5 && id<=8; }
static int inputScope(AudioObjectID id,const AudioObjectPropertyAddress *a) {
  return id==INPUT || id==TAP_INPUT || id==IN_VOLUME || id==IN_MUTE || a->mScope==kAudioObjectPropertyScopeInput;
}
static ULONG retain(void *d) { (void)d; return atomic_fetch_add(&references,1)+1; }
static ULONG release(void *d) { (void)d; UInt32 v=atomic_load(&references); while(v && !atomic_compare_exchange_weak(&references,&v,v-1)){} return v ? v-1:0; }
static HRESULT query(void *d,REFIID uuid,LPVOID *out) {
  if(!out)return E_POINTER; *out=NULL;
  CFUUIDRef value=CFUUIDCreateFromUUIDBytes(NULL,uuid);
  int matches=CFEqual(value,IUnknownUUID)||CFEqual(value,kAudioServerPlugInDriverInterfaceUUID);
  CFRelease(value); if(!matches)return E_NOINTERFACE; retain(d); *out=&interfacePointer; return S_OK;
}
void *glassLinkAudioFactory(CFAllocatorRef allocator,CFUUIDRef type) {
  (void)allocator; return CFEqual(type,kAudioServerPlugInTypeUUID)?&interfacePointer:NULL;
}
static OSStatus initialize(AudioServerPlugInDriverRef d,AudioServerPlugInHostRef h) {
  (void)d; host=h; mach_timebase_info_data_t t; mach_timebase_info(&t);
  ticksPerSample=1e9*(double)t.denom/t.numer/48000; atomic_store(&anchor,mach_absolute_time()); return noErr;
}
static OSStatus create(AudioServerPlugInDriverRef d,CFDictionaryRef desc,const AudioServerPlugInClientInfo *c,AudioObjectID *out) {
  (void)d;(void)desc;(void)c;(void)out;return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroy(AudioServerPlugInDriverRef d,AudioObjectID id) { (void)d;(void)id;return kAudioHardwareUnsupportedOperationError; }
static OSStatus client(AudioServerPlugInDriverRef d,AudioObjectID id,const AudioServerPlugInClientInfo *c) { (void)d;(void)c;return isDevice(id)?noErr:kAudioHardwareBadObjectError; }
static OSStatus config(AudioServerPlugInDriverRef d,AudioObjectID id,UInt64 action,void *info) {
  (void)d;(void)info;if(!isDevice(id))return kAudioHardwareBadObjectError;
  if(id!=DEVICE||action!=atomic_load(&pendingConfiguration))return noErr;
  pthread_mutex_lock(&propertyMutex);
  if(action!=atomic_load(&pendingConfiguration)){pthread_mutex_unlock(&propertyMutex);return noErr;}
  UInt32 value=(UInt32)(action&3),prior=atomic_exchange(&enabled,value);
  atomic_store(&pendingConfiguration,0);
  if((prior&2)!=(value&2)){atomic_store(&micReadEnd,atomic_load(&micWrite));atomic_store(&micOffset,INT64_MIN);atomic_store(&micStarting,1);}
  pthread_mutex_unlock(&propertyMutex);
  // The host inspects device layout and restarts IO after this callback.
  // Only non-device object notifications are sent directly.
  if(host) {
    AudioObjectPropertyAddress active={kAudioStreamPropertyIsActive,kAudioObjectPropertyScopeGlobal,0};
    if((prior&1)!=(value&1))host->PropertiesChanged(host,OUTPUT,1,&active);
    if((prior&2)!=(value&2))host->PropertiesChanged(host,INPUT,1,&active);
  }
  return noErr;
}
static OSStatus abortConfig(AudioServerPlugInDriverRef d,AudioObjectID id,UInt64 action,void *info) {
  (void)d;(void)info;if(!isDevice(id))return kAudioHardwareBadObjectError;
  pthread_mutex_lock(&propertyMutex);
  if(action==atomic_load(&pendingConfiguration)){atomic_store(&pendingConfiguration,0);atomic_store(&desiredEnabled,atomic_load(&enabled));}
  pthread_mutex_unlock(&propertyMutex);return noErr;
}

static UInt32 propertySize(AudioObjectID id,const AudioObjectPropertyAddress *a) {
  if(!validID(id)||!a)return 0;
  switch(a->mSelector) {
    case kAudioObjectPropertyBaseClass:case kAudioObjectPropertyClass:case kAudioObjectPropertyOwner:return 4;
    case kAudioObjectPropertyName:case kAudioObjectPropertyManufacturer:return sizeof(CFStringRef);
    case kAudioObjectPropertyOwnedObjects:return id==1?8:id==DEVICE?24:id==TAP_DEVICE?4:0;
  }
  if(id==1) switch(a->mSelector) {
    case kAudioPlugInPropertyBundleID:return sizeof(CFStringRef);
    case kAudioPlugInPropertyDeviceList:return 8;
    case kAudioPlugInPropertyTranslateUIDToDevice:return 4;
  }
  if(isDevice(id)) switch(a->mSelector) {
    case kAudioDevicePropertyDeviceUID:case kAudioDevicePropertyModelUID:return sizeof(CFStringRef);
    case kAudioDevicePropertyTransportType:case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyIsHidden:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyZeroTimeStampPeriod:return 4;
    case kAudioDevicePropertyStreams:return id==TAP_DEVICE?(a->mScope==kAudioObjectPropertyScopeOutput?0:4):4*((streamMask(a)&1?1:0)+(streamMask(a)&2?1:0));
    case kAudioDevicePropertyRelatedDevices:return 4;
    case kAudioDevicePropertyPreferredChannelsForStereo:return 8;
    case kAudioObjectPropertyControlList:return id==TAP_DEVICE?0:16;
    case kAudioDevicePropertyNominalSampleRate:return sizeof(Float64);
    case kAudioDevicePropertyAvailableNominalSampleRates:return sizeof(AudioValueRange);
    case kAudioObjectPropertyCustomPropertyInfoList:return id==DEVICE?5*sizeof(AudioServerPlugInCustomPropertyInfo):0;
    case PCM_INPUT:case PCM_OUTPUT:case ENABLE:case STATS:case FEATURES:return id==DEVICE?sizeof(CFPropertyListRef):0;
  }
  if(isStream(id)) switch(a->mSelector) {
    case kAudioStreamPropertyIsActive:case kAudioStreamPropertyDirection:case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:case kAudioStreamPropertyLatency:return 4;
    case kAudioStreamPropertyVirtualFormat:case kAudioStreamPropertyPhysicalFormat:return sizeof(AudioStreamBasicDescription);
    case kAudioStreamPropertyAvailableVirtualFormats:case kAudioStreamPropertyAvailablePhysicalFormats:return sizeof(AudioStreamRangedDescription);
  }
  if(isControl(id)) switch(a->mSelector) {
    case kAudioControlPropertyScope:case kAudioControlPropertyElement:return 4;
    case kAudioLevelControlPropertyScalarValue:case kAudioLevelControlPropertyDecibelValue:
    case kAudioLevelControlPropertyConvertScalarToDecibels:case kAudioLevelControlPropertyConvertDecibelsToScalar:
      return id==OUT_VOLUME||id==IN_VOLUME?4:0;
    case kAudioLevelControlPropertyDecibelRange:return id==OUT_VOLUME||id==IN_VOLUME?sizeof(AudioValueRange):0;
    case kAudioBooleanControlPropertyValue:return id==OUT_MUTE||id==IN_MUTE?4:0;
  }
  return 0;
}
static Boolean has(AudioServerPlugInDriverRef d,AudioObjectID id,pid_t pid,const AudioObjectPropertyAddress *a) {
  (void)d;(void)pid; return propertySize(id,a)>0 || (a && validID(id) &&
    (a->mSelector==kAudioObjectPropertyOwnedObjects || (isDevice(id) &&
    (a->mSelector==kAudioDevicePropertyStreams || a->mSelector==kAudioObjectPropertyControlList || a->mSelector==kAudioObjectPropertyCustomPropertyInfoList))));
}
static OSStatus settable(AudioServerPlugInDriverRef d,AudioObjectID id,pid_t pid,const AudioObjectPropertyAddress *a,Boolean *out) {
  if(!out||!has(d,id,pid,a))return kAudioHardwareUnknownPropertyError;
  *out=(id==DEVICE&&(a->mSelector==PCM_INPUT||a->mSelector==ENABLE)) ||
    (isControl(id)&&(a->mSelector==kAudioLevelControlPropertyScalarValue||a->mSelector==kAudioLevelControlPropertyDecibelValue||a->mSelector==kAudioBooleanControlPropertyValue)) ||
    (isStream(id)&&(a->mSelector==kAudioStreamPropertyIsActive||a->mSelector==kAudioStreamPropertyVirtualFormat||a->mSelector==kAudioStreamPropertyPhysicalFormat));
  return noErr;
}
static OSStatus size(AudioServerPlugInDriverRef d,AudioObjectID id,pid_t pid,const AudioObjectPropertyAddress *a,UInt32 q,const void *qual,UInt32 *out) {
  (void)q;(void)qual; if(!out)return kAudioHardwareIllegalOperationError;
  if(!has(d,id,pid,a))return kAudioHardwareUnknownPropertyError;*out=propertySize(id,a);return noErr;
}
static OSStatus get(AudioServerPlugInDriverRef d,AudioObjectID id,pid_t pid,const AudioObjectPropertyAddress *a,UInt32 q,const void *qual,UInt32 capacity,UInt32 *outSize,void *out) {
  UInt32 n=propertySize(id,a); if(!has(d,id,pid,a))return kAudioHardwareUnknownPropertyError;
  // HAL may fetch a prefix of a device/stream/control list. Array properties
  // must return that prefix rather than reject a smaller caller buffer.
  if(a->mSelector==kAudioObjectPropertyOwnedObjects||a->mSelector==kAudioPlugInPropertyDeviceList||
     a->mSelector==kAudioObjectPropertyControlList||a->mSelector==kAudioDevicePropertyStreams||
     a->mSelector==kAudioDevicePropertyRelatedDevices||a->mSelector==kAudioObjectPropertyCustomPropertyInfoList) {
    UInt32 unit=a->mSelector==kAudioObjectPropertyCustomPropertyInfoList?sizeof(AudioServerPlugInCustomPropertyInfo):4;
    if(capacity<n)n=(capacity/unit)*unit;
  }
  if(!outSize||capacity<n||(n&&!out))return kAudioHardwareBadPropertySizeError; *outSize=n;
  UInt32 u=0; Float64 rate=48000; Float32 f=0; CFStringRef s=NULL;
  pthread_mutex_lock(&propertyMutex);
  switch(a->mSelector) {
    case kAudioObjectPropertyBaseClass:u=isControl(id)?(id==OUT_VOLUME||id==IN_VOLUME?kAudioLevelControlClassID:kAudioBooleanControlClassID):kAudioObjectClassID;break;
    case kAudioObjectPropertyClass:u=id==1?kAudioPlugInClassID:isDevice(id)?kAudioDeviceClassID:isStream(id)?kAudioStreamClassID:id==OUT_VOLUME||id==IN_VOLUME?kAudioVolumeControlClassID:kAudioMuteControlClassID;break;
    case kAudioObjectPropertyOwner:u=id==1?0:isDevice(id)?1:id==TAP_INPUT?TAP_DEVICE:DEVICE;break;
    case kAudioObjectPropertyName:s=id==TAP_DEVICE||id==TAP_INPUT?CFSTR("glassLink internal output tap"):CFSTR("glassLink");break;
    case kAudioObjectPropertyManufacturer:s=CFSTR("glassLink");break;
    case kAudioPlugInPropertyBundleID:s=CFSTR("dev.kfpv.glasslink.audio");break;
    case kAudioDevicePropertyDeviceUID:s=id==TAP_DEVICE?CFSTR("dev.kfpv.glasslink.audio.outputtap"):CFSTR("dev.kfpv.glasslink.audio.duplex");break;
    case kAudioDevicePropertyModelUID:s=CFSTR("dev.kfpv.glasslink.audio.model");break;
    case kAudioPlugInPropertyDeviceList:{UInt32 devices[]={DEVICE,TAP_DEVICE};memcpy(out,devices,n);goto done;}
    case kAudioPlugInPropertyTranslateUIDToDevice:
      if(q==sizeof(CFStringRef)&&qual) {if(CFEqual(*(CFStringRef*)qual,CFSTR("dev.kfpv.glasslink.audio.duplex")))u=DEVICE;else if(CFEqual(*(CFStringRef*)qual,CFSTR("dev.kfpv.glasslink.audio.outputtap")))u=TAP_DEVICE;}break;
    case kAudioObjectPropertyOwnedObjects: {
      UInt32 objects[]={INPUT,OUTPUT,OUT_VOLUME,OUT_MUTE,IN_VOLUME,IN_MUTE};
      if(n){if(id==1){UInt32 devices[]={DEVICE,TAP_DEVICE};memcpy(out,devices,n);}else if(id==DEVICE)memcpy(out,objects,n);else if(id==TAP_DEVICE)memcpy(out,&(UInt32){TAP_INPUT},n);}goto done;
    }
    case kAudioObjectPropertyControlList: {UInt32 controls[]={OUT_VOLUME,OUT_MUTE,IN_VOLUME,IN_MUTE};if(n)memcpy(out,controls,n);goto done;}
    case kAudioDevicePropertyStreams:
      if(id==TAP_DEVICE){u=TAP_INPUT;break;}
      if(a->mScope==kAudioObjectPropertyScopeGlobal){UInt32 streams[2],count=0,mask=atomic_load(&enabled);if(mask&2)streams[count++]=INPUT;if(mask&1)streams[count++]=OUTPUT;if(n)memcpy(out,streams,n);goto done;}
      u=inputScope(id,a)?INPUT:OUTPUT;break;
    case kAudioDevicePropertyRelatedDevices:u=id;break;
    case kAudioDevicePropertyPreferredChannelsForStereo:{UInt32 channels[]={1,2};memcpy(out,channels,8);goto done;}
    case kAudioDevicePropertyTransportType:u=kAudioDeviceTransportTypeVirtual;break;
    case kAudioDevicePropertyDeviceIsAlive:u=id==TAP_DEVICE?1:!!atomic_load(&enabled);break;
    case kAudioStreamPropertyIsActive:u=id==TAP_INPUT?1:!!(atomic_load(&enabled)&(id==INPUT?2:1));break;
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:u=id==DEVICE&&!!streamMask(a);break;
    case kAudioDevicePropertyIsHidden:u=id==TAP_DEVICE||!atomic_load(&enabled);break;
    case kAudioDevicePropertyClockDomain:u=0x494d4c31;break;
    case kAudioDevicePropertyLatency:u=id==TAP_DEVICE?TAP_DELAY:(a->mScope==kAudioObjectPropertyScopeInput?MIC_PREFILL:0);break;
    case kAudioDevicePropertyDeviceIsRunning:u=atomic_load(&running)>0;break;
    case kAudioDevicePropertyZeroTimeStampPeriod:u=512;break;
    case kAudioDevicePropertyNominalSampleRate:memcpy(out,&rate,n);goto done;
    case kAudioDevicePropertyAvailableNominalSampleRates: {AudioValueRange v={48000,48000};memcpy(out,&v,n);goto done;}
    case kAudioStreamPropertyDirection:u=id!=OUTPUT;break;
    case kAudioStreamPropertyTerminalType:u=id!=OUTPUT?kAudioStreamTerminalTypeMicrophone:kAudioStreamTerminalTypeSpeaker;break;
    case kAudioStreamPropertyStartingChannel:u=1;break;
    case kAudioStreamPropertyVirtualFormat:case kAudioStreamPropertyPhysicalFormat: {AudioStreamBasicDescription v=format();memcpy(out,&v,n);goto done;}
    case kAudioStreamPropertyAvailableVirtualFormats:case kAudioStreamPropertyAvailablePhysicalFormats: {AudioStreamRangedDescription v={format(),{48000,48000}};memcpy(out,&v,n);goto done;}
    case kAudioControlPropertyScope:u=inputScope(id,a)?kAudioObjectPropertyScopeInput:kAudioObjectPropertyScopeOutput;break;
    case kAudioControlPropertyElement:u=kAudioObjectPropertyElementMain;break;
    case kAudioLevelControlPropertyScalarValue:f=volumes[id==IN_VOLUME];memcpy(out,&f,4);goto done;
    case kAudioLevelControlPropertyDecibelValue:f=volumes[id==IN_VOLUME]*96-96;memcpy(out,&f,4);goto done;
    case kAudioLevelControlPropertyDecibelRange: {AudioValueRange v={-96,0};memcpy(out,&v,n);goto done;}
    case kAudioLevelControlPropertyConvertScalarToDecibels:f=*(Float32*)out*96-96;memcpy(out,&f,4);goto done;
    case kAudioLevelControlPropertyConvertDecibelsToScalar:f=(*(Float32*)out+96)/96;memcpy(out,&f,4);goto done;
    case kAudioBooleanControlPropertyValue:u=mutes[id==IN_MUTE];break;
    case kAudioObjectPropertyCustomPropertyInfoList: {
      AudioServerPlugInCustomPropertyInfo info[5];UInt32 selectors[]={PCM_INPUT,PCM_OUTPUT,ENABLE,STATS,FEATURES};
      for(int i=0;i<5;i++)info[i]=(AudioServerPlugInCustomPropertyInfo){selectors[i],kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,kAudioServerPlugInCustomPropertyDataTypeNone};
      memcpy(out,info,n);goto done;
    }
    case PCM_INPUT:case PCM_OUTPUT:case ENABLE:case STATS:case FEATURES: {
      CFPropertyListRef value;
      if(a->mSelector==PCM_OUTPUT) {
        uint64_t r=atomic_load(&outputRead),w=atomic_load_explicit(&outputWrite,memory_order_acquire);UInt32 frames=(UInt32)fmin(w-r,4096);
        uint64_t temporary[4096];for(UInt32 i=0;i<frames;i++)temporary[i]=outputPCM[(r+i)%CAPACITY];
        atomic_store_explicit(&outputRead,r+frames,memory_order_release);
        value=CFDataCreate(NULL,(UInt8*)temporary,frames*8);
      } else if(a->mSelector==FEATURES){int version=1;value=CFNumberCreate(NULL,kCFNumberIntType,&version);}
      else if(a->mSelector==PCM_INPUT)value=CFDataCreate(NULL,NULL,0);
      else if(a->mSelector==ENABLE) {int e=atomic_load(&enabled);value=CFNumberCreate(NULL,kCFNumberIntType,&e);}
      else {int64_t stats[]={atomic_load(&outputDropped),atomic_load(&micUnderrun)};value=CFDataCreate(NULL,(UInt8*)stats,sizeof(stats));}
      memcpy(out,&value,sizeof(value));goto done;
    }
    default:break;
  }
  if(s){CFRetain(s);memcpy(out,&s,sizeof(s));}else if(n==4)memcpy(out,&u,4);
done:pthread_mutex_unlock(&propertyMutex);return noErr;
}
static OSStatus set(AudioServerPlugInDriverRef d,AudioObjectID id,pid_t pid,const AudioObjectPropertyAddress *a,UInt32 q,const void *qual,UInt32 n,const void *data) {
  (void)q;(void)qual;Boolean writable=false;OSStatus result=settable(d,id,pid,a,&writable);
  if(result||!writable)return result?result:kAudioHardwareUnsupportedOperationError;
  if(!data)return kAudioHardwareBadPropertySizeError;
  if(id==DEVICE) {
    UInt64 request=0;
    if(n!=sizeof(CFPropertyListRef))return kAudioHardwareBadPropertySizeError;
    CFPropertyListRef v=*(CFPropertyListRef*)data;
    if(!v)return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&propertyMutex);
    if(a->mSelector==ENABLE) {
      int value=0;if(CFGetTypeID(v)!=CFNumberGetTypeID()||!CFNumberGetValue(v,kCFNumberIntType,&value)||value<0||value>3){pthread_mutex_unlock(&propertyMutex);return kAudioHardwareIllegalOperationError;}
      if((UInt32)value!=atomic_load(&desiredEnabled)||(!atomic_load(&pendingConfiguration)&&(UInt32)value!=atomic_load(&enabled))) {
        request=((atomic_fetch_add(&configurationSerial,1)+1)<<2)|(UInt32)value;
        atomic_store(&desiredEnabled,value);atomic_store(&pendingConfiguration,request);
      }
    } else {
      if(CFGetTypeID(v)!=CFDataGetTypeID()||CFDataGetLength(v)>32768||CFDataGetLength(v)%8){pthread_mutex_unlock(&propertyMutex);return kAudioHardwareIllegalOperationError;}
      UInt32 frames=(UInt32)CFDataGetLength(v)/8;const UInt8 *bytes=CFDataGetBytePtr(v);uint64_t w=atomic_load(&micWrite);
      for(UInt32 i=0;i<frames;i++) {
        float samples[2];memcpy(samples,bytes+i*8,8);if(!isfinite(samples[0])||!isfinite(samples[1])){pthread_mutex_unlock(&propertyMutex);return kAudioHardwareIllegalOperationError;}
      }
      for(UInt32 i=0;i<frames;i++){uint64_t bits;memcpy(&bits,bytes+i*8,8);atomic_store(&micTags[(w+i)%CAPACITY],0);atomic_store(&micPCM[(w+i)%CAPACITY],bits);atomic_store(&micTags[(w+i)%CAPACITY],w+i+1);}
      atomic_store(&micWrite,w+frames);
    }
    pthread_mutex_unlock(&propertyMutex);
    if(request) {
      if(!host)return config(d,DEVICE,request,NULL);
      OSStatus status=host->RequestDeviceConfigurationChange(host,DEVICE,request,NULL);
      if(status!=noErr)abortConfig(d,DEVICE,request,NULL);
      return status;
    }
    return noErr;
  }
  if(isStream(id)) {
    if(a->mSelector==kAudioStreamPropertyIsActive)return n==4&&*(UInt32*)data==1?noErr:kAudioHardwareUnsupportedOperationError;
    AudioStreamBasicDescription wanted=format();return n==sizeof(wanted)&&memcmp(data,&wanted,n)==0?noErr:kAudioDeviceUnsupportedFormatError;
  }
  if(n!=4)return kAudioHardwareBadPropertySizeError;
  pthread_mutex_lock(&propertyMutex);
  if(a->mSelector==kAudioBooleanControlPropertyValue) mutes[id==IN_MUTE]=!!*(UInt32*)data;
  else {
    Float32 value=*(Float32*)data;if(a->mSelector==kAudioLevelControlPropertyDecibelValue)value=(value+96)/96;
    if(!isfinite(value)||value<0||value>1){pthread_mutex_unlock(&propertyMutex);return kAudioHardwareIllegalOperationError;}
    volumes[id==IN_VOLUME]=value;
  }
  pthread_mutex_unlock(&propertyMutex);
  AudioObjectPropertyAddress changes[2]={*a,*a};UInt32 count=1;
  if(a->mSelector!=kAudioBooleanControlPropertyValue){changes[0].mSelector=kAudioLevelControlPropertyScalarValue;changes[1].mSelector=kAudioLevelControlPropertyDecibelValue;count=2;}
  if(host)host->PropertiesChanged(host,id,count,changes);return noErr;
}
static OSStatus start(AudioServerPlugInDriverRef d,AudioObjectID id,UInt32 clientID) {
  (void)d;(void)clientID;if(!isDevice(id))return kAudioHardwareBadObjectError;
  pthread_mutex_lock(&propertyMutex);
  if(id==DEVICE && atomic_fetch_add(&publicRunning,1)==0) {
    // A newly opened native client must not consume audio captured before it opened.
    atomic_store(&micReadEnd,atomic_load(&micWrite));atomic_store(&micOffset,INT64_MIN);atomic_store(&micStarting,1);
  }
  atomic_fetch_add(&running,1);pthread_mutex_unlock(&propertyMutex);return noErr;
}
static OSStatus stop(AudioServerPlugInDriverRef d,AudioObjectID id,UInt32 clientID) {
  (void)d;(void)clientID;if(!isDevice(id))return kAudioHardwareBadObjectError;
  pthread_mutex_lock(&propertyMutex);
  if(id==DEVICE && atomic_load(&publicRunning)>0 && atomic_fetch_sub(&publicRunning,1)==1) {
    atomic_store(&micReadEnd,atomic_load(&micWrite));atomic_store(&micOffset,INT64_MIN);atomic_store(&micStarting,1);
  }
  UInt32 v=atomic_load(&running);while(v&&!atomic_compare_exchange_weak(&running,&v,v-1)){}
  pthread_mutex_unlock(&propertyMutex);return noErr;
}
static OSStatus timestamp(AudioServerPlugInDriverRef d,AudioObjectID id,UInt32 clientID,Float64 *sample,UInt64 *time,UInt64 *seed) {
  (void)d;(void)clientID;if(!isDevice(id))return kAudioHardwareBadObjectError;
  uint64_t base=atomic_load(&anchor),period=(uint64_t)((mach_absolute_time()-base)/(512*ticksPerSample));
  *sample=period*512;*time=base+(UInt64)(period*512*ticksPerSample);*seed=1;return noErr;
}
static OSStatus will(AudioServerPlugInDriverRef d,AudioObjectID id,UInt32 c,UInt32 op,Boolean *out,Boolean *inPlace) {
  (void)d;(void)c;if(!isDevice(id))return kAudioHardwareBadObjectError;*out=op==kAudioServerPlugInIOOperationReadInput||(id==DEVICE&&op==kAudioServerPlugInIOOperationWriteMix);*inPlace=true;return noErr;
}
static OSStatus beginEnd(AudioServerPlugInDriverRef d,AudioObjectID id,UInt32 c,UInt32 op,UInt32 count,const AudioServerPlugInIOCycleInfo *cycle) {
  (void)d;(void)c;(void)op;(void)count;(void)cycle;return isDevice(id)?noErr:kAudioHardwareBadObjectError;
}
static OSStatus io(AudioServerPlugInDriverRef d,AudioObjectID id,AudioObjectID stream,UInt32 c,UInt32 op,UInt32 count,const AudioServerPlugInIOCycleInfo *cycle,void *buffer,void *secondary) {
  (void)d;(void)c;(void)secondary;if(!isDevice(id)||count>CAPACITY||!buffer)return kAudioHardwareIllegalOperationError;
  UInt32 e=atomic_load(&enabled);
  if(id==TAP_DEVICE) {
    if(op!=kAudioServerPlugInIOOperationReadInput||stream!=TAP_INPUT)return kAudioHardwareIllegalOperationError;
    memset(buffer,0,count*8);if(!(e&1)||!cycle)return noErr;
    int64_t first=(int64_t)cycle->mInputTime.mSampleTime-TAP_DELAY;
    for(UInt32 i=0;i<count;i++) {
      int64_t position=first+i;if(position<0)continue;
      uint64_t slot=(uint64_t)position%CAPACITY,tag=atomic_load(&tapTags[slot]),bits=atomic_load(&tapPCM[slot]);
      if(tag==(uint64_t)position+1&&atomic_load(&tapTags[slot])==tag)memcpy((UInt8*)buffer+i*8,&bits,8);
      else atomic_fetch_add_explicit(&tapMissing,1,memory_order_relaxed);
    }
    return noErr;
  }
  if(op==kAudioServerPlugInIOOperationWriteMix&&stream==OUTPUT&&(e&1)) {
    if(cycle) {
      int64_t first=(int64_t)cycle->mOutputTime.mSampleTime;
      for(UInt32 i=0;i<count;i++) if(first+i>=0) {
        uint64_t position=(uint64_t)(first+i),slot=position%CAPACITY,bits;
        memcpy(&bits,(UInt8*)buffer+i*8,8);atomic_store(&tapTags[slot],0);atomic_store(&tapPCM[slot],bits);atomic_store(&tapTags[slot],position+1);
      }
    }
    uint64_t w=atomic_load_explicit(&outputWrite,memory_order_relaxed),r=atomic_load_explicit(&outputRead,memory_order_acquire);
    if(w-r+count>CAPACITY){atomic_fetch_add(&outputDropped,count);return noErr;}
    for(UInt32 i=0;i<count;i++)memcpy(&outputPCM[(w+i)%CAPACITY],(UInt8*)buffer+i*8,8);
    atomic_store_explicit(&outputWrite,w+count,memory_order_release);
  } else if(op==kAudioServerPlugInIOOperationReadInput&&stream==INPUT) {
    memset(buffer,0,count*8);if(!(e&2)||!cycle)return noErr;
    int64_t sample=(int64_t)cycle->mInputTime.mSampleTime,w=(int64_t)atomic_load(&micWrite),offset=atomic_load(&micOffset);
    // All clients reading the same sample timestamp receive the same audio.
    if(offset==INT64_MIN) {
      // After starvation, wait for fresh audio instead of replaying old samples.
      int64_t end=atomic_load(&micReadEnd);
      if(w<end+MIC_PREFILL+count){if(end&&!atomic_load(&micStarting))atomic_fetch_add(&micUnderrun,count);return noErr;}
      int64_t desired=w-MIC_PREFILL-count-sample;
      atomic_compare_exchange_strong(&micOffset,&offset,desired);offset=atomic_load(&micOffset);atomic_store(&micStarting,0);
    }
    int64_t first=sample+offset;
    if(first<0||first+count>w||w-first>CAPACITY) {atomic_fetch_add(&micUnderrun,count);atomic_store(&micOffset,INT64_MIN);return noErr;}
    int64_t end=atomic_load(&micReadEnd);
    while(first+count>end&&!atomic_compare_exchange_weak(&micReadEnd,&end,first+count)){}
    for(UInt32 i=0;i<count;i++) {
      uint64_t position=(uint64_t)(first+i),tag=atomic_load(&micTags[position%CAPACITY]);
      uint64_t bits=atomic_load(&micPCM[position%CAPACITY]);
      if(tag==position+1&&atomic_load(&micTags[position%CAPACITY])==tag)memcpy((UInt8*)buffer+i*8,&bits,8);
    }
  }
  return noErr;
}
static AudioServerPlugInDriverInterface interface={NULL,query,retain,release,initialize,create,destroy,client,client,config,abortConfig,has,settable,size,get,set,start,stop,timestamp,will,beginEnd,io,beginEnd};
