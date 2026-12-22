// CloudKit / iCloud gate vtable patches.
//
// On sideload (no iCloud entitlement) several C++ vtable methods reach
// sub_10035C938 which surfaces the "Turn on iCloud" modal and stalls the
// boot path. Three "gate" slots and one Permissions dispatcher are
// replaced with bypass functions that drive the success path directly.
//
// Two IO-callback slots crash with a null *(streamObj+104) under a
// streaming race; their replacements null-guard the chain and mark the
// stream object "done" so the poll function doesn't deadlock.
//
// Three LevelDB sync slots are replaced with an unconditional no-op that
// stops -SYNC- backup file creation + the CloudKit upload chain, which
// in turn prevents the "failed to sync world data" path that can delete
// local world files on failure.

#import "VtablePatches.h"
#import "../Internal/MCFIXInlineHook.h"
#import "../Internal/MCFIXState.h"
#import "../Internal/MCFIXVtablePatch.h"
#import "../VFS/MCFIXDeleteGuard.h"
#import "MCFIXLog.h"

#ifndef MCFIX_TROLLSTORE
#define MCFIX_TROLLSTORE 0
#endif

#import <mach-o/dyld.h>

const uintptr_t kVtableSlot1     = 0x1014A4B58UL;
const uintptr_t kVtableSlot1Alt  = 0x1014A4BA0UL;
const uintptr_t kVtableSlot1Alt2 = 0x10149F5B8UL;
const uintptr_t kVtableSlot2     = 0x10149C410UL;
const uintptr_t kVtableSlot3     = 0x1014A5758UL;
const uintptr_t kDispatcherSlot  = 0x1014A5150UL;
const uintptr_t kIoCallbackSlot  = 0x10154A3C8UL;
const uintptr_t kIoCallbackSlot2 = 0x10154A348UL;
const uintptr_t kSyncSlot               = 0x10154C5E0UL;
const uintptr_t kNoQuerySlot            = 0x10154C698UL;
const uintptr_t kNoWipeQueueSlot        = 0x10154C5C8UL;
const uintptr_t kIcloudSyncFromCloudSlot = 0x10154C570UL; // iCloudFS +0x20 sub_100CA718C
const uintptr_t kIcloudFetchWorldSlot    = 0x10154C578UL; // iCloudFS +0x28 sub_100CA73B0
const uintptr_t kIcloudDeleteWorldSlot   = 0x10154C5C8UL; // iCloudFS +0x78 sub_100CA9074
const uintptr_t kIcloudRemoveDirSlot     = 0x10154C600UL; // iCloudFS +0xB0 sub_100CA9260

static const uintptr_t kFnIcloudSyncFromCloud = 0x100CA718CUL;
static const uintptr_t kFnIcloudFetchWorld    = 0x100CA73B0UL;
static const uintptr_t kFnIcloudDeleteWorld   = 0x100CA9074UL;
static const uintptr_t kFnIcloudRemoveDir     = 0x100CA9260UL;
static const uintptr_t kFnBaseFSSyncFromCloud = 0x100795E64UL;
static const uintptr_t kFnBaseFSFetchWorld    = 0x100795ECCUL;
static const uintptr_t kFnBaseFSDeleteDir     = 0x1007964F8UL;

const uintptr_t kSuccessFunc1    = 0x10035A088UL;
const uintptr_t kSuccessFunc2    = 0x10035E93CUL;
const uintptr_t kFnStateUpdate3  = 0x100359EA8UL;
const uintptr_t kFnScreenObj3    = 0x10035F334UL;
const uintptr_t kFnProgression3  = 0x100437624UL;
const uintptr_t kFnKVCleanup3    = 0x100430C98UL;
const uintptr_t kDispatcherSuccess = 0x100359918UL;
const uintptr_t kNotifyChain     = 0x1001562E4UL;

typedef int64_t (*SuccessFn1)(int64_t storageProvider);
typedef void    (*SuccessFn2)(int64_t storageProvider, int64_t flags);
typedef int64_t (*DispatchSuccessFn)(int64_t);
typedef int64_t (*NotifyChainFn)(int64_t);

int64_t mcfix_gateBypass1(int64_t a1) {
    gMCFIXDiag.gate1++;
    if (!a1) return 0;
    int64_t platform = *(int64_t *)(a1 + 8);
    if (!platform) return 0;
    int64_t sp = *(int64_t *)(platform + 632);
    if (!sp) return 0;
    if (!*(int64_t *)(sp + 32)) return 0;

    MCFIXDiagOnce(@"gate1_invoked", @"gate1 → sub_10035A088");
    MCFIXSetWorldLifecycleState("menu");
    MCFIXDiagSnapshotWorlds("gate1_menu", NULL);
    intptr_t slide = MCFIXMainImageSlide();
    SuccessFn1 fn = (SuccessFn1)(kSuccessFunc1 + (uintptr_t)slide);
    gMCFIXLastStorageProvider = sp;
    return fn(sp);
}

