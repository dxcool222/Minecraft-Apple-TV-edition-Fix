#import "MCFIXDeleteGuard.h"

#import "MCFIXBypass.h"
#import "MCFIXPersistentRoot.h"
#import "../Internal/MCFIXInlineHook.h"

#import <errno.h>
#import <execinfo.h>
#import <dirent.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <time.h>
#import <unistd.h>

// Unslid IDA ranges (base 0x100000000; end is exclusive).

typedef struct {
    uintptr_t lo;
    uintptr_t hi;
} MCFIXAddrRange;

// 1) Explicit Play / Edit-World screen deletion UI & bridge functions.
static const MCFIXAddrRange kMCFIXWorldDeleteUIRanges[] = {
    {0x10032FCDCu, 0x100330A7Cu}, // sub_10032FCDC (Edit World delete button immediate)
    {0x1003355DCu, 0x100335698u}, // sub_1003355DC (Edit World delete modal confirm)
    {0x10035DA34u, 0x10035DB00u}, // sub_10035DA34 (MinecraftGame deleteWorld bridge)
};

// 2) WorldStorage::deleteLevel (+0x48 on 0x10154A880) and iCloudFS::deleteWorld (+0x78).
static const uintptr_t kMCFIXWorldStorageDeleteLo = 0x100C76C98u;
static const uintptr_t kMCFIXWorldStorageDeleteHi = 0x100C76D48u;

// 3) Storage Settings UI delete helpers (legacy single-item delete from Storage settings).
static const MCFIXAddrRange kMCFIXStorageSettingsDeleteRanges[] = {
    {0x10034D128u, 0x10034D180u}, // sub_10034D128
    {0x10034DA18u, 0x10034DA74u}, // sub_10034DA18
};

// 4) Sync / wipe / cloud-overwrite callers (never allowed to destroy user worlds).
static const MCFIXAddrRange kMCFIXWipeRanges[] = {
    {0x100CA718Cu, 0x100CA7340u}, // sub_100CA718C (iCloudFS+0x20 local root wipe)
    {0x100CA73B0u, 0x100CA7604u}, // sub_100CA73B0 (iCloudFS+0x28 cloud world fetch)
    {0x100CA6048u, 0x100CA6338u}, // sub_100CA6048 (CKAsset download removeItem/copyItem)
    {0x100CA9260u, 0x100CA9270u}, // sub_100CA9260 (iCloudFS+0xB0 thunk)
    {0x100CA95A8u, 0x100CA9758u}, // sub_100CA95A8 (post-query world tree walk)
    {0x100CA9838u, 0x100CA9948u}, // sub_100CA9838 (off_10154C668 world cloud diff)
    {0x100CA1138u, 0x100CA1324u}, // sub_100CA1138 (queue removeAllAssets)
    {0x100C9F6C0u, 0x100C9F858u}, // sub_100C9F6C0 (iCloud queue pump)
    {0x100CA551Cu, 0x100CA57D0u}, // sub_100CA551C (removeAllAssets completion)
};

// 5) Contextual iCloudFS delete / BaseFS recursive delete: only valid under UI delete.
static const MCFIXAddrRange kMCFIXContextDeleteRanges[] = {
    {0x100CA9074u, 0x100CA91D4u}, // sub_100CA9074 (iCloudFS+0x78)
    {0x1007964F8u, 0x100796590u}, // sub_1007964F8 (BaseFileSystem recursive delete)
};

// 6) Aborted import cleanup (sub_100C776E4 checks <worldDir>/import_lock before deleting).
static const uintptr_t kMCFIXImportCleanupLo = 0x100C776E4u;
static const uintptr_t kMCFIXImportCleanupHi = 0x100C7784Cu;

// 7) Recursive directory deleter (sub_100798AAC) — NEVER used by LevelDB maintenance.
static const uintptr_t kMCFIXRecursiveDeleteLo = 0x100798AACu;
static const uintptr_t kMCFIXRecursiveDeleteHi = 0x100798BBCu;

// 8) LevelDB POSIX Env & DBStorage ranges (legitimate DB maintenance / save rotation).
static const MCFIXAddrRange kMCFIXLevelDBAndStorageRanges[] = {
    {0x100E40000u, 0x100EC0000u}, // leveldb::* (0x100E75100 DeleteFile, 0x100E7523C DeleteDir)
    {0x100C6F248u, 0x100C70620u}, // DBStorage ctor/dtor/save (LOCK/LOG cleanup, level.dat save)
    {0x100C73FECu, 0x100C7426Cu}, // sub_100C73FEC (level.dat atomic rotation)
};

