/* BOUpdater.m - manifest check, download, sha256 verification, install, relaunch. */
#import "BOUpdater.h"
#import "BOVM.h"

#import <CommonCrypto/CommonDigest.h>
#import <AppKit/AppKit.h>

NSString *const BOUpdaterErrorDomain = @"BOUpdaterErrorDomain";

static NSString *const kBOConfigResource = @"UpdateConfig";
static NSString *const kBOImageFileName = @"blanket-os.ados";
static NSString *const kBOStateFileName = @"installed.json";

@implementation BOUpdater

+ (NSString *)supportDirectory {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = paths.count ? paths.firstObject : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    return [base stringByAppendingPathComponent:@"Blanket OS"];
}

+ (NSString *)installedImagePath {
    return [[self supportDirectory] stringByAppendingPathComponent:kBOImageFileName];
}

+ (NSString *)statePath {
    return [[self supportDirectory] stringByAppendingPathComponent:kBOStateFileName];
}

+ (NSDictionary *)installedState {
    NSData *data = [NSData dataWithContentsOfFile:[self statePath]];
    if (data == nil) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

+ (uint64_t)installedBuild {
    NSDictionary *state = [self installedState];
    if (state != nil) {
        id b = state[@"build"];
        if ([b respondsToSelector:@selector(longLongValue)]) return (uint64_t)[b longLongValue];
    }
    id bundled = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"BOImageBuild"];
    if ([bundled respondsToSelector:@selector(longLongValue)]) return (uint64_t)[bundled longLongValue];
    return 0;
}

+ (BOOL)hasManifestSource {
    return [self manifestURLString] != nil;
}

+ (BOOL)hasInstalledImage {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self installedImagePath]];
}

+ (NSString *)installedDigest {
    NSDictionary *state = [self installedState];
    id d = state[@"sha256"];
    return [d isKindOfClass:[NSString class]] ? (NSString *)d : nil;
}

+ (BOOL)installImageData:(NSData *)data
                  digest:(NSString *)digest
                   build:(uint64_t)build
                 version:(NSString *)version
                   error:(NSError **)error {
    if (data.length < 68 || memcmp(data.bytes, "ADOSARM1", 8) != 0) {
        if (error) *error = BOMakeError(BOUpdaterErrorNotAnImage,
            @"That file is not a Blanket OS system image: the ADOSARM1 marker is missing from its first eight bytes.");
        return NO;
    }
    NSString *hex = digest.length == 64 ? [digest lowercaseString] : BOSHA256Hex(data);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [self supportDirectory];
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    NSString *target = [self installedImagePath];
    NSString *temp = [target stringByAppendingString:@".download"];
    NSString *previous = [target stringByAppendingString:@".previous"];
    /* The new bytes go beside the old ones first, so a failed write costs
     * nothing. Then the old image is RENAMED, not deleted: if the new one
     * installs and does not boot, the way back is one rename, not a download.
     * Deleting it first was the one way this could leave him with no OS. */
    if (![data writeToFile:temp options:NSDataWritingAtomic error:error]) return NO;
    [fm removeItemAtPath:previous error:NULL];   /* an older previous is stale */
    if ([fm fileExistsAtPath:target]) {
        if (![fm moveItemAtPath:target toPath:previous error:error]) {
            [fm removeItemAtPath:temp error:NULL];
            if (error && *error == nil) {
                *error = BOMakeError(BOUpdaterErrorInstall,
                    @"Could not set the current image aside, so nothing was replaced.");
            }
            return NO;
        }
    }
    if (![fm moveItemAtPath:temp toPath:target error:error]) {
        /* Put the old one back before returning: the same rule the app bundle
         * uses in BOAppUpdate.m, in the same shape. */
        [fm moveItemAtPath:previous toPath:target error:NULL];
        return NO;
    }
    NSDictionary *state = @{
        @"build": @(build),
        @"version": version ?: @"",
        @"sha256": hex,
        @"installed_at": [[NSDate date] descriptionWithLocale:nil],
    };
    NSData *stateData = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingPrettyPrinted error:NULL];
    [stateData writeToFile:[self statePath] atomically:YES];
    BOLog(@"installed image %@ digest %@ build %llu", target, hex, build);
    return YES;
}

+ (NSString *)previousImagePath {
    return [[self installedImagePath] stringByAppendingString:@".previous"];
}

+ (BOOL)hasPreviousImage {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self previousImagePath]];
}

