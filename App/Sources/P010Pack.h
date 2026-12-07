#ifndef IML_P010_PACK_H
#define IML_P010_PACK_H
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#ifdef __aarch64__
#include <arm_neon.h>
#endif
static inline void IMLP010PackScalar(const uint16_t *restrict in,uint8_t *restrict out,size_t samples){
 for(size_t i=0;i<samples/4;i++){
  uint64_t v;memcpy(&v,in+i*4,8);
  uint64_t p=((v>>6)&0x3ffULL)|((v>>12)&0xffc00ULL)|((v>>18)&0x3ff00000ULL)|((v>>24)&0xffc0000000ULL);
  memcpy(out+i*5,&p,5);
 }
}
#ifdef __aarch64__
static inline void IMLP010PackNeon(const uint16_t *restrict in,uint8_t *restrict out,size_t samples){
 uint8_t indexes[48];for(int i=0;i<40;i++)indexes[i]=(i%5)*8+i/5;for(int i=40;i<48;i++)indexes[i]=255;
 uint8x16_t i0=vld1q_u8(indexes),i1=vld1q_u8(indexes+16);uint8x8_t i2=vld1_u8(indexes+32);
 for(size_t g=0;g<samples/32;g++){
  uint16x8x4_t v=vld4q_u16(in+g*32);
  uint16x8_t mask=vdupq_n_u16(0xffc0);
  for(int lane=0;lane<4;lane++)v.val[lane]=vandq_u16(v.val[lane],mask);
  uint8x8_t a=vshrn_n_u16(v.val[0],6);
  uint8x8_t b=vorr_u8(vmovn_u16(vshrq_n_u16(v.val[0],14)),vshrn_n_u16(v.val[1],4));
  uint8x8_t c=vorr_u8(vmovn_u16(vshrq_n_u16(v.val[1],12)),vshrn_n_u16(v.val[2],2));
  uint8x8_t d=vorr_u8(vmovn_u16(vshrq_n_u16(v.val[2],10)),vmovn_u16(v.val[3]));
  uint8x8_t e=vshrn_n_u16(v.val[3],8);
  uint8x16x3_t table={{vcombine_u8(a,b),vcombine_u8(c,d),vcombine_u8(e,vdup_n_u8(0))}};
  vst1q_u8(out+g*40,vqtbl3q_u8(table,i0));vst1q_u8(out+g*40+16,vqtbl3q_u8(table,i1));vst1_u8(out+g*40+32,vqtbl3_u8(table,i2));
 }
 size_t done=samples/32*32;IMLP010PackScalar(in+done,out+done*5/4,samples-done);
}
#endif
static inline void IMLP010Pack(const uint16_t *in,uint8_t *out,size_t samples){
#ifdef __aarch64__
 IMLP010PackNeon(in,out,samples);
#else
 IMLP010PackScalar(in,out,samples);
#endif
}
#endif
