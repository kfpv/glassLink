#include <metal_stdlib>
using namespace metal;
struct Params {
  uint width, height, bits, full444;
};
struct V {
  float4 position [[position]];
  float2 uv;
};
vertex V vertexMain(uint id [[vertex_id]]) {
  float2 p[3] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
  V o;
  o.position = float4(p[id], 0, 1);
  o.uv = float2((p[id].x + 1) * .5, 1 - (p[id].y + 1) * .5);
  return o;
}
float sample10(const device uchar *b, uint index) {
  uint i = index / 4 * 5, k = index % 4;
  return float(((uint(b[i + k]) | uint(b[i + k + 1]) << 8) >> (k * 2)) & 1023);
}
float3 nativeColor(float3 rgb, const device float4 *matrix) {
  if (matrix[0].w == 0.) return rgb;
  float3 encoded = clamp(rgb, 0., 1.);
  float3 linear = select(pow((encoded + .055) / 1.055, float3(2.4)), encoded / 12.92, encoded <= .04045);
  float3 adjusted = clamp(float3(dot(matrix[0].xyz, linear), dot(matrix[1].xyz, linear), dot(matrix[2].xyz, linear)), 0., 1.);
  return select(1.055 * pow(adjusted, float3(1. / 2.4)) - .055, 12.92 * adjusted, adjusted <= .0031308);
}
float4 displayColor(float3 rgb, constant Params &p, const device float4 *gamma, const device float4 *native) {
  rgb = nativeColor(rgb, native);
  if (p.full444 & 2) {
    float3 position = clamp(rgb, 0., 1.) * 1023.;
    uint3 lo = uint3(position), hi = min(lo + 1, uint3(1023));
    float3 a = float3(gamma[lo.r].r, gamma[lo.g].g, gamma[lo.b].b);
    float3 b = float3(gamma[hi.r].r, gamma[hi.g].g, gamma[hi.b].b);
    rgb = mix(a, b, position - float3(lo));
  }
  return float4(rgb, 1);
}
float3 decodeYUV(float l, float2 c, constant Params &p) {
  if (p.full444 & 4)
    return float3(l + 1.402*c.y, l - .344136*c.x - .714136*c.y, l + 1.772*c.x);
  return float3(l + 1.5748*c.y, l - .1873*c.x - .4681*c.y, l + 1.8556*c.x);
}
fragment float4 fragmentMain(V v [[stage_in]],
                             const device uchar *b [[buffer(0)]],
                             constant Params &p [[buffer(1)]],
                             const device float4 *gamma [[buffer(2)]],
                             const device float4 *native [[buffer(3)]]) {
  uint x = min(uint(v.uv.x * p.width), p.width - 1),
       y = min(uint(v.uv.y * p.height), p.height - 1);
  uint luma = y * p.width + x,
       chroma = p.width * p.height + (y / 2) * p.width + (x / 2) * 2;
  float l;
  float2 c;
  if (p.bits == 10) {
    l = (sample10(b, luma) - ((p.full444 & 1) ? 0. : 64.)) / ((p.full444 & 1) ? 1023. : 876.);
    c = (float2(sample10(b, chroma), sample10(b, chroma + 1)) - 512.) / ((p.full444 & 1) ? 1023. : 896.);
  } else {
    l = (p.full444 & 1) ? float(b[luma]) / 255. : (float(b[luma]) - 16.) / 219.;
    c = (float2(b[chroma], b[chroma + 1]) - 128.) / ((p.full444 & 1) ? 255. : 224.);
  }
  return displayColor(decodeYUV(l, c, p), p, gamma, native);
}
// Decoded ProRes planes are GPU-owned, right-aligned ten-bit R16Uint.
// Chroma can be full width or half width; both have full luma height.
fragment float4 fragmentProRes(V v [[stage_in]],
                              texture2d<uint> y [[texture(0)]],
                              texture2d<uint> u [[texture(1)]],
                              texture2d<uint> w [[texture(2)]],
                              constant Params &p [[buffer(1)]],
                              const device float4 *gamma [[buffer(2)]],
                              const device float4 *native [[buffer(3)]]) {
  uint2 xy = min(uint2(v.uv * float2(y.get_width(), y.get_height())),
                 uint2(y.get_width()-1, y.get_height()-1));
  float ratio = float(u.get_width()) / float(y.get_width());
  float cx = max((float(xy.x)+.5)*ratio-.5, 0.);
  uint x0 = uint(cx), x1 = min(x0+1, u.get_width()-1);
  float f = fract(cx);
  float l = (float(y.read(xy).r)-64.)/876.;
  float2 chroma = float2(mix(float(u.read(uint2(x0,xy.y)).r), float(u.read(uint2(x1,xy.y)).r), f),
                         mix(float(w.read(uint2(x0,xy.y)).r), float(w.read(uint2(x1,xy.y)).r), f));
  chroma = (chroma-512.)/896.;
  return displayColor(decodeYUV(l, chroma, p), p, gamma, native);
}