// 9) Active save/quit session / cloud sync state machine.
static const MCFIXAddrRange kMCFIXSaveSessionRanges[] = {
    {0x100C6F248u, 0x100C70620u},
    {0x100C76000u, 0x100C76C98u}, // WorldStorage excluding deleteLevel (0x100C76C98..D48)
    {0x100C76D48u, 0x100C78000u},
    {0x100CA0000u, 0x100CA9074u}, // iCloud* excluding deleteWorld (0x100CA9074..1D4)
    {0x100CA91D4u, 0x100CB0000u},
};

static _Thread_local int gMCFIXSyncWipeGuardDepth = 0;
static _Thread_local char gMCFIXUserDeleteWorldIds[4][128];
static _Thread_local int gMCFIXUserDeleteDepth = 0;

static pthread_mutex_t gMCFIXLogFileMutex = PTHREAD_MUTEX_INITIALIZER;
static char gMCFIXLifecycleState[32] = "boot";
static _Atomic uint64_t gMCFIXExitWipeUntilNs = 0;

static uint64_t MCFIXGuardMonotonicNs(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

void MCFIXMarkExitWipe(void) {
    atomic_store(&gMCFIXExitWipeUntilNs, MCFIXGuardMonotonicNs() + 2000000000ull);
}

int MCFIXIsExitWipeActive(void) {
    uint64_t until = atomic_load(&gMCFIXExitWipeUntilNs);
    return until != 0 && MCFIXGuardMonotonicNs() < until;
}

void MCFIXSetWorldLifecycleState(const char *state) {
    if (!state || !state[0]) return;
    pthread_mutex_lock(&gMCFIXLogFileMutex);
    strlcpy(gMCFIXLifecycleState, state, sizeof(gMCFIXLifecycleState));
    pthread_mutex_unlock(&gMCFIXLogFileMutex);
}

const char *MCFIXGetWorldLifecycleState(void) {
    return gMCFIXLifecycleState;
}

static uint64_t MCFIXCurrentThreadId(void) {
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    return tid;
}

static int MCFIXAddrInRanges(uintptr_t addr, const MCFIXAddrRange *arr, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (addr >= arr[i].lo && addr < arr[i].hi) {
            return 1;
        }
    }
    return 0;
}

static int MCFIXPathEndsWithComponent(const char *path, const char *suffix) {
    if (path == NULL || suffix == NULL) return 0;
    size_t lp = strlen(path);
    size_t ls = strlen(suffix);
    if (lp < ls || strcmp(path + (lp - ls), suffix) != 0) return 0;
    return lp == ls || path[lp - ls - 1] == '/';
}

int MCFIXExtractWorldIdFromPath(const char *path, char *outBuf, unsigned long outCap) {
    if (outBuf && outCap > 0) outBuf[0] = '\0';
    if (!path || !outBuf || outCap < 2) return 0;
    const char *needle = "/minecraftWorlds/";
    const char *hit = strstr(path, needle);
    if (!hit) {
        if (strncmp(path, "minecraftWorlds/", 16) == 0) {
            hit = path;
            needle = "minecraftWorlds/";
        } else {
            return 0;
        }
    }
    const char *start = hit + strlen(needle);
    while (*start == '/') start++;
    if (*start == '\0') return 0;
    const char *end = strchr(start, '/');
    size_t len = end ? (size_t)(end - start) : strlen(start);
    if (len == 0 || len >= outCap) return 0;
    if ((len == 1 && start[0] == '.') || (len == 2 && start[0] == '.' && start[1] == '.')) {
        return 0;
    }
    memcpy(outBuf, start, len);
    outBuf[len] = '\0';
    return 1;
}

void MCFIXPushUserWorldDeleteScope(const char *worldIdOrPath) {
    if (gMCFIXUserDeleteDepth >= 4) {
        gMCFIXUserDeleteDepth++;
        return;
    }
    char wid[128] = {0};
    if (worldIdOrPath && worldIdOrPath[0]) {
        if (!MCFIXExtractWorldIdFromPath(worldIdOrPath, wid, sizeof(wid))) {
            const char *slash = strrchr(worldIdOrPath, '/');
            const char *base = slash ? slash + 1 : worldIdOrPath;
            strlcpy(wid, base, sizeof(wid));
        }
    }
    strlcpy(gMCFIXUserDeleteWorldIds[gMCFIXUserDeleteDepth], wid, sizeof(gMCFIXUserDeleteWorldIds[0]));
    gMCFIXUserDeleteDepth++;
}

