#import "ProResDecoder.h"
#if defined(__x86_64__)
#define VK_USE_PLATFORM_METAL_EXT
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vulkan.h>
static void fail(NSError **error, int code, NSString *operation) {
    if (!error) return;
    char text[AV_ERROR_MAX_STRING_SIZE]; av_strerror(code, text, sizeof(text));
    *error = [NSError errorWithDomain:@"dev.kfpv.glasslink.prores" code:code
        userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"%@: %s",operation,text]}];
}
static VkExportMetalObjectCreateInfoEXT exportIntent = {
    .sType=VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT,
    .exportObjectType=VK_EXPORT_METAL_OBJECT_TYPE_METAL_TEXTURE_BIT_EXT
};
static enum AVPixelFormat choose(AVCodecContext *codec, const enum AVPixelFormat *formats) {
    for (; *formats!=AV_PIX_FMT_NONE; formats++) if (*formats==AV_PIX_FMT_VULKAN) {
        AVBufferRef *frames=NULL;
        if(avcodec_get_hw_frames_parameters(codec,codec->hw_device_ctx,*formats,&frames)<0) return AV_PIX_FMT_NONE;
        AVHWFramesContext *context=(AVHWFramesContext *)frames->data;
        AVVulkanFramesContext *vulkan=context->hwctx;
        vulkan->flags=AV_VK_FRAME_FLAG_DISABLE_MULTIPLANE; vulkan->create_pnext=&exportIntent;
        if(av_hwframe_ctx_init(frames)<0){av_buffer_unref(&frames);return AV_PIX_FMT_NONE;}
        av_buffer_unref(&codec->hw_frames_ctx); codec->hw_frames_ctx=frames; return *formats;
    }
    return AV_PIX_FMT_NONE;
}
@implementation IMLProResPacket { @public AVPacket *_packet; }
- (instancetype)initWithLength:(NSUInteger)length {
    if (!(self=[super init])) return nil;
    if (!length || length>32*1024*1024) return nil;
    _packet=av_packet_alloc();
    if (!_packet || av_new_packet(_packet,(int)length)<0) return nil;
    return self;
}
// Test/container adapter keeps FFmpeg ownership intact without copying payload.
- (instancetype)initWithPacketReference:(const AVPacket *)packet {
    if(!(self=[super init]))return nil;
    _packet=av_packet_alloc();
    if(!_packet || av_packet_ref(_packet,packet)<0)return nil;
    return self;
}
- (void *)mutableBytes { return _packet->data; }
- (NSUInteger)length { return _packet->size; }
- (void)dealloc { av_packet_free(&_packet); }
@end
@implementation IMLProResFrame { @public AVFrame *_frame; }
@synthesize planes=_planes, width=_width, height=_height, matrix601=_matrix601, events=_events, eventValues=_eventValues;
- (instancetype)initWithFrame:(AVFrame *)frame planes:(NSArray *)planes events:(NSArray *)events values:(NSArray *)values {
    if (!(self=[super init])) return nil;
    _frame=av_frame_clone(frame); if (!_frame) return nil;
    _planes=[planes copy]; _events=[events copy]; _eventValues=[values copy]; _width=frame->width; _height=frame->height;
    _matrix601=frame->colorspace==AVCOL_SPC_BT470BG || frame->colorspace==AVCOL_SPC_SMPTE170M;
    return self;
}
- (void)dealloc { _events=nil; _planes=nil; av_frame_free(&_frame); }
@end
@implementation IMLProResDecoder {
    AVBufferRef *_device; AVCodecContext *_codec; AVFrame *_frame;
    PFN_vkWaitSemaphores _wait; PFN_vkExportMetalObjectsEXT _export;
    AVVulkanDeviceContext *_vulkan; NSInteger _width, _height;
}
 + (BOOL)available { return MTLCreateSystemDefaultDevice()!=nil; }
