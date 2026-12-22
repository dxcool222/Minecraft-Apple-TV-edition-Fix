#import "MCFIXDeleteGuard.h"
#import "MCFIXPersistentRoot.h"
#import "MCFIXPosixOrigs.h"
#import "MCFIXBypass.h"
#import "MCFIXState.h"
#import "PathRedirect.h"
#import "PosixHooks.h"

#import <Foundation/Foundation.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <stdatomic.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef MCFIX_TROLLSTORE
#define MCFIX_TROLLSTORE 0
#endif

// Minimal stubs for standalone linking of PathRedirect.m + PosixHooks.m.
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

int (*mcfix_orig_access)(const char *path, int amode) = NULL;
int (*mcfix_orig_stat)(const char *path, struct stat *sb) = NULL;
int (*mcfix_orig_mkdir)(const char *path, mode_t mode) = NULL;
FILE *(*mcfix_orig_fopen)(const char *path, const char *mode) = NULL;
int (*mcfix_orig_fclose)(FILE *stream) = NULL;

static NSString *gTestVFSRoot = nil;
static NSString *gTestHome = nil;

NSString *MCFIXGameDataVFSSandboxRoot(void) { return gTestVFSRoot; }
FILE *gMCFIXWorldIconPendingFclose = NULL;
char  gMCFIXWorldIconPendingVfsPath[PATH_MAX] = {0};
int   gMCFIXWorldIconUITraceN = 0;
void  MCFIXLogAchievementFopenProbe(const char *p, const char *m, FILE *r) { (void)p; (void)m; (void)r; }
void  MCFIXLogWorldIconFopenProbe(const char *p, const char *m, FILE *r, const char *raw) { (void)p; (void)m; (void)r; (void)raw; }
void  MCFIXWorldIconDeleteTrace(const char *op, const char *raw, const char *res, int blk, int rc) { (void)op; (void)raw; (void)res; (void)blk; (void)rc; }
void  MCFIXWorldIconTraceUI(const char *s, const char *a, const char *m, const char *r, const char *res, int rc, off_t b, int j) {
    (void)s; (void)a; (void)m; (void)r; (void)res; (void)rc; (void)b; (void)j;
}
off_t MCFIXWorldIconFileBytes(NSString *p) { (void)p; return 0; }
BOOL  MCFIXWorldIconJPEGMagicOK(NSString *p) { (void)p; return YES; }
NSString *MCFIXWorldIdFromWorldIconPath(NSString *p) { (void)p; return nil; }
void  MCFIXWorldIconMirrorCanonicalToHome(NSString *w) { (void)w; }

// Shim HOME for MCFIXDeleteGuard log dir isolation during host test.
static int gFailed = 0;

static void expect(BOOL cond, const char *msg) {
    if (cond) {
        fprintf(stdout, "  ok  %s\n", msg);
        return;
    }
    fprintf(stderr, "  FAIL %s\n", msg);
    gFailed++;
}

static void initOrigPosixPtrs(void) {
    mcfix_orig_open = open;
    mcfix_orig_openat = openat;
    mcfix_orig_access = access;
    mcfix_orig_stat = stat;
    mcfix_orig_lstat = lstat;
    mcfix_orig_mkdir = mkdir;
    mcfix_orig_unlink = unlink;
    mcfix_orig_rmdir = rmdir;
    mcfix_orig_rename = rename;
    mcfix_orig_renameat = renameat;
    mcfix_orig_chmod = chmod;
    mcfix_orig_chown = chown;
    mcfix_orig_remove = remove;
    mcfix_orig_unlinkat = unlinkat;
    mcfix_orig_symlink = symlink;
    mcfix_orig_readlink = (int (*)(const char *, char *, size_t))(void *)readlink;
    mcfix_orig_fopen = fopen;
    mcfix_orig_fclose = fclose;
    mcfix_orig_opendir = opendir;
}