void MCFIXPopUserWorldDeleteScope(void) {
    if (gMCFIXUserDeleteDepth > 0) {
        gMCFIXUserDeleteDepth--;
        if (gMCFIXUserDeleteDepth < 4) {
            gMCFIXUserDeleteWorldIds[gMCFIXUserDeleteDepth][0] = '\0';
        }
    }
}

static int MCFIXActiveScopeMatchesPath(const char *path) {
    if (gMCFIXUserDeleteDepth <= 0 || !path) return 0;
    int idx = (gMCFIXUserDeleteDepth - 1 < 4) ? (gMCFIXUserDeleteDepth - 1) : 3;
    const char *scoped = gMCFIXUserDeleteWorldIds[idx];
    if (!scoped[0]) return 0;
    char pathWid[128] = {0};
    if (!MCFIXExtractWorldIdFromPath(path, pathWid, sizeof(pathWid))) {
        return 0;
    }
    return strcmp(scoped, pathWid) == 0;
}

void MCFIXPushSyncWipeGuard(void) {
    gMCFIXSyncWipeGuardDepth++;
}

void MCFIXPopSyncWipeGuard(void) {
    if (gMCFIXSyncWipeGuardDepth > 0) {
        gMCFIXSyncWipeGuardDepth--;
    }
}

int MCFIXIsSyncWipeGuardActive(void) {
    return gMCFIXSyncWipeGuardDepth > 0 ? 1 : 0;
}

int MCFIXDeleteGuardProtectsLiveRoot(const char *path) {
    if (!path) return 0;
    return MCFIXPathEndsWithComponent(path, "/Temp/games") ||
           MCFIXPathEndsWithComponent(path, "/Temp/games/com.mojang") ||
           MCFIXPathEndsWithComponent(path, "/com.mojang/minecraftWorlds") ||
           MCFIXPathEndsWithComponent(path, "/minecraftWorlds");
}

static int MCFIXPathIsWipeExempt(const char *path) {
    if (path == NULL) return 1;
    if (strstr(path, "-SYNC-") != NULL) return 1;
    const char *slash = strrchr(path, '/');
    const char *fn = slash ? slash + 1 : path;
    if (strcmp(fn, "level.dat_new") == 0 || strcmp(fn, "level.dat_old") == 0) {
        return 1;
    }
    if (strcmp(fn, "import_lock") == 0) {
        return 1;
    }
    if (strstr(fn, ".dbtmp") != NULL) {
        return 1;
    }
    return 0;
}

static int MCFIXPathIsLevelDBMaintenanceFile(const char *path) {
    if (!path || strstr(path, "/db/") == NULL) return 0;
    const char *slash = strrchr(path, '/');
    const char *fn = slash ? slash + 1 : path;
    if (strcmp(fn, "LOCK") == 0 || strcmp(fn, "LOG") == 0 || strcmp(fn, "LOG.old") == 0) {
        return 1;
    }
    if (strstr(fn, ".dbtmp") != NULL) return 1;
    if (strncmp(fn, "MANIFEST-", 9) == 0) return 1;
    size_t len = strlen(fn);
    if (len > 4 && (strcmp(fn + len - 4, ".log") == 0 ||
                    strcmp(fn + len - 4, ".ldb") == 0 ||
                    strcmp(fn + len - 4, ".sst") == 0)) {
        return 1;
    }
    return 0;
}

static int MCFIXPathIsWorldPayload(const char *path) {
    return path != NULL && strstr(path, "minecraftWorlds") != NULL && !MCFIXPathIsWipeExempt(path);
}

static int MCFIXWorldHasImportLock(const char *path) {
    if (!path) return 0;
    const char *needle = "minecraftWorlds/";
    const char *hit = strstr(path, needle);
    if (!hit) return 0;
    const char *widStart = hit + strlen(needle);
    if (!*widStart) return 0;
    const char *widEnd = strchr(widStart, '/');
    size_t prefixLen = widEnd ? (size_t)(widEnd - path) : strlen(path);
    if (prefixLen == 0 || prefixLen + 16 >= PATH_MAX) return 0;
    char lockPath[PATH_MAX];
    memcpy(lockPath, path, prefixLen);
    lockPath[prefixLen] = '\0';
    strlcat(lockPath, "/import_lock", sizeof(lockPath));
    BOOL prev = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    struct stat st;
    int rc = lstat(lockPath, &st);
    MCFIXBypassHooksSet(prev);
    return rc == 0;
}