int64_t mcfix_gateBypass2(int64_t a1) {
    gMCFIXDiag.gate2++;
    if (!a1) return 0;
    int64_t platform = *(int64_t *)(a1 + 8);
    if (!platform) return 0;
    int64_t sp = *(int64_t *)(platform + 632);
    if (!sp) return 0;
    if (!*(int64_t *)(sp + 24)) return 0;

    MCFIXDiagOnce(@"gate2_ok", @"gate2 → sub_10035E93C");
    MCFIXSetWorldLifecycleState("saving_or_quitting");
    intptr_t slide = MCFIXMainImageSlide();
    SuccessFn2 fn = (SuccessFn2)(kSuccessFunc2 + (uintptr_t)slide);
    fn(sp, 1);
    MCFIXDiagSnapshotWorlds("gate2_leave_game", NULL);
    return 0;
}

int64_t mcfix_gateBypass3(int64_t a1) {
    gMCFIXDiag.gate3++;
    if (!a1) return 8;
    int64_t platform = *(int64_t *)(a1 + 8);
    if (!platform) return 8;
    int64_t obj704 = *(int64_t *)(platform + 704);
    if (!obj704) return 8;
    if (!*(int64_t *)(obj704 + 32)) return 8;

    MCFIXDiagOnce(@"gate3_ok", @"gate3 → progression helpers");
    intptr_t slide = MCFIXMainImageSlide();

    typedef int64_t (*FnStateUpdate)(int64_t, int64_t);
    ((FnStateUpdate)(kFnStateUpdate3 + (uintptr_t)slide))(obj704, 0);

    if (*(int64_t *)(obj704 + 24) != 0) {
        typedef int64_t (*FnScreenObj)(int64_t);
        int64_t screenObj = ((FnScreenObj)(kFnScreenObj3 + (uintptr_t)slide))(obj704);
        typedef void (*FnProgression)(int64_t, int64_t);
        ((FnProgression)(kFnProgression3 + (uintptr_t)slide))(screenObj, (int64_t)0xFFFFFFFFLL);
        typedef void (*FnKVCleanup)(void);
        ((FnKVCleanup)(kFnKVCleanup3 + (uintptr_t)slide))();
    }
    return 8;
}

int64_t mcfix_permissionsForceSuccess(int64_t a1) {
    if (!a1) return 0;
    intptr_t slide = MCFIXMainImageSlide();
    gMCFIXDiag.perms++;

    int64_t sp = *(int64_t *)(a1 + 632);
    if (sp) (void)*(int64_t *)(sp + 32);
    if (sp && *(int64_t *)(sp + 32)) {
        ((DispatchSuccessFn)(kDispatcherSuccess + (uintptr_t)slide))(sp);
    }
    return ((NotifyChainFn)(kNotifyChain + (uintptr_t)slide))(a1);
}

int64_t mcfix_safeIoCallback(int64_t a1) {
    if (!a1) return 1;
    int64_t ctx = *(int64_t *)(a1 + 24);
    if (!ctx) return 1;
    int64_t streamObj = *(int64_t *)(ctx + 72);
    if (!streamObj) return 1;
    if (!*(int64_t *)(streamObj + 104)) {
        *(int8_t *)(streamObj + 240) = 1;
        return 1;
    }
    intptr_t slide = MCFIXMainImageSlide();
    typedef int64_t (*IoCallbackFn)(int64_t);
    return ((IoCallbackFn)(0x100C6EAC4UL + (uintptr_t)slide))(a1);
}

int64_t mcfix_safeIoCallback2(int64_t a1) {
    if (!a1) return 1;
    int64_t v2 = *(int64_t *)(a1 + 8);
    if (!v2) return 1;
    int64_t streamObj = *(int64_t *)(v2 + 72);
    if (!streamObj) return 1;
    if (!*(int64_t *)(streamObj + 104)) {
        *(int8_t *)(streamObj + 240) = 1;
        return 1;
    }
    intptr_t slide = MCFIXMainImageSlide();
    typedef int64_t (*IoCallback2Fn)(int64_t);
    return ((IoCallback2Fn)(0x100C6E47CUL + (uintptr_t)slide))(a1);
}

int64_t mcfix_syncSystemNoOp(int64_t a1, unsigned char *a2) {
    (void)a1; (void)a2;
    return 0;
}