- (instancetype)initWithWidth:(NSInteger)width height:(NSInteger)height error:(NSError **)error {
    if (!(self=[super init])) return nil;
    if(width<2 || height<2 || width>5120 || height>2880){fail(error,AVERROR(EINVAL),@"Invalid dimensions");return nil;}
    _width=width; _height=height;
    AVDictionary *options=NULL; av_dict_set(&options,"device_extensions","VK_EXT_metal_objects",0);
    NSString *library=[NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"libMoltenVK.dylib"];
    if(getenv("GLASSLINK_VULKAN_LIBRARY"))library=@(getenv("GLASSLINK_VULKAN_LIBRARY"));
    if(library && [NSFileManager.defaultManager fileExistsAtPath:library])
        av_dict_set(&options,"library_path",library.fileSystemRepresentation,0);
    int status=av_hwdevice_ctx_create(&_device,AV_HWDEVICE_TYPE_VULKAN,"0",options,0); av_dict_free(&options);
    if(status<0){fail(error,status,@"Create GPU decoder");return nil;}
    _codec=avcodec_alloc_context3(avcodec_find_decoder(AV_CODEC_ID_PRORES)); _frame=av_frame_alloc();
    if(!_codec || !_frame){fail(error,AVERROR(ENOMEM),@"Allocate decoder");return nil;}
    _codec->width=(int)width; _codec->height=(int)height; _codec->bits_per_raw_sample=10; _codec->skip_alpha=1;
    _codec->hw_device_ctx=av_buffer_ref(_device); _codec->get_format=choose; _codec->thread_count=1;
    if(!_codec->hw_device_ctx){fail(error,AVERROR(ENOMEM),@"Retain GPU device");return nil;}
    status=avcodec_open2(_codec,_codec->codec,NULL);
    if(status<0){fail(error,status,@"Open ProRes decoder");return nil;}
    AVHWDeviceContext *context=(AVHWDeviceContext *)_device->data; _vulkan=context->hwctx;
    _wait=(PFN_vkWaitSemaphores)_vulkan->get_proc_addr(_vulkan->inst,"vkWaitSemaphores");
    _export=(PFN_vkExportMetalObjectsEXT)_vulkan->get_proc_addr(_vulkan->inst,"vkExportMetalObjectsEXT");
    if(!_wait || !_export){fail(error,AVERROR(ENOSYS),@"GPU Metal export unavailable");return nil;}
    return self;
}
- (IMLProResFrame *)decode:(IMLProResPacket *)packet error:(NSError **)error {
    av_frame_unref(_frame);
    int status=avcodec_send_packet(_codec,packet->_packet);
    if(status>=0) status=avcodec_receive_frame(_codec,_frame);
    if(status<0){fail(error,status,@"Decode frame");return nil;}
    if(_frame->format!=AV_PIX_FMT_VULKAN || _frame->width!=_width || _frame->height!=_height){
        fail(error,AVERROR(EINVAL),@"Unexpected decoded frame");return nil;
    }
    if(_frame->colorspace!=AVCOL_SPC_UNSPECIFIED && _frame->colorspace!=AVCOL_SPC_BT709 &&
       _frame->colorspace!=AVCOL_SPC_BT470BG && _frame->colorspace!=AVCOL_SPC_SMPTE170M){
        fail(error,AVERROR(EINVAL),@"Unsupported color matrix");return nil;
    }
    AVVkFrame *image=(AVVkFrame *)_frame->data[0];
    AVHWFramesContext *context=(AVHWFramesContext *)_frame->hw_frames_ctx->data;
    AVVulkanFramesContext *frames=context->hwctx;
    VkSemaphore sem[8]; uint64_t values[8]; unsigned count=0;
    frames->lock_frame(context,image);
    for(int i=0;i<8;i++) if(image->sem[i]){sem[count]=image->sem[i];values[count++]=image->sem_value[i];}
    frames->unlock_frame(context,image);
    VkSemaphoreWaitInfo info={.sType=VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,.semaphoreCount=count,.pSemaphores=sem,.pValues=values};
    NSMutableArray *events=[NSMutableArray new],*eventValues=[NSMutableArray new];
    if(getenv("GLASSLINK_PRORES_GPU_EVENT")){
        for(unsigned i=0;i<count;i++){
            VkExportMetalSharedEventInfoEXT event={.sType=VK_STRUCTURE_TYPE_EXPORT_METAL_SHARED_EVENT_INFO_EXT,.semaphore=sem[i]};
            VkExportMetalObjectsInfoEXT objects={.sType=VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT,.pNext=&event};
            _export(_vulkan->act_dev,&objects);
            id<MTLSharedEvent> shared=event.mtlSharedEvent;
            if(!shared){fail(error,AVERROR(ENOSYS),@"Metal shared event export unavailable");return nil;}
            [events addObject:shared];[eventValues addObject:@(values[i])];
        }
        if(!events.count){fail(error,AVERROR(EINVAL),@"Missing decode completion event");return nil;}
    }else{
        VkResult waited=_wait(_vulkan->act_dev,&info,10000000000ull);
        if(waited!=VK_SUCCESS){fail(error,AVERROR(EIO),@"GPU decode completion failed");return nil;}
    }
    NSMutableArray *planes=[NSMutableArray new];
    for(int i=0;i<3;i++){
        if(!image->img[i]){fail(error,AVERROR(EINVAL),@"Missing decoded plane");return nil;}
        VkExportMetalTextureInfoEXT texture={.sType=VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT,.image=image->img[i],.plane=VK_IMAGE_ASPECT_COLOR_BIT};
        VkExportMetalObjectsInfoEXT objects={.sType=VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT,.pNext=&texture};
        _export(_vulkan->act_dev,&objects);
        id<MTLTexture> original=texture.mtlTexture;
        id<MTLTexture> view=[original newTextureViewWithPixelFormat:MTLPixelFormatR16Uint];
        if(!view){fail(error,AVERROR(EIO),@"Export Metal plane");return nil;}
        [planes addObject:view];
    }
    IMLProResFrame *result=[[IMLProResFrame alloc]initWithFrame:_frame planes:planes events:events values:eventValues];
    if(!result) fail(error,AVERROR(ENOMEM),@"Retain decoded frame");
    return result;
}
- (void)dealloc { av_frame_free(&_frame); avcodec_free_context(&_codec); av_buffer_unref(&_device); }
@end