// Capture IOSurfaces stay on the GPU. Output is tightly packed wire data.
// Four samples per thread produce five bytes without a shared output-byte race.
kernel void packCapture(texture2d<float, access::read> yt [[texture(0)]],
                        texture2d<float, access::read> uvt [[texture(1)]],
                        device uchar *out [[buffer(0)]],
                        constant Params &p [[buffer(1)]],
                        device const uchar *tiles [[buffer(2)]],
                        uint group [[thread_position_in_grid]]) {
  uint first = group * 4, total = p.width * p.height * 3 / 2;
  if (first >= total)
    return;
  // Changed-tile predicate: threads over clean tiles exit immediately.
  // Groups are 4-sample aligned and tiles 256-aligned, so one tile per thread.
  uint tile;
  if (first < p.width * p.height)
    tile = (first / p.width / 256) * ((p.width + 255) / 256) + (first % p.width) / 256;
  else {
    uint index = first - p.width * p.height;
    tile = (index / p.width / 128) * ((p.width + 255) / 256) + (index % p.width) / 256;
  }
  if (!tiles[tile])
    return;
  uint values[4];
  for (uint k = 0; k < 4; k++) {
    uint i = first + k;
    uint sourceKind = p.full444 & 3;
    if (sourceKind >= 2) {
      bool luma = i < p.width * p.height;
      uint index = luma ? i : i - p.width * p.height;
      uint2 xy = luma ? uint2(index % p.width, index / p.width)
                      : uint2((index % p.width) / 2 * 2, index / p.width * 2);
      float3 color = yt.read(xy).rgb;
      if (!luma)
        color =
            (color + yt.read(xy + uint2(1, 0)).rgb +
             yt.read(xy + uint2(0, 1)).rgb + yt.read(xy + uint2(1, 1)).rgb) *
            .25;
      if (sourceKind == 3)
        color = select(1.099 * pow(max(color, 0.), float3(.45)) - .099,
                       4.5 * color, color < .018);
      float y = dot(color, float3(.2126, .7152, .0722));
      float c = index % 2 ? (color.r - y) / 1.5748 : (color.b - y) / 1.8556;
      if (p.full444 & 8) {
        values[k] = uint(round(luma ? clamp(1023. * y, 0., 1023.)
                                   : clamp(512. + 1023. * c, 0., 1023.)));
        continue;
      }
      values[k] = uint(round(
          luma ? clamp((p.bits == 10 ? 64. : 16.) +
                           (p.bits == 10 ? 876. : 219.) * y,
                       p.bits == 10 ? 64. : 16., p.bits == 10 ? 940. : 235.)
               : clamp((p.bits == 10 ? 512. : 128.) +
                           (p.bits == 10 ? 896. : 224.) * c,
                       p.bits == 10 ? 64. : 16., p.bits == 10 ? 960. : 240.)));
    } else if (i < p.width * p.height) {
      uint2 xy = uint2(i % p.width, i / p.width);
      float raw = yt.read(xy).r;
      values[k] = p.bits == 8
                      ? uint(round(raw * 255.))
                      : (p.full444 ? uint(round(clamp(64. + 876. * raw * 65535. / 65472.,
                                         64., 940.))) : uint(round(raw * 65535. / 64.)));
    } else {
      uint index = i - p.width * p.height;
      uint2 xy = uint2((index % p.width) / 2, index / p.width);
      float2 uv;
      if (p.full444) {
        xy *= 2;
        uv = (uvt.read(xy).rg + uvt.read(xy + uint2(1, 0)).rg +
              uvt.read(xy + uint2(0, 1)).rg + uvt.read(xy + uint2(1, 1)).rg) *
             .25;
      } else
        uv = uvt.read(xy).rg;
      float raw = uv[index % 2];
      values[k] = p.bits == 8
                      ? uint(round(raw * 255.))
                      : (p.full444 ? uint(round(clamp(
                            512. + 896. * ((raw * 65535. / 64. - 512.) / 1023.),
                            64., 960.))) : uint(round(raw * 65535. / 64.)));
    }
  }
  if (p.bits == 8) {
    for (uint k = 0; k < 4; k++)
      out[first + k] = values[k];
  } else {
    uint a = values[0], c = values[1], d = values[2], e = values[3];
    out[group * 5] = a;
    out[group * 5 + 1] = (a >> 8) | (c << 2);
    out[group * 5 + 2] = (c >> 6) | (d << 4);
    out[group * 5 + 3] = (d >> 4) | (e << 6);
    out[group * 5 + 4] = e >> 2;
  }
}

