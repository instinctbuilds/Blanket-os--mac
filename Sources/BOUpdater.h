/* BOUpdater.h - in-app update check for the Blanket OS guest image.
 *
 * The manifest URL is read from UpdateConfig.plist inside the app bundle, so a
 * package can be re-pointed at a different manifest without a rebuild.
 */
#import <Foundation/Foundation.h>

extern NSString *const BOUpdaterErrorDomain;

typedef NS_ENUM(NSInteger, BOUpdaterError) {
    BOUpdaterErrorNoConfig = 1,
    BOUpdaterErrorBadURL,
    BOUpdaterErrorNetwork,
    BOUpdaterErrorHTTPStatus,
    BOUpdaterErrorBadManifest,
    BOUpdaterErrorNotAnImage,
    BOUpdaterErrorSizeMismatch,
    BOUpdaterErrorDigestMismatch,
    BOUpdaterErrorInstall,
};

@interface BOUpdater : NSObject

/* Where the app keeps a downloaded image and what it installed. */
+ (BOOL)hasInstalledImage;
/* YES only when this build was packaged with a manifest URL to check. */
+ (BOOL)hasManifestSource;
/* The manifest address from UpdateConfig.plist, or nil. */
+ (NSString *)manifestURLString;
+ (NSString *)supportDirectory;
+ (NSString *)installedImagePath;
+ (uint64_t)installedBuild;          /* from installed.json, else 0 */
+ (NSString *)installedDigest;       /* may be nil */

/* Runs the whole check off the calling thread's back: progress strings are
 * delivered on the main thread, then completion(ok, humanMessage). */
- (void)checkForUpdatesWithProgress:(void (^)(NSString *status))progress
                         completion:(void (^)(BOOL ok, NSString *message))completion;

/* THE IMAGE THAT WAS HERE BEFORE THE LAST UPDATE. An update keeps the old
 * image as blanket-os.ados.previous instead of deleting it, so a new image that
 * installs but does not boot can be undone from the window with one press.
 * Discarded once a frame has actually been drawn from the new one. */
+ (BOOL)hasPreviousImage;

/* Quit and reopen this app, the way the updater does after installing. */
- (void)relaunch;
+ (BOOL)restorePreviousImage:(NSError **)error;
+ (void)discardPreviousImage;

/* Install image bytes the user picked from disk. The digest is computed here if
 * none is passed. Build 0 means "unknown build", which the update check handles
 * by comparing digests instead of numbers. */
+ (BOOL)installImageData:(NSData *)data
                  digest:(NSString *)digest
                   build:(uint64_t)build
                 version:(NSString *)version
                   error:(NSError **)error;

@end