+ (BOOL)restorePreviousImage:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *target = [self installedImagePath];
    NSString *previous = [self previousImagePath];
    if (![fm fileExistsAtPath:previous]) {
        if (error) *error = BOMakeError(BOUpdaterErrorInstall,
            @"There is no previous image to go back to.");
        return NO;
    }
    NSString *failed = [target stringByAppendingString:@".failed"];
    [fm removeItemAtPath:failed error:NULL];
    if ([fm fileExistsAtPath:target]) [fm moveItemAtPath:target toPath:failed error:NULL];
    if (![fm moveItemAtPath:previous toPath:target error:error]) {
        [fm moveItemAtPath:failed toPath:target error:NULL];
        return NO;
    }
    /* The record described the image that just failed. Removing it makes the
     * installed build unknown rather than wrong, and an unknown build never
     * refuses an update - so pressing Update again re-offers the new one. */
    [fm removeItemAtPath:[self statePath] error:NULL];
    BOLog(@"restored the previous image at %@", target);
    return YES;
}

+ (void)discardPreviousImage {
    NSString *previous = [self previousImagePath];
    if ([[NSFileManager defaultManager] fileExistsAtPath:previous]) {
        [[NSFileManager defaultManager] removeItemAtPath:previous error:NULL];
        BOLog(@"discarded the previous image at %@: the new one has drawn a frame", previous);
    }
}

+ (NSString *)manifestURLString {
    NSURL *url = [[NSBundle mainBundle] URLForResource:kBOConfigResource withExtension:@"plist"];
    if (url == nil) return nil;
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfURL:url];
    id value = cfg[@"ManifestURL"];
    if (![value isKindOfClass:[NSString class]]) return nil;
    NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : nil;
}

/* ---- small synchronous HTTP helpers (called from a background queue) ---- */
static NSError *BOMakeError(BOUpdaterError code, NSString *message) {
    return [NSError errorWithDomain:BOUpdaterErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSData *BOHTTPGet(NSURL *url, NSTimeInterval timeout, NSError **error) {
    __block NSData *result = nil;
    __block NSError *failure = nil;
    __block NSInteger status = 0;
    __block NSString *contentType = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = timeout;
    cfg.timeoutIntervalForResource = timeout;
    cfg.HTTPAdditionalHeaders = @{@"User-Agent": @"BlanketOS-Updater/1"};
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    NSURLSessionDataTask *task = [session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
        if (err != nil) {
            failure = err;
        } else {
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                status = ((NSHTTPURLResponse *)response).statusCode;
                contentType = ((NSHTTPURLResponse *)response).allHeaderFields[@"Content-Type"];
            }
            result = data;
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 5.0) * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    if (failure != nil) {
        if (error) *error = BOMakeError(BOUpdaterErrorNetwork,
            [NSString stringWithFormat:@"Could not reach the update server: %@", failure.localizedDescription]);
        return nil;
    }
    if (result == nil) {
        if (error) *error = BOMakeError(BOUpdaterErrorNetwork, @"The update server sent nothing back.");
        return nil;
    }
    if (status != 0 && (status < 200 || status >= 300)) {
        if (error) *error = BOMakeError(BOUpdaterErrorHTTPStatus,
            [NSString stringWithFormat:@"The update server answered HTTP %ld.", (long)status]);
        return nil;
    }
    if (contentType != nil && [contentType rangeOfString:@"text/html" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        NSString *head = [[NSString alloc] initWithData:[result subdataWithRange:NSMakeRange(0, MIN((NSUInteger)512, result.length))]
                                               encoding:NSUTF8StringEncoding];
        if (head != nil && ([head rangeOfString:@"<html" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                            [head rangeOfString:@"<!DOCTYPE" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
            if (error) *error = BOMakeError(BOUpdaterErrorNotAnImage,
                @"That link returned a web page, not the file. The sharing link is probably a preview page rather than a direct download.");
            return nil;
        }
    }
    return result;
}

static NSString *BOSHA256Hex(NSData *data) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return [hex copy];
}

- (void)relaunch {
    NSURL *bundleURL = [[NSBundle mainBundle] bundleURL];
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    cfg.createsNewApplicationInstance = YES;
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:bundleURL configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSApp terminate:nil];
        });
    }];
}