// P010-only experiment: preserve high ten bits with integer texture loads.
kernel void packP010Integer(texture2d<uint, access::read> y [[texture(0)]],
                            texture2d<uint, access::read> uv [[texture(1)]],
                            device uchar *out [[buffer(0)]],
                            constant Params &p [[buffer(1)]],
                            device const uchar *tiles [[buffer(2)]],
                            uint group [[thread_position_in_grid]]) {
  uint first=group*4, area=p.width*p.height;
  if(first>=area*3/2)return;
  uint tile;
  if(first<area)
    tile = (first / p.width / 256) * ((p.width + 255) / 256) + (first % p.width) / 256;
  else {
    uint index=first-area;
    tile = (index / p.width / 128) * ((p.width + 255) / 256) + (index % p.width) / 256;
  }
  if(!tiles[tile])return;
  uint4 v;
  if(first<area){
    uint2 xy=uint2(first%p.width,first/p.width);
    v=uint4(y.read(xy).r,y.read(xy+uint2(1,0)).r,
            y.read(xy+uint2(2,0)).r,y.read(xy+uint2(3,0)).r)>>6;
  }else{
    uint index=first-area;uint2 xy=uint2(index%p.width/2,index/p.width);
    v=uint4(uv.read(xy).rg,uv.read(xy+uint2(1,0)).rg)>>6;
  }
  out[group*5]=v.x;out[group*5+1]=(v.x>>8)|(v.y<<2);
  out[group*5+2]=(v.y>>6)|(v.z<<4);out[group*5+3]=(v.z>>4)|(v.w<<6);
  out[group*5+4]=v.w>>2;
}

// Experimental partial-frame packing into existing v6 wire order.
kernel void packP010Compact(texture2d<uint, access::read> y [[texture(0)]],
                            texture2d<uint, access::read> uv [[texture(1)]],
                            device uchar *out [[buffer(0)]],
                            constant Params &p [[buffer(1)]],
                            device const uchar *tiles [[buffer(2)]],
                            constant uint *offsets [[buffer(3)]], uint group [[thread_position_in_grid]]) {
  uint first=group*4, area=p.width*p.height;
  if(first>=area*3/2)return;
  uint tile;
  if(first<area)
    tile = (first / p.width / 256) * ((p.width + 255) / 256) + (first % p.width) / 256;
  else {
    uint index=first-area;
    tile = (index / p.width / 128) * ((p.width + 255) / 256) + (index % p.width) / 256;
  }
  if(!tiles[tile])return;
  uint4 v;
  if(first<area){
    uint2 xy=uint2(first%p.width,first/p.width);
    v=uint4(y.read(xy).r,y.read(xy+uint2(1,0)).r,
            y.read(xy+uint2(2,0)).r,y.read(xy+uint2(3,0)).r)>>6;
  }else{
    uint index=first-area;uint2 xy=uint2(index%p.width/2,index/p.width);
    v=uint4(uv.read(xy).rg,uv.read(xy+uint2(1,0)).rg)>>6;
  }
  uint index=first<area?first:first-area;
  uint tx=(index%p.width)/256,ty=(index/p.width)/(first<area?256:128);
  uint tileWidth=min(256u,p.width-tx*256), tileRows=min(256u,p.height-ty*256);
  uint local=(index/p.width)%(first<area?256:128)*tileWidth+(index%p.width)%256;
  if(first>=area)local+=tileRows*tileWidth;
  uint destination=offsets[tile]+local/4*5;
  out[destination]=v.x;out[destination+1]=(v.x>>8)|(v.y<<2);
  out[destination+2]=(v.y>>6)|(v.z<<4);out[destination+3]=(v.z>>4)|(v.w<<6);
  out[destination+4]=v.w>>2;
}

