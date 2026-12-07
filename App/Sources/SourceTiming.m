#import "SourceTiming.h"
#include <stdatomic.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

enum { Slots = 4096, Magic = 0x494d4c54 };
typedef struct {
  _Atomic uint64_t sequence, submitNS, gpuEndNS;
} TimingSlot;
typedef struct {
  _Atomic uint32_t magic;
  uint32_t version;
  TimingSlot slots[Slots];
} TimingFile;

@implementation IMLSourceTiming {
  TimingFile *_file;
  NSString *_path;
  BOOL _writer;
  NSLock *_writerLock;
}
- (instancetype)initWithPath:(NSString *)path writer:(BOOL)writer {
  if (!(self = [super init])) return nil;
  int flags = writer ? O_RDWR | O_CREAT | O_EXCL : O_RDONLY;
  int fd = open(path.fileSystemRepresentation, flags | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (fd < 0) return nil;
  struct stat info;
  BOOL valid = !fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_uid == getuid();
  if (valid && writer) valid = !ftruncate(fd, sizeof(TimingFile));
  if (valid && !writer) valid = info.st_size == sizeof(TimingFile);
  void *memory = valid ? mmap(NULL, sizeof(TimingFile), writer ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, 0) : MAP_FAILED;
  close(fd);
  if (memory == MAP_FAILED) { if (writer) unlink(path.fileSystemRepresentation); return nil; }
  _file = memory; _writer = writer; _path = [path copy];
  if (writer) {
    _writerLock = [NSLock new];
    for (int i = 0; i < Slots; i++) {
      atomic_init(&_file->slots[i].sequence, 0);
      atomic_init(&_file->slots[i].submitNS, 0);
      atomic_init(&_file->slots[i].gpuEndNS, 0);
    }
    _file->version = 1;
    atomic_init(&_file->magic, 0);
    atomic_store_explicit(&_file->magic, Magic, memory_order_release);
  } else if (atomic_load_explicit(&_file->magic, memory_order_acquire) != Magic || _file->version != 1) {
    return nil;
  }
  return self;
}
- (void)submitted:(uint32_t)frame at:(double)time {
  if (!_writer || !frame || time <= 0) return;
  [_writerLock lock];
  TimingSlot *slot = &_file->slots[frame % Slots];
  atomic_store_explicit(&slot->sequence, 0, memory_order_seq_cst);
  atomic_store_explicit(&slot->gpuEndNS, 0, memory_order_seq_cst);
  atomic_store_explicit(&slot->submitNS, (uint64_t)(time * 1e9), memory_order_seq_cst);
  atomic_store_explicit(&slot->sequence, frame, memory_order_seq_cst);
  [_writerLock unlock];
}
- (void)completed:(uint32_t)frame at:(double)time {
  if (!_writer || time <= 0) return;
  [_writerLock lock];
  TimingSlot *slot = &_file->slots[frame % Slots];
  if (atomic_load_explicit(&slot->sequence, memory_order_seq_cst) == frame)
    atomic_store_explicit(&slot->gpuEndNS, (uint64_t)(time * 1e9), memory_order_seq_cst);
  [_writerLock unlock];
}
- (BOOL)read:(uint32_t)counter submit:(double *)submit gpuEnd:(double *)gpuEnd {
  TimingSlot *slot = &_file->slots[counter % Slots];
  uint64_t sequence = atomic_load_explicit(&slot->sequence, memory_order_seq_cst);
  if (!sequence || (sequence & 65535) != (counter & 65535)) return NO;
  uint64_t begin = atomic_load_explicit(&slot->submitNS, memory_order_seq_cst);
  uint64_t end = atomic_load_explicit(&slot->gpuEndNS, memory_order_seq_cst);
  if (atomic_load_explicit(&slot->sequence, memory_order_seq_cst) != sequence) return NO;
  *submit = begin / 1e9; *gpuEnd = end / 1e9;
  return begin > 0;
}
- (void)dealloc {
  if (_file) munmap(_file, sizeof(TimingFile));
  if (_writer && _path) unlink(_path.fileSystemRepresentation);
}
@end
