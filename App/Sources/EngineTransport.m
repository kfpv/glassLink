#import "EngineInternal.h"

int transfer(int fd, void *memory, size_t size, BOOL writing) {
  unsigned char *p = memory;
  while (size) {
    ssize_t n = writing ? send(fd, p, size, 0) : recv(fd, p, size, 0);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return -1;
    p += n;
    size -= n;
  }
  return 0;
}
static int flushVectors(int fd, struct iovec *vectors, size_t *count) {
  // Shared writev drain with partial-write adjustment. One syscall carries many
  // user pages (kernel scatter-gather) instead of one syscall per region.
  size_t first = 0;
  while (first < *count) {
    ssize_t n = writev(fd, vectors + first, (int)(*count - first));
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return -1;
    while (first < *count && (size_t)n >= vectors[first].iov_len) {
      n -= vectors[first].iov_len;
      first++;
    }
    if (first < *count && n) {
      vectors[first].iov_base = (uint8_t *)vectors[first].iov_base + n;
      vectors[first].iov_len -= n;
    }
  }
  *count = 0;
  return 0;
}
int transferGathered(int fd, struct iovec *vectors, int count) {
  size_t c = (size_t)count;
  return flushVectors(fd, vectors, &c);
}
int sendSurfaceGathered(int fd, CVPixelBufferRef pixel,
                               struct iovec *prefix, int prefixCount) {
  // Prefix vectors (header, length, tile bitmap) share the first writev with
  // payload rows: one syscall instead of a header send plus payload sends.
  // Chunked at IOV_MAX; only the first chunk carries the prefix. Row vectors
  // omit alignment padding, same as before.
  struct iovec vectors[1024];
  size_t count = 0;
  for (int i = 0; i < prefixCount && count < 1024; i++)
    vectors[count++] = prefix[i];
  for (int plane = 0; plane < 2; plane++) {
    uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane);
    size_t rows = CVPixelBufferGetHeightOfPlane(pixel, plane);
    size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane);
    size_t width = CVPixelBufferGetWidth(pixel);
    for (size_t row = 0; row < rows;) {
      size_t span = pitch == width ? rows - row : 1;
      vectors[count++] = (struct iovec){base + row * pitch, width * span};
      row += span;
      if (count == 1024 || (plane == 1 && row == rows)) {
        if (flushVectors(fd, vectors, &count))
          return -1;
      }
    }
  }
  return 0;
}
// Composite a v6 tile stream (bitmap + concatenated tile runs) into a frame
// with explicit plane strides. Strict: rejects short or trailing data.
BOOL compositeTiles(const uint8_t *stream, size_t length,
                           const uint8_t *map, NSUInteger tiles, NSInteger w,
                           NSInteger h, int bits, uint8_t *yBase,
                           size_t yStride, uint8_t *uvBase, size_t uvStride) {
  const uint8_t *p = stream, *end = stream + length;
  for (NSUInteger t = 0; t < tiles; t++) {
    if (!map[t])
      continue;
    size_t x0, yRow0, yRows, tileW, uvRow0, uvRows;
    deltaTileGeometry(t, w, h, &x0, &yRow0, &yRows, &tileW, &uvRow0, &uvRows);
    // Wire runs are packed: 1 byte/sample at 8-bit, 5 bytes/4 samples at 10.
    size_t destX = bits == 10 ? x0 / 4 * 5 : x0;
    size_t runLen = bits == 10 ? tileW / 4 * 5 : tileW;
    for (size_t r = 0; r < yRows; r++) {
      if ((size_t)(end - p) < runLen)
        return NO;
      memcpy(yBase + (yRow0 + r) * yStride + destX, p, runLen);
      p += runLen;
    }
    for (size_t r = 0; r < uvRows; r++) {
      if ((size_t)(end - p) < runLen)
        return NO;
      memcpy(uvBase + (uvRow0 + r) * uvStride + destX, p, runLen);
      p += runLen;
    }
  }
  return p == end;
}
// Gather changed tile runs from a packed frame into writev vectors.
int sendPlanesTilesGathered(int fd, struct iovec *prefix, int prefixCount,
                                   const uint8_t *base, size_t yStride,
                                   const uint8_t *uv, size_t uvStride, const uint8_t *map,
                                   NSUInteger tiles, NSInteger w, NSInteger h,
                                   int bits) {
  struct iovec vectors[1024];
  size_t count = 0;
  for (int i = 0; i < prefixCount && count < 1024; i++)
    vectors[count++] = prefix[i];
  for (NSUInteger t = 0; t < tiles; t++) {
    if (!map[t])
      continue;
    size_t x0, yRow0, yRows, tileW, uvRow0, uvRows;
    deltaTileGeometry(t, w, h, &x0, &yRow0, &yRows, &tileW, &uvRow0, &uvRows);
    size_t srcX = bits == 10 ? x0 / 4 * 5 : x0;
    size_t runLen = bits == 10 ? tileW / 4 * 5 : tileW;
    for (size_t r = 0; r < yRows; r++) {
      vectors[count++] = (struct iovec){
          (void *)(base + (yRow0 + r) * yStride + srcX), runLen};
      if (count == 1024) {
        if (flushVectors(fd, vectors, &count))
          return -1;
      }
    }
    for (size_t r = 0; r < uvRows; r++) {
      vectors[count++] = (struct iovec){
          (void *)(uv + (uvRow0 + r) * uvStride + srcX), runLen};
      if (count == 1024) {
        if (flushVectors(fd, vectors, &count))
          return -1;
      }
    }
  }
  return flushVectors(fd, vectors, &count);
}
size_t compactTiles(uint8_t *dest, const uint8_t *y, size_t yStride,
    const uint8_t *uv, size_t uvStride, const uint8_t *map,
    NSUInteger tiles, NSInteger w, NSInteger h, int bits) {
  size_t used = 0;
  for (NSUInteger t=0;t<tiles;t++) {
    if (!map[t]) continue;
    size_t x, row, rows, width, uvRow, uvRows;
    deltaTileGeometry(t,w,h,&x,&row,&rows,&width,&uvRow,&uvRows);
    size_t dx=bits==10?x/4*5:x, run=bits==10?width/4*5:width;
    for(size_t r=0;r<rows;r++) {memcpy(dest+used,y+(row+r)*yStride+dx,run);used+=run;}
    for(size_t r=0;r<uvRows;r++) {memcpy(dest+used,uv+(uvRow+r)*uvStride+dx,run);used+=run;}
  }
  return used;
}
int sendPackedTilesGathered(int fd, struct iovec *prefix, int count,
    const uint8_t *base, const uint8_t *map, NSUInteger tiles,
    NSInteger w, NSInteger h, int bits) {
  size_t stride = bits == 10 ? (size_t)w / 4 * 5 : (size_t)w;
  return sendPlanesTilesGathered(fd, prefix, count, base, stride,
      base + stride * h, stride, map, tiles, w, h, bits);
}
void socketOptions(int fd, int size) {
  int yes = 1;
  struct timeval timeout = {8, 0};
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof(size));
  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof(size));
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}
// A source-address bind alone is insufficient after a bridge link flap on macOS.
// Scope the socket to the matching local subnet, without changing global routes.
int bindNetwork(int fd, struct in_addr destination, NSString *requested) {
  unsigned index = 0;
  if (requested.length && ![requested isEqual:@"auto"]) {
    index = if_nametoindex(requested.UTF8String);
    if (!index) return -1;
  } else {
    struct ifaddrs *addresses = NULL;
    if (getifaddrs(&addresses)) return -1;
    int longest = -1;
    for (struct ifaddrs *a = addresses; a; a = a->ifa_next) {
      if (!a->ifa_addr || !a->ifa_netmask || a->ifa_addr->sa_family != AF_INET ||
          !(a->ifa_flags & IFF_UP)) continue;
      uint32_t local = ((struct sockaddr_in *)a->ifa_addr)->sin_addr.s_addr;
      uint32_t mask = ((struct sockaddr_in *)a->ifa_netmask)->sin_addr.s_addr;
      int prefix = __builtin_popcount(mask);
      if ((local & mask) == (destination.s_addr & mask) && prefix > longest) {
        longest = prefix;
        index = if_nametoindex(a->ifa_name);
      }
    }
    freeifaddrs(addresses);
  }
  if (index && setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, sizeof(index))) return -1;
  return (int)index;
}
BOOL socketAddress(NSString *text, NSInteger port, struct sockaddr_storage *storage, socklen_t *length) {
  memset(storage, 0, sizeof(*storage));
  if ([text containsString:@":"]) {
    NSArray *parts = [text componentsSeparatedByString:@"%"];
    struct sockaddr_in6 *a = (void *)storage;
    a->sin6_len = sizeof(*a); a->sin6_family = AF_INET6; a->sin6_port = htons(port);
    if (inet_pton(AF_INET6, [parts[0] UTF8String], &a->sin6_addr) != 1) return NO;
    if (parts.count == 2) a->sin6_scope_id = if_nametoindex([parts[1] UTF8String]);
    if (IN6_IS_ADDR_LINKLOCAL(&a->sin6_addr) && !a->sin6_scope_id) return NO;
    *length = sizeof(*a);
  } else {
    struct sockaddr_in *a = (void *)storage;
    a->sin_len = sizeof(*a); a->sin_family = AF_INET; a->sin_port = htons(port);
    if (inet_pton(AF_INET, text.UTF8String, &a->sin_addr) != 1) return NO;
    *length = sizeof(*a);
  }
  return YES;
}

