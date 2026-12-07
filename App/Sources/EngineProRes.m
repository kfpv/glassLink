#import "EngineInternal.h"

// Compressed frames use the existing authenticated session, viewer, color
// buffers, presentation feedback and stop lifecycle.
@implementation IMLEngine (ProRes)
- (BOOL)readProResGamma:(dispatch_queue_t)renderQueue {
  uint32_t payload[1024*3]; if(transfer(_socket,payload,sizeof(payload),NO))return NO;
  float values[4096];
  for(int i=0;i<1024;i++){
    for(int c=0;c<3;c++){uint32_t bits=ntohl(payload[i*3+c]);float v;memcpy(&v,&bits,4);if(!isfinite(v)||v<0||v>1){[self finish:@"Invalid display gamma table"];return NO;}values[i*4+c]=v;}
    values[i*4+3]=1;
  }
  const float *copy=values;
  dispatch_sync(renderQueue, ^{self.gammaBuffer=[self.device newBufferWithBytes:copy length:sizeof(values) options:MTLResourceStorageModeShared];});
  _gammaUpdates++;return YES;
}
- (void)receiveProRes {
  IMLConfig *c=self.config;
  if(self.transportOnly || !c.receiveAcknowledgment || ![IMLProResDecoder available]){[self finish:@"GPU ProRes receiver unavailable"];return;}
  NSError *error=nil;IMLProResDecoder *decoder=[[IMLProResDecoder alloc]initWithWidth:c.width height:c.height error:&error];
  if(!decoder){[self finish:error.localizedDescription];return;}
  NSCondition *mailbox=[NSCondition new];
  __block IMLProResPacket *pending=nil;
  __block NSUInteger pendingSequence=0,receivedCount=0;
  __block BOOL incomingDone=NO;
  __block NSString *readerFailure=nil;
  NSString *renderFailure=nil;
  dispatch_group_t reader=dispatch_group_create(),presentations=dispatch_group_create();
  dispatch_queue_t renderQueue=dispatch_queue_create("glasslink.prores.render",dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0));
  self.receiverRenderQueue=renderQueue;self.receiverPresentations=presentations;
  dispatch_group_async(reader,dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0),^{@autoreleasepool{
    NSUInteger expected=0;
    while(!self->_stopped){@autoreleasepool{
      FrameHeader header;if(transfer(self->_socket,&header,sizeof(header),NO))break;
      uint64_t sequence=be64toh(header.sequence);
      if(sequence==UINT64_MAX-1 && c.mirrorGamma){if(![self readProResGamma:renderQueue])break;continue;}
      if(sequence==UINT64_MAX){
        __block int failed=0;dispatch_sync(self.replyQueue,^{uint64_t reply=header.sequence;failed=transfer(self->_socket,&reply,8,YES);});
        if(failed)break;self->_heartbeats++;continue;
      }
      if(sequence!=expected++){readerFailure=@"Unexpected compressed frame sequence";break;}
      uint32_t length;if(transfer(self->_socket,&length,4,NO))break;length=ntohl(length);
      IMLProResPacket *packet=[[IMLProResPacket alloc]initWithLength:length];
      if(!packet){readerFailure=@"Invalid compressed packet length";break;}
      double start=clockNow();if(transfer(self->_socket,packet.mutableBytes,packet.length,NO))break;
      if(sequence>=30)add(self->_stats,@"receive",(clockNow()-start)*1000);
      self->_wirePayloadBytes+=packet.length;
      __block int ackFailure=0;
      dispatch_sync(self.replyQueue,^{uint64_t reply=htobe64(sequence);ackFailure=transfer(self->_socket,&reply,8,YES);});
      if(ackFailure)break;
      [mailbox lock];
      if(pending)@synchronized(self->_stats){self->_stats[@"prores_replaced_ready_frames"]=@([self->_stats[@"prores_replaced_ready_frames"] unsignedLongLongValue]+1);}
      pending=packet;pendingSequence=(NSUInteger)sequence;receivedCount++;
      [mailbox broadcast];[mailbox unlock];
    }}
    [mailbox lock];incomingDone=YES;[mailbox broadcast];[mailbox unlock];
  }});
  while(!self->_stopped){@autoreleasepool{
    [mailbox lock];
    while(!pending && !incomingDone && !self->_stopped)[mailbox waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:.2]];
    IMLProResPacket *packet=pending;NSUInteger sequence=pendingSequence;pending=nil;BOOL done=incomingDone;
    [mailbox unlock];if(!packet){if(done)break;continue;}
    double start=clockNow();NSError *decodeError=nil;IMLProResFrame *frame=[decoder decode:packet error:&decodeError];
    if(!frame){renderFailure=decodeError.localizedDescription;[self stop];break;}
    if(frame.planes[0].device.registryID!=self.device.registryID){renderFailure=@"Decoder and viewer Metal devices differ";[self stop];break;}
    if(frame.matrix601!=[c.yuvMatrix isEqual:@"rec601"]){renderFailure=@"Encoded color matrix differs from session";[self stop];break;}
    if(sequence>=30)add(_stats,@"prores_decode",(clockNow()-start)*1000);
    __block BOOL rendered=NO;
    dispatch_sync(renderQueue,^{
      rendered=[self renderBuffer:nil gpuBuffer:nil surface:NULL prores:frame index:sequence presentations:presentations];
      if(rendered)self->_cachedProResFrame=frame;
    });
    if(!rendered){[self stop];break;}
    _completed++;double now=clockNow();
    if(_completed==1){_firstComplete=now;[self status:@"First frame ready"];}
    if(_completed==31)_measuredFirst=now;_lastComplete=now;
    if(c.frameLimit>0 && _completed>=(NSUInteger)c.frameLimit){[self markEnd];[self stop];break;}
  }}
  [self stop];dispatch_group_wait(reader,DISPATCH_TIME_FOREVER);
  dispatch_group_wait(presentations,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC));
  self.receiverRenderQueue=nil;dispatch_sync(renderQueue,^{self->_cachedProResFrame=nil;});
  _stats[@"prores_received_frames"]=@(receivedCount);
  if(c.screenshotPath.length)dispatch_sync(dispatch_get_main_queue(),^{self->_screenshotVerified=@([self screenshot]);});
  [self finish:renderFailure ?: readerFailure ?: (_completed?nil:@"No compressed frames rendered")];
}
- (void)runProResSender {
  IMLConfig *c=self.config;
  NSError *error=nil;__block NSString *encodeFailure=nil;__weak IMLEngine *weakSelf=self;
  IMLProResEncoder *encoder=[[IMLProResEncoder alloc]initWithWidth:c.width height:c.height codec:c.videoCodec
      matrix601:[c.yuvMatrix isEqual:@"rec601"] completion:^(IMLProResEncodedFrame *frame,NSError *failure){
    IMLEngine *owner=weakSelf;if(!owner)return;
    if(failure){[owner->_credit lock];if(!encodeFailure)encodeFailure=failure.localizedDescription;[owner->_credit unlock];[owner stop];return;}
    [owner->_credit lock];
    if(!owner->_stopped && (!owner->_hasProResSequence || frame.sequence>owner->_highestProResSequence)){
      owner->_hasProResSequence=YES;owner->_highestProResSequence=frame.sequence;
      if(owner->_pendingProRes)@synchronized(owner->_stats){owner->_stats[@"prores_replaced_encoded_frames"]=@([owner->_stats[@"prores_replaced_encoded_frames"] unsignedLongLongValue]+1);}
      owner->_pendingProRes=frame;
      [owner->_credit broadcast];
    }
    [owner->_credit unlock];
  } error:&error];
  if(!encoder){[self finish:error.localizedDescription];return;}
  encoder.normalizeSRGBCaptureMetadata=YES;
  if(![self connect]){[encoder invalidate];return;}
  dispatch_group_t workers=dispatch_group_create();
  dispatch_group_async(workers,dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0),^{[self readAcknowledgements];});
  dispatch_group_async(workers,dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE,0),^{@autoreleasepool{
    uint64_t sequence=0;
    while(!self->_stopped){@autoreleasepool{
      [self->_credit lock];while(!self->_latest && !self->_stopped)[self->_credit wait];
      CMSampleBufferRef sample=self->_latest;double arrival=self->_latestArrival;self->_latest=NULL;[self->_credit unlock];
      if(!sample)continue;
      NSError *encodeError=nil;
      BOOL accepted=[encoder submit:sample sequence:sequence captureTime:arrival error:&encodeError];CFRelease(sample);
      if(accepted)sequence++;
      else if(encodeError){[self->_credit lock];if(!encodeFailure)encodeFailure=encodeError.localizedDescription;[self->_credit unlock];[self stop];break;}
    }}
  }});
  while(!_stopped && (!c.frameLimit || _sequence<(NSUInteger)c.frameLimit)){@autoreleasepool{
    [_credit lock];
    while((!_pendingProRes || _outstanding>=(NSUInteger)c.inflight) && !_stopped){
      if(![_credit waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:.5]])break;
    }
    if(_stopped){[_credit unlock];break;}
    IMLProResEncodedFrame *frame=_outstanding<(NSUInteger)c.inflight?_pendingProRes:nil;
    if(frame)_pendingProRes=nil;
    NSUInteger sequence=_sequence;
    if(frame){
      _sequence++;_outstanding++;_sendTimes[@(sequence)]=@(clockNow());
      if(c.presentationFeedback){_presentationOrigins[@(sequence)]=@(frame.captureTime);if(sequence>=256)[_presentationOrigins removeObjectForKey:@(sequence-256)];}
    }
    [_credit unlock];
    if(![self sendGammaIfChanged]){[self stop];break;}
    if(!frame){FrameHeader heartbeat={htobe64(UINT64_MAX),0};if(transfer(_socket,&heartbeat,sizeof(heartbeat),YES))[self stop];continue;}
    CMBlockBufferRef data=CMSampleBufferGetDataBuffer(frame.sampleBuffer);size_t total=0,contiguous=0;char *payload=NULL;
    OSStatus status=CMBlockBufferGetDataPointer(data,0,&contiguous,&total,&payload);
    NSMutableData *copy=nil;
    if(status || contiguous!=total){copy=[NSMutableData dataWithLength:frame.length];status=CMBlockBufferCopyDataBytes(data,0,frame.length,copy.mutableBytes);payload=copy.mutableBytes;total=copy.length;}
    if(status || total!=frame.length || total>UINT32_MAX){[self stop];break;}
    FrameHeader header={htobe64(sequence),htobe64((uint64_t)(frame.captureTime*1e9))};uint32_t length=htonl((uint32_t)total);
    struct iovec vectors[3]={{&header,sizeof(header)},{&length,sizeof(length)},{payload,total}};
    double start=clockNow();if(transferGathered(_socket,vectors,3)){[self stop];break;}
    _wirePayloadBytes+=total;
    if(sequence>=30){add(_stats,@"prores_encode",(frame.completeTime-frame.submitTime)*1000);add(_stats,@"send",(clockNow()-start)*1000);}
  }}
  if(!_stopped){
    [_credit lock];NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:5];
    while(_outstanding && !_stopped && [_credit waitUntilDate:deadline]){}
    [_credit unlock];[self markEnd];
  }
  [self stop];dispatch_group_wait(workers,DISPATCH_TIME_FOREVER);[encoder invalidate];
  [_credit lock];_pendingProRes=nil;[_credit unlock];_stats[@"prores_encoder"]=[encoder metrics];
  [self finish:encodeFailure];
}
@end