static const char *MCFIXResolveLogDir(char outDir[PATH_MAX]) {
    static char sDir[PATH_MAX];
    static int sReady = 0;
    const char *envDir = getenv("MCFIX_TEST_VFS_DIR");
    if (envDir && envDir[0]) {
        strlcpy(outDir, envDir, PATH_MAX);
        return outDir;
    }
    if (!sReady) {
        NSString *dir = MCFIXResolvePersistentVFSRoot();
        if (dir.length == 0) {
            dir = [NSHomeDirectory() stringByAppendingPathComponent:
                @"Library/Caches/MinecraftStorageFix/GameData/vfs"];
            BOOL prev = MCFIXBypassHooksActive();
            MCFIXBypassHooksSet(YES);
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:nil];
            MCFIXBypassHooksSet(prev);
        }
        if (dir.length > 0 && [dir getFileSystemRepresentation:sDir maxLength:PATH_MAX - 64]) {
            sReady = 1;
        }
    }
    if (!sReady) return NULL;
    strlcpy(outDir, sDir, PATH_MAX);
    return outDir;
}

static void MCFIXWriteLineToVFSLog(const char *filename, const char *line, size_t maxBytes) {
    char dir[PATH_MAX];
    if (!MCFIXResolveLogDir(dir)) return;
    char logPath[PATH_MAX];
    snprintf(logPath, sizeof(logPath), "%s/%s", dir, filename);

    pthread_mutex_lock(&gMCFIXLogFileMutex);
    BOOL prev = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    struct stat st;
    const char *mode = "a";
    if (stat(logPath, &st) == 0 && (size_t)st.st_size > maxBytes) {
        mode = "w";
    }
    FILE *f = fopen(logPath, mode);
    if (f) {
        fputs(line, f);
        fflush(f);
        fclose(f);
    }
    MCFIXBypassHooksSet(prev);
    pthread_mutex_unlock(&gMCFIXLogFileMutex);
}

void MCFIXDiagLogPersistence(const char *category,
                             const char *op,
                             const char *rawPath,
                             const char *resolvedPath,
                             const char *decision,
                             const char *reason,
                             int rc,
                             int errnum) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t tid = MCFIXCurrentThreadId();
    char buf[2048];
    snprintf(buf, sizeof(buf),
             "%ld.%03d tid=0x%llx state=%s [%s] op=%s dec=%s reason=%s rc=%d errno=%d raw=%s res=%s\n",
             (long)tv.tv_sec, (int)(tv.tv_usec / 1000),
             (unsigned long long)tid,
             gMCFIXLifecycleState,
             category ?: "?",
             op ?: "?",
             decision ?: "-",
             reason ?: "-",
             rc, errnum,
             rawPath ?: "?",
             resolvedPath ?: "-");
    MCFIXWriteLineToVFSLog("mcfix-persistence.log", buf, 512 * 1024);
}

