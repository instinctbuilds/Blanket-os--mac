/* BOAppUpdate.m - see BOAppUpdate.h.
 *
 * THE SHAPE, and why it is this shape: the app never replaces its own bundle
 * while it is running. It downloads a zip, checks it, unpacks it into a staging
 * folder, and then starts a copy of ITSELF - the old binary, already in memory
 * as a file - which waits for the app to exit, swaps the two bundles with two
 * renames on one volume, and launches the new one. If the new one does not write
 * its start marker, the apply process puts the old bundle back and launches it.
 *
 * The worst case that remains is the apply process being killed between the two
 * renames: the old app is then not at its path but still exists beside it as
 * "Blanket OS (previous).app", and it is launchable by double-click. Two
 * renames on one volume is the smallest window this can have without a helper
 * running as root, and this app will not install one.
 */
#import "BOAppUpdate.h"
#import "BOUpdater.h"
#import "BOVM.h"

#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <spawn.h>
#import <signal.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

extern char **environ;

NSString *const BOAppUpdateErrorDomain = @"BOAppUpdateErrorDomain";

#ifndef BLANKET_BUILD_NUMBER
#define BLANKET_BUILD_NUMBER 0
#endif
#ifndef BLANKET_BUILD_COMMIT
#define BLANKET_BUILD_COMMIT "unknown"
#endif

uint64_t BOAppBuildNumber(void) { return (uint64_t)(BLANKET_BUILD_NUMBER); }
NSString *BOAppBuildVersion(void) { return [NSString stringWithUTF8String:BLANKET_BUILD_COMMIT] ?: @"unknown"; }

static NSString *BOUpdateDirectory(void) {
    return [[BOUpdater supportDirectory] stringByAppendingPathComponent:@"update"];
}
static NSString *BOStartMarkerPath(void) {
    return [BOUpdateDirectory() stringByAppendingPathComponent:@"started.json"];
}
static NSString *BOResultPath(void) {
    return [BOUpdateDirectory() stringByAppendingPathComponent:@"last-result.json"];
}

static NSString *BOSHA256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *s = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", digest[i]];
    return s;
}

static NSString *BOSHA256OfFile(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    return d ? BOSHA256Hex(d) : nil;
}

static void BOWriteJSON(NSString *path, NSDictionary *object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    [data writeToFile:path atomically:YES];
}

void BOAppUpdateWriteStartMarker(void) {
    @autoreleasepool {
        BOWriteJSON(BOStartMarkerPath(), @{
            @"pid": @((long)getpid()),
            @"build": @(BOAppBuildNumber()),
            @"version": BOAppBuildVersion(),
            @"at": [[NSDate date] description],
        });
    }
}

NSString *BOAppUpdateTakeResultMessage(void) {
    NSString *path = BOResultPath();
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data == nil) return nil;
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![parsed isKindOfClass:[NSDictionary class]]) return nil;
    id ok = ((NSDictionary *)parsed)[@"ok"];
    if ([ok respondsToSelector:@selector(boolValue)] && [ok boolValue]) return nil;  /* success is silent */
    id message = ((NSDictionary *)parsed)[@"message"];
    return [message isKindOfClass:[NSString class]] ? (NSString *)message : nil;
}

BOOL BOAppUpdateIsApplyMode(int argc, const char *argv[]) {
    return argc >= 2 && strcmp(argv[1], "--apply-update") == 0;
}

static pid_t BOLaunchBundleExecutable(NSString *bundlePath) {
    NSString *exe = [bundlePath stringByAppendingPathComponent:@"Contents/MacOS/BlanketOS"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:exe]) return -1;
    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr) != 0) return -1;
    sigset_t defaults, mask;
    sigemptyset(&defaults);
    sigemptyset(&mask);
    posix_spawnattr_setsigdefault(&attr, &defaults);
    posix_spawnattr_setsigmask(&attr, &mask);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
    char *argv[2];
    argv[0] = (char *)exe.fileSystemRepresentation;
    argv[1] = NULL;
    pid_t pid = 0;
    int rc = posix_spawn(&pid, exe.fileSystemRepresentation, NULL, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    return rc == 0 ? pid : -1;
}

