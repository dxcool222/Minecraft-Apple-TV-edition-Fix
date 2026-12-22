#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>

#import "MCFIXBypass.h"
#import "MCFIXDeleteGuard.h"
#import "MCFIXPosixOrigs.h"
#import "MCFIXState.h"
#import "PathRedirect.h"
#import "PosixHooks.h"

#ifndef MCFIX_TROLLSTORE
#define MCFIX_TROLLSTORE 0
#endif

// Standalone stubs matching vfs_posix_regression_test.m so NSFileManagerSwizzle.m + PathRedirect.m link cleanly.
MCFIXDiagCounters gMCFIXDiag;
int64_t gMCFIXPendingGatePlatform = 0;
int64_t gMCFIXSyncManager = 0;
int64_t gMCFIXBootstrapHost = 0;
int64_t gMCFIXLastStorageProvider = 0;
int64_t gMCFIXDiagPlatform = 0;
int64_t gMCFIXAppPlatformApple = 0;
BOOL    gMCFIXMenuPresented = NO;
int     gMCFIXMenuAttemptGeneration = 0;
void   *gOrigCloudKitBootstrap = NULL;
_Atomic bool gMCFIXBootstrapReady = true;
_Atomic bool gMCFIXMarketplaceVFSPassThrough = false;

static NSString *gTestVFSRoot = nil;
NSString *MCFIXGameDataVFSSandboxRoot(void) { return gTestVFSRoot; }

FILE *gMCFIXWorldIconPendingFclose = NULL;
char  gMCFIXWorldIconPendingVfsPath[PATH_MAX] = {0};
uint32_t gMCFIXWorldIconUITraceN = 0;
const uint32_t kMCFIXWorldIconUITraceCap = 96;

NSString *MCFIXWorldIdFromWorldIconPath(NSString *ps) {
    NSRange r = [ps rangeOfString:@"/minecraftWorlds/"];
    if (r.location == NSNotFound) return nil;
    NSString *tail = [ps substringFromIndex:r.location + r.length];
    NSRange s = [tail rangeOfString:@"/"];
    return (s.location == NSNotFound) ? nil : [tail substringToIndex:s.location];
}
BOOL MCFIXWorldIconMagicLooksJPEG(const unsigned char *hdr, size_t n) {
    return (n >= 3 && hdr[0] == 0xFF && hdr[1] == 0xD8 && hdr[2] == 0xFF);
}
off_t MCFIXWorldIconFileBytes(NSString *p) {
    NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil];
    return a ? [a fileSize] : -1;
}
void MCFIXWorldIconDualPathSnapshot(const char *phase, NSString *worldId, NSString *bindPathRaw) {
    (void)phase; (void)worldId; (void)bindPathRaw;
}
void MCFIXWorldIconTraceUI(const char *iface, const char *phase, const char *op,
                           const char *raw, const char *resolved, int rc, off_t bytes, int jpeg) {
    (void)iface; (void)phase; (void)op; (void)raw; (void)resolved; (void)rc; (void)bytes; (void)jpeg;
}

@interface NSFileManager (MCFIXTestExpose)
- (NSData *)mcfix_worldIcon_contentsAtPath:(NSString *)path;
@end

@interface NSData (MCFIXTestExpose)
+ (instancetype)mcfix_worldIcon_dataWithContentsOfFile:(NSString *)path;
+ (instancetype)mcfix_worldIcon_dataWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)opts error:(NSError **)err;
+ (instancetype)mcfix_worldIcon_dataWithContentsOfURL:(NSURL *)url;
+ (instancetype)mcfix_worldIcon_dataWithContentsOfURL:(NSURL *)url options:(NSDataReadingOptions)opts error:(NSError **)err;
@end

static int gFailed = 0;
static void expect(BOOL cond, const char *msg) {
    if (cond) {
        fprintf(stdout, "  ok  %s\n", msg);
        return;
    }
    fprintf(stderr, "  FAIL %s\n", msg);
    gFailed++;
}

static void installWorldIconSwizzles(void) {
    Class fmCls = [NSFileManager class];
    Method fmOrig = class_getInstanceMethod(fmCls, @selector(contentsAtPath:));
    Method fmSwiz = class_getInstanceMethod(fmCls, @selector(mcfix_worldIcon_contentsAtPath:));
    expect(fmOrig != NULL && fmSwiz != NULL, "NSFileManager contentsAtPath: methods present");
    if (fmOrig && fmSwiz) {
        method_exchangeImplementations(fmOrig, fmSwiz);
    }

    Class dataMeta = object_getClass([NSData class]);
    void (^swapClass)(SEL, SEL, const char *) = ^(SEL a, SEL b, const char *label) {
        Method o = class_getInstanceMethod(dataMeta, a);
        Method t = class_getInstanceMethod(dataMeta, b);
        expect(o != NULL && t != NULL, label);
        if (o && t) {
            method_exchangeImplementations(o, t);
        }
    };
    swapClass(@selector(dataWithContentsOfFile:),
              @selector(mcfix_worldIcon_dataWithContentsOfFile:),
              "NSData +dataWithContentsOfFile: present");
    swapClass(@selector(dataWithContentsOfFile:options:error:),
              @selector(mcfix_worldIcon_dataWithContentsOfFile:options:error:),
              "NSData +dataWithContentsOfFile:options:error: present");
    swapClass(@selector(dataWithContentsOfURL:),
              @selector(mcfix_worldIcon_dataWithContentsOfURL:),
              "NSData +dataWithContentsOfURL: present");
    swapClass(@selector(dataWithContentsOfURL:options:error:),
              @selector(mcfix_worldIcon_dataWithContentsOfURL:options:error:),
              "NSData +dataWithContentsOfURL:options:error: present");
}