void MCFIXDiagSnapshotWorlds(const char *stage, const char *detail) {
    char vfsDir[PATH_MAX];
    if (!MCFIXResolveLogDir(vfsDir)) return;
    char worldsDir[PATH_MAX];
    snprintf(worldsDir, sizeof(worldsDir), "%s/tmp/Temp/games/com.mojang/minecraftWorlds", vfsDir);

    struct timeval tv;
    gettimeofday(&tv, NULL);

    BOOL prev = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    DIR *d = opendir(worldsDir);
    if (!d) {
        MCFIXBypassHooksSet(prev);
        char line[512];
        snprintf(line, sizeof(line),
                 "%ld.%03d state=%s [SNAP] stage=%s detail=%s worldsDir=MISSING errno=%d\n",
                 (long)tv.tv_sec, (int)(tv.tv_usec / 1000),
                 gMCFIXLifecycleState, stage ?: "?", detail ?: "-", errno);
        MCFIXWriteLineToVFSLog("mcfix-persistence.log", line, 512 * 1024);
        return;
    }
    char summary[1600];
    int pos = snprintf(summary, sizeof(summary),
                       "%ld.%03d state=%s [SNAP] stage=%s detail=%s worlds=[",
                       (long)tv.tv_sec, (int)(tv.tv_usec / 1000),
                       gMCFIXLifecycleState, stage ?: "?", detail ?: "-");
    int count = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char wPath[PATH_MAX], ldat[PATH_MAX], ltxt[PATH_MAX], dbDirPath[PATH_MAX], cur[PATH_MAX];
        snprintf(wPath, sizeof(wPath), "%s/%s", worldsDir, ent->d_name);
        struct stat wst;
        if (stat(wPath, &wst) != 0 || !S_ISDIR(wst.st_mode)) {
            continue;
        }
        snprintf(ldat, sizeof(ldat), "%s/level.dat", wPath);
        snprintf(ltxt, sizeof(ltxt), "%s/levelname.txt", wPath);
        snprintf(dbDirPath, sizeof(dbDirPath), "%s/db", wPath);
        snprintf(cur, sizeof(cur), "%s/CURRENT", dbDirPath);

        struct stat stLdat, stCur;
        long long ldatSize = (stat(ldat, &stLdat) == 0) ? (long long)stLdat.st_size : -1;
        int hasCur = (stat(cur, &stCur) == 0) ? 1 : 0;
        int dbFiles = 0;
        DIR *dbd = opendir(dbDirPath);
        if (dbd) {
            struct dirent *de;
            while ((de = readdir(dbd)) != NULL) {
                if (de->d_name[0] != '.') dbFiles++;
            }
            closedir(dbd);
        }
        char lname[48] = {0};
        FILE *lf = fopen(ltxt, "r");
        if (lf) {
            size_t r = fread(lname, 1, sizeof(lname) - 1, lf);
            lname[r] = '\0';
            for (size_t i = 0; i < r; i++) {
                if (lname[i] == '\n' || lname[i] == '\r') { lname[i] = '\0'; break; }
            }
            fclose(lf);
        }
        if (pos < (int)sizeof(summary) - 160) {
            pos += snprintf(summary + pos, sizeof(summary) - (size_t)pos,
                            "%s{id=%s,name=\"%s\",ldat=%lld,cur=%d,dbFiles=%d}",
                            count ? "," : "", ent->d_name, lname, ldatSize, hasCur, dbFiles);
        }
        count++;
    }
    closedir(d);
    MCFIXBypassHooksSet(prev);

    snprintf(summary + (pos < (int)sizeof(summary) - 32 ? pos : (int)sizeof(summary) - 32),
             32, "] total=%d\n", count);
    MCFIXWriteLineToVFSLog("mcfix-persistence.log", summary, 512 * 1024);
}

static void MCFIXDeleteGuardWrite(const char *op, const char *path, int decision, int sawGame,
                                  const char *reason, uintptr_t *gameFrames, int gameCount) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    char line[2048];
    int pos = snprintf(line, sizeof(line),
                       "%ld.%03d tid=0x%llx state=%s %s dec=%d reason=%s game=%d scope=%d path=%s stack=",
                       (long)tv.tv_sec, (int)(tv.tv_usec / 1000),
                       (unsigned long long)MCFIXCurrentThreadId(),
                       gMCFIXLifecycleState,
                       op ? op : "?", decision, reason ? reason : "-",
                       sawGame, gMCFIXUserDeleteDepth,
                       path ? path : "?");
    for (int i = 0; i < gameCount && pos < (int)sizeof(line) - 32; i++) {
        pos += snprintf(line + pos, sizeof(line) - (size_t)pos,
                        "%s0x%lx", i ? "," : "", (unsigned long)gameFrames[i]);
    }
    if (pos < (int)sizeof(line) - 2) {
        line[pos++] = '\n';
        line[pos] = '\0';
    }
    MCFIXWriteLineToVFSLog("delete-trace.log", line, 256 * 1024);
}

