/* BOVM.m - Blanket OS guest host on Hypervisor.framework.
 *
 * The guest is an ARM64 system image (magic ADOSARM1). The host owns
 * the RAM image, the canonical 256-byte boot block at 0x10000, the shared
 * 1024x640 framebuffer, the 256-event input ring, and the initial EL1 state.
 * Nothing here is Linux, QEMU, virtio or a third-party VM engine: this file is
 * the whole virtualization layer, on Apple's own Hypervisor.framework.
 */
#import "BOVM.h"

#import <Hypervisor/hv.h>
#import <Hypervisor/hv_vm.h>
#import <Hypervisor/hv_vcpu.h>
#import <Hypervisor/hv_vcpu_types.h>

#import <CommonCrypto/CommonDigest.h>
#import <mach/mach_time.h>
#import <stddef.h>
#import <stdlib.h>
#import <string.h>
#import <time.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>

NSString *const BOVMErrorDomain = @"BOVMErrorDomain";

/* ------------------------------------------------------------------ */
/* The boot contract: the addresses, sizes and formats the Blanket OS    */
/* image expects its host to provide. These are fixed by the image.      */
/* ------------------------------------------------------------------ */
static const uint64_t kBORamBytes            = 0x40000000ULL;
static const uint64_t kBOBootGPA             = 0x00010000ULL;
static const uint64_t kBOFramebufferGPA      = 0x02000000ULL;
static const uint32_t kBOFramebufferWidth    = 1024u;
static const uint32_t kBOFramebufferHeight   = 640u;
static const uint32_t kBOFramebufferStride   = 4096u;
static const uint64_t kBOFramebufferBytes    = 2621440ULL;
static const uint32_t kBOFramebufferBGRX32   = 1u;
static const uint64_t kBOInputControlGPA     = 0x00030000ULL;
static const uint64_t kBOInputEventsGPA      = 0x00031000ULL;
static const uint32_t kBOInputCapacity       = 256u;
static const uint32_t kBOEventBytes          = 8u;
static const uint32_t kBOInputActive         = 1u;
static const uint64_t kBOStackGPA            = 0x09000000ULL;
static const uint64_t kBOStackBytes          = 0x00010000ULL;
static const uint32_t kBOArchitecture        = 0xaa64u;
static const uint32_t kBOInitialPSTATE       = 0x3c5u;
static const uint64_t kBOKernelLoadGPA       = 0x08000000ULL;
static const uint64_t kBOMaxKernelBytes      = 0x01000000ULL;
static const uint32_t kBOImageHeaderBytes    = 64u;
static const uint32_t kBOImageABIVersion     = 1u;
static const uint64_t kBOImageArchTag        = 0xaa64ULL;
static const uint64_t kBORandomCap           = 0x00000001ULL;

/* The guest calls this host answers. */
static const uint16_t kBOHVCPutchar   = 0xad00u;
static const uint16_t kBOHVCYield     = 0xad01u;
static const uint16_t kBOHVCStop      = 0xad02u;
static const uint16_t kBOHVCGetRandom = 0xad03u;
static const uint16_t kBOHVCHandback  = 0xad04u;
static const uint16_t kBOHVCLoad      = 0xad05u;

/* Input event types. */
static const uint16_t kBOEvSyn      = 0u;
static const uint16_t kBOEvKey      = 1u;
static const uint16_t kBOEvAbs      = 3u;
static const uint16_t kBOAbsX       = 0u;
static const uint16_t kBOAbsY       = 1u;
static const uint16_t kBOButtonLeft = 0x110u;

/* ------------------------------------------------------------------ */
/* The store the guest is served from                                  */
/* ------------------------------------------------------------------ */
/* The guest's block layer asks the host for a mailbox BEFORE it looks for
 * hardware (src/ad_blk_sdhci.c: `if (ad_blk_host_probe()) { ...host... }` and the
 * SD controller is the else). With no mailbox it falls through to the ZynqMP SD
 * controller at 0xFF160000, which no Mac has, and its first register read aborts
 * the guest. So this app publishes the mailbox and serves it from a file - the
 * path the ABI was designed around, in its own words: "a page can be served by a
 * process outside the VM, which is what makes the rig proof and the Mac
 * implementation the same protocol".
 *
 * TWO 4 KiB PAGES at 0x00050000: the control page and the 512-byte data page at
 * +0x1000. One request outstanding at a time. The guest writes op, lba and
 * status, then seq with a barrier; the host performs the I/O, writes status and
 * the data, then echoes host_seq. Field offsets are the image's, from
 * include/ad_blk_host.h. */
/* THE DEVICE WINDOW THE GUEST MAPS AND THIS HOST DOES NOT HAVE.
 *
 * The kernel maps one 2 MiB block at 0xFF000000 as device memory (kernel.c, the
 * durable-store row) because that is where the ZynqMP SD controller lives in the
 * rig. A Mac has no such controller, and this app maps RAM only, so the guest's
 * first register read inside that window is a stage-2 fault that kills the boot
 * before the guest can run its own "no device here" check - ad_blk_sdhci.c reads
 * the version register and returns AD_BLK_NO_DEVICE on 0xFFFF or 0.
 *
 * So a data access inside this window is answered here: reads return all ones at
 * the access width, writes are ignored, and BOTH ARE COUNTED AND LOGGED. That is
 * the difference between an absent device and a working one - the guest sees the
 * same value a missing chip would drive, and the log says a device was emulated
 * rather than served. Nothing outside this window is treated this way: an
 * unmapped address anywhere else is still a fault and still stops the VM. */
static const uint64_t kBODeviceWindowGPA = 0xFF000000ULL;
static const uint64_t kBODeviceWindowEnd = 0x100000000ULL;

static const uint64_t kBOBlkHostGPA     = 0x00050000ULL;
static const uint64_t kBOBlkHostDataGPA = 0x00051000ULL;
static const uint32_t kBOBlkBlockBytes  = 512u;
static const uint32_t kBOBlkBlocks      = 65536u;   /* 32 MiB, a sparse file until the guest writes */
static const uint32_t kBOBlkVersion     = 1u;
static const uint32_t kBOBlkStatusOk    = 1u;
static const uint32_t kBOBlkStatusError = 2u;
static const uint32_t kBOBlkStatusRange = 3u;
static const uint32_t kBOBlkOpRead      = 0u;
static const uint32_t kBOBlkOpWrite     = 1u;
static const uint32_t kBOBlkOpFlush     = 2u;

typedef struct {
    char     magic[8];
    uint32_t version;
    uint32_t block_bytes;
    uint32_t capacity;
    uint32_t status;      /* host -> guest */
    uint64_t seq;         /* guest -> host */
    uint64_t host_seq;    /* host -> guest */
    uint32_t op;
    uint32_t lba;
    uint32_t requests;
    uint32_t errors;
    uint64_t service_ns;
    uint32_t flushes;
    uint32_t pad;
    uint32_t guest_state;
    uint32_t guest_saw;
} BOBlkHost;

_Static_assert(offsetof(BOBlkHost, version) == 0x08, "blk host version offset");
_Static_assert(offsetof(BOBlkHost, block_bytes) == 0x0C, "blk host block_bytes offset");
_Static_assert(offsetof(BOBlkHost, capacity) == 0x10, "blk host capacity offset");
_Static_assert(offsetof(BOBlkHost, status) == 0x14, "blk host status offset");
_Static_assert(offsetof(BOBlkHost, seq) == 0x18, "blk host seq offset");
_Static_assert(offsetof(BOBlkHost, host_seq) == 0x20, "blk host host_seq offset");
_Static_assert(offsetof(BOBlkHost, op) == 0x28, "blk host op offset");
_Static_assert(offsetof(BOBlkHost, lba) == 0x2C, "blk host lba offset");
_Static_assert(offsetof(BOBlkHost, guest_state) == 0x48, "blk host guest_state offset");
_Static_assert(sizeof(BOBlkHost) == 0x50, "blk host control page layout");

