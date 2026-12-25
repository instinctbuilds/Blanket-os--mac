/* BOVM.h - Blanket OS guest host: Hypervisor.framework virtual machine.
 *
 * The constants in BOVM.m are the boot contract this app shares with the
 * Blanket OS image. They are fixed by the image's ABI, not by this app: change
 * one and the image either refuses the boot or draws in the wrong place.
 */
#import <Foundation/Foundation.h>

extern NSString *const BOVMErrorDomain;

typedef NS_ENUM(NSInteger, BOVMError) {
    BOVMErrorImageMissing = 1,
    BOVMErrorImageTooSmall,
    BOVMErrorImageMagic,
    BOVMErrorImageVersion,
    BOVMErrorImageHeaderBytes,
    BOVMErrorImageFileBytes,
    BOVMErrorImageLoadGPA,
    BOVMErrorImageArchitecture,
    BOVMErrorImageReserved,
    BOVMErrorImageMemoryBytes,
    BOVMErrorImageEntry,
    BOVMErrorMemoryAlloc,
    BOVMErrorVMCreate,
    BOVMErrorVMMap,
    BOVMErrorVCPUCreate,
    BOVMErrorVCPURegister,
    BOVMErrorStoreFile,
};

/* Host log path: ~/Library/Logs/BlanketOS-host.log
 * Guest console path: ~/Library/Logs/BlanketOS-guest.log */
NSString *BOHostLogPath(void);
NSString *BOGuestLogPath(void);
void BOLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

@interface BOVM : NSObject

@property (nonatomic, readonly) uint32_t width;
@property (nonatomic, readonly) uint32_t height;
@property (nonatomic, readonly) NSString *imagePath;
@property (nonatomic, readonly) NSString *imageSHA256;
@property (nonatomic, readonly) uint64_t imageMemoryBytes;
@property (nonatomic, readonly) uint64_t imageEntryPC;

/* Called on the main thread when a fresh framebuffer snapshot is available. */
@property (nonatomic, copy) void (^frameHandler)(void);
/* Called on the main thread once if the guest stops on its own. */
@property (nonatomic, copy) void (^stopHandler)(NSString *reason);

- (instancetype)initWithImagePath:(NSString *)path error:(NSError **)error;

/* Creates the VM, maps RAM, loads the image, authors the boot block and the
 * initial EL1 state. Returns NO with *error on any refusal. */
- (BOOL)startWithError:(NSError **)error;

/* Blocking run loop; call on a thread of its own. Returns when the guest stops
 * or requestStop is called. */
- (void)runUntilStopped;
- (void)requestStop;

- (BOOL)guestReady;
- (void)copyFramebufferInto:(uint8_t *)destination;
- (NSString *)consoleText;

/* One plain-words line, updated once a second while the VM runs, saying what
 * the host can see of the guest: whether the CPU ever executed, where it is,
 * and how many times the vCPU has come back. It exists so that a window with
 * nothing drawn in it can say why instead of being black. */
- (NSString *)diagnosticText;

/* What the host knows right now, without waiting for a reading: whether the run
 * loop is still going, how many times the vCPU has come back and why, and the
 * last exit in words. A guest that finished in under a second used to leave the
 * window saying the host had not taken its first reading, which accused the
 * host of the guest's stopping. */
- (NSString *)runStateText;

/* The last n bytes the guest printed, as hex. A console full of one repeated
 * byte is unreadable as text and unambiguous as hex. */
- (NSString *)consoleHexTail:(NSUInteger)n;

/* The first thirty-two vCPU exits, one per line, each naming its cause: an HVC
 * and its number, or an exception and its syndrome. */
- (NSString *)firstExitsText;

/* Input. These are queued on the caller's thread and published to the shared
 * ring only while the vCPU is stopped. */
- (void)postPointerX:(int32_t)x y:(int32_t)y;
- (void)postKey:(uint16_t)code pressed:(BOOL)pressed;
- (void)postButton:(uint16_t)code pressed:(BOOL)pressed;

@end