static int MCFIXAnalyzeCallStack(uintptr_t *gameFrames, int maxFrames, int *outGameCount,
                                 int *outSawGame, int *outUiDelete, int *outStorageDelete,
                                 int *outWSDelete, int *outWipe, int *outContextDel,
                                 int *outImportClean, int *outRecursiveDel,
                                 int *outLevelDB, int *outSaveSession) {
    void *frames[48];
    int count = backtrace(frames, 48);
    intptr_t slide = MCFIXMainImageSlide();
    uintptr_t lo = MCFIXImageLo();
    uintptr_t hi = MCFIXImageHi();

    int gameCount = 0;
    int sawGame = 0, uiDel = 0, stDel = 0, wsDel = 0;
    int wipe = 0, ctxDel = 0, impClean = 0, recDel = 0, ldb = 0, saveSess = 0;

    for (int i = 0; i < count; i++) {
        uintptr_t rt = (uintptr_t)frames[i];
        if (rt < lo || rt >= hi) continue;
        sawGame = 1;
        uintptr_t u = rt - (uintptr_t)slide;
        if (gameFrames && gameCount < maxFrames) {
            gameFrames[gameCount++] = u;
        }
        if (MCFIXAddrInRanges(u, kMCFIXWorldDeleteUIRanges,
                              sizeof(kMCFIXWorldDeleteUIRanges) / sizeof(kMCFIXWorldDeleteUIRanges[0]))) {
            uiDel = 1;
        }
        if (MCFIXAddrInRanges(u, kMCFIXStorageSettingsDeleteRanges,
                              sizeof(kMCFIXStorageSettingsDeleteRanges) / sizeof(kMCFIXStorageSettingsDeleteRanges[0]))) {
            stDel = 1;
        }
        if (u >= kMCFIXWorldStorageDeleteLo && u < kMCFIXWorldStorageDeleteHi) {
            wsDel = 1;
        }
        if (MCFIXAddrInRanges(u, kMCFIXWipeRanges,
                              sizeof(kMCFIXWipeRanges) / sizeof(kMCFIXWipeRanges[0]))) {
            wipe = 1;
        }
        if (MCFIXAddrInRanges(u, kMCFIXContextDeleteRanges,
                              sizeof(kMCFIXContextDeleteRanges) / sizeof(kMCFIXContextDeleteRanges[0]))) {
            ctxDel = 1;
        }
        if (u >= kMCFIXImportCleanupLo && u < kMCFIXImportCleanupHi) {
            impClean = 1;
        }
        if (u >= kMCFIXRecursiveDeleteLo && u < kMCFIXRecursiveDeleteHi) {
            recDel = 1;
        }
        if (MCFIXAddrInRanges(u, kMCFIXLevelDBAndStorageRanges,
                              sizeof(kMCFIXLevelDBAndStorageRanges) / sizeof(kMCFIXLevelDBAndStorageRanges[0]))) {
            ldb = 1;
        }
        if (MCFIXAddrInRanges(u, kMCFIXSaveSessionRanges,
                              sizeof(kMCFIXSaveSessionRanges) / sizeof(kMCFIXSaveSessionRanges[0]))) {
            saveSess = 1;
        }
    }
    if (outGameCount) *outGameCount = gameCount;
    if (outSawGame) *outSawGame = sawGame;
    if (outUiDelete) *outUiDelete = uiDel;
    if (outStorageDelete) *outStorageDelete = stDel;
    if (outWSDelete) *outWSDelete = wsDel;
    if (outWipe) *outWipe = wipe;
    if (outContextDel) *outContextDel = ctxDel;
    if (outImportClean) *outImportClean = impClean;
    if (outRecursiveDel) *outRecursiveDel = recDel;
    if (outLevelDB) *outLevelDB = ldb;
    if (outSaveSession) *outSaveSession = saveSess;
    return sawGame;
}

int MCFIXCurrentStackIsUserWorldDelete(void) {
    int uiDel = 0, stDel = 0, wsDel = 0, wipe = 0, saveSess = 0;
    MCFIXAnalyzeCallStack(NULL, 0, NULL, NULL, &uiDel, &stDel, &wsDel, &wipe, NULL, NULL, NULL, NULL, &saveSess);
    if (wipe) return 0;
    if (uiDel && wsDel) return 1;
    if (uiDel && !saveSess) return 1;
    if (stDel && !saveSess) return 1;
    return 0;
}

int MCFIXCurrentStackIsCloudDownload(void) {
    void *frames[32];
    int count = backtrace(frames, 32);
    intptr_t slide = MCFIXMainImageSlide();
    uintptr_t lo = MCFIXImageLo();
    uintptr_t hi = MCFIXImageHi();
    for (int i = 0; i < count; i++) {
        uintptr_t rt = (uintptr_t)frames[i];
        if (rt < lo || rt >= hi) continue;
        uintptr_t u = rt - (uintptr_t)slide;
        if (u >= 0x100CA6048u && u < 0x100CA6338u) return 1; // sub_100CA6048
        if (u >= 0x100CA73B0u && u < 0x100CA7604u) return 1; // sub_100CA73B0
    }
    return 0;
}