#pragma pack(push, 1)
typedef struct {
    uint8_t  magic[8];
    uint32_t version;
    uint32_t header_bytes;
    uint64_t file_bytes;
    uint64_t memory_bytes;
    uint64_t entry_offset;
    uint64_t load_gpa;
    uint64_t reserved[2];
} BOImageHeader;

typedef struct {
    uint8_t  magic[8];
    uint32_t version;
    uint32_t structure_bytes;
    uint64_t ram_bytes;
    uint64_t kernel_gpa;
    uint64_t kernel_memory_bytes;
    uint64_t entry_pc;
    uint64_t reserved_platform[2];
    uint64_t stack_gpa;
    uint64_t stack_bytes;
    uint64_t framebuffer_gpa;
    uint64_t framebuffer_bytes;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t pixel_format;
    uint64_t input_control_gpa;
    uint64_t input_events_gpa;
    uint32_t input_capacity;
    uint32_t input_event_bytes;
    uint64_t input_generation;
    uint32_t architecture;
    uint32_t initial_pstate;
    uint64_t reserved[13];
} BOBootInfo;

typedef struct {
    uint16_t type;
    uint16_t code;
    int32_t  value;
} BOEvent;

typedef struct {
    uint32_t producer;
    uint32_t consumer;
    uint64_t generation;
    uint32_t capacity;
    uint32_t event_bytes;
    uint32_t guest_ready;
    uint32_t host_status;
    uint64_t reserved[4];
} BOInputControl;
#pragma pack(pop)

/* Compile-time proof that the structures above are the ABI's sizes and that the
 * fields the guest's boot checks read sit at the offsets it asserts. If the
 * contract ever moves, this build stops here instead of booting a wrong block. */
_Static_assert(sizeof(BOImageHeader) == 64, "image header must be 64 bytes");
_Static_assert(sizeof(BOBootInfo) == 256, "boot info must be 256 bytes");
_Static_assert(offsetof(BOBootInfo, input_generation) == 136, "boot info input_generation offset");
_Static_assert(offsetof(BOBootInfo, architecture) == 144, "boot info architecture offset");
_Static_assert(sizeof(BOInputControl) == 64, "input control must be 64 bytes");
_Static_assert(offsetof(BOInputControl, guest_ready) == 24, "ring guest_ready offset");
_Static_assert(sizeof(BOEvent) == 8, "event must be 8 bytes");

/* ------------------------------------------------------------------ */
/* Logging                                                            */
/* ------------------------------------------------------------------ */
NSString *BOHostLogPath(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
    return [dir stringByAppendingPathComponent:@"BlanketOS-host.log"];
}
NSString *BOGuestLogPath(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
    return [dir stringByAppendingPathComponent:@"BlanketOS-guest.log"];
}

static void BOAppendToFile(NSString *path, NSString *line) {
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (data == nil) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:NULL];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:data attributes:nil];
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh == nil) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
    } @catch (NSException *e) {
        (void)e;
    }
    [fh closeFile];
}

void BOLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        [fmt setDateFormat:@"yyyy-MM-dd HH:mm:ss.SSS"];
    });
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [fmt stringFromDate:[NSDate date]], body];
    fputs([line UTF8String], stderr);
    BOAppendToFile(BOHostLogPath(), line);
}

@interface BOVM () {
    uint8_t *_ram;
    size_t   _ramSize;
    hv_vcpu_t _vcpu;
    hv_vcpu_exit_t *_exitInfo;
    BOOL _started;
    BOOL _stopRequested;
    BOOL _running;
    NSLock *_inputLock;
    NSLock *_frameLock;
    uint8_t *_snapshot;
    NSMutableData *_console;
    NSMutableArray *_pendingFrames; /* NSData each holding 1..n BOEvent */
    int32_t _pointerX;
    int32_t _pointerY;
    BOOL _pointerDirty;
    uint64_t _lastTickMach;
    NSString *_imagePath;
    NSString *_imageSHA256;
    uint64_t _imageMemoryBytes;
    uint64_t _imageEntryPC;
    uint32_t _generation;
    NSThread *_refreshThread;
    NSData  *_bodyData;
    NSUInteger _bodyBytes;
    /* The heartbeat: what the host can see of the guest once a second. */
    uint64_t _diagLastBeatMach;
    uint64_t _diagTick;
    uint64_t _diagExits;
    uint64_t _diagFirstPC;
    uint64_t _diagPrevPC;
    uint64_t _diagMoves;
    BOOL     _diagProbeLogged;
    BOOL     _diagPrevSeen;
    BOOL     _diagPCSeen;
    NSString *_diagText;
    /* Every vCPU exit, counted by what caused it. A fixed program counter with
     * a climbing exit count is a loop only if the exits are calls the guest
     * makes; if they are cancellations the CPU never ran at all. These counts
     * are the difference, and they are what the window reports. */
    uint64_t _hvcCount[8];
    uint64_t _hvcOther;
    uint64_t _cancelCount;
    uint64_t _excCount;
    uint64_t _pcWriteFail;
    uint64_t _pcAtHvc;
    uint64_t _pcPastHvc;
    uint64_t _pcUnclear;
    uint64_t _exitLogged;
    NSMutableArray *_exitTail;
    NSString *_lastExit;
    /* The guest console line being collected, byte by byte, until a terminator
     * arrives. Without this the log only captured a line when the guest
     * happened to send a bare CR before the LF. */
    NSMutableData *_guestLine;
    /* The guest's own stack pointer, read from the vCPU while it is stopped -
     * the same way the PC is read. On a stop it is the SP at the stop call, and
     * if a fault was nested it is the handler's stack, which is the difference
     * between a first fault and a second one taken inside the vector. */
    uint64_t _lastSP;
    uint64_t _lastTTBR0;
    /* The store the guest is served from. */
    int      _storeFD;
    uint64_t _blkRequests;
    uint64_t _blkErrors;
    uint64_t _blkFlushes;
    BOOL     _blkServing;
    NSString *_storePath;
    uint64_t _devReads;
    uint64_t _devWrites;
}
@end

@implementation BOVM

- (instancetype)initWithImagePath:(NSString *)path error:(NSError **)error {
    self = [super init];
    if (self == nil) return nil;
    _width = kBOFramebufferWidth;
    _height = kBOFramebufferHeight;
    _imagePath = [path copy];
    _inputLock = [[NSLock alloc] init];
    _frameLock = [[NSLock alloc] init];
    _pendingFrames = [NSMutableArray array];
    _console = [[NSMutableData alloc] init];
    _generation = 1;
    if (![self loadImageWithError:error]) return nil;
    return self;
}

- (NSString *)imagePath { return _imagePath; }
- (NSString *)imageSHA256 { return _imageSHA256; }
- (uint64_t)imageMemoryBytes { return _imageMemoryBytes; }
- (uint64_t)imageEntryPC { return _imageEntryPC; }

