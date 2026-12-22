#import "Bootstrap.h"

#import <Foundation/Foundation.h>

#import "AchievementIcons.h"
#import "CatalogStub.h"
#import "../Marketplace/MCFIXEntitlementCatalog.h"
#import "../Marketplace/MCFIXMarketplaceIdentity.h"
#import "../Internal/MCFIXState.h"
#import "../Xbox/XBLIdentityCapture.h"
#import "MCFIXBypass.h"
#import "MCFIXDeleteGuard.h"
#import "MCFIXGameDataVFS.h"
#import "MCFIXLog.h"
#import "MCFIXPersistentRoot.h"
#import "MCFIXPosixOrigs.h"
#import "WorldIcon.h"

#ifndef MCFIX_TROLLSTORE
#define MCFIX_TROLLSTORE 0
#endif

#import <errno.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <stdio.h>
#import <sys/stat.h>
#import <unistd.h>

NSString *MCFIXGameDataVFSSandboxRoot(void) {
    // Library/Application Support (Documents if that cannot be created).
    // Caches and tmp are purgeable and are not the world store.
    return MCFIXResolvePersistentVFSRoot();
}

NSString *MCFIXGameDataVFSSandboxRootStd(void) {
    static NSString *sStdRoot = nil;
    static dispatch_once_t sStdOnce;
    dispatch_once(&sStdOnce, ^{
        sStdRoot = [MCFIXGameDataVFSSandboxRoot() stringByStandardizingPath];
    });
    return sStdRoot ?: @"";
}

/// True for normal POSIX file paths (leading `/`). Does not treat `file://` as absolute; game paths are always filesystem strings here.
/// IDA sub_10062E6AC / sub_100C7CBF4: world_icon.jpeg lives under the same redirected world folder as the save.
/// IDA sub_1005F5390: AchievementIcons stays on the tmp/minecraftpe VFS tail so mkdir and the hashed PNG share one tree.

