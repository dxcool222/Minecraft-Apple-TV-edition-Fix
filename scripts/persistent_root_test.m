#import "MCFIXPersistentRoot.h"

#import <Foundation/Foundation.h>
#import <limits.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

static int gFailed = 0;

static void expect(BOOL cond, NSString *message) {
    if (cond) {
        fprintf(stdout, "  ok  %s\n", message.UTF8String);
        return;
    }
    fprintf(stderr, "  FAIL %s\n", message.UTF8String);
    gFailed++;
}

static void writeFile(NSString *path, NSString *body, NSDate *mtime) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];
    [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    if (mtime != nil) {
        [fm setAttributes:@{NSFileModificationDate : mtime} ofItemAtPath:path error:nil];
    }
}

static void makeWorld(NSString *gamesRoot, NSString *wid, NSString *level, NSString *db, NSDate *mtime) {
    NSString *world = [gamesRoot stringByAppendingPathComponent:
        [@"com.mojang/minecraftWorlds" stringByAppendingPathComponent:wid]];
    writeFile([world stringByAppendingPathComponent:@"level.dat"], level, mtime);
    writeFile([world stringByAppendingPathComponent:@"db/CURRENT"], db, nil);
    writeFile([world stringByAppendingPathComponent:@"levelname.txt"], wid, nil);
    writeFile([world stringByAppendingPathComponent:@"world_icon.jpeg"], @"jpeg-bytes", nil);
}

static NSString *readFile(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
}

static BOOL excluded(NSString *path) {
    id value = nil;
    [[NSURL fileURLWithPath:path isDirectory:YES] getResourceValue:&value
                                                            forKey:NSURLIsExcludedFromBackupKey
                                                             error:nil];
    return [value isKindOfClass:[NSNumber class]] && [value boolValue];
}