- (BOOL)loadImageWithError:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfFile:_imagePath options:0 error:error];
    if (data == nil) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageMissing
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"No guest image at %@", _imagePath]}];
        return NO;
    }
    if (data.length < kBOImageHeaderBytes + 4) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageTooSmall
                                            userInfo:@{NSLocalizedDescriptionKey:@"Guest image is shorter than its header."}];
        return NO;
    }
    BOImageHeader h;
    memcpy(&h, data.bytes, sizeof(h));
    if (memcmp(h.magic, "ADOSARM1", 8) != 0) {
        char got[9];
        memcpy(got, h.magic, 8);
        got[8] = 0;
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageMagic
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image magic is '%s', not ADOSARM1. This is not an ARM64 Blanket OS image.", got]}];
        return NO;
    }
    if (h.version != kBOImageABIVersion) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageVersion
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image ABI version %u, expected %u.", h.version, kBOImageABIVersion]}];
        return NO;
    }
    if (h.header_bytes != kBOImageHeaderBytes) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageHeaderBytes
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image header_bytes %u, expected %u.", h.header_bytes, kBOImageHeaderBytes]}];
        return NO;
    }
    if (h.file_bytes != (uint64_t)data.length) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageFileBytes
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image says %llu bytes, file is %llu.", h.file_bytes, (unsigned long long)data.length]}];
        return NO;
    }
    if (h.load_gpa != kBOKernelLoadGPA) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageLoadGPA
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image load address 0x%llx, expected 0x%llx.", h.load_gpa, kBOKernelLoadGPA]}];
        return NO;
    }
    if (h.reserved[0] != kBOImageArchTag) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageArchitecture
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image architecture tag 0x%llx, expected 0x%llx.", h.reserved[0], kBOImageArchTag]}];
        return NO;
    }
    if (h.reserved[1] != 0) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageReserved
                                            userInfo:@{NSLocalizedDescriptionKey:@"Guest image header reserved[1] is not zero."}];
        return NO;
    }
    if (h.memory_bytes < h.file_bytes - kBOImageHeaderBytes ||
        h.memory_bytes > kBOMaxKernelBytes ||
        h.memory_bytes > kBORamBytes - kBOKernelLoadGPA) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageMemoryBytes
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image memory_bytes 0x%llx is outside the kernel window (max 0x%llx).", h.memory_bytes, kBOMaxKernelBytes]}];
        return NO;
    }
    if (h.entry_offset >= h.file_bytes - kBOImageHeaderBytes || (h.entry_offset % 4) != 0) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorImageEntry
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Guest image entry offset 0x%llx is not a 4-byte aligned offset inside the body.", h.entry_offset]}];
        return NO;
    }
    _imageMemoryBytes = h.memory_bytes;
    _imageEntryPC = h.load_gpa + h.entry_offset;

    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    _imageSHA256 = [hex copy];

    _bodyBytes = data.length - kBOImageHeaderBytes;
    _bodyData = [data subdataWithRange:NSMakeRange(kBOImageHeaderBytes, data.length - kBOImageHeaderBytes)];
    return YES;
}

+ (NSString *)storePath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = paths.count ? paths.firstObject
                                 : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    return [[base stringByAppendingPathComponent:@"Blanket OS"] stringByAppendingPathComponent:@"store.img"];
}

/* Publishes the mailbox and starts the thread that answers it. Called before the
 * vCPU runs, so the guest's probe finds the page already written.
 *
 * IF THE FILE CANNOT BE CREATED THE VM DOES NOT START. A mailbox with no file
 * behind it would answer every read with zeros - the guest would look alive and
 * do nothing, which is worse than refusing, and it is the same standard that
 * stops this app from mapping the SD controller it cannot emulate. */
- (BOOL)startBlockServerWithError:(NSError **)error {
    NSString *path = [[self class] storePath];
    NSString *dir = [path stringByDeletingLastPathComponent];
    NSError *fmError = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                   withIntermediateDirectories:YES attributes:nil error:&fmError]) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorStoreFile
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Could not create %@: %@", dir,
                                                    fmError.localizedDescription ?: @"unknown error"]}];
        return NO;
    }
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorStoreFile
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Could not open the store file %@: %s", path, strerror(errno)]}];
        return NO;
    }
    const off_t want = (off_t)kBOBlkBlocks * (off_t)kBOBlkBlockBytes;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < want) {
        if (ftruncate(fd, want) != 0) {
            if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorStoreFile
                                                userInfo:@{NSLocalizedDescriptionKey:
                                                    [NSString stringWithFormat:@"Could not size the store file %@ to %lld bytes: %s",
                                                        path, (long long)want, strerror(errno)]}];
            close(fd);
            return NO;
        }
    }
    _storeFD = fd;
    _storePath = path;

    BOBlkHost *c = (BOBlkHost *)(_ram + kBOBlkHostGPA);
    memset(c, 0, sizeof *c);
    memcpy(c->magic, "BLKHST01", 8);
    c->version = kBOBlkVersion;
    c->block_bytes = kBOBlkBlockBytes;
    c->capacity = kBOBlkBlocks;
    c->status = 0;
    __atomic_thread_fence(__ATOMIC_SEQ_CST);

    _blkServing = YES;
    NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(blockServerMain) object:nil];
    t.name = @"Blanket OS store";
    [t start];

    BOLog(@"store published at 0x%llx: %u blocks of %u bytes, file %@",
          kBOBlkHostGPA, kBOBlkBlocks, kBOBlkBlockBytes, path);
    return YES;
}

/* One request at a time, answered in place. The guest polls host_seq with a
 * bounded count, so a host that stops answering is the guest's timeout rather
 * than its hang - and every failure here is reported to the guest as a status,
 * never as silence. */
- (void)blockServerMain {
    @autoreleasepool {
        volatile BOBlkHost *c = (volatile BOBlkHost *)(_ram + kBOBlkHostGPA);
        uint8_t *data = _ram + kBOBlkHostDataGPA;
        while (!_stopRequested) {
            uint64_t seq = c->seq;
            if (seq == c->host_seq) { usleep(200); continue; }
            __atomic_thread_fence(__ATOMIC_SEQ_CST);
            uint32_t op = c->op;
            uint32_t lba = c->lba;
            uint32_t status = kBOBlkStatusError;
            if (op == kBOBlkOpRead || op == kBOBlkOpWrite) {
                if (lba >= kBOBlkBlocks) {
                    status = kBOBlkStatusRange;
                } else {
                    off_t off = (off_t)lba * (off_t)kBOBlkBlockBytes;
                    ssize_t n = (op == kBOBlkOpRead)
                        ? pread(_storeFD, data, kBOBlkBlockBytes, off)
                        : pwrite(_storeFD, data, kBOBlkBlockBytes, off);
                    if (n == (ssize_t)kBOBlkBlockBytes) status = kBOBlkStatusOk;
                }
            } else if (op == kBOBlkOpFlush) {
                if (fsync(_storeFD) == 0) { status = kBOBlkStatusOk; _blkFlushes++; }
            }
            _blkRequests++;
            if (status != kBOBlkStatusOk) {
                _blkErrors++;
                BOLog(@"store request failed: op=%u lba=%u status=%u", op, lba, status);
            }
            c->status = status;
            __atomic_thread_fence(__ATOMIC_SEQ_CST);
            c->host_seq = seq;
            c->requests = (uint32_t)_blkRequests;
            c->errors = (uint32_t)_blkErrors;
            c->flushes = (uint32_t)_blkFlushes;
        }
        _blkServing = NO;
    }
}

- (BOOL)startWithError:(NSError **)error {
    if (_started) return YES;

    _ramSize = (size_t)kBORamBytes;
    _ram = mmap(NULL, _ramSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (_ram == MAP_FAILED || _ram == NULL) {
        _ram = NULL;
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorMemoryAlloc
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"Could not reserve %llu MiB of guest RAM.", kBORamBytes / (1024ULL * 1024ULL)]}];
        return NO;
    }

    /* Image body at 0x08000000; everything up to memory_bytes is BSS and must read zero. */
    memcpy(_ram + kBOKernelLoadGPA, _bodyData.bytes, (size_t)_bodyBytes);
    memset(_ram + kBOKernelLoadGPA + _bodyBytes, 0, (size_t)(_imageMemoryBytes - _bodyBytes));

    [self authorBootBlock];
    [self authorInputRing];
    if (![self startBlockServerWithError:error]) return NO;

    _snapshot = calloc(1, (size_t)kBOFramebufferStride * kBOFramebufferHeight);
    if (_snapshot == NULL) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorMemoryAlloc
                                            userInfo:@{NSLocalizedDescriptionKey:@"Could not allocate the framebuffer snapshot."}];
        return NO;
    }

    /* hv_vm_options_t is a bit field and 0 is the default set: no options. The
     * named constant HV_VM_DEFAULT is not visible in the public SDK headers. */
    hv_return_t r = hv_vm_create(0);
    if (r != HV_SUCCESS) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorVMCreate
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"hv_vm_create failed with 0x%x. The app is not signed with com.apple.security.hypervisor, or this Mac cannot host a virtual machine.", (unsigned)r]}];
        return NO;
    }
    r = hv_vm_map(_ram, 0, _ramSize, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC);
    if (r != HV_SUCCESS) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorVMMap
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"hv_vm_map of %zu bytes at IPA 0 failed with 0x%x.", _ramSize, (unsigned)r]}];
        return NO;
    }
    r = hv_vcpu_create(&_vcpu, &_exitInfo, NULL);
    if (r != HV_SUCCESS) {
        if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorVCPUCreate
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"hv_vcpu_create failed with 0x%x.", (unsigned)r]}];
        return NO;
    }
    if (![self authorInitialEL1State:error]) return NO;

    _started = YES;
    BOLog(@"vm started: ram=%llu MiB image=%@ sha256=%@ entry=0x%llx kernel_memory=0x%llx",
          kBORamBytes / (1024ULL * 1024ULL), _imagePath.lastPathComponent, _imageSHA256,
          _imageEntryPC, _imageMemoryBytes);
    return YES;
}