/// Copy legacy on-container saves into the Caches VFS mirror so reads/writes stay consistent.
void MCFIXMigrateRealGameStorageToVFS(void) {
    static NSString *const kKey = @"MinecraftStorageFix_migrated_real_games_to_vfs_v1";
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kKey]) {
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *home = [NSHomeDirectory() stringByStandardizingPath];
    NSString *vfs = MCFIXGameDataVFSSandboxRoot();
    NSArray<NSString *> *relRoots = @[
        @"Library/games/com.mojang",
        @"Documents/games/com.mojang",
    ];
    for (NSString *rel in relRoots) {
        NSString *src = [[home stringByAppendingPathComponent:rel] stringByStandardizingPath];
        NSString *dst = [[vfs stringByAppendingPathComponent:rel] stringByStandardizingPath];
        BOOL srcDir = NO;
        if (![fm fileExistsAtPath:src isDirectory:&srcDir] || !srcDir) {
            continue;
        }
        BOOL dstDir = NO;
        if ([fm fileExistsAtPath:dst isDirectory:&dstDir] && dstDir) {
            continue;
        }
        [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
        NSError *err = nil;
        if ([fm copyItemAtPath:src toPath:dst error:&err]) {
            MCFIXLogOnce(MCFIXLogCatVFS, [NSString stringWithFormat:@"migrate_%@", src.lastPathComponent],
                         @"migrated %@ -> %@", src, dst);
        } else {
            MCFIXLog(MCFIXLogCatError, @"migrate failed %@ -> %@ err=%@", src, dst, err);
        }
    }
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

/// If `redirected` lives under the Caches VFS root, return the matching legacy $HOME path.
/// Mirror prefs/skins both ways so reads after relaunch hit the same files the game wrote.
void MCFIXSyncBidirectionalSkinAndPrefs(void) {
    static NSString *const kKey = @"MinecraftStorageFix_bidir_skin_prefs_v1";
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([[NSUserDefaults standardUserDefaults] boolForKey:kKey]) {
            return;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *vfsRoot = [[MCFIXGameDataVFSSandboxRoot()
            stringByAppendingPathComponent:@"Library/games/com.mojang"] stringByStandardizingPath];
        NSString *legRoot = [[NSHomeDirectory()
            stringByAppendingPathComponent:@"Library/games/com.mojang"] stringByStandardizingPath];
        NSArray<NSString *> *relNames = @[
            @"options.txt", @"options.txt.bak", @"launcher_profiles.json", @"launcher_settings.json",
        ];
        NSArray<NSString *> *relDirs = @[ @"skin_packs" ];
        void (^copyIfMissing)(NSString *, NSString *) = ^(NSString *src, NSString *dst) {
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:src isDirectory:&isDir]) {
                return;
            }
            if ([fm fileExistsAtPath:dst]) {
                return;
            }
            [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
            NSError *e = nil;
            if ([fm copyItemAtPath:src toPath:dst error:&e]) {
                MCFIXLogOnce(MCFIXLogCatVFS, [NSString stringWithFormat:@"bidir_%@", src.lastPathComponent],
                             @"bidir copy %@ -> %@", src.lastPathComponent, dst);
            }
        };
        for (NSString *name in relNames) {
            copyIfMissing([legRoot stringByAppendingPathComponent:name],
                          [vfsRoot stringByAppendingPathComponent:name]);
            copyIfMissing([vfsRoot stringByAppendingPathComponent:name],
                          [legRoot stringByAppendingPathComponent:name]);
        }
        for (NSString *dir in relDirs) {
            copyIfMissing([legRoot stringByAppendingPathComponent:dir],
                          [vfsRoot stringByAppendingPathComponent:dir]);
            copyIfMissing([vfsRoot stringByAppendingPathComponent:dir],
                          [legRoot stringByAppendingPathComponent:dir]);
        }
        NSString *vfsBase = MCFIXGameDataVFSSandboxRoot();
        NSString *legBase = NSHomeDirectory();
        NSArray<NSString *> *extraRelPaths = @[
            @"tmp/Temp/games/com.mojang/minecraftpe/options.txt",
            @"tmp/Temp/games/com.mojang/minecraftpe",
        ];
        for (NSString *rel in extraRelPaths) {
            copyIfMissing([[legBase stringByAppendingPathComponent:rel] stringByStandardizingPath],
                          [[vfsBase stringByAppendingPathComponent:rel] stringByStandardizingPath]);
            copyIfMissing([[vfsBase stringByAppendingPathComponent:rel] stringByStandardizingPath],
                          [[legBase stringByAppendingPathComponent:rel] stringByStandardizingPath]);
        }
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kKey];
    });
}

//  VFS sandbox tree + bundle seeds (Phase 3 storage layers only — no gate/RL hooks)
// ---------------------------------------------------------------------------

