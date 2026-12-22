#import "MCFIXPersistentRoot.h"

#import "../Util/MCFIXBypass.h"
#import "MCFIXLog.h"

#import <TargetConditionals.h>
#import <errno.h>
#import <limits.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef MCFIX_TROLLSTORE
#define MCFIX_TROLLSTORE 0
#endif

static BOOL MCFIXPathIsSymlink(NSString *path) {
    struct stat st;
    const char *c = path.fileSystemRepresentation;
    if (c == NULL || lstat(c, &st) != 0) {
        return NO;
    }
    return S_ISLNK(st.st_mode);
}

static BOOL MCFIXSameDirectory(NSString *a, NSString *b) {
    struct stat sa;
    struct stat sb;
    const char *ca = a.fileSystemRepresentation;
    const char *cb = b.fileSystemRepresentation;
    if (ca == NULL || cb == NULL || stat(ca, &sa) != 0 || stat(cb, &sb) != 0) {
        return NO;
    }
    return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino;
}

BOOL MCFIXExcludeItemFromBackup(NSURL *url) {
    if (url.path.length == 0) {
        return NO;
    }
    NSError *err = nil;
    BOOL ok = [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&err];
    if (!ok) {
        MCFIXLog(MCFIXLogCatError, @"exclude-from-backup failed %@: %@", url.path, err);
    }
    return ok;
}

static NSDate *MCFIXLevelDatDate(NSString *worldDir) {
    NSString *level = [worldDir stringByAppendingPathComponent:@"level.dat"];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:level error:nil];
    id date = attrs[NSFileModificationDate];
    return [date isKindOfClass:[NSDate class]] ? date : nil;
}

static BOOL MCFIXCopyWorldReplacingDest(NSString *from, NSString *to) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *incoming = [to stringByAppendingString:@".mcfix-incoming"];
    [fm removeItemAtPath:incoming error:nil];
    NSError *err = nil;
    if (![fm copyItemAtPath:from toPath:incoming error:&err]) {
        MCFIXLog(MCFIXLogCatError, @"world copy failed %@ -> %@ %@", from, incoming, err);
        return NO;
    }
    NSString *previous = [to stringByAppendingString:@".mcfix-previous"];
    [fm removeItemAtPath:previous error:nil];
    BOOL destExists = [fm fileExistsAtPath:to];
    if (destExists && ![fm moveItemAtPath:to toPath:previous error:&err]) {
        [fm removeItemAtPath:incoming error:nil];
        MCFIXLog(MCFIXLogCatError, @"world swap-aside failed %@: %@", to, err);
        return NO;
    }
    if (![fm moveItemAtPath:incoming toPath:to error:&err]) {
        if (destExists) {
            [fm moveItemAtPath:previous toPath:to error:nil];
        }
        MCFIXLog(MCFIXLogCatError, @"world swap-in failed %@: %@", to, err);
        return NO;
    }
    [fm removeItemAtPath:previous error:nil];
    return YES;
}