- (void)checkForUpdatesWithProgress:(void (^)(NSString *))progress
                         completion:(void (^)(BOOL, NSString *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        void (^say)(NSString *) = ^(NSString *s) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (progress) progress(s); });
        };
        void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *m) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok, m); });
        };

        NSString *urlString = [BOUpdater manifestURLString];
        if (urlString == nil) {
            finish(NO, @"No update source is configured in this build (UpdateConfig.plist has no ManifestURL).");
            return;
        }
        NSURL *manifestURL = [NSURL URLWithString:urlString];
        if (manifestURL == nil || manifestURL.scheme.length == 0) {
            finish(NO, [NSString stringWithFormat:@"The manifest URL in this build is not a URL: %@", urlString]);
            return;
        }
        BOLog(@"update: manifest %@", urlString);
        say(@"Checking for updates…");
        NSError *error = nil;
        NSData *manifestData = BOHTTPGet(manifestURL, 30.0, &error);
        if (manifestData == nil) {
            finish(NO, error.localizedDescription ?: @"Could not fetch the manifest.");
            return;
        }
        id parsed = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:&error];
        if (![parsed isKindOfClass:[NSDictionary class]]) {
            finish(NO, @"The manifest is not a JSON object.");
            return;
        }
        NSDictionary *manifest = (NSDictionary *)parsed;
        NSString *imageURLString = manifest[@"image_url"];
        NSString *expected = manifest[@"sha256"];
        id buildValue = manifest[@"build"];
        NSString *version = manifest[@"version"];
        if (![imageURLString isKindOfClass:[NSString class]] || ![expected isKindOfClass:[NSString class]] ||
            ![buildValue respondsToSelector:@selector(longLongValue)]) {
            finish(NO, @"The manifest is missing image_url, sha256 or build.");
            return;
        }
        expected = [expected lowercaseString];
        if (expected.length != 64) {
            finish(NO, @"The manifest's sha256 is not a 64-character hex digest.");
            return;
        }
        uint64_t remoteBuild = (uint64_t)[buildValue longLongValue];
        uint64_t currentBuild = [BOUpdater installedBuild];
        NSString *currentDigest = [BOUpdater installedDigest];
        BOLog(@"update: remote build=%llu version=%@ digest=%@ current build=%llu",
              remoteBuild, version ?: @"?", expected, currentBuild);

        if (currentDigest != nil && [currentDigest isEqualToString:expected]) {
            finish(YES, [NSString stringWithFormat:@"Already up to date (build %llu).", currentBuild]);
            return;
        }
        if (remoteBuild <= currentBuild) {
            finish(YES, [NSString stringWithFormat:@"Already up to date (build %llu; the manifest has %llu).",
                         currentBuild, remoteBuild]);
            return;
        }

        NSURL *imageURL = [NSURL URLWithString:imageURLString];
        if (imageURL == nil || imageURL.scheme.length == 0) {
            finish(NO, @"The manifest's image_url is not a URL.");
            return;
        }
        say([NSString stringWithFormat:@"Downloading build %llu…", remoteBuild]);
        NSData *image = BOHTTPGet(imageURL, 600.0, &error);
        if (image == nil) {
            finish(NO, error.localizedDescription ?: @"The image download failed.");
            return;
        }
        id sizeValue = manifest[@"size"];
        if ([sizeValue respondsToSelector:@selector(longLongValue)]) {
            long long expectedSize = [sizeValue longLongValue];
            if (expectedSize > 0 && expectedSize != (long long)image.length) {
                finish(NO, [NSString stringWithFormat:@"The download is %lu bytes but the manifest says %lld. Nothing was changed.",
                            (unsigned long)image.length, expectedSize]);
                return;
            }
        }
        say(@"Verifying the image…");
        NSString *actual = BOSHA256Hex(image);
        if (![actual isEqualToString:expected]) {
            finish(NO, [NSString stringWithFormat:
                @"The download does not match the manifest.\n\nexpected %@\nreceived %@\n\nNothing was changed.",
                expected, actual]);
            return;
        }
        if (image.length < 68) {
            finish(NO, @"The downloaded file is too small to be a Blanket OS image. Nothing was changed.");
            return;
        }
        if (memcmp(image.bytes, "ADOSARM1", 8) != 0) {
            finish(NO, @"The downloaded file is not an ARM64 Blanket OS image (magic ADOSARM1 missing). Nothing was changed.");
            return;
        }

        say(@"Installing…");
        if (![BOUpdater installImageData:image
                                  digest:actual
                                   build:remoteBuild
                                 version:([version isKindOfClass:[NSString class]] ? version : @"")
                                   error:&error]) {
            finish(NO, [NSString stringWithFormat:@"Could not install the image: %@",
                        error.localizedDescription ?: @"unknown error"]);
            return;
        }
        BOLog(@"update: installed build %llu at %@", remoteBuild, [BOUpdater installedImagePath]);
        finish(YES, [NSString stringWithFormat:@"Installed build %llu. Relaunching…", remoteBuild]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self relaunch];
        });
    });
}

@end