static const char *MCFIXReadCppStringCStr(const void *cppStr) {
    if (!cppStr) return NULL;
    const unsigned char *bytes = (const unsigned char *)cppStr;
    if ((int8_t)bytes[23] >= 0) {
        return (const char *)bytes;
    }
    const char * const *ptr = (const char * const *)bytes;
    return *ptr;
}

int64_t mcfix_iCloudFSSyncFromCloud(int64_t a1, int64_t a2) {
    intptr_t slide = MCFIXMainImageSlide();
#if MCFIX_TROLLSTORE
    MCFIXDiagLogPersistence("ICLOUD", "syncFromCloud+0x20", NULL, NULL, "GUARD", "sync_wipe_guard", 0, 0);
    MCFIXPushSyncWipeGuard();
    typedef int64_t (*FnSyncFromCloud)(int64_t, int64_t);
    int64_t rc = ((FnSyncFromCloud)(kFnIcloudSyncFromCloud + (uintptr_t)slide))(a1, a2);
    MCFIXPopSyncWipeGuard();
    MCFIXDiagSnapshotWorlds("after_syncFromCloud", NULL);
    return rc;
#else
    // Sideload is VFS-only: delegate directly to BaseFileSystem+0x20 (sub_100795E64),
    // which immediately invokes the completion functor with status=2 (success)
    // without wiping a1+32 or touching iCloudStorage.
    MCFIXDiagLogPersistence("LOCALFS", "syncFromCloud+0x20", NULL, NULL, "ALLOW", "basefs_local_complete", 0, 0);
    typedef int64_t (*FnBaseSyncFromCloud)(int64_t, int64_t);
    int64_t rc = ((FnBaseSyncFromCloud)(kFnBaseFSSyncFromCloud + (uintptr_t)slide))(a1, a2);
    MCFIXDiagSnapshotWorlds("after_basefs_sync", NULL);
    return rc;
#endif
}

int64_t mcfix_iCloudFSFetchWorld(int64_t a1, const void *a2, int64_t a3) {
    const char *wid = MCFIXReadCppStringCStr(a2);
    intptr_t slide = MCFIXMainImageSlide();
#if MCFIX_TROLLSTORE
    MCFIXDiagLogPersistence("ICLOUD", "fetchWorld+0x28", wid, NULL, "GUARD", "sync_wipe_guard", 0, 0);
    MCFIXPushSyncWipeGuard();
    typedef int64_t (*FnFetchWorld)(int64_t, const void *, int64_t);
    int64_t rc = ((FnFetchWorld)(kFnIcloudFetchWorld + (uintptr_t)slide))(a1, a2, a3);
    MCFIXPopSyncWipeGuard();
    return rc;
#else
    MCFIXDiagLogPersistence("LOCALFS", "fetchWorld+0x28", wid, NULL, "ALLOW", "basefs_local_complete", 0, 0);
    typedef int64_t (*FnBaseFetchWorld)(int64_t, const void *, int64_t);
    return ((FnBaseFetchWorld)(kFnBaseFSFetchWorld + (uintptr_t)slide))(a1, a2, a3);
#endif
}

int64_t mcfix_iCloudFSDeleteWorld(int64_t a1, const void *fullPathStr, const void *worldIdStr) {
    const char *cPath = MCFIXReadCppStringCStr(fullPathStr);
    const char *cWid  = MCFIXReadCppStringCStr(worldIdStr);
    if (!MCFIXCurrentStackIsUserWorldDelete()) {
        MCFIXDiagLogPersistence("GUARD", "iCloudFS+0x78", cPath, cWid, "BLOCK", "not_ui_world_delete", 0, 0);
        return 0;
    }
    const char *scopeKey = (cWid && cWid[0]) ? cWid : cPath;
    if (!scopeKey || !scopeKey[0]) {
        MCFIXDiagLogPersistence("GUARD", "iCloudFS+0x78", cPath, cWid, "BLOCK", "empty_world_id", 0, 0);
        return 0;
    }
    MCFIXPushUserWorldDeleteScope(scopeKey);
    MCFIXDiagLogPersistence("ICLOUD", "deleteWorld+0x78", cPath, cWid, "ALLOW", "ui_world_delete", 0, 0);
    intptr_t slide = MCFIXMainImageSlide();
#if MCFIX_TROLLSTORE
    typedef int64_t (*FnDeleteWorld)(int64_t, const void *, const void *);
    int64_t rc = ((FnDeleteWorld)(kFnIcloudDeleteWorld + (uintptr_t)slide))(a1, fullPathStr, worldIdStr);
#else
    // Sideload: perform local world folder delete only; do not queue CloudKit deletes.
    typedef int64_t (*FnLocalDeleteDir)(int64_t, const void *);
    int64_t rc = ((FnLocalDeleteDir)(kFnBaseFSDeleteDir + (uintptr_t)slide))(a1, fullPathStr);
#endif
    MCFIXPopUserWorldDeleteScope();
    MCFIXDiagSnapshotWorlds("after_user_delete", scopeKey);
    return rc;
}