/// Copy world ids from `srcGames`/com.mojang/minecraftWorlds into `dstGames`.
/// A world already stored is replaced only when the source level.dat is newer.
/// Returns YES when there was nothing to copy or every copy succeeded.
static BOOL MCFIXMergeWorldsFromGamesRoot(NSString *srcGames, NSString *dstGames) {
    if (srcGames.length == 0 || dstGames.length == 0 || MCFIXPathIsSymlink(srcGames)) {
        return YES;
    }
    if (MCFIXSameDirectory(srcGames, dstGames)) {
        return YES;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL srcDir = NO;
    NSString *srcWorlds = [srcGames stringByAppendingPathComponent:@"com.mojang/minecraftWorlds"];
    if (![fm fileExistsAtPath:srcWorlds isDirectory:&srcDir] || !srcDir || MCFIXPathIsSymlink(srcWorlds)) {
        return YES;
    }
    NSString *dstWorlds = [dstGames stringByAppendingPathComponent:@"com.mojang/minecraftWorlds"];
    NSError *mkErr = nil;
    if (![fm createDirectoryAtPath:dstWorlds withIntermediateDirectories:YES attributes:nil error:&mkErr]) {
        MCFIXLog(MCFIXLogCatError, @"minecraftWorlds mkdir %@: %@", dstWorlds, mkErr);
        return NO;
    }
    NSArray<NSString *> *ids = [fm contentsOfDirectoryAtPath:srcWorlds error:nil];
    BOOL ok = YES;
    for (NSString *wid in ids) {
        if (wid.length == 0 || [wid hasPrefix:@"."] || [wid containsString:@"/"] ||
            [wid isEqualToString:@".."]) {
            continue;
        }
        NSString *from = [srcWorlds stringByAppendingPathComponent:wid];
        if (MCFIXPathIsSymlink(from)) {
            continue;
        }
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:from isDirectory:&isDir] || !isDir) {
            continue;
        }
        NSString *to = [dstWorlds stringByAppendingPathComponent:wid];
        BOOL destIsDir = NO;
        BOOL destExists = [fm fileExistsAtPath:to isDirectory:&destIsDir] && destIsDir &&
                          !MCFIXPathIsSymlink(to);
        if (destExists) {
            NSDate *srcDate = MCFIXLevelDatDate(from);
            NSDate *dstDate = MCFIXLevelDatDate(to);
            if (srcDate == nil || (dstDate != nil && [srcDate compare:dstDate] != NSOrderedDescending)) {
                continue;
            }
        }
        if (!MCFIXCopyWorldReplacingDest(from, to)) {
            ok = NO;
            continue;
        }
        MCFIXExcludeItemFromBackup([NSURL fileURLWithPath:to isDirectory:YES]);
    }
    return ok;
}

static void MCFIXRemoveShadowTextureDirs(NSString *gamesRoot) {
    if (gamesRoot.length == 0 || MCFIXPathIsSymlink(gamesRoot)) {
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *rels = @[
        @"com.mojang/resource_packs/vanilla/textures/ui/world_icon",
        @"com.mojang/resource_packs/vanilla/textures/ui/achievement",
    ];
    for (NSString *rel in rels) {
        NSString *path = [gamesRoot stringByAppendingPathComponent:rel];
        if (MCFIXPathIsSymlink(path)) {
            continue;
        }
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:path isDirectory:&isDir] && isDir) {
            [fm removeItemAtPath:path error:nil];
        }
    }
    NSString *vanilla = [gamesRoot stringByAppendingPathComponent:@"com.mojang/resource_packs/vanilla"];
    NSString *manifest = [vanilla stringByAppendingPathComponent:@"manifest.json"];
    BOOL vanillaDir = NO;
    if (!MCFIXPathIsSymlink(vanilla) &&
        [fm fileExistsAtPath:vanilla isDirectory:&vanillaDir] && vanillaDir &&
        ![fm fileExistsAtPath:manifest]) {
        [fm removeItemAtPath:vanilla error:nil];
    }
}