static void MCFIXCopyBundleResourceTree(NSString *bundleRel, NSString *vfsRel) {
    if (bundleRel.length == 0 || vfsRel.length == 0) {
        return;
    }
    NSString *src = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:bundleRel];
    NSString *dst = [[MCFIXGameDataVFSSandboxRoot() stringByAppendingPathComponent:vfsRel]
        stringByStandardizingPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:src isDirectory:&isDir] || !isDir) {
        return;
    }
    BOOL prevBypass = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:src];
    NSString *rel = nil;
    NSUInteger copied = 0;
    while ((rel = [en nextObject])) {
        NSString *srcFile = [src stringByAppendingPathComponent:rel];
        BOOL fileIsDir = NO;
        if (![fm fileExistsAtPath:srcFile isDirectory:&fileIsDir] || fileIsDir) {
            continue;
        }
        NSString *dstFile = [dst stringByAppendingPathComponent:rel];
        if ([fm fileExistsAtPath:dstFile]) {
            continue;
        }
        [fm createDirectoryAtPath:[dstFile stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
        NSError *err = nil;
        if ([fm copyItemAtPath:srcFile toPath:dstFile error:&err]) {
            copied++;
        }
    }
    MCFIXBypassHooksSet(prevBypass);
    if (copied > 0) {
        MCFIXLogOnce(MCFIXLogCatVFS, [NSString stringWithFormat:@"seed_%@", vfsRel],
                     @"seeded %lu files %@ -> %@", (unsigned long)copied, bundleRel, vfsRel);
    }
}

/// IDA: sub_1005F5390 loads tmp/minecraftpe/AchievementIcons/{CityHash64(xboxId)}.png.
/// Bundle only has UI chrome (clock, trophy, …) — not per-achievement art. Those PNGs
/// must come from Xbox (hex filenames). We seed chrome only; CityHash64 is for future
/// materialize when an Xbox id string is known.

static void MCFIXSeedEngineOptionsTxtInVFS(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *vfs = MCFIXGameDataVFSSandboxRoot();
        NSArray<NSString *> *relPaths = @[
            @"tmp/Temp/games/com.mojang/minecraftpe/options.txt",
            @"Library/games/com.mojang/options.txt",
            @"Documents/games/com.mojang/options.txt",
        ];
        static NSString *const kSeed =
            @"mp_username:Player\n"
            @"game_difficulty:1\n"
            @"ctrl_type:0\n";
        BOOL prevBypass = MCFIXBypassHooksActive();
        MCFIXBypassHooksSet(YES);
        for (NSString *rel in relPaths) {
            NSString *dst = [[vfs stringByAppendingPathComponent:rel] stringByStandardizingPath];
            if ([fm fileExistsAtPath:dst]) {
                continue;
            }
            [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
            NSError *err = nil;
            if ([kSeed writeToFile:dst atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
                MCFIXLogOnce(MCFIXLogCatVFS, @"options_seed", @"seeded options.txt @ %@", dst);
            }
            NSString *leg = [[NSHomeDirectory() stringByAppendingPathComponent:rel]
                stringByStandardizingPath];
            if (![fm fileExistsAtPath:leg]) {
                [fm createDirectoryAtPath:[leg stringByDeletingLastPathComponent]
              withIntermediateDirectories:YES
                               attributes:nil
                                    error:nil];
                if ([kSeed writeToFile:leg atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
                    MCFIXLogOnce(MCFIXLogCatVFS, @"options_legacy", @"seeded legacy options.txt @ %@", leg);
                }
            }
        }
        MCFIXBypassHooksSet(prevBypass);
    });
}

static void MCFIXEnsureGameVFSSandboxTree(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *vfs = MCFIXGameDataVFSSandboxRoot();
    NSArray<NSString *> *relPaths = @[
        @"Library/games/com.mojang/skin_packs",
        @"Library/games/com.mojang/minecraftpe",
        @"Library/games/com.mojang/premium_cache",
        @"Library/games/com.mojang/premium_cache/skin_packs",
        @"tmp/Temp/games/com.mojang/minecraftpe",
        @"tmp/Temp/games/com.mojang/skin_packs",
        @"tmp/minecraftpe",
        @"tmp/minecraftpe/AchievementIcons",
        @"tmp/minecraftpe/resource_pack_download_cache",
        @"tmp/minecraftpe/games/com.mojang/minecraftpe",
        @"tmp/minecraftpe/games/com.mojang/skin_packs",
    ];
    BOOL prevBypass = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    for (NSString *rel in relPaths) {
        NSString *dst = [[vfs stringByAppendingPathComponent:rel] stringByStandardizingPath];
        [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
    }
    MCFIXBypassHooksSet(prevBypass);
}

/// IDA: clientId.txt and external_servers.txt under minecraftpe roots.
/// global_resource_packs.json is intentionally not created. sub_10057D44C
/// reads Temp/games/com.mojang/minecraftpe/global_resource_packs.json, and an
/// empty array replaces the bundle vanilla pack.
static void MCFIXSeedMinecraftPEConfigFilesInVFS(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *vfs = MCFIXGameDataVFSSandboxRoot();
        NSArray<NSString *> *peDirs = @[
            @"Library/games/com.mojang/minecraftpe",
            @"tmp/minecraftpe",
            @"tmp/Temp/games/com.mojang/minecraftpe",
            @"tmp/minecraftpe/games/com.mojang/minecraftpe",
        ];
        NSString *clientId = [[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-"
                                                                                    withString:@""];
        if (clientId.length == 0) {
            clientId = @"mcfixdefaultclientid00";
        }
        NSString *clientBody = [clientId stringByAppendingString:@"\n"];
        static NSString *const kExternalServers = @"\n";
        BOOL prevBypass = MCFIXBypassHooksActive();
        MCFIXBypassHooksSet(YES);
        // sub_10057D44C reads Temp/games/com.mojang/minecraftpe/global_resource_packs.json.
        // A stub of "[]" is an explicit empty pack list. Leave the file absent so
        // the game keeps the bundle vanilla pack (gamerpic, world icon, achievements).
        NSArray<NSString *> *packListDirs = @[
            [vfs stringByAppendingPathComponent:@"tmp/Temp/games/com.mojang/minecraftpe"],
            [vfs stringByAppendingPathComponent:@"tmp/minecraftpe"],
            [vfs stringByAppendingPathComponent:@"Library/games/com.mojang/minecraftpe"],
            [NSHomeDirectory() stringByAppendingPathComponent:@"tmp/Temp/games/com.mojang/minecraftpe"],
            [NSHomeDirectory() stringByAppendingPathComponent:@"tmp/minecraftpe"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"minecraftpe"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"Temp/games/com.mojang/minecraftpe"],
        ];
        for (NSString *dir in packListDirs) {
            NSString *stub = [dir stringByAppendingPathComponent:@"global_resource_packs.json"];
            NSData *body = [NSData dataWithContentsOfFile:stub];
            if (body == nil) {
                continue;
            }
            NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
            NSString *trimmed = [text stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([trimmed isEqualToString:@"[]"]) {
                [fm removeItemAtPath:stub error:nil];
            }
        }
        for (NSString *dirRel in peDirs) {
            NSString *dir = [[vfs stringByAppendingPathComponent:dirRel] stringByStandardizingPath];
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            NSDictionary<NSString *, NSString *> *files = @{
                @"clientId.txt" : clientBody,
                @"external_servers.txt" : kExternalServers,
            };
            for (NSString *name in files) {
                NSString *dst = [dir stringByAppendingPathComponent:name];
                if ([fm fileExistsAtPath:dst]) {
                    continue;
                }
                NSError *err = nil;
                if ([files[name] writeToFile:dst atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
                    MCFIXLogOnce(MCFIXLogCatVFS, [NSString stringWithFormat:@"cfg_%@_%@", dirRel, name],
                                 @"seeded %@/%@", dirRel, name);
                }
            }
        }
        MCFIXBypassHooksSet(prevBypass);
    });
}

/// IDA sub_100C9BCEC passes NSTemporaryDirectory()/Temp into sub_1006E64E0.
/// The external root is that Temp directory, not Library/games. An empty
/// directory named world_icon or achievement on that root is what the UI
/// texture lookup (sub_10035A088 appends "/world_icon") opens, and a directory
/// is not a JPEG, so the renderer shows the missing texture.
static BOOL MCFIXVFSPathIsSymlink(NSString *path) {
    struct stat st;
    const char *c = path.fileSystemRepresentation;
    if (c == NULL || lstat(c, &st) != 0) {
        return NO;
    }
    return S_ISLNK(st.st_mode);
}

static void MCFIXRemoveShadowTextureDirs(NSString *gamesRoot) {
    if (gamesRoot.length == 0 || MCFIXVFSPathIsSymlink(gamesRoot)) {
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *rels = @[
        @"com.mojang/resource_packs/vanilla/textures/ui/world_icon",
        @"com.mojang/resource_packs/vanilla/textures/ui/achievement",
    ];
    BOOL prev = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    for (NSString *rel in rels) {
        NSString *path = [gamesRoot stringByAppendingPathComponent:rel];
        if (MCFIXVFSPathIsSymlink(path)) {
            continue;
        }
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:path isDirectory:&isDir] && isDir) {
            [fm removeItemAtPath:path error:nil];
        }
    }
    // An empty external vanilla pack (no manifest) replaces the bundle pack
    // and every UI texture, including gamerpic.png, becomes the missing texture.
    NSString *vanilla = [gamesRoot stringByAppendingPathComponent:
        @"com.mojang/resource_packs/vanilla"];
    NSString *manifest = [vanilla stringByAppendingPathComponent:@"manifest.json"];
    BOOL vanillaDir = NO;
    if (!MCFIXVFSPathIsSymlink(vanilla) &&
        [fm fileExistsAtPath:vanilla isDirectory:&vanillaDir] && vanillaDir &&
        ![fm fileExistsAtPath:manifest]) {
        [fm removeItemAtPath:vanilla error:nil];
    }
    MCFIXBypassHooksSet(prev);
}

static void MCFIXRemoveCachedShadowTextureDirs(void) {
    NSString *vfs = MCFIXGameDataVFSSandboxRoot();
    for (NSString *rel in @[ @"tmp/Temp/games", @"Library/games", @"Documents/games" ]) {
        NSString *root = [[vfs stringByAppendingPathComponent:rel] stringByStandardizingPath];
        MCFIXRemoveShadowTextureDirs(root);
    }
}

void MCFIXInstallVFSSandboxLayers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        BOOL prevVFS = MCFIXBypassHooksActive();
        MCFIXBypassHooksSet(YES);
        MCFIXInstallPersistentWorldStorage();
        MCFIXBypassHooksSet(prevVFS);
        MCFIXRemoveCachedShadowTextureDirs();
        MCFIXEnsureGameVFSSandboxTree();
        MCFIXSeedEngineOptionsTxtInVFS();
        MCFIXSeedAchievementIconsFromBundle();
        MCFIXLogWorldIconBootProbe();
        MCFIXLogAchievementIconBootProbe();
        MCFIXSeedMinecraftPEConfigFilesInVFS();
        MCFIXLogOnce(MCFIXLogCatVFS, @"sandbox_tree",
                     @"sandbox tree + options + AchievementIcons + minecraftpe config seeds");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSUInteger synced = MCFIXSyncAchievementIconsBidirectional();
            if (synced > 0) {
                MCFIXLog(MCFIXLogCatVFS, @"ACH sync boot copied=%lu files (vfs<->home)", (unsigned long)synced);
            }
            MCFIXLogAchievementIconBootProbe();
            MCFIXLogWorldIconBootProbe();
        });
    });
}