fragment float4 fragmentNV12(V v [[stage_in]],
                             texture2d<float> y [[texture(0)]],
                             texture2d<float> uv [[texture(1)]],
                             constant Params &p [[buffer(1)]],
                             const device float4 *gamma [[buffer(2)]],
                             const device float4 *native [[buffer(3)]]) {
  constexpr sampler s(filter::linear, address::clamp_to_edge);
  float l = p.bits == 10 ? (y.sample(s, v.uv).r * 1023. - ((p.full444 & 1) ? 0. : 64.)) / ((p.full444 & 1) ? 1023. : 876.)
                        : ((p.full444 & 1) ? y.sample(s, v.uv).r : (y.sample(s, v.uv).r * 255. - 16.) / 219.);
  float2 c = p.bits == 10 ? (uv.sample(s, v.uv).rg * 1023. - 512.) / ((p.full444 & 1) ? 1023. : 896.)
                         : (uv.sample(s, v.uv).rg * 255. - 128.) / ((p.full444 & 1) ? 255. : 224.);
  return displayColor(decodeYUV(l, c, p), p, gamma, native);
}

kernel void unpack10(const device uchar *b [[buffer(0)]],
                     constant Params &p [[buffer(1)]],
                     texture2d<float, access::write> y [[texture(0)]],
                     texture2d<float, access::write> uv [[texture(1)]],
                     uint group [[thread_position_in_grid]]) {
  uint first = group * 4, luma = p.width * p.height;
  if (first >= luma * 3 / 2) return;
  if (first < luma) {
    for (uint k = 0; k < 4; k++)
      y.write(float4(sample10(b, first + k) / 1023.),
              uint2((first + k) % p.width, (first + k) / p.width));
  } else {
    uint index = first - luma;
    for (uint k = 0; k < 4; k += 2)
      uv.write(float4(sample10(b, first + k) / 1023.,
                      sample10(b, first + k + 1) / 1023., 0, 1),
               uint2((index + k) % p.width / 2, (index + k) / p.width));
  }
}

float4 sourceColor(float3 c, constant Params &p) {
  if (p.full444 == 3)
    c = select(pow((c + .099) / 1.099, float3(1. / .45)),
               c / 4.5, c < .081);
  return float4(c, 1);
}
fragment float4 noiseFragment(V v [[stage_in]],
                              constant uint &frame [[buffer(0)]],
                              constant Params &p [[buffer(1)]]) {
  uint x = min(uint(v.uv.x * p.width), p.width - 1),
       y = min(uint(v.uv.y * p.height), p.height - 1);
  if (x >= 100 && x < 356 && y >= p.height / 2 && y < p.height / 2 + 32) {
    float value = float((frame >> ((x - 100) / 16)) & 1);
    return sourceColor(float3(value), p);
  }
  if (x >= 512 && x < 1536 && y >= p.height / 2 - 96 && y < p.height / 2 - 64) {
    float value = float(x - 512) / 1023.;
    return sourceColor(float3(value), p);
  }
  if (p.full444 == 4) {
    float value = float((x + frame * 8) % p.width) / float(p.width - 1);
    return sourceColor(float3(value), p);
  }
  if (p.full444 == 5) {
    const float3 patches[16] = {
      float3(0), float3(.01), float3(.02), float3(.04),
      float3(.08), float3(.18), float3(.5), float3(.75), float3(1),
      float3(1,0,0), float3(0,1,0), float3(0,0,1),
      float3(0,1,1), float3(1,0,1), float3(1,1,0), float3(.25,.5,.75)
    };
    return sourceColor(patches[min(x * 16 / p.width, 15u)], p);
  }
  if (p.full444 == 9) return sourceColor(float3(.15 + .7 * float(frame%120)/119.), p);
  if (p.full444 == 11) {
    uint tx = (frame * 31 + 17) % p.width, ty = (frame * 19 + 17) % p.height;
    return sourceColor(x==tx && y==ty ? float3(1) : float3(.18), p);
  }
  if (p.full444 == 12)
    return sourceColor(frame%2 ? float3(1,0,0) : float3(0,.2126/.7152,0), p);
  uint nx = p.full444 == 10 ? (x + frame*8)%p.width : x;
  uint timeSeed = p.full444 == 10 ? 0 : frame;
  uint n = nx * 0x85ebca6b + y * 0xc2b2ae35 + timeSeed * 0x9e3779b9;
  n ^= n >> 16;
  n *= 0x7feb352d;
  n ^= n >> 15;
  n *= 0x846ca68b;
  n ^= n >> 16;
  float3 noisy = float3(float(n & 1023) / 1023.,
                       float((n >> 10) & 1023) / 1023.,
                       float((n >> 20) & 1023) / 1023.);
  if (p.full444 == 6 || (p.full444 == 7 && frame % 240 < 120) || (p.full444 == 8 && frame % 120 != 0)) {
    uint bx = 600 + (frame * 24) % 1024;
    uint by = p.height / 2 - 256 + (frame * 12) % 512;
    if (x < bx || x >= bx + 512 || y < by || y >= by + 512) noisy = float3(.18);
  }
  return sourceColor(noisy, p);
}