/* The canonical 256-byte boot block at GPA 0x10000. Every field below is
 * checked by the guest at boot; a wrong one stops it before it can draw
 * anything, which looks like a black window and nothing else. */
- (void)authorBootBlock {
    BOBootInfo b;
    memset(&b, 0, sizeof(b));
    memcpy(b.magic, "ADOSARMB", 8);
    b.version = 1;
    b.structure_bytes = 256;
    b.ram_bytes = kBORamBytes;
    b.kernel_gpa = kBOKernelLoadGPA;
    b.kernel_memory_bytes = _imageMemoryBytes;
    b.entry_pc = _imageEntryPC;
    b.reserved_platform[0] = 0;
    b.reserved_platform[1] = 0;
    b.stack_gpa = kBOStackGPA;
    b.stack_bytes = kBOStackBytes;
    b.framebuffer_gpa = kBOFramebufferGPA;
    b.framebuffer_bytes = kBOFramebufferBytes;
    b.width = kBOFramebufferWidth;
    b.height = kBOFramebufferHeight;
    b.stride = kBOFramebufferStride;
    b.pixel_format = kBOFramebufferBGRX32;
    b.input_control_gpa = kBOInputControlGPA;
    b.input_events_gpa = kBOInputEventsGPA;
    b.input_capacity = kBOInputCapacity;
    b.input_event_bytes = kBOEventBytes;
    b.input_generation = _generation;
    b.architecture = kBOArchitecture;
    b.initial_pstate = kBOInitialPSTATE;
    /* reserved[0] bit 0: the host answers HVC 0xad03. Bits 1..4 stay clear: we
     * offer no app load and ask for no trace, so the console is a plain boot. */
    b.reserved[0] = kBORandomCap;
    /* reserved[1]: wall clock at boot, ns since the Unix epoch. 0 would declare
     * a clockless machine, and some guest builds refuse to run on one. */
    b.reserved[1] = (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000000000.0);
    for (int i = 2; i < 13; i++) b.reserved[i] = 0;
    memcpy(_ram + kBOBootGPA, &b, sizeof(b));
}

/* The shared input ring's control page. The host sets generation>=1 and zeroes
 * the ring, indices and guest_ready at a fresh start; the guest refuses the
 * boot unless host_status says the ring is active. */
- (void)authorInputRing {
    BOInputControl *c = (BOInputControl *)(_ram + kBOInputControlGPA);
    memset(c, 0, sizeof(*c));
    memset(_ram + kBOInputEventsGPA, 0, (size_t)kBOInputCapacity * kBOEventBytes);
    c->producer = 0;
    c->consumer = 0;
    c->generation = _generation;
    c->capacity = kBOInputCapacity;
    c->event_bytes = kBOEventBytes;
    c->guest_ready = 0;
    c->host_status = kBOInputActive;
}

/* Initial CPU state the image expects: EL1h, PSTATE 0x3c5,
 * PC = load+entry, SP_EL1 = stack top, X0 = boot GPA, X1..X30 zero,
 * SCTLR_EL1 M/C/I off with the RES1 bits the CPU reports preserved. */
- (BOOL)authorInitialEL1State:(NSError **)error {
    hv_return_t r;
    uint64_t pc = _imageEntryPC;
    uint64_t cpsr = kBOInitialPSTATE;

    r = hv_vcpu_set_reg(_vcpu, HV_REG_PC, pc);
    if (r != HV_SUCCESS) goto regfail;
    r = hv_vcpu_set_reg(_vcpu, HV_REG_CPSR, cpsr);
    if (r != HV_SUCCESS) goto regfail;
    for (uint32_t i = 0; i <= 30; i++) {
        uint64_t zero = 0;
        r = hv_vcpu_set_reg(_vcpu, (hv_reg_t)(HV_REG_X0 + i), zero);
        if (r != HV_SUCCESS) goto regfail;
    }
    {
        uint64_t boot = kBOBootGPA;
        r = hv_vcpu_set_reg(_vcpu, HV_REG_X0, boot);
        if (r != HV_SUCCESS) goto regfail;
    }
    r = hv_vcpu_set_sys_reg(_vcpu, HV_SYS_REG_SP_EL1, kBOStackGPA + kBOStackBytes);
    if (r != HV_SUCCESS) goto regfail;
    {
        /* MMU, data cache and instruction cache off, as the ABI's initial state
         * requires. A fresh vCPU already has them off, so a refused write here is
         * reported and survived rather than fatal: the log names it, and the
         * read-back below says what the guest will actually start with. */
        uint64_t sctlr = 0;
        r = hv_vcpu_get_sys_reg(_vcpu, HV_SYS_REG_SCTLR_EL1, &sctlr);
        if (r != HV_SUCCESS) {
            BOLog(@"warning: could not read SCTLR_EL1 (0x%x)", (unsigned)r);
        } else {
            sctlr &= ~((uint64_t)1u);        /* M: stage-1 MMU off */
            sctlr &= ~((uint64_t)(1u << 2)); /* C: data cache off */
            sctlr &= ~((uint64_t)(1u << 12));/* I: instruction cache off */
            hv_return_t wr = hv_vcpu_set_sys_reg(_vcpu, HV_SYS_REG_SCTLR_EL1, sctlr);
            if (wr != HV_SUCCESS) {
                BOLog(@"warning: SCTLR_EL1 write refused (0x%x); keeping the framework's reset value",
                      (unsigned)wr);
            }
            uint64_t back = 0;
            hv_vcpu_get_sys_reg(_vcpu, HV_SYS_REG_SCTLR_EL1, &back);
            BOLog(@"initial SCTLR_EL1 wrote=0x%llx reads=0x%llx (M=%llu C=%llu I=%llu) PC=0x%llx CPSR=0x%llx SP_EL1=0x%llx",
                  sctlr, back, back & 1u, (back >> 2) & 1u, (back >> 12) & 1u,
                  pc, cpsr, kBOStackGPA + kBOStackBytes);
        }
    }
    return YES;

regfail:
    if (error) *error = [NSError errorWithDomain:BOVMErrorDomain code:BOVMErrorVCPURegister
                                        userInfo:@{NSLocalizedDescriptionKey:
                                            [NSString stringWithFormat:@"Setting the initial CPU state failed with 0x%x.", (unsigned)r]}];
    return NO;
}

- (BOOL)guestReady {
    if (_ram == NULL) return NO;
    volatile BOInputControl *c = (volatile BOInputControl *)(_ram + kBOInputControlGPA);
    return c->guest_ready == 1u;
}

- (NSString *)diagnosticText {
    [_inputLock lock];
    NSString *s = [_diagText copy];
    [_inputLock unlock];
    return s ?: @"";
}