IMLProResPacket *IMLProResReferencePacket(const void *packet) {
    return [[IMLProResPacket alloc]initWithPacketReference:(const AVPacket *)packet];
}

#else
@implementation IMLProResPacket
- (instancetype)initWithLength:(NSUInteger)length { (void)length; return nil; }
- (void *)mutableBytes { return NULL; }
- (NSUInteger)length { return 0; }
@end
@implementation IMLProResFrame
- (NSArray *)planes { return @[]; }
- (NSArray *)events { return @[]; }
- (NSArray *)eventValues { return @[]; }
- (NSInteger)width { return 0; }
- (NSInteger)height { return 0; }
- (BOOL)matrix601 { return NO; }
@end
@implementation IMLProResDecoder
+ (BOOL)available { return NO; }
- (instancetype)initWithWidth:(NSInteger)width height:(NSInteger)height error:(NSError **)error {
    (void)width;(void)height;
    if(error)*error=[NSError errorWithDomain:@"dev.kfpv.glasslink.prores" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"GPU ProRes receiver currently requires the tested Intel/MoltenVK build."}];
    return nil;
}
- (IMLProResFrame *)decode:(IMLProResPacket *)packet error:(NSError **)error {
    (void)packet;if(error)*error=[NSError errorWithDomain:@"dev.kfpv.glasslink.prores" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"GPU ProRes receiver unavailable"}];return nil;
}
@end
#endif