int main(void) {
    @autoreleasepool {
        NSString *base = [NSTemporaryDirectory()
            stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
        NSString *vfs = [base stringByAppendingPathComponent:@"AppSupport/MinecraftStorageFix/GameData/vfs"];
        NSString *liveParent = [base stringByAppendingPathComponent:@"tmp/Temp"];
        NSString *live = [liveParent stringByAppendingPathComponent:@"games"];
        NSString *legacy = [base stringByAppendingPathComponent:@"Caches/GameData/vfs/tmp/Temp/games"];
        NSString *persistent = [vfs stringByAppendingPathComponent:@"tmp/Temp/games"];
        NSDate *older = [NSDate dateWithTimeIntervalSince1970:1700000000];
        NSDate *newer = [NSDate dateWithTimeIntervalSince1970:1700001000];
        NSDate *newest = [NSDate dateWithTimeIntervalSince1970:1700002000];

        makeWorld(live, @"W1", @"level-v2", @"db-v2", newer);
        makeWorld(legacy, @"W1", @"level-v1", @"db-v1", older);
        makeWorld(legacy, @"W2", @"level-w2", @"db-w2", newer);
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:[legacy stringByAppendingPathComponent:
                                      @"com.mojang/resource_packs/vanilla/textures/ui/world_icon"]
            withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:[legacy stringByAppendingPathComponent:
                                      @"com.mojang/resource_packs/vanilla/textures/ui/achievement"]
            withIntermediateDirectories:YES attributes:nil error:nil];

        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"first init");

        struct stat st;
        expect(lstat(live.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode), @"live path is a symlink");
        char linkbuf[PATH_MAX];
        ssize_t n = readlink(live.fileSystemRepresentation, linkbuf, sizeof(linkbuf) - 1);
        expect(n > 0, @"readlink");
        if (n > 0) {
            linkbuf[n] = 0;
        }
        char canon[PATH_MAX];
        expect(realpath(persistent.fileSystemRepresentation, canon) != NULL, @"persistent realpath");
        expect(n > 0 && strcmp(linkbuf, canon) == 0, @"symlink targets the persistent games directory");

        NSString *w1 = [persistent stringByAppendingPathComponent:@"com.mojang/minecraftWorlds/W1"];
        NSString *w2 = [persistent stringByAppendingPathComponent:@"com.mojang/minecraftWorlds/W2"];
        expect([readFile([w1 stringByAppendingPathComponent:@"level.dat"]) isEqualToString:@"level-v2"],
               @"older legacy level.dat did not replace the newer live save");
        expect([readFile([w1 stringByAppendingPathComponent:@"db/CURRENT"]) isEqualToString:@"db-v2"],
               @"older import left the database in place");
        expect([readFile([w1 stringByAppendingPathComponent:@"levelname.txt"]) isEqualToString:@"W1"],
               @"levelname.txt kept");
        expect([readFile([w1 stringByAppendingPathComponent:@"world_icon.jpeg"]) isEqualToString:@"jpeg-bytes"],
               @"world icon file kept inside the world");
        expect([readFile([w2 stringByAppendingPathComponent:@"level.dat"]) isEqualToString:@"level-w2"],
               @"legacy-only world migrated");
        expect([readFile([w2 stringByAppendingPathComponent:@"db/CURRENT"]) isEqualToString:@"db-w2"],
               @"legacy-only world database migrated");
        NSArray *ids = [fm contentsOfDirectoryAtPath:[persistent stringByAppendingPathComponent:
                                                         @"com.mojang/minecraftWorlds"] error:nil];
        expect(ids.count == 2, @"one directory per world id");
        expect(![fm fileExistsAtPath:[persistent stringByAppendingPathComponent:
                                        @"com.mojang/resource_packs/vanilla"]],
               @"empty vanilla pack was not copied onto the games root");
        expect(excluded(persistent), @"persistent games directory excluded from backup");
        expect(excluded(w1), @"world directory excluded from backup");

        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"second init is a no-op success");
        expect([readFile([w1 stringByAppendingPathComponent:@"level.dat"]) isEqualToString:@"level-v2"],
               @"second init did not rewrite level.dat");
        expect(lstat(live.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode), @"symlink still in place");

        NSError *rmErr = nil;
        expect([fm removeItemAtPath:liveParent error:&rmErr], @"delete temporary directory");
        expect([fm fileExistsAtPath:[w1 stringByAppendingPathComponent:@"level.dat"]],
               @"deleting tmp did not delete the persistent world");
        expect([fm fileExistsAtPath:[w1 stringByAppendingPathComponent:@"db/CURRENT"]],
               @"deleting tmp did not delete the world database");
        [fm createDirectoryAtPath:liveParent withIntermediateDirectories:YES attributes:nil error:nil];
        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"init after tmp deletion");
        expect(lstat(live.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode), @"symlink restored");
        expect([readFile([w1 stringByAppendingPathComponent:@"level.dat"]) isEqualToString:@"level-v2"],
               @"level.dat survived tmp deletion and re-init");
        expect([readFile([w2 stringByAppendingPathComponent:@"db/CURRENT"]) isEqualToString:@"db-w2"],
               @"second world survived tmp deletion");
        ids = [fm contentsOfDirectoryAtPath:[persistent stringByAppendingPathComponent:
                                                @"com.mojang/minecraftWorlds"] error:nil];
        expect(ids.count == 2, @"re-init did not duplicate worlds from the legacy copy");

        expect([fm removeItemAtPath:w2 error:nil], @"delete W2 from the store");
        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"init after a local delete");
        expect(![fm fileExistsAtPath:w2], @"deleted world was not restored from the legacy copy");

        expect([fm removeItemAtPath:live error:nil], @"remove symlink without following it");
        expect([fm fileExistsAtPath:w1], @"removing the symlink left the world bytes");
        makeWorld(live, @"W1", @"level-old", @"db-old", older);
        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"init with an older live directory");
        expect([readFile([w1 stringByAppendingPathComponent:@"level.dat"]) isEqualToString:@"level-v2"],
               @"older live level.dat did not overwrite the stored save");
        expect([readFile([w1 stringByAppendingPathComponent:@"db/CURRENT"]) isEqualToString:@"db-v2"],
               @"older live database did not overwrite the stored database");
        expect(lstat(live.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode),
               @"live path returned to the persistent store");

        expect([fm removeItemAtPath:live error:nil], @"remove symlink before newer import");
        expect([fm fileExistsAtPath:w1], @"world still present before newer import");
        makeWorld(live, @"W1", @"level-v3", @"db-v3", newest);
        writeFile([[live stringByAppendingPathComponent:@"com.mojang/minecraftWorlds/W1"]
                      stringByAppendingPathComponent:@"extra.meta"],
                  @"meta", nil);
        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"init with a newer live directory");
        expect([readFile([w1 stringByAppendingPathComponent:@"level.dat"]) isEqualToString:@"level-v3"],
               @"newer level.dat replaced the stored save");
        expect([readFile([w1 stringByAppendingPathComponent:@"db/CURRENT"]) isEqualToString:@"db-v3"],
               @"newer import replaced the whole world database");
        expect([readFile([w1 stringByAppendingPathComponent:@"levelname.txt"]) isEqualToString:@"W1"],
               @"newer import kept levelname.txt");
        expect([readFile([w1 stringByAppendingPathComponent:@"extra.meta"]) isEqualToString:@"meta"],
               @"newer import kept world metadata");

        NSString *vanilla = [persistent stringByAppendingPathComponent:@"com.mojang/resource_packs/vanilla"];
        [fm createDirectoryAtPath:[vanilla stringByAppendingPathComponent:@"textures/ui/world_icon"]
            withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:[vanilla stringByAppendingPathComponent:@"textures/ui/achievement"]
            withIntermediateDirectories:YES attributes:nil error:nil];
        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"scrub empty texture dirs");
        expect(![fm fileExistsAtPath:vanilla], @"empty vanilla pack removed");

        [fm createDirectoryAtPath:vanilla withIntermediateDirectories:YES attributes:nil error:nil];
        writeFile([vanilla stringByAppendingPathComponent:@"manifest.json"], @"{}\n", nil);
        writeFile([vanilla stringByAppendingPathComponent:@"textures/gui/newgui/gamerpic.png"], @"png", nil);
        expect(MCFIXInstallPersistentWorldStorageAt(vfs, live, @[ legacy ]), @"keep a real resource pack");
        expect([fm fileExistsAtPath:[vanilla stringByAppendingPathComponent:@"manifest.json"]],
               @"vanilla pack with manifest.json remains");
        expect([fm fileExistsAtPath:[vanilla stringByAppendingPathComponent:@"textures/gui/newgui/gamerpic.png"]],
               @"pack texture remains");

        [fm removeItemAtPath:base error:nil];
        fprintf(stdout, gFailed == 0 ? "PASS\n" : "FAIL %d\n", gFailed);
        return gFailed == 0 ? 0 : 1;
    }
}