int BOAppUpdateRunApply(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 6) return 2;
        NSString *installed = [NSString stringWithUTF8String:argv[2]];
        NSString *staged    = [NSString stringWithUTF8String:argv[3]];
        NSString *previous  = [NSString stringWithUTF8String:argv[4]];
        pid_t parent = (pid_t)atoi(argv[5]);
        NSFileManager *fm = [NSFileManager defaultManager];

        /* Wait for the app that started us to go away. Bounded by the clock, not
         * by a count of sleeps: usleep(100ms) is a minimum, and on a busy machine
         * six hundred of them is not sixty seconds. The test that runs this on
         * every build found that out - it waited eighty-five. */
        time_t deadline = time(NULL) + 60;
        while (time(NULL) < deadline) {
            if (parent <= 0 || kill(parent, 0) != 0) break;
            usleep(100000);
        }
        usleep(300000);

        [fm removeItemAtPath:BOStartMarkerPath() error:NULL];
        [fm removeItemAtPath:previous error:NULL];

        if (![fm moveItemAtPath:installed toPath:previous error:NULL]) {
            BOWriteJSON(BOResultPath(), @{@"ok": @NO,
                @"message": @"I couldn't update. You're still on the old version."});
            BOLaunchBundleExecutable(installed);
            return 1;
        }
        if (![fm moveItemAtPath:staged toPath:installed error:NULL]) {
            /* The old bundle is the only app on disk at this point. Whether it
             * comes back is checked, not assumed: an unchecked restore here is
             * the one way this can leave him with no app and a message saying
             * the opposite. */
            if ([fm moveItemAtPath:previous toPath:installed error:NULL]) {
                BOWriteJSON(BOResultPath(), @{@"ok": @NO,
                    @"message": @"I couldn't finish updating, so I put the old one back."});
                BOLaunchBundleExecutable(installed);
            } else {
                BOWriteJSON(BOResultPath(), @{@"ok": @NO, @"message":
                    [NSString stringWithFormat:
                        @"I couldn't finish updating, and I couldn't put the old one back. It is still here: %@",
                        previous]});
            }
            return 1;
        }

        pid_t child = BOLaunchBundleExecutable(installed);
        BOOL started = NO;
        time_t startedBy = time(NULL) + 20;
        while (child > 0 && time(NULL) < startedBy) {
            usleep(100000);
            NSData *data = [NSData dataWithContentsOfFile:BOStartMarkerPath()];
            if (data != nil) {
                id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                if ([parsed isKindOfClass:[NSDictionary class]] &&
                    [((NSDictionary *)parsed)[@"pid"] intValue] == (int)child) {
                    started = YES;
                    break;
                }
            }
            if (kill(child, 0) != 0) break;   /* it exited without ever starting */
        }
        if (started) {
            [fm removeItemAtPath:BOStartMarkerPath() error:NULL];
            /* The new one is running, so the old copy is no longer the thing
             * that saves him - it is a second app in Applications that launches
             * an older build if he double-clicks it. Not before this point: up
             * to here it was the only bundle he had. */
            [fm removeItemAtPath:previous error:NULL];
            return 0;
        }

        /* The new one did not start. Put the old one back and say so. */
        if (child > 0) kill(child, SIGKILL);
        usleep(500000);
        NSString *failed = [installed stringByAppendingString:@".failed"];
        [fm removeItemAtPath:failed error:NULL];
        BOOL cleared = [fm moveItemAtPath:installed toPath:failed error:NULL];
        if (!cleared) cleared = [fm removeItemAtPath:installed error:NULL];
        BOOL restored = [fm moveItemAtPath:previous toPath:installed error:NULL];
        if (!restored) {
            BOWriteJSON(BOResultPath(), @{@"ok": @NO, @"message":
                [NSString stringWithFormat:
                    @"The new version wouldn't start and I couldn't put the old one back. It is still here: %@",
                    previous]});
            return 1;
        }
        if (!cleared) [fm removeItemAtPath:failed error:NULL];
        BOWriteJSON(BOResultPath(), @{@"ok": @NO,
            @"message": @"The new version wouldn't start, so I put the old one back."});
        BOLaunchBundleExecutable(installed);
        return 1;
    }
}

/* ------------------------------------------------------------------ */
/* The check                                                          */
/* ------------------------------------------------------------------ */