NSString *MCFIXMinecraftSavesBasePath(void) {
    // Same directory the live Temp/games symlink targets. Not Caches.
    return MCFIXResolvePersistentVFSRoot();
}

const char *MCFIXMinecraftSavesBasePathUTF8(void) {
    static char buf[PATH_MAX];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *p = MCFIXMinecraftSavesBasePath();
        if (![p getFileSystemRepresentation:buf maxLength:sizeof(buf)]) {
            const char *u8 = p.UTF8String;
            if (u8) {
                (void)snprintf(buf, sizeof(buf), "%s", u8);
            } else {
                buf[0] = '\0';
            }
        }
    });
    return buf;
}

// IDA: purchaseReceipt @ CatalogItem+120 → sub_100697EA8 vtable+16 → sub_100697B24 (Base64 decode)
// → sub_100663D38 keeps every other byte (UTF-16LE → ASCII) → sub_101069414 (string move)
// → sub_10106A36C (RapidJSON). Outer JSON field is Base64(UTF-16LE(inner UTF-8 JSON)).
//
// sub_100663098: std::string::operator=(item+88, identity) from sub_100661820 before sub_100663D38.
// sub_100663D38: ownerId length must be > 0 (!v13 @ 0x100663F50) and byte-equal to item+88.
// Offline sub_100661820 → "" fails both checks; use static XUID for .ent + receipts + hash path.