- (NSString *)firstExitsText {
    [_inputLock lock];
    NSArray *tail = [_exitTail copy];
    uint64_t total = _exitLogged;
    [_inputLock unlock];
    if (tail.count == 0) return @"";
    /* THE TAIL, NOT THE HEAD. The first thirty-two exits of a boot are its
     * first line of output; the reason it stopped is at the end, and a head
     * always shows the beginning however long the boot ran. */
    uint64_t first = total - (uint64_t)tail.count + 1;
    NSMutableString *out = [NSMutableString stringWithFormat:
        @"(the last %lu of %llu exits to the host)\n",
        (unsigned long)tail.count, (unsigned long long)total];
    for (NSUInteger i = 0; i < tail.count; i++) {
        [out appendFormat:@"#%llu %@\n", (unsigned long long)(first + i), tail[i]];
    }
    return out;
}

- (void)copyFramebufferInto:(uint8_t *)destination {
    if (_ram == NULL || destination == NULL) return;
    [_frameLock lock];
    if (_snapshot != NULL) memcpy(destination, _snapshot, (size_t)kBOFramebufferStride * kBOFramebufferHeight);
    [_frameLock unlock];
}

- (NSString *)consoleText {
    [_inputLock lock];
    NSString *s = [[NSString alloc] initWithData:_console encoding:NSUTF8StringEncoding];
    /* A guest that prints one non-ASCII byte used to turn the whole console
     * into an empty string, which reads exactly like a guest that printed
     * nothing. Latin-1 maps every byte to a character and never fails, so the
     * text is always there and the hex beside it says what the bytes are. */
    if (s == nil) s = [[NSString alloc] initWithData:_console encoding:NSISOLatin1StringEncoding];
    [_inputLock unlock];
    return s ?: @"";
}

- (NSString *)hexOfRamAt:(uint64_t)gpa length:(NSUInteger)n {
    if (_ram == NULL || gpa + n > _ramSize) return @"(outside the RAM this host mapped)";
    NSMutableString *s = [NSMutableString string];
    for (NSUInteger i = 0; i < n; i++) [s appendFormat:@"%02x", _ram[gpa + i]];
    return s;
}

- (NSString *)consoleHexTail:(NSUInteger)n {
    [_inputLock lock];
    NSUInteger len = _console.length;
    NSUInteger from = len > n ? len - n : 0;
    const uint8_t *b = _console.bytes;
    NSMutableString *s = [NSMutableString string];
    for (NSUInteger i = from; i < len; i++) [s appendFormat:@"%02x ", b[i]];
    [_inputLock unlock];
    return s;
}

- (void)snapshotFramebuffer {
    if (_ram == NULL || _snapshot == NULL) return;
    const uint8_t *fb = _ram + kBOFramebufferGPA;
    [_frameLock lock];
    memcpy(_snapshot, fb, (size_t)kBOFramebufferStride * kBOFramebufferHeight);
    [_frameLock unlock];
}

/* ------------------------------------------------------------------ */
/* Input queue                                                        */
/* ------------------------------------------------------------------ */
- (void)postPointerX:(int32_t)x y:(int32_t)y {
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x > (int32_t)kBOFramebufferWidth - 1) x = (int32_t)kBOFramebufferWidth - 1;
    if (y > (int32_t)kBOFramebufferHeight - 1) y = (int32_t)kBOFramebufferHeight - 1;
    [_inputLock lock];
    _pointerX = x;
    _pointerY = y;
    _pointerDirty = YES;
    [_inputLock unlock];
}

- (void)queueEventFrame:(const BOEvent *)events count:(NSUInteger)count {
    NSData *frame = [NSData dataWithBytes:events length:count * sizeof(BOEvent)];
    [_inputLock lock];
    [_pendingFrames addObject:frame];
    if (_pendingFrames.count > 256) [_pendingFrames removeObjectAtIndex:0];
    [_inputLock unlock];
}

- (void)postKey:(uint16_t)code pressed:(BOOL)pressed {
    BOEvent e[2];
    e[0].type = kBOEvKey;
    e[0].code = code;
    e[0].value = pressed ? 1 : 0;
    e[1].type = kBOEvSyn;
    e[1].code = 0;
    e[1].value = 0;
    [self queueEventFrame:e count:2];
}

- (void)postButton:(uint16_t)code pressed:(BOOL)pressed {
    /* A frame may not exceed 16 events. */
    [_inputLock lock];
    int32_t px = _pointerX, py = _pointerY;
    [_inputLock unlock];
    BOEvent f[4];
    f[0].type = kBOEvAbs;
    f[0].code = kBOAbsX;
    f[0].value = px;
    f[1].type = kBOEvAbs;
    f[1].code = kBOAbsY;
    f[1].value = py;
    f[2].type = kBOEvKey;
    f[2].code = code;
    f[2].value = pressed ? 1 : 0;
    f[3].type = kBOEvSyn;
    f[3].code = 0;
    f[3].value = 0;
    [self queueEventFrame:f count:4];
}

/* Publishes queued frames and the pointer position. Called only while the vCPU
 * is stopped, which is the ABI's rule for touching the ring. */
- (void)publishPendingInput {
    if (_ram == NULL) return;
    volatile BOInputControl *c = (volatile BOInputControl *)(_ram + kBOInputControlGPA);
    if (c->guest_ready != 1u) return;

    [_inputLock lock];
    NSArray *frames = [_pendingFrames copy];
    [_pendingFrames removeAllObjects];
    BOOL pointerDirty = _pointerDirty;
    int32_t px = _pointerX, py = _pointerY;
    _pointerDirty = NO;
    [_inputLock unlock];

    uint32_t producer = c->producer;
    uint32_t consumer = c->consumer;
    uint32_t used = producer - consumer;
    if (used > kBOInputCapacity) used = kBOInputCapacity;

    if (pointerDirty) {
        if (used + 3 <= kBOInputCapacity) {
            BOEvent ev[3];
            ev[0].type = kBOEvAbs; ev[0].code = kBOAbsX; ev[0].value = px;
            ev[1].type = kBOEvAbs; ev[1].code = kBOAbsY; ev[1].value = py;
            ev[2].type = kBOEvSyn; ev[2].code = 0;       ev[2].value = 0;
            uint8_t *ring = _ram + kBOInputEventsGPA;
            for (uint32_t i = 0; i < 3; i++) {
                uint32_t slot = (producer + i) % kBOInputCapacity;
                memcpy(ring + (size_t)slot * kBOEventBytes, &ev[i], kBOEventBytes);
            }
            producer += 3;
            used += 3;
        } else {
            [_inputLock lock]; _pointerDirty = YES; [_inputLock unlock];
        }
    }

    for (NSData *frame in frames) {
        NSUInteger count = frame.length / sizeof(BOEvent);
        if (count == 0 || count > 16) continue;
        if (used + count > kBOInputCapacity) {
            /* Backpressure: keep the frame for the next tick rather than
             * overwriting a slot the guest has not read. */
            [_inputLock lock];
            [_pendingFrames insertObject:frame atIndex:0];
            [_inputLock unlock];
            break;
        }
        const BOEvent *ev = (const BOEvent *)frame.bytes;
        uint8_t *ring = _ram + kBOInputEventsGPA;
        for (NSUInteger i = 0; i < count; i++) {
            uint32_t slot = (producer + (uint32_t)i) % kBOInputCapacity;
            memcpy(ring + (size_t)slot * kBOEventBytes, &ev[i], kBOEventBytes);
        }
        producer += (uint32_t)count;
        used += (uint32_t)count;
    }

    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    c->producer = producer; /* producer last: the guest sees whole frames only */
}