static void writeBody(NSString *path, const char *body) {
    MCFIXBypassHooksSet(YES);
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [@(body) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    MCFIXBypassHooksSet(NO);
}

int main(void) {
    char tmpTmpl[] = "/tmp/mcfix_reg_XXXXXX";
    const char *mk = mkdtemp(tmpTmpl);
    if (!mk) return 1;
    setenv("HOME", mk, 1);
    @autoreleasepool {
        initOrigPosixPtrs();
        NSString *realHome = NSHomeDirectory();
        NSString *scratchHome = [NSString stringWithUTF8String:mk];
        setenv("HOME", scratchHome.fileSystemRepresentation, 1);
        gTestHome = scratchHome;
        gTestVFSRoot = [scratchHome stringByAppendingPathComponent:@"Library/Application Support/MinecraftStorageFix/GameData/vfs"];
        [[NSFileManager defaultManager] createDirectoryAtPath:gTestVFSRoot
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        setenv("MCFIX_TEST_VFS_DIR", gTestVFSRoot.fileSystemRepresentation, 1);
        MCFIXWarmPathRedirectCaches();

        NSString *liveGames = [scratchHome stringByAppendingPathComponent:@"tmp/Temp/games"];
        expect(MCFIXInstallPersistentWorldStorageAt(gTestVFSRoot, liveGames, @[]),
               "install persistent world storage symlink");

        // Prepare two worlds via live path (Sideload redirects minecraftWorlds, TrollStore follows symlink).
        NSString *liveWorlds = [liveGames stringByAppendingPathComponent:@"com.mojang/minecraftWorlds"];
        NSString *w1Live = [liveWorlds stringByAppendingPathComponent:@"W1"];
        NSString *w2Live = [liveWorlds stringByAppendingPathComponent:@"W2"];
        NSString *persistentWorlds = [gTestVFSRoot stringByAppendingPathComponent:@"tmp/Temp/games/com.mojang/minecraftWorlds"];
        NSString *w1Persist = [persistentWorlds stringByAppendingPathComponent:@"W1"];
        NSString *w2Persist = [persistentWorlds stringByAppendingPathComponent:@"W2"];

        writeBody([w1Persist stringByAppendingPathComponent:@"level.dat"], "w1-level-v1");
        writeBody([w1Persist stringByAppendingPathComponent:@"level.dat_new"], "w1-level-v2");
        writeBody([w1Persist stringByAppendingPathComponent:@"level.dat_old"], "w1-level-v0");
        writeBody([w1Persist stringByAppendingPathComponent:@"levelname.txt"], "World One");
        writeBody([w1Persist stringByAppendingPathComponent:@"world_icon.jpeg"], "jpeg-w1");
        writeBody([w1Persist stringByAppendingPathComponent:@"db/CURRENT"], "MANIFEST-000001\n");
        writeBody([w1Persist stringByAppendingPathComponent:@"db/MANIFEST-000001"], "manifest");
        writeBody([w1Persist stringByAppendingPathComponent:@"db/000005.ldb"], "ldb");
        writeBody([w1Persist stringByAppendingPathComponent:@"db/LOCK"], "");
        writeBody([w1Persist stringByAppendingPathComponent:@"db/LOG"], "log");
        writeBody([w1Persist stringByAppendingPathComponent:@"db/MANIFEST-000001-SYNC-000001"], "sync-tmp");

        writeBody([w2Persist stringByAppendingPathComponent:@"level.dat"], "w2-level-v1");
        writeBody([w2Persist stringByAppendingPathComponent:@"levelname.txt"], "World Two");
        writeBody([w2Persist stringByAppendingPathComponent:@"db/CURRENT"], "MANIFEST-000002\n");
        writeBody([w2Persist stringByAppendingPathComponent:@"db/000009.ldb"], "ldb2");

        // 1. Verify open/stat/opendir on live path sees the persistent data in both variants.
        struct stat st;
        expect(mcfix_posix_stat([w1Live stringByAppendingPathComponent:@"db/CURRENT"].fileSystemRepresentation, &st) == 0,
               "stat via live path reaches persistent db/CURRENT");
        DIR *d = mcfix_posix_opendir(liveWorlds.fileSystemRepresentation);
        expect(d != NULL, "opendir on live minecraftWorlds succeeds");
        int seenW1 = 0, seenW2 = 0;
        if (d) {
            struct dirent *ent;
            while ((ent = readdir(d)) != NULL) {
                if (strcmp(ent->d_name, "W1") == 0) seenW1 = 1;
                if (strcmp(ent->d_name, "W2") == 0) seenW2 = 1;
            }
            closedir(d);
        }
        expect(seenW1 && seenW2, "world enumeration lists both W1 and W2 consistently");

        // 2. Relative openat + renameat (level.dat save rotation: removes level.dat_new during swap).
        int w1fd = mcfix_posix_open(w1Live.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
        expect(w1fd >= 0, "open dirfd for W1 succeeds");
        expect(mcfix_posix_renameat(w1fd, "level.dat_new", w1fd, "level.dat") == 0,
               "renameat rotates level.dat_new -> level.dat");
        NSString *committed = [NSString stringWithContentsOfFile:[w1Persist stringByAppendingPathComponent:@"level.dat"]
                                                        encoding:NSUTF8StringEncoding error:nil];
        expect([committed isEqualToString:@"w1-level-v2"], "level.dat content updated in persistent store");
        expect(![[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"level.dat_new"]],
               "level.dat_new consumed by atomic rotation (only level.dat + level.dat_old remain)");

        // 3. Relative unlinkat bypass test: MUST block /db/CURRENT, /level.dat, and /db AT_REMOVEDIR!
        int dbFd = mcfix_posix_open([w1Live stringByAppendingPathComponent:@"db"].fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
        expect(dbFd >= 0, "open dirfd for W1/db succeeds");
        expect(mcfix_posix_unlinkat(dbFd, "CURRENT", 0) == 0, "relative unlinkat(dbFd, CURRENT) returns fake 0");
        expect([[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"db/CURRENT"]],
               "relative unlinkat did NOT delete db/CURRENT");
        expect(mcfix_posix_unlinkat(dbFd, "MANIFEST-000001", 0) == 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"db/MANIFEST-000001"]],
               "relative unlinkat did NOT delete db/MANIFEST-000001");
        expect(mcfix_posix_unlinkat(w1fd, "level.dat", 0) == 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"level.dat"]],
               "relative unlinkat did NOT delete level.dat");
        expect(mcfix_posix_unlinkat(w1fd, "db", AT_REMOVEDIR) == 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"db"]],
               "relative unlinkat(AT_REMOVEDIR) did NOT delete db dir");

        // 4. Legitimate LOCK & -SYNC- cleanup works, while sync wipe guard blocks world_icon/db/level.dat.
        MCFIXPushSyncWipeGuard();
        expect(mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"world_icon.jpeg"].fileSystemRepresentation) == 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"world_icon.jpeg"]],
               "sync wipe guard protects world_icon.jpeg from cloud wipe");
        expect(mcfix_posix_unlink([w1Live stringByAppendingPathComponent:@"db/000005.ldb"].fileSystemRepresentation) == 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"db/000005.ldb"]],
               "sync wipe guard protects db/000005.ldb");
        expect(mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"db/MANIFEST-000001-SYNC-000001"].fileSystemRepresentation) == 0 &&
               ![[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"db/MANIFEST-000001-SYNC-000001"]],
               "-SYNC- temp cleanup is still allowed during sync guard");
        MCFIXPopSyncWipeGuard();

        // 5. Simulated tmp purge (delete Temp/games symlink + Temp) & relaunch recovery!
        unlink(liveGames.fileSystemRepresentation);
        [[NSFileManager defaultManager] removeItemAtPath:[scratchHome stringByAppendingPathComponent:@"tmp/Temp"] error:nil];
        expect([[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"level.dat"]],
               "tmp purge left persistent W1/level.dat untouched");
        expect(MCFIXInstallPersistentWorldStorageAt(gTestVFSRoot, liveGames, @[]),
               "relaunch restores Temp/games symlink");
        expect(mcfix_posix_stat([w1Live stringByAppendingPathComponent:@"db/CURRENT"].fileSystemRepresentation, &st) == 0,
               "after tmp purge + relaunch, W1/db/CURRENT is readable");

        // 6. Scoped UI world delete of W1 deletes W1 completely without touching W2!
        MCFIXPushUserWorldDeleteScope("W1");
        expect(mcfix_posix_unlinkat(dbFd, "CURRENT", 0) == 0 &&
               ![[NSFileManager defaultManager] fileExistsAtPath:[w1Persist stringByAppendingPathComponent:@"db/CURRENT"]],
               "scoped UI delete removes W1/db/CURRENT via relative unlinkat");
        expect(mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"db/MANIFEST-000001"].fileSystemRepresentation) == 0 &&
               mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"db/000005.ldb"].fileSystemRepresentation) == 0 &&
               mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"db/LOCK"].fileSystemRepresentation) == 0 &&
               mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"db/LOG"].fileSystemRepresentation) == 0 &&
               mcfix_posix_unlinkat(w1fd, "db", AT_REMOVEDIR) == 0,
               "scoped UI delete cleans W1/db");
        expect(mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"level.dat"].fileSystemRepresentation) == 0 &&
               mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"level.dat_old"].fileSystemRepresentation) == 0 &&
               mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"levelname.txt"].fileSystemRepresentation) == 0 &&
               mcfix_posix_remove([w1Live stringByAppendingPathComponent:@"world_icon.jpeg"].fileSystemRepresentation) == 0 &&
               mcfix_posix_rmdir(w1Live.fileSystemRepresentation) == 0,
               "scoped UI delete removes W1 folder");
        // Verify W1 scope refuses deleting W2!
        expect(mcfix_posix_remove([w2Live stringByAppendingPathComponent:@"level.dat"].fileSystemRepresentation) == 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:[w2Persist stringByAppendingPathComponent:@"level.dat"]],
               "W1 UI delete scope did NOT touch W2/level.dat");
        MCFIXPopUserWorldDeleteScope();

        expect(![[NSFileManager defaultManager] fileExistsAtPath:w1Persist], "W1 deleted from persistent store");
        expect([[NSFileManager defaultManager] fileExistsAtPath:[w2Persist stringByAppendingPathComponent:@"db/CURRENT"]],
               "W2/db/CURRENT preserved untouched");
        expect([[NSFileManager defaultManager] fileExistsAtPath:[w2Persist stringByAppendingPathComponent:@"level.dat"]],
               "W2/level.dat preserved untouched");

        // Verify live minecraftWorlds root cannot be rmdir'd or renamed even under scope.
        expect(mcfix_posix_rmdir(liveWorlds.fileSystemRepresentation) == 0 &&
               [[NSFileManager defaultManager] fileExistsAtPath:persistentWorlds],
               "minecraftWorlds root protected from rmdir");

        close(dbFd);
        close(w1fd);

        // Verify diagnostic trace files were written in persistent VFS root!
        expect([[NSFileManager defaultManager] fileExistsAtPath:[gTestVFSRoot stringByAppendingPathComponent:@"mcfix-persistence.log"]],
               "mcfix-persistence.log created in persistent VFS");

        (void)realHome;
        [[NSFileManager defaultManager] removeItemAtPath:scratchHome error:nil];
        fprintf(stdout, gFailed == 0 ? "PASS\n" : "FAIL %d\n", gFailed);
        return gFailed == 0 ? 0 : 1;
    }
}