int main(void) {
    char tmpTmpl[] = "/tmp/mcfix_icon_XXXXXX";
    const char *mk = mkdtemp(tmpTmpl);
    if (!mk) return 1;
    setenv("HOME", mk, 1);
    @autoreleasepool {
        NSString *scratch = [NSHomeDirectory() stringByStandardizingPath];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:scratch withIntermediateDirectories:YES attributes:nil error:nil];

        gTestVFSRoot = [scratch stringByAppendingPathComponent:@"Library/Caches/MinecraftStorageFix/GameData/vfs"];
        [fm createDirectoryAtPath:gTestVFSRoot withIntermediateDirectories:YES attributes:nil error:nil];
        setenv("MCFIX_TEST_VFS_DIR", gTestVFSRoot.fileSystemRepresentation, 1);

        MCFIXWarmPathRedirectCaches();
        installWorldIconSwizzles();

        const unsigned char fakeJpegBytes[] = { 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01 };
        NSData *jpegData = [NSData dataWithBytes:fakeJpegBytes length:sizeof(fakeJpegBytes)];
        const unsigned char fakePngBytes[] = { 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
        NSData *pngData = [NSData dataWithBytes:fakePngBytes length:sizeof(fakePngBytes)];

        NSString *liveWorldDir = [scratch stringByAppendingPathComponent:@"tmp/Temp/games/com.mojang/minecraftWorlds/W1"];
        NSString *vfsWorldDir  = [gTestVFSRoot stringByAppendingPathComponent:@"tmp/Temp/games/com.mojang/minecraftWorlds/W1"];
        [fm createDirectoryAtPath:vfsWorldDir withIntermediateDirectories:YES attributes:nil error:nil];
        // Intentionally do NOT create liveWorldDir (reproduces missing Temp/games symlink on tvOS).

        NSString *liveWorldIcon = [liveWorldDir stringByAppendingPathComponent:@"world_icon.jpeg"];
        NSString *vfsWorldIcon  = [vfsWorldDir stringByAppendingPathComponent:@"world_icon.jpeg"];
        [jpegData writeToFile:vfsWorldIcon atomically:YES];

        NSString *liveCustomIcon = [liveWorldDir stringByAppendingPathComponent:@"custom_icon.jpeg"];
        NSString *vfsCustomIcon  = [vfsWorldDir stringByAppendingPathComponent:@"custom_icon.jpeg"];
        [jpegData writeToFile:vfsCustomIcon atomically:YES];

        // Non-world assets on live HOME must remain untouched by VFS redirection.
        NSString *liveAch = [scratch stringByAppendingPathComponent:@"tmp/minecraftpe/AchievementIcons/1234.png"];
        [fm createDirectoryAtPath:liveAch.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [pngData writeToFile:liveAch atomically:YES];

        NSString *liveGamerpic = [scratch stringByAppendingPathComponent:@"tmp/Temp/games/com.mojang/resource_packs/vanilla/textures/gui/newgui/gamerpic.png"];
        [fm createDirectoryAtPath:liveGamerpic.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [pngData writeToFile:liveGamerpic atomically:YES];

#if MCFIX_TROLLSTORE
        expect([NSData dataWithContentsOfFile:liveWorldIcon] == nil,
               "TrollStore keeps NSData +dataWithContentsOfFile: on live path without sideload VFS redirect");
        expect([[NSData dataWithContentsOfFile:vfsWorldIcon] isEqualToData:jpegData],
               "TrollStore still reads real path normally");
#else
        NSData *d1 = [NSData dataWithContentsOfFile:liveWorldIcon];
        expect([d1 isEqualToData:jpegData],
               "Sideload +[NSData dataWithContentsOfFile:] redirects world_icon.jpeg to VFS");

        NSError *readErr = nil;
        NSData *d2 = [NSData dataWithContentsOfFile:liveWorldIcon options:0 error:&readErr];
        expect([d2 isEqualToData:jpegData] && readErr == nil,
               "Sideload +[NSData dataWithContentsOfFile:options:error:] redirects world_icon.jpeg to VFS");

        NSData *d3 = [NSData dataWithContentsOfURL:[NSURL fileURLWithPath:liveWorldIcon]];
        expect([d3 isEqualToData:jpegData],
               "Sideload +[NSData dataWithContentsOfURL:] redirects world_icon.jpeg to VFS");

        NSData *d4 = [NSData dataWithContentsOfFile:liveCustomIcon];
        expect([d4 isEqualToData:jpegData],
               "Sideload +[NSData dataWithContentsOfFile:] redirects custom_icon.jpeg to VFS");

        NSData *d5 = [fm contentsAtPath:liveWorldIcon];
        expect([d5 isEqualToData:jpegData],
               "Sideload -[NSFileManager contentsAtPath:] redirects world_icon.jpeg to VFS");
#endif

        expect([[NSData dataWithContentsOfFile:liveAch] isEqualToData:pngData],
               "Achievement icon reads stay on live minecraftpe path");
        expect([[NSData dataWithContentsOfFile:liveGamerpic] isEqualToData:pngData],
               "Profile/vanilla UI icon reads stay on live resource_packs path");

        [fm removeItemAtPath:scratch error:nil];
        fprintf(stdout, gFailed == 0 ? "PASS\n" : "FAIL %d\n", gFailed);
        return gFailed == 0 ? 0 : 1;
    }
}