static NSString *const kMCFIXMojangCreatorId = @"00000000-0000-0000-0009-000000000000";
static os_unfair_lock gMCFIXEntitlementEnsureLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *gMCFIXEnsuredEntitlementPaths = nil;
static _Thread_local BOOL gMCFIXEntitlementFileMutation = NO;

BOOL MCFIXEntitlementFileMutationInProgress(void) {
    return gMCFIXEntitlementFileMutation;
}

static BOOL MCFIXEntitlementFileExistsAtPath(NSString *entPath) {
    if (entPath.length == 0) {
        return NO;
    }
    const char *p = entPath.fileSystemRepresentation;
    if (!p) {
        return NO;
    }
    struct stat st;
    return stat(p, &st) == 0 && S_ISREG(st.st_mode);
}

static NSString *MCFIXDecodePurchaseReceiptJSONString(NSString *encodedReceipt) {
    if (encodedReceipt.length == 0) {
        return nil;
    }
    NSData *data = [[NSData alloc] initWithBase64EncodedString:encodedReceipt options:0];
    if (data.length < 2) {
        return nil;
    }
    NSMutableData *utf8 = [NSMutableData dataWithCapacity:data.length / 2];
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i + 1 < data.length; i += 2) {
        if (bytes[i] == 0 && bytes[i + 1] != 0) {
            break;
        }
        uint8_t ch = bytes[i];
        [utf8 appendBytes:&ch length:1];
    }
    if (utf8.length == 0) {
        return nil;
    }
    return [[NSString alloc] initWithData:utf8 encoding:NSUTF8StringEncoding];
}