static NSData *BOHTTPGet(NSURL *url, NSTimeInterval timeout, NSError **error) {
    __block NSData *result = nil;
    __block NSError *failure = nil;
    __block NSInteger status = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = timeout;
    cfg.timeoutIntervalForResource = timeout;
    cfg.HTTPAdditionalHeaders = @{@"User-Agent": @"BlanketOS-Updater/2"};
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    NSURLSessionDataTask *task = [session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
        if (err != nil) {
            failure = err;
        } else {
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) status = ((NSHTTPURLResponse *)response).statusCode;
            result = data;
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 5.0) * NSEC_PER_SEC)));
    [session invalidateAndCancel];
    if (result == nil) {
        if (error) *error = failure ?: [NSError errorWithDomain:BOAppUpdateErrorDomain code:1
                                                       userInfo:@{NSLocalizedDescriptionKey: @"The download did not finish."}];
        return nil;
    }
    if (status != 0 && (status < 200 || status > 299)) {
        if (error) *error = [NSError errorWithDomain:BOAppUpdateErrorDomain code:(NSInteger)status
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                [NSString stringWithFormat:@"The server answered %ld.", (long)status]}];
        return nil;
    }
    return result;
}

@implementation BOAppUpdate

- (void)checkWithProgress:(void (^)(NSString *))progress
               completion:(void (^)(BOOL, NSString *))completion {
    void (^say)(NSString *) = ^(NSString *s) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (progress) progress(s); });
    };
    void (^finish)(BOOL, NSString *) = ^(BOOL cont, NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(cont, message); });
    };

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            /* WHERE WE ARE MATTERS BEFORE ANYTHING IS DOWNLOADED. An app running
             * from a mounted disk image cannot be replaced, and finding that out
             * after a 3.5 MB download would be rude. */
            NSURL *bundleURL = [[NSBundle mainBundle] bundleURL];
            NSString *installed = bundleURL.path;
            NSString *folder = [installed stringByDeletingLastPathComponent];
            if (installed.length == 0 || access([folder fileSystemRepresentation], W_OK) != 0) {
                finish(NO, @"I can't update from there. Drag Blanket OS to Applications first.");
                return;
            }

            NSString *manifestURLString = [BOUpdater manifestURLString];
            if (manifestURLString.length == 0) {
                finish(YES, @"This build has no update source.");
                return;
            }
            NSURL *manifestURL = [NSURL URLWithString:manifestURLString];
            if (manifestURL == nil) { finish(YES, @"This build's update address is not a URL."); return; }

            say(@"Checking for updates…");
            NSError *error = nil;
            NSData *manifestData = BOHTTPGet(manifestURL, 30.0, &error);
            if (manifestData == nil) {
                finish(YES, @"Couldn't check for a new version of the app.");
                return;
            }
            id parsed = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:NULL];
            if (![parsed isKindOfClass:[NSDictionary class]]) {
                finish(YES, @"Couldn't check for a new version of the app.");
                return;
            }
            NSDictionary *app = ((NSDictionary *)parsed)[@"app"];
            if (![app isKindOfClass:[NSDictionary class]]) {
                /* A manifest without an app section is an image-only manifest:
                 * that is not an error, it is how this worked before. */
                finish(YES, @"Couldn't check for a new version of the app.");
                return;
            }
            id buildValue = app[@"build"];
            NSString *zipURLString = app[@"url"];
            NSString *expected = app[@"sha256"];
            NSString *exeExpected = app[@"exe_sha256"];
            if (![buildValue respondsToSelector:@selector(longLongValue)] ||
                ![zipURLString isKindOfClass:[NSString class]] ||
                ![expected isKindOfClass:[NSString class]] || [expected length] != 64 ||
                ![exeExpected isKindOfClass:[NSString class]] || [exeExpected length] != 64) {
                finish(YES, @"Couldn't check for a new version of the app.");
                return;
            }
            uint64_t remote = (uint64_t)[buildValue longLongValue];
            uint64_t mine = BOAppBuildNumber();
            BOLog(@"app update: manifest build=%llu this build=%llu", remote, mine);

            if (remote <= mine) {
                finish(YES, @"You're on the newest version.");
                return;
            }

            /* ---- download ---- */
            say(@"Downloading the new version…");
            NSURL *zipURL = [NSURL URLWithString:zipURLString];
            if (zipURL == nil) { finish(NO, @"That failed. You're still on the old version."); return; }
            NSData *zip = BOHTTPGet(zipURL, 600.0, &error);
            if (zip == nil) {
                finish(NO, [NSString stringWithFormat:@"That failed. You're still on the old version.\n%@",
                            error.localizedDescription ?: @"The download did not finish."]);
                return;
            }
            say(@"Checking it…");
            NSString *actual = BOSHA256Hex(zip);
            if (![actual isEqualToString:[expected lowercaseString]]) {
                finish(NO, @"That failed. You're still on the old version.\nThe download was not the file it should have been.");
                return;
            }

            /* ---- stage ---- */
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *updateDir = BOUpdateDirectory();
            NSString *stage = [updateDir stringByAppendingPathComponent:@"Blanket OS.app"];
            NSString *zipPath = [updateDir stringByAppendingPathComponent:@"app.zip"];
            [fm removeItemAtPath:updateDir error:NULL];
            if (![fm createDirectoryAtPath:updateDir withIntermediateDirectories:YES attributes:nil error:NULL]) {
                finish(NO, @"That failed. You're still on the old version.\nI couldn't make room for it.");
                return;
            }
            if (![zip writeToFile:zipPath options:NSDataWritingAtomic error:&error]) {
                finish(NO, @"That failed. You're still on the old version.\nI couldn't save it.");
                return;
            }
            error = nil;
            NSTask *unzip = [[NSTask alloc] init];
            unzip.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
            unzip.arguments = @[@"-x", @"-k", zipPath, updateDir];
            @try { [unzip launchAndReturnError:&error]; [unzip waitUntilExit]; }
            @catch (NSException *e) { error = [NSError errorWithDomain:BOAppUpdateErrorDomain code:2
                                                              userInfo:@{NSLocalizedDescriptionKey: e.reason ?: @"unzip failed"}]; }
            if (unzip.terminationStatus != 0 || ![fm fileExistsAtPath:stage]) {
                [fm removeItemAtPath:updateDir error:NULL];
                finish(NO, @"That failed. You're still on the old version.\nThe download could not be unpacked.");
                return;
            }

            /* ---- check the thing we are about to install ---- */
            NSDictionary *stagedInfo = [NSDictionary dictionaryWithContentsOfFile:
                [stage stringByAppendingPathComponent:@"Contents/Info.plist"]];
            NSString *stagedId = stagedInfo[@"CFBundleIdentifier"];
            NSString *myId = [[NSBundle mainBundle] bundleIdentifier];
            if (![stagedId isKindOfClass:[NSString class]] || ![stagedId isEqualToString:myId ?: @"com.instinctbuilds.blanketos"]) {
                [fm removeItemAtPath:updateDir error:NULL];
                finish(NO, @"That failed. You're still on the old version.\nThe download was not Blanket OS.");
                return;
            }
            NSString *stagedExe = [stage stringByAppendingPathComponent:@"Contents/MacOS/BlanketOS"];
            NSString *exeDigest = BOSHA256OfFile(stagedExe);
            if (exeDigest == nil || ![exeDigest isEqualToString:[exeExpected lowercaseString]]) {
                [fm removeItemAtPath:updateDir error:NULL];
                finish(NO, @"That failed. You're still on the old version.\nThe new app did not match the one that was published.");
                return;
            }

            /* ---- hand over to a copy of this binary ---- */
            NSString *applyPath = [updateDir stringByAppendingPathComponent:@"apply"];
            NSString *myExe = [[NSBundle mainBundle] executablePath];
            [fm removeItemAtPath:applyPath error:NULL];
            if (![fm copyItemAtPath:myExe toPath:applyPath error:&error]) {
                [fm removeItemAtPath:updateDir error:NULL];
                finish(NO, @"That failed. You're still on the old version.\nI couldn't start the installer.");
                return;
            }
            [fm setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:applyPath error:NULL];

            NSString *previousName = [[installed.lastPathComponent stringByDeletingPathExtension]
                stringByAppendingString:@" (previous).app"];
            NSString *previous = [folder stringByAppendingPathComponent:previousName];

            error = nil;
            NSTask *apply = [[NSTask alloc] init];
            apply.executableURL = [NSURL fileURLWithPath:applyPath];
            apply.arguments = @[@"--apply-update", installed, stage, previous,
                                [NSString stringWithFormat:@"%d", (int)getpid()]];
            @try { [apply launchAndReturnError:&error]; }
            @catch (NSException *e) { error = [NSError errorWithDomain:BOAppUpdateErrorDomain code:3
                                                              userInfo:@{NSLocalizedDescriptionKey: e.reason ?: @"could not start the installer"}]; }
            if (error != nil) {
                finish(NO, @"That failed. You're still on the old version.\nI couldn't start the installer.");
                return;
            }
            say(@"Ready. Reopening…");
            BOLog(@"app update: handing over to %@ for %@ -> %@", applyPath, installed, stage);
            dispatch_async(dispatch_get_main_queue(), ^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
            });
        }
    });
}

@end