/* ------------------------------------------------------------------ */
/* Run loop                                                           */
/* ------------------------------------------------------------------ */
- (void)handleHVC:(uint16_t)imm yield:(BOOL *)outYield {
    uint64_t x0 = 0, x1 = 0;
    *outYield = NO;
    switch (imm) {
        case kBOHVCPutchar: {
            hv_vcpu_get_reg(_vcpu, HV_REG_X0, &x0);
            uint8_t ch = (uint8_t)(x0 & 0xffu);
            [_inputLock lock];
            /* Keep the END of a long console, not the beginning: a guest stuck
             * printing fills any fixed buffer, and the useful bytes are the
             * ones it is printing now. */
            if (_console.length >= 65536) [_console replaceBytesInRange:NSMakeRange(0, 32768) withBytes:NULL length:0];
            [_console appendBytes:&ch length:1];
            [_inputLock unlock];
            /* ONE COMPLETE LINE, THEN THE LOG. The old code looked for the last
             * newline in the whole console AFTER appending this one, so the text
             * it took was always empty and a guest line reached the log only
             * when a bare CR arrived first. That is why one boot's log carried
             * seventeen guest lines and the next carried none. */
            [_inputLock lock];
            if (_guestLine == nil) _guestLine = [NSMutableData data];
            NSString *complete = nil;
            if (ch == '\n' || ch == '\r') {
                if (_guestLine.length > 0) {
                    complete = [[NSString alloc] initWithData:_guestLine encoding:NSUTF8StringEncoding];
                    [_guestLine setLength:0];
                }
            } else {
                [_guestLine appendBytes:&ch length:1];
                if (_guestLine.length > 8192) [_guestLine setLength:0];
            }
            [_inputLock unlock];
            if (complete.length > 0) {
                /* THE HOST LOG CARRIES IT TOO, AS IT ARRIVES. These lines have reached the
                 * guest log since the line buffer went in, but the host log only ever saw
                 * them inside the "has not drawn anything yet" panel, which is written when
                 * the view is redrawn and its text has changed. A boot that never redrew
                 * logged the console nowhere, and the crash record was a photograph. Same
                 * line, same order, at the moment it arrives, whatever the window is doing. */
                BOAppendToFile(BOGuestLogPath(), [complete stringByAppendingString:@"\n"]);
                BOLog(@"guest: %@", complete);
            }
            break;
        }
        case kBOHVCYield:
            *outYield = YES;
            break;
        case kBOHVCStop:
            BOLog(@"guest requested stop (HVC 0xad02)");
            [self noteLastExit:@"the guest asked to stop (HVC 0xad02)"];
            _stopRequested = YES;
            break;
        case kBOHVCGetRandom: {
            hv_vcpu_get_reg(_vcpu, HV_REG_X0, &x0);
            hv_vcpu_get_reg(_vcpu, HV_REG_X1, &x1);
            if (x1 > 0 && x1 <= 4096 && x0 + x1 <= kBORamBytes) {
                arc4random_buf(_ram + x0, (size_t)x1);
                hv_vcpu_set_reg(_vcpu, HV_REG_X0, 0);
                hv_vcpu_set_reg(_vcpu, HV_REG_X1, x1);
            } else {
                BOLog(@"getrandom refused: gpa=0x%llx len=%llu", x0, x1);
                hv_vcpu_set_reg(_vcpu, HV_REG_X0, 1);
                hv_vcpu_set_reg(_vcpu, HV_REG_X1, 0);
            }
            break;
        }
        case kBOHVCHandback:
            BOLog(@"guest handed back (HVC 0xad04)");
            [self noteLastExit:@"the guest handed control back (HVC 0xad04)"];
            _stopRequested = YES;
            break;
        case kBOHVCLoad:
            /* No LOAD capability was advertised, so this is unexpected. Answer
             * ERR_NONE rather than leaving the guest waiting on a register. */
            BOLog(@"load requested but no load capability was advertised (HVC 0xad05)");
            hv_vcpu_set_reg(_vcpu, HV_REG_X0, 6);
            break;
        default:
            BOLog(@"unknown HVC 0x%04x", imm);
            break;
    }
}

- (void)hostTick {
    [self publishPendingInput];
    [self snapshotFramebuffer];
    if (_frameHandler) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.frameHandler) self.frameHandler();
        });
    }
    /* The guest polls and yields; keep the host loop near 60 Hz so an idle
     * Blanket OS does not spin a core flat out. */
    uint64_t now = mach_absolute_time();
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    if (_lastTickMach != 0) {
        uint64_t elapsedNs = (now - _lastTickMach) * tb.numer / tb.denom;
        const uint64_t targetNs = 16000000ULL; /* ~60 Hz */
        if (elapsedNs < targetNs) {
            uint64_t sleepNs = targetNs - elapsedNs;
            struct timespec ts;
            ts.tv_sec = (time_t)(sleepNs / 1000000000ULL);
            ts.tv_nsec = (long)(sleepNs % 1000000000ULL);
            nanosleep(&ts, NULL);
        }
    }
    _lastTickMach = mach_absolute_time();
    [self heartbeat];
}

/* ------------------------------------------------------------------ */
/* The one-second heartbeat                                           */
/* ------------------------------------------------------------------ */
/* A black window used to be the one failure this app could not describe: every
 * fault it knows about is a dialog, so a guest that never printed and never
 * faulted left nothing to read. This reads the guest's program counter once a
 * second while the vCPU is stopped, which separates the only two states that
 * can produce that window: the CPU never executed (the counter never moves
 * off the entry point) or it is executing and has not reached its first
 * print (the counter moves). */
