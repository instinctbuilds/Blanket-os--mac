/* BOAppUpdate.h - replacing the whole app, not just the OS image.
 *
 * The Update button has always updated the guest image. This is the other half:
 * a newer build of the app itself, downloaded, checked, and swapped in by a
 * separate process so that a bad download cannot leave a Mac with an app that
 * will not open.
 *
 * The build number compared against the manifest is compiled into the binary by
 * build-app.sh, not read from a file beside it.
 */
#import <Foundation/Foundation.h>

extern NSString *const BOAppUpdateErrorDomain;

/* Compiled in by the build. 0 and "unknown" when a local build passed neither. */
uint64_t BOAppBuildNumber(void);
NSString *BOAppBuildVersion(void);

/* Apply mode: this same executable, run as
 *   BlanketOS --apply-update <installed> <staged> <previous> <parent pid>
 * It waits for the parent to exit, swaps the bundles, launches the new one,
 * and puts the old one back if the new one does not start. */
BOOL BOAppUpdateIsApplyMode(int argc, const char *argv[]);
int BOAppUpdateRunApply(int argc, const char *argv[]);

/* The first thing main() does: before the window, before the VM, before
 * anything that can fail slowly. The apply process waits for this file and
 * rolls back if it does not appear. */
void BOAppUpdateWriteStartMarker(void);

/* What the last apply did, to be shown once on the next launch, or nil. */
NSString *BOAppUpdateTakeResultMessage(void);

@interface BOAppUpdate : NSObject

/* Checks, downloads, verifies, stages and hands over to the apply process.
 * completion(continueToImageCheck, message) is delivered on the main thread.
 * When an update is being applied the app terminates instead of completing. */
- (void)checkWithProgress:(void (^)(NSString *status))progress
               completion:(void (^)(BOOL continueToImageCheck, NSString *message))completion;

@end