static BOOL MCFIXReplaceWithSymlink(NSString *linkPath, NSString *target) {
    const char *linkC = linkPath.fileSystemRepresentation;
    const char *targetC = target.fileSystemRepresentation;
    if (linkC == NULL || targetC == NULL) {
        return NO;
    }
    char canonical[PATH_MAX];
    if (realpath(targetC, canonical) != NULL) {
        targetC = canonical;
    }
    if (MCFIXPathIsSymlink(linkPath)) {
        char existing[PATH_MAX];
        ssize_t n = readlink(linkC, existing, sizeof(existing) - 1);
        if (n > 0) {
            existing[n] = '\0';
            if (strcmp(existing, targetC) == 0) {
                return YES;
            }
        }
        if (unlink(linkC) != 0) {
            MCFIXLog(MCFIXLogCatError, @"unlink symlink failed %@ errno=%d", linkPath, errno);
            return NO;
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (!MCFIXPathIsSymlink(linkPath) && [fm fileExistsAtPath:linkPath isDirectory:&isDir]) {
        NSString *backup = [linkPath stringByAppendingString:@".mcfix-migrated"];
        if ([fm fileExistsAtPath:backup]) {
            NSString *previous = [backup stringByAppendingString:@".previous"];
            NSError *rmErr = nil;
            if ([fm fileExistsAtPath:previous]) {
                [fm removeItemAtPath:previous error:&rmErr];
            }
            if ([fm fileExistsAtPath:previous]) {
                unlink(previous.fileSystemRepresentation);
            }
            NSError *mvPrevErr = nil;
            if (![fm moveItemAtPath:backup toPath:previous error:&mvPrevErr]) {
                MCFIXLog(MCFIXLogCatError, @"move old backup aside failed %@: %@", backup, mvPrevErr);
                return NO;
            }
        }
        NSError *mvErr = nil;
        if (![fm moveItemAtPath:linkPath toPath:backup error:&mvErr]) {
            MCFIXLog(MCFIXLogCatError, @"move live games aside failed %@: %@", linkPath, mvErr);
            return NO;
        }
    }
    NSError *err = nil;
    if (![fm createDirectoryAtPath:linkPath.stringByDeletingLastPathComponent
       withIntermediateDirectories:YES
                        attributes:nil
                             error:&err]) {
        MCFIXLog(MCFIXLogCatError, @"mkdir symlink parent %@: %@", linkPath, err);
        return NO;
    }
    if (symlink(targetC, linkC) != 0) {
        MCFIXLog(MCFIXLogCatError, @"symlink failed %@ -> %s errno=%d", linkPath, targetC, errno);
        return NO;
    }
    return YES;
}

BOOL MCFIXBindLiveDirectoryToPersistent(NSString *liveLink,
                                        NSString *persistentDir,
                                        NSArray<NSString *> *migrationSources) {
    if (liveLink.length == 0 || persistentDir.length == 0) {
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    if (![fm createDirectoryAtPath:persistentDir withIntermediateDirectories:YES attributes:nil error:&err]) {
        MCFIXLog(MCFIXLogCatError, @"persistent games mkdir %@: %@", persistentDir, err);
        return NO;
    }
    MCFIXExcludeItemFromBackup([NSURL fileURLWithPath:persistentDir isDirectory:YES]);
    BOOL copied = YES;
    for (NSString *src in migrationSources) {
        if (!MCFIXMergeWorldsFromGamesRoot(src, persistentDir)) {
            copied = NO;
        }
    }
    MCFIXRemoveShadowTextureDirs(persistentDir);
    if (!copied) {
        MCFIXLog(MCFIXLogCatError, @"world migration incomplete; live path left in place %@", liveLink);
        return NO;
    }
    if (!MCFIXReplaceWithSymlink(liveLink, persistentDir)) {
        return NO;
    }
    NSString *worlds = [persistentDir stringByAppendingPathComponent:@"com.mojang/minecraftWorlds"];
    for (NSString *wid in [fm contentsOfDirectoryAtPath:worlds error:nil]) {
        if ([wid hasPrefix:@"."]) {
            continue;
        }
        MCFIXExcludeItemFromBackup([NSURL fileURLWithPath:[worlds stringByAppendingPathComponent:wid]
                                               isDirectory:YES]);
    }
    return YES;
}

static char gMCFIXRootSummary[256] = "unresolved";

const char *MCFIXPersistentRootResolutionSummary(void) {
    return gMCFIXRootSummary;
}

static NSString *MCFIXCreateStore(NSSearchPathDirectory directory, const char **errSummaryOut) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSURL *base = [fm URLForDirectory:directory
                             inDomain:NSUserDomainMask
                    appropriateForURL:nil
                               create:YES
                                error:&err];
    if (base.path.length == 0) {
        if (errSummaryOut) {
            *errSummaryOut = err ? err.localizedDescription.UTF8String : "empty_url";
        }
        MCFIXLog(MCFIXLogCatError, @"URLForDirectory %lu failed: %@", (unsigned long)directory, err);
        return nil;
    }
    NSURL *store = [base URLByAppendingPathComponent:@"MinecraftStorageFix" isDirectory:YES];
    NSURL *vfs = [[store URLByAppendingPathComponent:@"GameData" isDirectory:YES]
        URLByAppendingPathComponent:@"vfs" isDirectory:YES];
    err = nil;
    if (![fm createDirectoryAtURL:vfs withIntermediateDirectories:YES attributes:nil error:&err]) {
        if (errSummaryOut) {
            *errSummaryOut = err ? err.localizedDescription.UTF8String : "mkdir_failed";
        }
        MCFIXLog(MCFIXLogCatError, @"persistent store mkdir %@: %@", vfs.path, err);
        return nil;
    }
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:vfs.path isDirectory:&isDir] || !isDir) {
        if (errSummaryOut) *errSummaryOut = "not_dir";
        return nil;
    }
    if (access(vfs.path.fileSystemRepresentation, W_OK) != 0) {
        if (errSummaryOut) *errSummaryOut = "not_writable";
        return nil;
    }
    MCFIXExcludeItemFromBackup(store);
    return vfs.path;
}

NSString *MCFIXResolvePersistentVFSRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        BOOL prevBypass = MCFIXBypassHooksActive();
        MCFIXBypassHooksSet(YES);
        const char *appErr = "skipped";
        const char *docErr = "skipped";
        const char *cacheErr = "skipped";

#if TARGET_OS_TV && !MCFIX_TROLLSTORE
        // tvOS sideload sandbox denies Library/Application Support and Documents
        // with EPERM (deny(1) file-write-create). Use Library/Caches first.
        root = MCFIXCreateStore(NSCachesDirectory, &cacheErr);
        if (root.length == 0) {
            root = MCFIXCreateStore(NSApplicationSupportDirectory, &appErr);
        }
        if (root.length == 0) {
            root = MCFIXCreateStore(NSDocumentDirectory, &docErr);
        }
#else
        root = MCFIXCreateStore(NSApplicationSupportDirectory, &appErr);
        if (root.length == 0) {
            root = MCFIXCreateStore(NSDocumentDirectory, &docErr);
        }
        if (root.length == 0) {
            root = MCFIXCreateStore(NSCachesDirectory, &cacheErr);
        }
#endif
        if (root.length == 0) {
            NSString *tmpVfs = [[NSTemporaryDirectory() stringByAppendingPathComponent:@"MinecraftStorageFix"]
                stringByAppendingPathComponent:@"GameData/vfs"];
            if ([[NSFileManager defaultManager] createDirectoryAtPath:tmpVfs
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil]) {
                root = tmpVfs;
                snprintf(gMCFIXRootSummary, sizeof(gMCFIXRootSummary), "tmp_fallback");
            } else {
                root = @"";
                snprintf(gMCFIXRootSummary, sizeof(gMCFIXRootSummary),
                         "NONE(app=%s doc=%s cache=%s)", appErr ?: "?", docErr ?: "?", cacheErr ?: "?");
                MCFIXLog(MCFIXLogCatError, @"Application Support, Documents, and Caches all unavailable");
            }
        } else {
            const char *chosen =
                [root containsString:@"/Library/Caches/"] ? "Caches" :
                [root containsString:@"/Library/Application Support/"] ? "AppSupport" :
                [root containsString:@"/Documents/"] ? "Documents" : "Other";
            snprintf(gMCFIXRootSummary, sizeof(gMCFIXRootSummary),
                     "%s(app=%s doc=%s cache=%s)", chosen, appErr ?: "ok", docErr ?: "ok", cacheErr ?: "ok");
        }
        MCFIXBypassHooksSet(prevBypass);
    });
    return root ?: @"";
}

static NSString *MCFIXWorldMigrationMarker(NSString *vfs) {
    return [vfs stringByAppendingPathComponent:@".mcfix-worlds-migrated"];
}

