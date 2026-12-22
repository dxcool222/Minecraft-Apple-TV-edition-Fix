#pragma once

#import <stdint.h>

/// Context-aware deletion and persistence guard + always-on diagnostic logger.
///
/// Verified against minecraftappletv 1.1.5 (base 0x100000000):
/// - Real Play/Edit-World UI delete flow:
///     sub_10032FCDC / sub_1003355DC -> sub_10035DA34 -> sub_100C76C98 (WorldStorage::deleteLevel)
///     -> sub_100CA9074 (iCloudFileSystem+0x78) -> sub_1007964F8 -> sub_100798AAC (remove/rmdir)
/// - Storage Settings item delete helpers:
///     sub_10034D128, sub_10034DA18
/// - CloudKit sync / local-root wipe / cloud-asset overwrite callers:
///     sub_100CA718C (iCloudFS+0x20), sub_100CA73B0 (iCloudFS+0x28),
///     sub_100CA6048 (NSFileManager removeItemAtPath + copyItemAtURL),
///     sub_100CA9260 (iCloudFS+0xB0), sub_100CA95A8, sub_100CA9838,
///     sub_100CA1138, sub_100C9F6C0, sub_100CA551C
/// - Aborted import cleanup:
///     sub_100C776E4 (only when <world>/import_lock exists)
/// - LevelDB POSIX Env & DBStorage:
///     0x100E40000..0x100EC0000 (sub_100E75100 unlink, sub_100E7523C rmdir),
///     0x100C6F248..0x100C70620 (DBStorage open/save/close)
///
/// Returns 1 to block (pretend success), 0 to allow, -1 for conservative path fallback.
int MCFIXDeleteGuardClassify(const char *path, int isRmdir);

/// Same decision for a single unslid return address (`sawGameFrame == 0` when no game frame found).
int MCFIXDeleteGuardDecide(const char *path, int isRmdir, int sawGameFrame, uintptr_t unslidCaller);

/// Protects live Temp/games symlink and com.mojang roots from removal or rename.
int MCFIXDeleteGuardProtectsLiveRoot(const char *path);

/// 1 = refuse deletion. Used by NSFileManager swizzles, removefile(), and relative unlinkat().
int MCFIXDeleteGuardRefuseRemoval(const char *path);

/// Extract `<worldId>` from `.../minecraftWorlds/<worldId>(/...)` into `outBuf`.
/// Returns 1 if extracted cleanly, 0 otherwise.
int MCFIXExtractWorldIdFromPath(const char *path, char *outBuf, unsigned long outCap);

/// Thread-scoped explicit UI deletion authorization bound to a single `<worldId>`.
void MCFIXPushUserWorldDeleteScope(const char *worldIdOrPath);
void MCFIXPopUserWorldDeleteScope(void);

/// Thread-scoped CloudKit sync/wipe guard (active inside iCloudFS +0x20, +0x28, +0xB0).
void MCFIXPushSyncWipeGuard(void);
void MCFIXPopSyncWipeGuard(void);
int  MCFIXIsSyncWipeGuardActive(void);

/// Stack inspectors used by vtable wrappers and NSFileManager copy/move guards.
int MCFIXCurrentStackIsUserWorldDelete(void);
int MCFIXCurrentStackIsCloudDownload(void);

/// World lifecycle tracking for persistent diagnostics.
void MCFIXSetWorldLifecycleState(const char *state);
const char *MCFIXGetWorldLifecycleState(void);

void MCFIXMarkExitWipe(void);
int  MCFIXIsExitWipeActive(void);

/// Always-on lightweight persistent diagnostic log (survives app quit/reboot; readable over FTP).
void MCFIXDiagLogPersistence(const char *category,
                             const char *op,
                             const char *rawPath,
                             const char *resolvedPath,
                             const char *decision,
                             const char *reason,
                             int rc,
                             int errnum);

/// Logs a compact inventory of every world under persistent storage (db files, level.dat, levelname.txt).
void MCFIXDiagSnapshotWorlds(const char *stage, const char *detail);