- (void)heartbeat {
    if (_ram == NULL) return;
    uint64_t now = mach_absolute_time();
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    /* The first reading is taken at once, not one second later. A guest that
     * prints everything and stops inside that second is exactly the guest this
     * paragraph exists for, and it used to be the one guest it could not
     * describe. */
    if (_diagLastBeatMach != 0) {
        uint64_t elapsedNs = (now - _diagLastBeatMach) * tb.numer / tb.denom;
        if (elapsedNs < 1000000000ULL) return;
    }
    _diagLastBeatMach = now;
    _diagTick++;

    uint64_t pc = 0;
    hv_return_t r = hv_vcpu_get_reg(_vcpu, HV_REG_PC, &pc);
    BOOL ready = [self guestReady];
    if (r == HV_SUCCESS) {
        if (!_diagPCSeen) { _diagPCSeen = YES; _diagFirstPC = pc; }
        if (_diagPrevSeen && pc != _diagPrevPC) _diagMoves++;
        _diagPrevPC = pc;
        _diagPrevSeen = YES;
    }

    uint64_t hvcTotal = _hvcOther;
    for (int i = 0; i < 8; i++) hvcTotal += _hvcCount[i];
    double perSecond = _diagTick > 0 ? (double)hvcTotal / (double)_diagTick : 0.0;

    NSString *words;
    if (r != HV_SUCCESS) {
        words = [NSString stringWithFormat:
            @"The host could not read the CPU's program counter (error 0x%x).", (unsigned)r];
    } else if (ready) {
        words = @"The guest is running.";
    } else if (_excCount > 0) {
        words = [NSString stringWithFormat:
            @"The CPU took %llu exception(s) to the host; the first are listed below and name the faulting instruction.",
            (unsigned long long)_excCount];
    } else if (hvcTotal == 0 && _cancelCount > 0) {
        words = [NSString stringWithFormat:
            @"The CPU is not executing: all %llu vCPU runs came back cancelled before an instruction retired. This is the host taking the CPU back too early, not the guest.",
            (unsigned long long)_cancelCount];
    } else if (_diagMoves == 0 && _diagTick >= 2) {
        words = [NSString stringWithFormat:
            @"The CPU is executing and coming back to the same instruction: every second the guest is at 0x%016llx with the vCPU stopped, and it has called the host %llu times, about %.0f a second. That is a loop, not a CPU that never started.",
            pc, (unsigned long long)hvcTotal, perSecond];
    } else if (_diagMoves == 0) {
        words = [NSString stringWithFormat:
            @"First reading taken: the CPU is at 0x%016llx. The next reading says whether it moves.", pc];
    } else {
        words = [NSString stringWithFormat:
            @"The CPU is running, but the guest has not drawn. It is at 0x%016llx and has moved %llu times in %llu seconds.",
            pc, (unsigned long long)_diagMoves, (unsigned long long)_diagTick];
    }

    /* The registers and the code around the program counter, read while the
     * vCPU is stopped. A guest that prints the same byte forever is standing on
     * an instruction that says why, and this is the only way to see it without
     * the image's symbol table. */
    NSString *probe = @"";
    if (_diagTick >= 2 && r == HV_SUCCESS) {
        uint64_t x0 = 0, x1 = 0, x2 = 0, x3 = 0;
        hv_vcpu_get_reg(_vcpu, HV_REG_X0, &x0);
        hv_vcpu_get_reg(_vcpu, HV_REG_X1, &x1);
        hv_vcpu_get_reg(_vcpu, HV_REG_X2, &x2);
        hv_vcpu_get_reg(_vcpu, HV_REG_X3, &x3);
        probe = [NSString stringWithFormat:
            @"\nregs x0=0x%016llx x1=0x%016llx x2=0x%016llx x3=0x%016llx"
             "\nRAM at the PC, 64 bytes: %@",
            x0, x1, x2, x3, [self hexOfRamAt:pc length:64]];
        if (!_diagProbeLogged) {
            _diagProbeLogged = YES;
            BOLog(@"probe %@", [probe stringByReplacingOccurrencesOfString:@"\n" withString:@" | "]);
        }
    }

    NSString *text = [NSString stringWithFormat:
        @"%@\nCPU pc=0x%016llx sp=0x%016llx ttbr0=0x%016llx (read live, vCPU stopped)  ready=%d  seconds=%llu  vCPU exits=%llu\n"
         "calls: putchar=%llu yield=%llu stop=%llu random=%llu handback=%llu load=%llu other=%llu\n"
         "store: requests=%llu errors=%llu flushes=%llu serving=%d file=%@\n"
         "absent devices: reads=%llu writes=%llu\n"
         "cancelled=%llu exceptions=%llu pc-writes-failed=%llu\n"
         "pc was AT the hvc %llu times, PAST it %llu times, unclear %llu times",
        words, pc, (unsigned long long)_lastSP, (unsigned long long)_lastTTBR0, ready ? 1 : 0,
        (unsigned long long)_diagTick, (unsigned long long)_diagExits,
        (unsigned long long)_hvcCount[0], (unsigned long long)_hvcCount[1],
        (unsigned long long)_hvcCount[2], (unsigned long long)_hvcCount[3],
        (unsigned long long)_hvcCount[4], (unsigned long long)_hvcCount[5],
        (unsigned long long)_hvcOther,
        (unsigned long long)_blkRequests, (unsigned long long)_blkErrors,
        (unsigned long long)_blkFlushes, _blkServing ? 1 : 0,
        _storePath.lastPathComponent ?: @"(none)",
        (unsigned long long)_devReads, (unsigned long long)_devWrites,
        (unsigned long long)_cancelCount, (unsigned long long)_excCount,
        (unsigned long long)_pcWriteFail,
        (unsigned long long)_pcAtHvc, (unsigned long long)_pcPastHvc,
        (unsigned long long)_pcUnclear];
    text = [text stringByAppendingString:probe];
    [_inputLock lock];
    _diagText = [text copy];
    [_inputLock unlock];
    BOLog(@"heartbeat %@", [text stringByReplacingOccurrencesOfString:@"\n" withString:@" | "]);
}

/* The guest may yield on its own after every frame; it is not obliged to. This
 * timer takes the vCPU back about 30 times a second so the window keeps up
 * whatever the guest does, without the guest's cooperation. */
- (void)refreshThreadMain {
    @autoreleasepool {
        while (!_stopRequested) {
            struct timespec ts;
            ts.tv_sec = 0;
            ts.tv_nsec = 33000000L;
            nanosleep(&ts, NULL);
            if (_stopRequested) break;
            hv_vcpus_exit(&_vcpu, 1);
        }
    }
}

/* WHICH SIDE OF THE HVC THE PROGRAM COUNTER IS ON.
 *
 * The framework does not say whether the PC reported for an HVC exit points AT
 * the instruction or PAST it, and the two answers differ by one instruction on
 * every call. That is not academic: a guest string loop compiles to
 *
 *     ldrb w0,[x2] ; hvc #0xad00 ; add w1,w1,#1 ; ... ; b.ne back
 *
 * and if the host advances a PC that the framework has already advanced, the
 * instruction it skips is the loop's own increment. The guest then prints the
 * first byte of the string forever, never reaches the NUL, and looks exactly
 * like a guest with an unterminated buffer.
 *
 * Guest RAM is mapped, so this is answerable rather than assumable: read the
 * word at the reported PC and the word before it, and see which one is this
 * exact HVC. The counts below are printed, so the answer is on the record. */
- (uint32_t)insnAt:(uint64_t)gpa {
    if (_ram == NULL || gpa + 4 > _ramSize) return 0xffffffffu;
    uint32_t w = 0;
    memcpy(&w, _ram + gpa, 4);
    return w;
}

- (uint64_t)advanceForHVC:(uint16_t)imm reportedPC:(uint64_t)pc {
    const uint32_t hvc = 0xD4000002u | ((uint32_t)imm << 5);
    uint32_t at = [self insnAt:pc];
    uint32_t before = (pc >= 4) ? [self insnAt:pc - 4] : 0;
    if (at == hvc && before != hvc) { _pcAtHvc++; return 4; }      /* points at it: step over */
    if (before == hvc && at != hvc) { _pcPastHvc++; return 0; }    /* already past it: leave it */
    _pcUnclear++;
    return 4;
}

/* An absent device, answered the way a missing chip would answer: all ones on a
 * read, nothing on a write. Returns NO when it cannot be done honestly - an
 * instruction the syndrome does not describe (ISV=0) is not guessed at, and the
 * caller falls through to the fault report. */
- (BOOL)emulateAbsentDeviceWithISS:(uint32_t)iss address:(uint64_t)va pc:(uint64_t)pc {
    if (((iss >> 24) & 1u) == 0) {
        BOLog(@"device access at 0x%llx has no valid syndrome (ISV=0); not emulated", va);
        return NO;
    }
    uint32_t sas = (iss >> 22) & 3u;
    uint32_t srt = (iss >> 16) & 0x1fu;
    BOOL write = ((iss >> 6) & 1u) != 0;
    if (write) {
        _devWrites++;
        BOLog(@"device write at 0x%llx size=%u ignored: no device there", va, sas);
    } else {
        uint64_t ones = 0xFFFFFFFFFFFFFFFFULL;
        if (sas == 0) ones = 0xFFULL;
        else if (sas == 1) ones = 0xFFFFULL;
        else if (sas == 2) ones = 0xFFFFFFFFULL;
        _devReads++;
        hv_vcpu_set_reg(_vcpu, (hv_reg_t)(HV_REG_X0 + srt), ones);
        BOLog(@"device read at 0x%llx size=%u -> 0x%llx: no device there, answered as all ones", va, sas, ones);
    }
    hv_vcpu_set_reg(_vcpu, HV_REG_PC, pc + 4);
    return YES;
}

/* The first thirty-two exits, named one by one, and then a count of every
 * kind. A fault that repeats two million times is one reason repeated, so the
 * first few are worth more than the last million. */
- (void)noteExit:(NSString *)what {
    _exitLogged++;
    [_inputLock lock];
    if (_exitTail == nil) _exitTail = [NSMutableArray array];
    if (_exitTail.count >= 32) [_exitTail removeObjectAtIndex:0];
    [_exitTail addObject:what];
    _lastExit = [what copy];
    [_inputLock unlock];
    BOLog(@"exit %llu %@", (unsigned long long)_exitLogged, what);
}

- (void)noteLastExit:(NSString *)what {
    if (what == nil) return;
    [_inputLock lock];
    _lastExit = [what copy];
    [_inputLock unlock];
}

/* What the host can say without a reading: the loop's own state, every exit
 * counted by cause, and the last one in words. Always available, including
 * after the loop has left - which is the moment a reading cannot be taken any
 * more and the old panel went silent about the guest and blamed the host. */