BOOL MCFIXInstallPersistentWorldStorageAt(NSString *vfs,
                                          NSString *liveLink,
                                          NSArray<NSString *> *legacyGamesRoots) {
    if (vfs.length == 0 || liveLink.length == 0) {
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    if (![fm createDirectoryAtPath:vfs withIntermediateDirectories:YES attributes:nil error:&err]) {
        MCFIXLog(MCFIXLogCatError, @"vfs root mkdir %@: %@", vfs, err);
        return NO;
    }
    NSString *persistent = [vfs stringByAppendingPathComponent:@"tmp/Temp/games"];
    BOOL migrated = [fm fileExistsAtPath:MCFIXWorldMigrationMarker(vfs)];
    NSMutableArray<NSString *> *sources = [NSMutableArray arrayWithObject:liveLink];
    if (!migrated) {
        [sources addObject:[liveLink stringByAppendingString:@".mcfix-migrated"]];
        for (NSString *root in legacyGamesRoots) {
            if (root.length > 0) {
                [sources addObject:root];
            }
        }
    }
    if (!MCFIXBindLiveDirectoryToPersistent(liveLink, persistent, sources)) {
        return NO;
    }
    NSString *marker = MCFIXWorldMigrationMarker(vfs);
    if (![fm fileExistsAtPath:marker]) {
        [@"1\n" writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    MCFIXExcludeItemFromBackup([NSURL fileURLWithPath:vfs isDirectory:YES]);
    return YES;
}

void MCFIXInstallPersistentWorldStorage(void) {
    BOOL prevBypass = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    @try {
        NSString *vfs = MCFIXResolvePersistentVFSRoot();
        if (vfs.length == 0) {
            return;
        }
        NSString *live = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Temp/games"];
        NSMutableArray<NSString *> *legacy = [NSMutableArray array];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *caches = [fm URLForDirectory:NSCachesDirectory
                                   inDomain:NSUserDomainMask
                          appropriateForURL:nil
                                     create:NO
                                      error:nil];
        if (caches.path.length > 0) {
            NSString *base = [caches.path stringByAppendingPathComponent:@"MinecraftStorageFix"];
            [legacy addObject:[base stringByAppendingPathComponent:@"GameData/vfs/tmp/Temp/games"]];
            [legacy addObject:[[base stringByAppendingPathComponent:@"GameData/vfs/tmp/Temp/games"]
                                  stringByAppendingString:@".mcfix-migrated"]];
            [legacy addObject:[base stringByAppendingPathComponent:@"GameData/vfs/Library/games"]];
            [legacy addObject:[base stringByAppendingPathComponent:@"GameData/vfs/Documents/games"]];
            [legacy addObject:[base stringByAppendingPathComponent:@"MinecraftSaves/games"]];
        }
        NSURL *appSupport = [fm URLForDirectory:NSApplicationSupportDirectory
                                       inDomain:NSUserDomainMask
                              appropriateForURL:nil
                                         create:NO
                                          error:nil];
        if (appSupport.path.length > 0) {
            [legacy addObject:[appSupport.path stringByAppendingPathComponent:@"MinecraftSaves/games"]];
        }
        NSURL *docs = [fm URLForDirectory:NSDocumentDirectory
                                 inDomain:NSUserDomainMask
                        appropriateForURL:nil
                                   create:NO
                                    error:nil];
        if (docs.path.length > 0) {
            [legacy addObject:[docs.path stringByAppendingPathComponent:@"MinecraftSaves/games"]];
        }
        NSString *home = NSHomeDirectory();
        [legacy addObject:[home stringByAppendingPathComponent:@"Library/games"]];
        [legacy addObject:[home stringByAppendingPathComponent:@"Documents/games"]];
        [legacy addObject:[vfs stringByAppendingPathComponent:@"Library/games"]];
        [legacy addObject:[vfs stringByAppendingPathComponent:@"Documents/games"]];

        if (MCFIXInstallPersistentWorldStorageAt(vfs, live, legacy)) {
            MCFIXLogOnce(MCFIXLogCatVFS, @"persistent_worlds",
                         @"live Temp/games -> %@", [vfs stringByAppendingPathComponent:@"tmp/Temp/games"]);
        }
    } @finally {
        MCFIXBypassHooksSet(prevBypass);
    }
}