int64_t mcfix_iCloudFSRemoveFolder(int64_t a1, const void *fullPathStr) {
    const char *cPath = MCFIXReadCppStringCStr(fullPathStr);
    intptr_t slide = MCFIXMainImageSlide();
    BOOL isUserDelete = MCFIXCurrentStackIsUserWorldDelete();
    if (!isUserDelete) {
        MCFIXDiagLogPersistence("ICLOUD", "removeDir+0xB0", cPath, NULL, "GUARD", "sync_wipe_guard", 0, 0);
        MCFIXPushSyncWipeGuard();
    } else {
        MCFIXDiagLogPersistence("LOCALFS", "removeDir+0xB0", cPath, NULL, "ALLOW", "ui_world_delete", 0, 0);
    }
#if MCFIX_TROLLSTORE
    typedef int64_t (*FnRemoveDir)(int64_t, const void *);
    int64_t rc = ((FnRemoveDir)(kFnIcloudRemoveDir + (uintptr_t)slide))(a1, fullPathStr);
#else
    typedef int64_t (*FnRemoveDir)(int64_t, const void *);
    int64_t rc = ((FnRemoveDir)(kFnBaseFSDeleteDir + (uintptr_t)slide))(a1, fullPathStr);
#endif
    if (!isUserDelete) {
        MCFIXPopSyncWipeGuard();
    }
    return rc;
}

int MCFIXInstallLocalBaseFileSystemSideload(void) {
#if MCFIX_TROLLSTORE
    return 0;
#else
    // Replace remaining iCloudFileSystem (0x10154C550) cloud methods with their
    // BaseFileSystem (0x1014D9CF0) local equivalents from the original binary.
    struct SlotMap {
        uintptr_t vtableSlot;
        uintptr_t baseImpl;
    };
    static const struct SlotMap kSlots[] = {
        {0x10154C560UL, 0x100795E40UL}, // +0x10 setSyncFlags -> BaseFS noop
        {0x10154C568UL, 0x100795E50UL}, // +0x18 isReady      -> BaseFS return 1
        {0x10154C580UL, 0x100795F34UL}, // +0x30 pollSync     -> BaseFS return 0
        {0x10154C5B0UL, 0x10079608CUL}, // +0x60 deleteFile   -> BaseFS local remove
        {0x10154C5B8UL, 0x10079613CUL}, // +0x68 getSize      -> BaseFS local stat/walk
        {0x10154C5D0UL, 0x1007962B0UL}, // +0x80 renameFile   -> BaseFS local rename
        {0x10154C5D8UL, 0x100796420UL}, // +0x88 notifyMod    -> BaseFS noop
        {0x10154C5E0UL, 0x100796430UL}, // +0x90 syncSnap     -> BaseFS noop (no -SYNC-)
        {0x10154C5E8UL, 0x1007965C0UL}, // +0x98 beginBatch   -> BaseFS noop
        {0x10154C5F0UL, 0x1007965D0UL}, // +0xA0 endBatch     -> BaseFS noop (no ~DBStorage cloud upload)
    };
    intptr_t slide = MCFIXMainImageSlide();
    int patched = 0;
    for (size_t i = 0; i < sizeof(kSlots) / sizeof(kSlots[0]); i++) {
        void *fn = (void *)(kSlots[i].baseImpl + (uintptr_t)slide);
        if (mcfix_patchVtableSlot(kSlots[i].vtableSlot, fn)) {
            patched++;
        }
    }
    return patched;
#endif
}

BOOL MCFIXVerifyVtableSlot(uintptr_t staticSlotAddr, void *expectedFn, const char *label) {
    intptr_t slide = MCFIXMainImageSlide();
    void **slot = (void **)(staticSlotAddr + (uintptr_t)slide);
    BOOL ok = (*slot == expectedFn);
    MCFIXLogOnce(MCFIXLogCatBoot, [NSString stringWithFormat:@"syncguard_%s", label],
                 @"SyncGuard %s slot=0x%lx installed=%d current=%p expected=%p",
          label ?: "?", staticSlotAddr, ok ? 1 : 0, *slot, expectedFn);
    return ok;
}