static BOOL MCFIXPurchaseReceiptOwnerIdMatches(NSString *encodedReceipt, NSString *expectedOwnerId) {
    NSString *innerJSON = MCFIXDecodePurchaseReceiptJSONString(encodedReceipt);
    if (innerJSON.length == 0) {
        return NO;
    }
    NSData *jsonData = [innerJSON dataUsingEncoding:NSUTF8StringEncoding];
    if (jsonData.length == 0) {
        return NO;
    }
    NSError *err = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&err];
    if (![parsed isKindOfClass:[NSDictionary class]] || err) {
        return NO;
    }
    NSString *ownerId = [(NSDictionary *)parsed objectForKey:@"ownerId"];
    if (![ownerId isKindOfClass:[NSString class]]) {
        return NO;
    }
    return [ownerId isEqualToString:expectedOwnerId ?: @""];
}

BOOL MCFIXProductionEntitlementFileIsValidAtPath(NSString *entPath, NSString *expectedOwnerId) {
    if (entPath.length == 0) {
        return NO;
    }
    const char *pathC = entPath.fileSystemRepresentation;
    if (!pathC) {
        return NO;
    }
    struct stat st;
    if (stat(pathC, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 128) {
        return NO;
    }

    NSError *readErr = nil;
    NSData *jsonData = [NSData dataWithContentsOfFile:entPath options:0 error:&readErr];
    if (jsonData.length == 0 || readErr) {
        return NO;
    }

    NSError *parseErr = nil;
    id rootObj = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&parseErr];
    if (![rootObj isKindOfClass:[NSDictionary class]] || parseErr) {
        return NO;
    }
    NSDictionary *root = (NSDictionary *)rootObj;

    id inventory = root[@"Inventory"];
    if (![inventory isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    id items = [(NSDictionary *)inventory objectForKey:@"items"];
    if (![items isKindOfClass:[NSArray class]]) {
        return NO;
    }
    if ([(NSArray *)items count] < (NSInteger)kMCFIXProductionEntitlementCatalogCount) {
        return NO;
    }

    NSDictionary *firstItem = [(NSArray *)items firstObject];
    if (![firstItem isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    NSString *purchaseReceipt = firstItem[@"purchaseReceipt"];
    if (![purchaseReceipt isKindOfClass:[NSString class]] || purchaseReceipt.length == 0) {
        return NO;
    }
    if (!MCFIXPurchaseReceiptOwnerIdMatches(purchaseReceipt, expectedOwnerId)) {
        return NO;
    }

    NSString *outerReceipt = root[@"EntitlementReceipt"];
    if (![outerReceipt isKindOfClass:[NSString class]] || outerReceipt.length == 0) {
        return NO;
    }
    return MCFIXPurchaseReceiptOwnerIdMatches(outerReceipt, expectedOwnerId);
}

void MCFIXScheduleEntitlementCatalogReload(void) {
}

void MCFIXInvalidateEntitlementOwnerCache(void) {
    os_unfair_lock_lock(&gMCFIXEntitlementEnsureLock);
    [gMCFIXEnsuredEntitlementPaths removeAllObjects];
    os_unfair_lock_unlock(&gMCFIXEntitlementEnsureLock);
}

NSString *MCFIXReceiptOwnerIdForEntitlementProfile(NSString *activeXUID) {
    if (activeXUID == nil) {
        return MCFIXActiveProfileIdentity();
    }
    if (activeXUID.length == 0) {
        return @"";
    }
    return MCFIXSanitizedProfileIdentityOrOffline(activeXUID);
}

static NSString *MCFIXOwnerIdForEntitlementEnsure(NSString *activeXUID) {
    return MCFIXReceiptOwnerIdForEntitlementProfile(activeXUID);
}

NSString *MCFIXActiveProfileIdentity(void) {
    NSString *live = MCFIXCopyActiveLiveXUID();
    if (MCFIXProfileIdentityIsValidNumericXUID(live)) {
        return live;
    }
    NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];
    for (NSString *key in @[ @"last_xuid", @"MCFIX_XboxIdentity", @"MCFIX_MarketplaceIdentity" ]) {
        NSString *identity = [defs stringForKey:key];
        if (MCFIXProfileIdentityIsValidNumericXUID(identity)) {
            return identity;
        }
    }
    return MCFIXOfflineMarketplaceIdentity;
}

static NSUInteger MCFIXEntitlementIdentityHash(NSString *identity) {
    if (identity.length == 0) {
        return 0;
    }
    uint32_t hash = 0;
    for (NSUInteger i = 0; i < identity.length; i++) {
        unsigned char c = (unsigned char)[identity characterAtIndex:i];
        hash = (uint32_t)c + 31u * hash;
    }
    return (NSUInteger)hash;
}

NSString *MCFIXEntitlementStorageFileNameForIdentity(NSString *identity) {
    if (identity.length == 0) {
        return @"0.ent";
    }
    NSUInteger hash = MCFIXEntitlementIdentityHash(identity);
    return [NSString stringWithFormat:@"%lu.ent", (unsigned long)hash];
}

NSString *MCFIXEntitlementStorageFileName(void) {
    return MCFIXEntitlementStorageFileNameForIdentity(MCFIXActiveProfileIdentity());
}

BOOL MCFIXEnsureEntitlementFileAtPath(NSString *entPath, NSString *activeXUID) {
    (void)entPath;
    (void)activeXUID;
    return NO;
}

void MCFIXEnsureProductionEntitlementAtStorageRoot(NSString *storageRoot) {
    (void)storageRoot;
}

/// Inner receipt JSON: itemType + creatorId (must match outer Inventory creatorId) + ownerId (matches item+88).
static NSString *MCFIXBuildPurchaseReceiptInnerPayload(NSString *itemTypeUUID, NSString *ownerId) {
    return [NSString stringWithFormat:
        @"{\"itemType\":\"%@\",\"creatorId\":\"%@\",\"ownerId\":\"%@\"}",
        itemTypeUUID, kMCFIXMojangCreatorId, ownerId ?: @""];
}

static NSString *MCFIXEncodePurchaseReceiptInnerJSON(NSString *innerJSON) {
    if (innerJSON.length == 0) {
        return @"";
    }
    NSData *utf8 = [innerJSON dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length == 0) {
        return @"";
    }
    NSMutableData *utf16le = [NSMutableData dataWithCapacity:utf8.length * 2];
    const unsigned char *bytes = utf8.bytes;
    for (NSUInteger i = 0; i < utf8.length; i++) {
        uint8_t pair[2] = { bytes[i], 0 };
        [utf16le appendBytes:pair length:2];
    }
    return [utf16le base64EncodedStringWithOptions:0] ?: @"";
}

static NSDictionary *MCFIXEntitlementInventoryItem(NSString *productId,
                                                   NSString *typeUUID,
                                                   NSString *friendlyName,
                                                   NSString *ownerId) {
    NSString *inner = MCFIXBuildPurchaseReceiptInnerPayload(typeUUID, ownerId);
    return @{
        @"type" : typeUUID,
        @"quantity" : @1,
        @"productId" : productId,
        @"friendlyName" : friendlyName,
        @"creatorId" : kMCFIXMojangCreatorId,
        @"purchaseReceipt" : MCFIXEncodePurchaseReceiptInnerJSON(inner),
    };
}

BOOL MCFIXGenerateProductionEntitlementFile(NSString *targetPath, NSString *ownerId) {
    if (targetPath.length == 0) {
        return NO;
    }
    NSString *receiptOwner = ownerId ?: @"";
    NSMutableArray<NSDictionary *> *items =
        [NSMutableArray arrayWithCapacity:kMCFIXProductionEntitlementCatalogCount];
    for (size_t i = 0; i < kMCFIXProductionEntitlementCatalogCount; i++) {
        const MCFIXEntitlementCatalogEntry *e = &kMCFIXProductionEntitlementCatalog[i];
        [items addObject:MCFIXEntitlementInventoryItem(@(e->productId), @(e->typeUUID),
                                                         @(e->friendlyName), receiptOwner)];
    }

    NSString *entitlementReceiptInner = [NSString stringWithFormat:
        @"{\"OwnerId\":\"%@\",\"DeviceId\":\"\"}", receiptOwner];
    NSDictionary *root = @{
        @"Balance" : @0,
        @"EntitlementReceipt" : MCFIXEncodePurchaseReceiptInnerJSON(entitlementReceiptInner),
        @"Inventory" : @{ @"items" : items },
    };

    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:root options:0 error:&err];
    if (!json || err) {
        MCFIXLog(MCFIXLogCatError, @"0.ent JSON build failed: %@", err);
        return NO;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [targetPath stringByDeletingLastPathComponent];
    BOOL prevBypass = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL ok = [json writeToFile:targetPath options:NSDataWritingAtomic error:&err];
    if (ok) {
        MCFIXLogOnce(MCFIXLogCatVFS, [NSString stringWithFormat:@"ent_seed_%@", targetPath.lastPathComponent],
                     @"wrote production entitlement (%lu items, ownerId='%@') @ %@",
                     (unsigned long)items.count, receiptOwner, targetPath);
    } else {
        MCFIXLog(MCFIXLogCatError, @"0.ent write failed %@: %@", targetPath, err);
    }
    MCFIXBypassHooksSet(prevBypass);
    return ok;
}

void MCFIXGenerateDefaultProductionEntitlementFile(NSString *targetPath, NSString *activeXUID) {
    NSString *ownerId = MCFIXOwnerIdForEntitlementEnsure(activeXUID);
    MCFIXGenerateProductionEntitlementFile(targetPath, ownerId);
}

void MCFIXEnsureMinecraftSavesAndMigrateFromTempIfNeeded(void) {
    // Do not move Temp/games into Caches. That directory is purged, and moving
    // it detaches the world folder from the path sub_1006E64E0 scans.
    // Migration copies worlds into Application Support and leaves Temp/games
    // as a symlink. InstallVFSSandboxLayers calls this again; both are safe.
    BOOL prev = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    MCFIXInstallPersistentWorldStorage();
    MCFIXBypassHooksSet(prev);
    MCFIXDiagSnapshotWorlds("boot_migrate", "after_persistent_root");
}