// Tile differ: per-16px-block exact-change flags between current and previous
// capture (Y + UV). Straight-line uniform work; unorm float equality is exact
// for identical inputs at both depths. 57.6k threads for occupancy.
kernel void tileDiff(texture2d<float, access::read> aY [[texture(0)]],
                     texture2d<float, access::read> aUV [[texture(1)]],
                     texture2d<float, access::read> bY [[texture(2)]],
                     texture2d<float, access::read> bUV [[texture(3)]],
                     device uint *out [[buffer(0)]],
                     constant Params &p [[buffer(1)]],
                     uint t [[thread_position_in_grid]]) {
  uint BW = (p.width + 15) / 16, BH = (p.height + 15) / 16;
  if (t >= BW * BH) return;
  uint tiles=((p.width+255)/256)*((p.height+255)/256);
  if(out[BW*BH]*10>tiles*7){out[t]=1;return;}
  uint bx = t % BW, by = t / BW;
  uint x0 = bx * 16, y0 = by * 16;
  uint x1 = min(x0 + 16u, p.width), y1 = min(y0 + 16u, p.height);
  uint d0 = 0, d1 = 0, d2 = 0, d3 = 0;
  for (uint y = y0; y < y1; y++) {
    uint xe = min(x0 + ((x1 - x0) & ~3u), x1);
    for (uint x = x0; x < xe; x += 4) {
      d0 |= as_type<uint>(aY.read(uint2(x, y)).r) ^ as_type<uint>(bY.read(uint2(x, y)).r);
      d1 |= as_type<uint>(aY.read(uint2(x + 1, y)).r) ^ as_type<uint>(bY.read(uint2(x + 1, y)).r);
      d2 |= as_type<uint>(aY.read(uint2(x + 2, y)).r) ^ as_type<uint>(bY.read(uint2(x + 2, y)).r);
      d3 |= as_type<uint>(aY.read(uint2(x + 3, y)).r) ^ as_type<uint>(bY.read(uint2(x + 3, y)).r);
    }
    for (uint x = xe; x < x1; x++)
      d0 |= as_type<uint>(aY.read(uint2(x, y)).r) ^ as_type<uint>(bY.read(uint2(x, y)).r);
  }
  uint ux0 = x0 / 2, uy0 = y0 / 2;
  uint ux1 = (x1 + 1) / 2, uy1 = (y1 + 1) / 2;
  for (uint y = uy0; y < uy1; y++) {
    uint uxe = min(ux0 + ((ux1 - ux0) & ~1u), ux1);
    for (uint x = ux0; x < uxe; x++) {
      float2 auv = aUV.read(uint2(x, y)).rg, buv = bUV.read(uint2(x, y)).rg;
      d0 |= as_type<uint>(auv.x) ^ as_type<uint>(buv.x);
      d1 |= as_type<uint>(auv.y) ^ as_type<uint>(buv.y);
    }
    for (uint x = uxe; x < ux1; x++) {
      float2 auv = aUV.read(uint2(x, y)).rg, buv = bUV.read(uint2(x, y)).rg;
      d2 |= as_type<uint>(auv.x) ^ as_type<uint>(buv.x);
      d3 |= as_type<uint>(auv.y) ^ as_type<uint>(buv.y);
    }
  }
  out[t] = (d0 | d1 | d2 | d3) ? 1u : 0u;
}

