#import "MCFIXDeleteGuard.h"

#import <Foundation/Foundation.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

static int gFailed = 0;

static void expect(int cond, const char *message) {
    if (cond) {
        fprintf(stdout, "  ok  %s\n", message);
        return;
    }
    fprintf(stderr, "  FAIL %s\n", message);
    gFailed++;
}

static void writeFile(NSString *path, const char *body) {
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [@(body) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static int apply(NSString *path, int isRmdir, int sawGame, uintptr_t caller) {
    const char *c = path.fileSystemRepresentation;
    int decision = MCFIXDeleteGuardDecide(c, isRmdir, sawGame, caller);
    if (decision == 1) {
        return 0;
    }
    if (isRmdir) {
        return rmdir(c);
    }
    return unlink(c);
}

int main(void) {
    @autoreleasepool {
        NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [@"mcfix-wipe-" stringByAppendingString:[NSUUID UUID].UUIDString]];
        NSString *world = [base stringByAppendingPathComponent:
            @"tmp/Temp/games/com.mojang/minecraftWorlds/W1"];
        NSString *level = [world stringByAppendingPathComponent:@"level.dat"];
        NSString *db = [world stringByAppendingPathComponent:@"db/CURRENT"];
        NSString *icon = [world stringByAppendingPathComponent:@"world_icon.jpeg"];
        NSString *name = [world stringByAppendingPathComponent:@"levelname.txt"];
        NSString *sync = [world stringByAppendingPathComponent:@"db/MANIFEST-000001-SYNC-000001"];
        NSString *old = [world stringByAppendingPathComponent:@"level.dat_old"];
        writeFile(level, "live-level");
        writeFile(db, "live-db");
        writeFile(icon, "jpeg");
        writeFile(name, "W1");
        writeFile(sync, "temp-sync");
        writeFile(old, "old-level");

        const uintptr_t wipe = 0x100CA9100u;       // inside sub_100CA9074 (without UI scope)
        const uintptr_t queue = 0x100CA1200u;      // inside sub_100CA1138
        const uintptr_t preSync = 0x100CA7200u;    // inside sub_100CA718C
        const uintptr_t cloudDl = 0x100CA6100u;    // inside sub_100CA6048
        const uintptr_t cloudEvict = 0x100C77700u; // inside sub_100C776E4
        const uintptr_t uiBridge = 0x10035DA50u;   // inside sub_10035DA34 (Play deleteWorld)
        const uintptr_t storageDel = 0x10034D140u; // sub_10034D128 (Storage Settings)
        const uintptr_t leveldb = 0x100E75120u;    // leveldb::PosixEnv::DeleteFile
        const uintptr_t unknownGame = 0x100500000u;

        expect(apply(level, 0, 1, wipe) == 0, "unscoped wipe unlink of level.dat returns success");
        expect([[NSFileManager defaultManager] fileExistsAtPath:level],
               "unscoped wipe did not delete level.dat");
        expect(apply(db, 0, 1, queue) == 0, "queued removal returns success");
        expect([[NSFileManager defaultManager] fileExistsAtPath:db],
               "queued removal did not delete the database");
        expect(apply(db, 0, 1, cloudDl) == 0, "cloud download remove on db returns success");
        expect([[NSFileManager defaultManager] fileExistsAtPath:db],
               "cloud download did not delete db/CURRENT");
        expect(apply(icon, 0, 1, preSync) == 0, "pre-sync directory wipe returns success");
        expect([[NSFileManager defaultManager] fileExistsAtPath:icon],
               "pre-sync wipe did not delete the world icon");
        expect(apply(name, 0, 1, wipe) == 0 &&
                   [[NSFileManager defaultManager] fileExistsAtPath:name],
               "wipe did not delete levelname.txt");

        expect(apply(sync, 0, 1, wipe) == 0, "SYNC temp unlink is allowed");
        expect(![[NSFileManager defaultManager] fileExistsAtPath:sync],
               "cloud -SYNC- copy was actually removed");
        expect(apply(old, 0, 1, wipe) == 0, "level.dat_old cleanup is allowed");
        expect(![[NSFileManager defaultManager] fileExistsAtPath:old],
               "level.dat_old was actually removed");

        expect(apply(level, 0, 1, cloudEvict) == 0, "cloudEvict without import_lock returns success");
        expect([[NSFileManager defaultManager] fileExistsAtPath:level],
               "sub_100C776E4 without import_lock did not delete level.dat");
        expect(MCFIXDeleteGuardDecide(world.fileSystemRepresentation, 1, 1, cloudEvict) == 1,
               "sub_100C776E4 without import_lock refuses rmdir");

        NSString *ldb = [world stringByAppendingPathComponent:@"db/000014.ldb"];
        writeFile(ldb, "table");
        expect(MCFIXDeleteGuardDecide(ldb.fileSystemRepresentation, 0, 1, leveldb) == 0,
               "real LevelDB PosixEnv::DeleteFile allows .ldb maintenance");
        expect(apply(ldb, 0, 1, leveldb) == 0, "LevelDB maintenance unlink returns");
        expect(![[NSFileManager defaultManager] fileExistsAtPath:ldb],
               "LevelDB maintenance actually deleted the table");
        expect(MCFIXDeleteGuardDecide(level.fileSystemRepresentation, 0, 1, leveldb) == -1,
               "LevelDB caller cannot delete level.dat outside /db/");

        // NSFileManager/removefile fallback MUST refuse removing /db directory & /db/CURRENT!
        NSString *dbDir = [world stringByAppendingPathComponent:@"db"];
        expect(MCFIXDeleteGuardRefuseRemoval(dbDir.fileSystemRepresentation) == 1,
               "MCFIXDeleteGuardRefuseRemoval blocks removing /db directory");
        expect(MCFIXDeleteGuardRefuseRemoval(db.fileSystemRepresentation) == 1,
               "MCFIXDeleteGuardRefuseRemoval blocks removing /db/CURRENT");

        // Scoped UI world delete allows sub_100CA9074 for W1 ONLY (not W2 or minecraftWorlds).
        MCFIXPushUserWorldDeleteScope("W1");
        expect(MCFIXDeleteGuardDecide(db.fileSystemRepresentation, 0, 1, wipe) == 0,
               "scoped UI delete allows deleting W1/db/CURRENT via iCloudFS+0x78");
        expect(MCFIXDeleteGuardDecide(
                   [base stringByAppendingPathComponent:@"tmp/Temp/games/com.mojang/minecraftWorlds/W2/level.dat"].fileSystemRepresentation,
                   0, 1, wipe) == 1,
               "scoped UI delete for W1 refuses deleting unrelated world W2");
        MCFIXPopUserWorldDeleteScope();

        expect(apply(level, 0, 1, uiBridge) == 0, "Play UI delete unlink returns");
        expect(![[NSFileManager defaultManager] fileExistsAtPath:level],
               "Play UI delete actually removed level.dat");
        expect(apply(db, 0, 1, storageDel) == 0 &&
                   ![[NSFileManager defaultManager] fileExistsAtPath:db],
               "Storage UI delete actually removed the database");

        expect(apply(dbDir, 1, 1, uiBridge) == 0, "Play UI rmdir of db returns");
        expect(![[NSFileManager defaultManager] fileExistsAtPath:dbDir],
               "Play UI delete actually removed the db directory");

        writeFile([world stringByAppendingPathComponent:@"db/CURRENT"], "again");
        expect(apply([world stringByAppendingPathComponent:@"db"], 1, 1, wipe) == 0,
               "unscoped wipe rmdir returns success");
        expect([[NSFileManager defaultManager] fileExistsAtPath:
                    [world stringByAppendingPathComponent:@"db/CURRENT"]],
               "unscoped wipe rmdir did not delete the database directory");

        expect(MCFIXDeleteGuardDecide(level.fileSystemRepresentation, 0, 0, wipe) == -1,
               "a stack with no game frame falls back instead of guessing");
        writeFile(level, "restored");
        expect(MCFIXDeleteGuardDecide(level.fileSystemRepresentation, 0, 1, unknownGame) == -1,
               "an unidentified game caller falls back instead of deleting the world");

        // import_lock present -> sub_100C776E4 allowed.
        NSString *impWorld = [base stringByAppendingPathComponent:
            @"tmp/Temp/games/com.mojang/minecraftWorlds/IMP1"];
        writeFile([impWorld stringByAppendingPathComponent:@"import_lock"], "1");
        writeFile([impWorld stringByAppendingPathComponent:@"level.dat"], "tmp");
        expect(MCFIXDeleteGuardDecide(
                   [impWorld stringByAppendingPathComponent:@"level.dat"].fileSystemRepresentation,
                   0, 1, cloudEvict) == 0,
               "sub_100C776E4 allowed when import_lock is present");

        [[NSFileManager defaultManager] removeItemAtPath:base error:nil];
        fprintf(stdout, gFailed == 0 ? "PASS\n" : "FAIL %d\n", gFailed);
        return gFailed == 0 ? 0 : 1;
    }
}