// Single-frame unit-testable classifier (used by delete_guard_test and stack walk checks).
int MCFIXDeleteGuardDecide(const char *path, int isRmdir, int sawGameFrame, uintptr_t unslidCaller) {
    (void)isRmdir;
    if (MCFIXDeleteGuardProtectsLiveRoot(path)) {
        return 1;
    }
    if (!MCFIXPathIsWorldPayload(path)) {
        return 0;
    }
    if (!sawGameFrame) {
        return -1;
    }
    // Sync / wipe / cloud-overwrite callers: ALWAYS BLOCK.
    if (MCFIXAddrInRanges(unslidCaller, kMCFIXWipeRanges,
                          sizeof(kMCFIXWipeRanges) / sizeof(kMCFIXWipeRanges[0]))) {
        return 1;
    }
    // iCloudFS+0x78 / BaseFS::deleteDir without active UI scope or UI frame: BLOCK.
    if (MCFIXAddrInRanges(unslidCaller, kMCFIXContextDeleteRanges,
                          sizeof(kMCFIXContextDeleteRanges) / sizeof(kMCFIXContextDeleteRanges[0]))) {
        return MCFIXActiveScopeMatchesPath(path) ? 0 : 1;
    }
    // Play/Edit-World UI delete frames or Storage Settings delete frames: ALLOW.
    if (MCFIXAddrInRanges(unslidCaller, kMCFIXWorldDeleteUIRanges,
                          sizeof(kMCFIXWorldDeleteUIRanges) / sizeof(kMCFIXWorldDeleteUIRanges[0])) ||
        (unslidCaller >= kMCFIXWorldStorageDeleteLo && unslidCaller < kMCFIXWorldStorageDeleteHi) ||
        MCFIXAddrInRanges(unslidCaller, kMCFIXStorageSettingsDeleteRanges,
                          sizeof(kMCFIXStorageSettingsDeleteRanges) / sizeof(kMCFIXStorageSettingsDeleteRanges[0]))) {
        return 0;
    }
    // Aborted import cleanup: ONLY allow if import_lock exists in that world folder.
    if (unslidCaller >= kMCFIXImportCleanupLo && unslidCaller < kMCFIXImportCleanupHi) {
        return MCFIXWorldHasImportLock(path) ? 0 : 1;
    }
    // Legitimate LevelDB maintenance inside /db/ (LOCK, LOG, .ldb, .log, MANIFEST-*, .dbtmp): ALLOW.
    if (MCFIXAddrInRanges(unslidCaller, kMCFIXLevelDBAndStorageRanges,
                          sizeof(kMCFIXLevelDBAndStorageRanges) / sizeof(kMCFIXLevelDBAndStorageRanges[0]))) {
        if (!isRmdir && MCFIXPathIsLevelDBMaintenanceFile(path)) {
            return 0;
        }
    }
    // Unrecognized game frame is not permission to delete world files; fall back safely.
    return -1;
}