static void writeSample(uint8_t *b, size_t index, int bits, uint32_t value) {
  if (bits == 8) {
    b[index] = value;
    return;
  }
  size_t offset = index / 4 * 5;
  uint64_t v = 0;
  for (int k = 0; k < 5; k++)
    v |= (uint64_t)b[offset + k] << (k * 8);
  unsigned shift = (index % 4) * 10;
  v = (v & ~((uint64_t)1023 << shift)) | ((uint64_t)value << shift);
  for (int k = 0; k < 5; k++)
    b[offset + k] = v >> (k * 8);
}
NSArray<NSData *> *makePatterns(IMLConfig *c, int count) {
  size_t bytes = frameBytes(c.width, c.height, c.bits);
  NSMutableArray<NSData *> *patterns = [NSMutableArray new];
  for (int k = 0; k < count; k++) {
    NSMutableData *d = [NSMutableData dataWithLength:bytes];
    uint8_t *out = d.mutableBytes;
    uint32_t random = 123456789u + k * 9473u;
    for (size_t i = 0; i < (size_t)(c.width * c.height * 3 / 2); i += 4) {
      uint32_t values[4];
      for (int j = 0; j < 4; j++) {
        random ^= random << 13;
        random ^= random >> 17;
        random ^= random << 5;
        values[j] = c.bits == 10 ? 64 + random % 877 : (c.fullRange ? random % 256 : 16 + random % 220);
      }
      if (c.bits == 8) {
        for (int j = 0; j < 4; j++)
          out[i + j] = values[j];
      } else {
        uint64_t v = (uint64_t)values[0] | (uint64_t)values[1] << 10 |
                     (uint64_t)values[2] << 20 | (uint64_t)values[3] << 30;
        for (int j = 0; j < 5; j++)
          out[i / 4 * 5 + j] = (v >> (j * 8)) & 255;
      }
    }
    if (c.width >= 1138)
      for (int y = (int)c.height / 2; y < (int)c.height / 2 + 32; y++)
        for (int x = 256; x < 1133; x++)
          writeSample(out, y * c.width + x, (int)c.bits,
                      c.bits == 10 ? 64 + x - 256 : (c.fullRange ? (x - 256) * 255 / 876 : 16 + (x - 256) * 219 / 876));
    if (c.width >= 1138)
      for (int y = (int)c.height / 4; y < (int)c.height / 4 + 16; y++)
        for (int x = 252; x < 1138; x++)
          writeSample(out, c.width * c.height + y * c.width + x, (int)c.bits,
                      c.bits == 10 ? 512 : 128);
    if (c.width >= 1536 && c.bits == 8) {
      for (int y = (int)c.height / 2; y < (int)c.height / 2 + 32; y++)
        for (int x = 1280; x < 1536; x++)
          writeSample(out, y * c.width + x, 8,
                      (k >> ((x - 1280) / 16)) & 1 ? (c.fullRange ? 255 : 235) : (c.fullRange ? 0 : 16));
      for (int y = (int)c.height / 4; y < (int)c.height / 4 + 16; y++)
        for (int x = 1280; x < 1536; x++)
          writeSample(out, c.width * c.height + y * c.width + x, 8, 128);
    }
    [patterns addObject:d];
  }
  return patterns;
}