// Benchmark-only candidate scan. Production sender keeps tileDiff.
kernel void tileDiffMasked(texture2d<float, access::read> aY [[texture(0)]],
                     texture2d<float, access::read> aUV [[texture(1)]],
                     texture2d<float, access::read> bY [[texture(2)]],
                     texture2d<float, access::read> bUV [[texture(3)]],
                     device uint *out [[buffer(0)]],
                     constant Params &p [[buffer(1)]],
                     constant uchar *candidate [[buffer(2)]],
                     uint t [[thread_position_in_grid]]) {
  uint BW = (p.width + 15) / 16, BH = (p.height + 15) / 16;
  if (t >= BW * BH) return;
  uint tiles=((p.width+255)/256)*((p.height+255)/256);
  if(out[BW*BH]*10>tiles*7){out[t]=1;return;}
  uint bx = t % BW, by = t / BW;
  if (!candidate[(by/16)*((p.width+255)/256)+(bx/16)]) { out[t]=0; return; }
  uint x0 = bx * 16, y0 = by * 16;
  uint x1 = min(x0 + 16u, p.width), y1 = min(y0 + 16u, p.height);
  uint d0 = 0, d1 = 0, d2 = 0, d3 = 0;
  for (uint y = y0; y < y1; y++) {
    uint xe = min(x0 + ((x1 - x0) & ~3u), x1);
    for (uint x = x0; x < xe; x += 4) {
      d0 |= as_type<uint>(aY.read(uint2(x, y)).r) ^ as_type<uint>(bY.read(uint2(x, y)).r);
      d1 |= as_type<uint>(aY.read(uint2(x + 1, y)).r) ^ as_type<uint>(bY.read(uint2(x + 1, y)).r);
      d2 |= as_type<uint>(aY.read(uint2(x + 2, y)).r) ^ as_type<uint>(bY.read(uint2(x + 2, y)).r);
      d3 |= as_type<uint>(aY.read(uint2(x + 3, y)).r) ^ as_type<uint>(bY.read(uint2(x + 3, y)).r);
    }
    for (uint x = xe; x < x1; x++)
      d0 |= as_type<uint>(aY.read(uint2(x, y)).r) ^ as_type<uint>(bY.read(uint2(x, y)).r);
  }
  uint ux0 = x0 / 2, uy0 = y0 / 2;
  uint ux1 = (x1 + 1) / 2, uy1 = (y1 + 1) / 2;
  for (uint y = uy0; y < uy1; y++) {
    uint uxe = min(ux0 + ((ux1 - ux0) & ~1u), ux1);
    for (uint x = ux0; x < uxe; x++) {
      float2 auv = aUV.read(uint2(x, y)).rg, buv = bUV.read(uint2(x, y)).rg;
      d0 |= as_type<uint>(auv.x) ^ as_type<uint>(buv.x);
      d1 |= as_type<uint>(auv.y) ^ as_type<uint>(buv.y);
    }
    for (uint x = uxe; x < ux1; x++) {
      float2 auv = aUV.read(uint2(x, y)).rg, buv = bUV.read(uint2(x, y)).rg;
      d2 |= as_type<uint>(auv.x) ^ as_type<uint>(buv.x);
      d3 |= as_type<uint>(auv.y) ^ as_type<uint>(buv.y);
    }
  }
  out[t] = (d0 | d1 | d2 | d3) ? 1u : 0u;
}

kernel void markerProbe(texture2d<float, access::read> y [[texture(0)]],
                        device uint *out [[buffer(0)]],
                        constant Params &p [[buffer(1)]],
                        uint i [[thread_position_in_grid]]) {
  if (i == 0) {
    uint frame = 0;
    for (uint bit = 0; bit < 16; bit++)
      if (y.read(uint2(108 + bit * 16, p.height / 2 + 16)).r > .5)
        frame |= 1 << bit;
    out[0] = frame;
  }
  if (i < 1024 && p.width >= 1536)
    out[i + 1] = uint(round(y.read(uint2(512 + i, p.height / 2 - 80)).r *
                            (p.bits == 10 ? 65535. / 64. : 255.)));
}

kernel void tileDenseProbe(texture2d<float, access::read> aY [[texture(0)]],
 texture2d<float, access::read> aUV [[texture(1)]],
 texture2d<float, access::read> bY [[texture(2)]],
 texture2d<float, access::read> bUV [[texture(3)]],
 device atomic_uint *count [[buffer(0)]], constant Params &p [[buffer(1)]],
 uint t [[thread_position_in_grid]]) {
 uint cols=(p.width+255)/256,rows=(p.height+255)/256;
 if(t>=cols*rows)return;
 uint2 pos=uint2((t%cols)*256,(t/cols)*256);
 bool changed=aY.read(pos).r!=bY.read(pos).r || any(aUV.read(pos/2).rg!=bUV.read(pos/2).rg);
 if(changed)atomic_fetch_add_explicit(count,1u,memory_order_relaxed);
}