int MCFIXDeleteGuardClassify(const char *path, int isRmdir) {
    if (MCFIXDeleteGuardProtectsLiveRoot(path)) {
        MCFIXDeleteGuardWrite(isRmdir ? "rmdir" : "remove", path, 1, 0, "live_root", NULL, 0);
        return 1;
    }
    if (!MCFIXPathIsWorldPayload(path)) {
        return 0;
    }

    uintptr_t gameFrames[10];
    int gameCount = 0;
    int sawGame = 0, uiDel = 0, stDel = 0, wsDel = 0;
    int wipe = 0, ctxDel = 0, impClean = 0, recDel = 0, ldb = 0, saveSess = 0;
    MCFIXAnalyzeCallStack(gameFrames, 10, &gameCount, &sawGame, &uiDel, &stDel,
                          &wsDel, &wipe, &ctxDel, &impClean, &recDel, &ldb, &saveSess);

    int decision = -1;
    const char *reason = "fallback";

    // Explicit thread-local sync/wipe guard (e.g. inside iCloudFS +0x20/+0x28/+0xB0) wins over everything.
    if (gMCFIXSyncWipeGuardDepth > 0 || wipe) {
        decision = 1;
        reason = (gMCFIXSyncWipeGuardDepth > 0) ? "sync_guard_scope" : "icloud_wipe_frame";
    } else if (MCFIXActiveScopeMatchesPath(path) && !saveSess) {
        // Active verified user-delete scope for this exact worldId (set ONLY inside UI-verified deleteWorld).
        decision = 0;
        reason = "scoped_ui_world_delete";
    } else if (sawGame && (uiDel || (stDel && !saveSess && !ctxDel))) {
        if (saveSess && !uiDel) {
            decision = 1;
            reason = "save_session_conflict";
        } else {
            decision = 0;
            reason = uiDel ? "ui_world_delete" : "storage_settings_delete";
        }
    } else if (ctxDel) {
        // sub_100CA9074 or sub_1007964F8 WITHOUT verified UI world-delete ancestor -> BLOCK!
        decision = 1;
        reason = "unauth_ctx_delete";
    } else if (impClean) {
        if (MCFIXWorldHasImportLock(path)) {
            decision = 0;
            reason = "import_lock_cleanup";
        } else {
            decision = 1;
            reason = "import_clean_no_lock";
        }
    } else if (!isRmdir && sawGame && ldb && !recDel && !MCFIXIsExitWipeActive() &&
               MCFIXPathIsLevelDBMaintenanceFile(path)) {
        // LevelDB PosixEnv::DeleteFile or DBStorage LOCK/LOG cleanup (never via sub_100798AAC).
        decision = 0;
        reason = "leveldb_maintenance";
    } else if (!isRmdir && sawGame && !recDel && !saveSess && !MCFIXIsExitWipeActive() &&
               path && (strstr(path, "world_icon") != NULL || strstr(path, "custom_icon") != NULL)) {
        decision = 0;
        reason = "thumbnail_replace";
    } else if (recDel) {
        // sub_100798AAC recursive delete inside minecraftWorlds without UI authorization -> BLOCK!
        decision = 1;
        reason = "unauth_recursive_delete";
    }

    int interesting = (decision != 0) || isRmdir ||
                      (path && (strstr(path, "level.dat") != NULL ||
                                strstr(path, "levelname") != NULL ||
                                strstr(path, "world_icon") != NULL ||
                                strstr(path, "custom_icon") != NULL ||
                                strstr(path, "CURRENT") != NULL ||
                                strstr(path, "MANIFEST") != NULL));
    if (interesting) {
        MCFIXDeleteGuardWrite(isRmdir ? "rmdir" : "remove", path, decision, sawGame, reason,
                              gameFrames, gameCount);
    }
    return decision;
}

int MCFIXDeleteGuardRefuseRemoval(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return 0;
    }
    if (MCFIXDeleteGuardProtectsLiveRoot(path)) {
        return 1;
    }
    int isDir = 0;
    BOOL prev = MCFIXBypassHooksActive();
    MCFIXBypassHooksSet(YES);
    struct stat st;
    int stRc = lstat(path, &st);
    if (stRc == 0 && S_ISDIR(st.st_mode)) {
        isDir = 1;
    }
    MCFIXBypassHooksSet(prev);

    int decision = MCFIXDeleteGuardClassify(path, isDir);
    if (decision == 1) {
        return 1;
    }
    if (decision == 0) {
        return 0;
    }
    // Conservative fallback when Foundation / removefile / external caller has no UI permission:
    if (strstr(path, "minecraftWorlds") == NULL) {
        return 0;
    }
    if (MCFIXPathIsWipeExempt(path)) {
        return 0;
    }
    // Block removing ANY world directory (including /db!) unless user delete authorized it!
    if (isDir) {
        MCFIXDiagLogPersistence("GUARD", "refuse_dir", path, path, "BLOCK", "fallback_dir_protect", 0, 0);
        return 1;
    }
    // Inside /db/, never let unknown/Foundation removefile wipe CURRENT/MANIFEST/.ldb!
    if (strstr(path, "/db/") != NULL) {
        const char *slash = strrchr(path, '/');
        const char *fn = slash ? slash + 1 : path;
        if (strcmp(fn, "LOCK") == 0 || strcmp(fn, "LOG") == 0 || strstr(fn, ".dbtmp") != NULL) {
            return MCFIXIsExitWipeActive() ? 1 : 0;
        }
        MCFIXDiagLogPersistence("GUARD", "refuse_db_file", path, path, "BLOCK", "fallback_db_protect", 0, 0);
        return 1;
    }
    const char *slash = strrchr(path, '/');
    const char *fn = slash ? slash + 1 : path;
    if (strcmp(fn, "level.dat") == 0 || strcmp(fn, "levelname.txt") == 0 ||
        strstr(fn, "world_behavior_packs") != NULL || strstr(fn, "world_resource_packs") != NULL ||
        strstr(fn, "world_icon") != NULL || strstr(fn, "custom_icon") != NULL) {
        return 1;
    }
    return 0;
}