- (NSString *)runStateText {
    [_inputLock lock];
    NSString *last = [_lastExit copy];
    [_inputLock unlock];
    uint64_t hvcTotal = _hvcOther;
    for (int i = 0; i < 8; i++) hvcTotal += _hvcCount[i];
    NSString *tail = last.length ? [@"   last exit: " stringByAppendingString:last] : @"";
    return [NSString stringWithFormat:
        @"run loop %@   vCPU exits=%llu   cancelled=%llu   exceptions=%llu   calls to the host=%llu   ready=%d   sp=0x%016llx   ttbr0=0x%016llx%@",
        _running ? @"running" : @"NOT RUNNING",
        (unsigned long long)_diagExits, (unsigned long long)_cancelCount,
        (unsigned long long)_excCount, (unsigned long long)hvcTotal,
        [self guestReady] ? 1 : 0, (unsigned long long)_lastSP,
        (unsigned long long)_lastTTBR0, tail];
}

- (void)countHVC:(uint16_t)imm {
    if (imm >= kBOHVCPutchar && imm <= kBOHVCLoad) _hvcCount[imm - kBOHVCPutchar]++;
    else _hvcOther++;
}

- (void)runUntilStopped {
    if (!_started) return;
    _exitTail = [NSMutableArray array];
    _running = YES;
    BOLog(@"vCPU run loop entered");
    {
        uint64_t pc0 = 0;
        if (hv_vcpu_get_reg(_vcpu, HV_REG_PC, &pc0) == HV_SUCCESS) {
            BOLog(@"initial guest PC=0x%llx (image entry from the header: 0x%llx)", pc0, _imageEntryPC);
        }
    }
    _refreshThread = [[NSThread alloc] initWithTarget:self selector:@selector(refreshThreadMain) object:nil];
    _refreshThread.name = @"Blanket OS display timer";
    [_refreshThread start];
    while (!_stopRequested) {
        hv_return_t r = hv_vcpu_run(_vcpu);
        _diagExits++;
        if (r != HV_SUCCESS) {
            BOLog(@"hv_vcpu_run failed with 0x%x", (unsigned)r);
            [self noteLastExit:[NSString stringWithFormat:@"hv_vcpu_run failed with 0x%x", (unsigned)r]];
            if (self.stopHandler) {
                NSString *why = [NSString stringWithFormat:@"hv_vcpu_run failed with 0x%x", (unsigned)r];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.stopHandler) self.stopHandler(why);
                });
            }
            break;
        }
        hv_vcpu_exit_t *e = _exitInfo;
        if (e->reason == HV_EXIT_REASON_EXCEPTION) {
            uint64_t esr = e->exception.syndrome;
            uint32_t ec = (uint32_t)((esr >> 26) & 0x3f);
            if (ec == 0x16) { /* HVC64 */
                uint16_t imm = (uint16_t)(esr & 0xffff);
                BOOL yielded = NO;
                [self countHVC:imm];
                [self handleHVC:imm yield:&yielded];
                uint64_t pc = 0;
                hv_return_t gr = hv_vcpu_get_reg(_vcpu, HV_REG_PC, &pc);
                uint64_t sp = 0, ttbr0 = 0;
                if (hv_vcpu_get_sys_reg(_vcpu, HV_SYS_REG_SP_EL1, &sp) == HV_SUCCESS) _lastSP = sp;
                if (hv_vcpu_get_sys_reg(_vcpu, HV_SYS_REG_TTBR0_EL1, &ttbr0) == HV_SUCCESS) _lastTTBR0 = ttbr0;
                uint64_t adv = [self advanceForHVC:imm reportedPC:pc];
                hv_return_t sr = hv_vcpu_set_reg(_vcpu, HV_REG_PC, pc + adv);
                if (gr != HV_SUCCESS || sr != HV_SUCCESS) _pcWriteFail++;
                [self noteExit:[NSString stringWithFormat:
                    @"HVC 0x%04x pc=0x%016llx word@pc=%08x word@pc-4=%08x step=%llu advance=%s",
                    imm, pc, [self insnAt:pc], (pc >= 4) ? [self insnAt:pc - 4] : 0u,
                    (unsigned long long)adv,
                    (gr == HV_SUCCESS && sr == HV_SUCCESS) ? "ok" : "FAILED"]];
                if (yielded) [self hostTick];
            } else {
                uint64_t pc = 0;
                hv_vcpu_get_reg(_vcpu, HV_REG_PC, &pc);
                uint64_t sp = 0, ttbr0 = 0;
                if (hv_vcpu_get_sys_reg(_vcpu, HV_SYS_REG_SP_EL1, &sp) == HV_SUCCESS) _lastSP = sp;
                if (hv_vcpu_get_sys_reg(_vcpu, HV_SYS_REG_TTBR0_EL1, &ttbr0) == HV_SUCCESS) _lastTTBR0 = ttbr0;
                /* A data access to a device window this host does not implement:
                 * answer it as an absent device instead of stopping the guest. */
                if ((ec == 0x24 || ec == 0x25)) {
                    uint64_t va = e->exception.virtual_address;
                    if (va >= kBODeviceWindowGPA && va < kBODeviceWindowEnd &&
                        [self emulateAbsentDeviceWithISS:(uint32_t)(esr & 0x1FFFFFFu) address:va pc:pc]) {
                        continue;
                    }
                }
                _excCount++;
                [self noteExit:[NSString stringWithFormat:@"exception EC=0x%x ESR=0x%016llx pc=0x%016llx", ec, esr, pc]];
                NSString *why = [NSString stringWithFormat:
                    @"unexpected EL2 exception EC=0x%x ESR=0x%llx at PC=0x%llx", ec, esr, pc];
                BOLog(@"%@", why);
                if (self.stopHandler) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self.stopHandler) self.stopHandler(why);
                    });
                }
                break;
            }
        } else if (e->reason == HV_EXIT_REASON_CANCELED) {
            /* Either the display timer asked for the vCPU back so a frame could be
             * shown, or the app is shutting down. The guest's state is untouched
             * either way; it resumes on the next run. */
            _cancelCount++;
            if (_stopRequested) break;
            [self hostTick];
        } else {
            BOLog(@"unexpected vCPU exit reason %d", (int)e->reason);
            [self noteLastExit:[NSString stringWithFormat:@"the vCPU came back for an unexpected reason (%d)", (int)e->reason]];
            break;
        }
    }
    _running = NO;
    _stopRequested = YES;
    {
        /* A guest that stops mid-line still said something. */
        [_inputLock lock];
        NSString *tail = (_guestLine.length > 0)
            ? [[NSString alloc] initWithData:_guestLine encoding:NSUTF8StringEncoding] : nil;
        if (tail.length > 0) [_guestLine setLength:0];
        [_inputLock unlock];
        if (tail.length > 0) {
            BOAppendToFile(BOGuestLogPath(), [tail stringByAppendingString:@"\n"]);
            BOLog(@"guest (no terminator): %@", tail);
        }
    }
    [self snapshotFramebuffer];
    BOLog(@"vCPU run loop left");
    /* One last redraw. Without it the window keeps the picture from the last
     * tick, which is why a guest that printed its reason for stopping in the
     * final milliseconds showed a console ending on an earlier line. */
    if (_frameHandler) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.frameHandler) self.frameHandler();
        });
    }
}

- (void)requestStop {
    _stopRequested = YES;
    if (_started) hv_vcpus_exit(&_vcpu, 1);
}

- (void)dealloc {
    if (_started) {
        hv_vcpus_exit(&_vcpu, 1);
        hv_vcpu_destroy(_vcpu);
        hv_vm_destroy();
    }
    _stopRequested = YES;
    for (int i = 0; i < 100 && _blkServing; i++) usleep(2000);
    if (_storeFD > 0) { close(_storeFD); _storeFD = -1; }
    if (_snapshot != NULL) free(_snapshot);
    if (_ram != NULL && _ram != MAP_FAILED) munmap(_ram, _ramSize);
}

@end
