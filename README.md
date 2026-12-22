# Minecraft Apple TV Edition Fix (v2)

This repository is the **v2** branch of **Minecraft Apple TV Edition Fix**, a restoration and compatibility tweak for **Minecraft Apple TV Edition (tvOS 1.1.5)**. It builds `MinecraftStorageFix.framework`, injects it into a decrypted `minecraftappletv` IPA/TIPA, applies two targeted ARM64 binary patches, and repacks the app for installation on Apple TV.

For the original release, see the [main branch](https://github.com/dxcool222/Minecraft-Apple-TV-edition-Fix/tree/main).

> **Legal notice:** This repository does not include Minecraft IPAs or copyrighted game assets. You must supply your own legally obtained decrypted Minecraft tvOS 1.1.5 IPA or TIPA.

---

## Overview: What V2 Fixes

Legacy Minecraft tvOS 1.1.5 was built expecting App Store iCloud, CloudKit, keychain, and older tvOS UIKit behavior. When run today—especially when sideloaded or installed on newer tvOS releases—worlds can fail to persist, sync calls can crash or wipe saves, the system keyboard refuses input, and there is no built-in way to back up worlds.

No in-game setup is required. Once loaded (`+[MinecraftStorageFix load]`), `MinecraftStorageFix.framework` activates its fixes automatically:

- **Native tvOS keyboard (`KeyboardFix`):** Restores text entry and remote/controller navigation in the system keyboard (world names, seeds, chat, etc.) and restores gameplay controls cleanly after dismissing it.
- **World persistence (`MCFIXPersistentRoot`, `MCFIXDeleteGuard`):** Stores worlds in a persistent location that survives tvOS clearing `tmp/`, links `NSTemporaryDirectory()/Temp/games` into that store, migrates older world copies when `level.dat` is newer, and blocks unintended deletion/wipe paths while still allowing real user deletes from the Play/Edit World UI.
- **Virtual file system / path redirection (`PathRedirect`, `PosixHooks`, `NSFileManagerSwizzle`):** Intercepts both C/POSIX file calls (`fishhook`) and Objective-C `NSFileManager`/`NSData` calls so game storage works reliably inside the app sandbox.
- **iCloud and CloudKit compatibility (`FakeCKContainer`, `CompletionShims`, `VtablePatches`):** On sideload builds, replaces unavailable iCloud/CloudKit APIs and C++ gates with safe local shims so the game launches and saves locally without crashing or prompting for iCloud. On TrollStore builds, keeps native iCloud/CloudKit active and wraps `iCloudFS` sync/fetch/removeDir calls with wipe guards to protect local worlds.
- **World and achievement icons (`WorldIcon`, `AchievementIcons`):** Canonicalizes `world_icon.jpeg` reads to one VFS file with mirror-back on save so thumbnails stay consistent, and seeds/syncs bundled achievement UI chrome assets into `tmp/minecraftpe/AchievementIcons`.
- **Built-in plain FTP server (`MCFIXFTPServer`):** Exposes the persistent `GameData/vfs` folder over your local network on port `2121` so you can back up worlds, transfer files, and inspect diagnostic logs with a client like FileZilla.

It also includes Xbox Live / keychain / StoreKit / push-notification compatibility shims and 1.1.5 ownership/padlock UI patches.

---

## Compatibility

### Target Application

| Field | Value |
| --- | --- |
| Game version | Minecraft Apple TV Edition (tvOS) **1.1.5** |
| App bundle | `Payload/minecraftappletv.app` |
| Main executable | `minecraftappletv` (thin 64-bit ARM64 Mach-O) |
| Build variants | `sideload` (default) and `trollstore` (`MCFIX_TROLLSTORE=1`) |

Other Minecraft versions are not supported. `scripts/patch_game_binary.py` verifies exact original 1.1.5 prologue bytes and stops if the binary does not match.

### Minimum Deployment Target vs. Verified OS Compatibility

| Scope | Version | Notes |
| --- | --- | --- |
| **Minimum deployment target (build setting)** | **tvOS 15.0** | Configured via `TVOS_DEPLOYMENT_TARGET = 15.0` and `SDKROOT = appletvos` in `MinecraftStorageFix.xcodeproj/project.pbxproj`. This only controls compilation compatibility—it does **not** guarantee runtime verification on tvOS 15.0. |
| **Verified root-cause / runtime analysis in source** | **tvOS 16.5** | `KeyboardFix.h` / `KeyboardFix.m` explicitly document hardware telemetry and IDA Pro 9.3 root-cause verification on **tvOS 16.5**. |
| **Other tvOS versions & Apple TV hardware models** | **Not documented as verified** | This repository does not record verified test results for specific Apple TV hardware models or tvOS versions other than tvOS 16.5 (for `KeyboardFix`). |

---

## TrollStore vs. Non-Jailbroken (Sideload) Builds

In simple terms, pick the build that matches how you install apps on your Apple TV:

- **Non-jailbroken / Sideload (`sideload`, default):** Use this if you install the `.ipa` with a normal signing/sideloading tool (without TrollStore). Because sideloaded copies do not have Apple's original App Store iCloud or keychain entitlements, this build stores worlds locally inside `Library/Caches`, replaces iCloud/CloudKit with safe offline stand-ins, fixes keychain errors, and removes the unavailable iCloud entitlement checks.
- **TrollStore (`trollstore`, `MCFIX_TROLLSTORE=1`):** Use this if your Apple TV has TrollStore. TrollStore preserves the original App Store entitlements from the input binary, so this build stores worlds in `Library/Application Support`, leaves native iCloud/CloudKit and keychain access groups intact, and wraps `iCloudFS` operations with sync-wipe guards so cloud sync cannot delete your local worlds.

### Detailed Comparison

| Behavior | Sideload (default, `MCFIX_TROLLSTORE=0`) | TrollStore (`MCFIX_TROLLSTORE=1`) |
| --- | --- | --- |
| Entitlements during repack | Ad-hoc signed with `ldid -S` | Extracts original App Store entitlements with `ldid -e` before patching, then re-signs with `ldid -S<orig.entitlements>` |
| Persistent VFS root search order | 1. `Library/Caches/MinecraftStorageFix/GameData/vfs`<br>2. `Library/Application Support/...`<br>3. `Documents/...`<br>4. `tmp/...` fallback | 1. `Library/Application Support/MinecraftStorageFix/GameData/vfs`<br>2. `Documents/...`<br>3. `Library/Caches/...`<br>4. `tmp/...` fallback |
| Path redirection (`PathRedirect.m`) | Redirects `minecraftWorlds` under `Library/games`, `Documents/games`, `tmp/Temp/games`, and `tmp/minecraftpe` into the persistent VFS root | Returns original paths unchanged; relies on the `NSTemporaryDirectory()/Temp/games` symlink into the persistent store so native iCloud and the game share one directory |
| iCloud & CloudKit | Replaced with local fakes/no-ops (`FakeCKContainer`, `CompletionShims`, ubiquity token/container shims, `iCloudNotificationListener` no-op, vtable gates 1–3, permissions dispatcher, and CloudKit sync/upload no-ops) | Left on the system iCloud/CloudKit implementation; `iCloudFS` sync/fetch/removeDir calls are wrapped with `MCFIXPushSyncWipeGuard()` so cloud sync cannot wipe local worlds |
| `iCloudFileSystem` vtable | Replaces 10 cloud slots with original `BaseFileSystem` local equivalents (`+0x10` through `+0xA0`) and delegates `+0x20`/`+0x28`/`+0x78`/`+0xB0` to local `BaseFileSystem` implementations | Keeps native `iCloudFileSystem` implementations, guarded by sync-wipe protection and UI-delete authorization checks |
| Keychain (`SecItem*` & `XBLKeychainStorage`) | Hooks `SecItemAdd`, `SecItemCopyMatching`, `SecItemUpdate`, and `SecItemDelete` via fishhook to strip `kSecAttrAccessGroup` (prevents `-34018` errors), plus late-binds `-[XBLKeychainStorage dictionaryForKeychainQuery:]` | Not hooked (keeps original keychain access groups, including iCloud groups) |
| `LSBundleProxy -entitlements` | Strips iCloud/ubiquity entitlement keys so the app takes offline paths cleanly | Not hooked |
| Shared across both variants | POSIX hooks (`fishhook`), `NSFileManager` swizzles, persistent `Temp/games` symlink & migration, delete guard, `KeyboardFix`, `XBLFocus`, `XBLServiceManager` / `XBLMSADeviceClient` hooks, StoreKit shims, push/notification no-ops, world/achievement icon handling, catalog stub, gameplay unlock inline hooks, 1.1.5 binary patches, and built-in FTP server | Same |

---

## Requirements

- **macOS**
- **Full Xcode** installed at `/Applications/Xcode.app` (Command Line Tools alone are not sufficient)
- **Apple TV (`appletvos`) SDK** installed in Xcode — verify with:
  ```bash
  xcodebuild -showsdks
  ```
- **`python3`** (used by `patch_game_binary.py`, `inject_dylib.py`, and final archive verification)
- **`ldid`** on your `PATH` (e.g., `brew install ldid`) — verify with:
  ```bash
  which ldid
  ```
- **`zip`** and **`unzip`**
- **`otool`** and **`lipo`** (bundled with Xcode)
- Your own **decrypted Minecraft tvOS 1.1.5 IPA or TIPA**

`optool` is **not** required. This repository includes its own Python Mach-O load-command injector (`scripts/inject_dylib.py`).

> **Note on `project.pbxproj`:** The Xcode project contains `DEVELOPMENT_TEAM = FYWQN9JD52` and `PRODUCT_BUNDLE_IDENTIFIER = com.tylinux.MinecraftStorageFix`, but `scripts/build_and_inject_ipa.sh` builds with `CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO` and signs the packaged binaries with `ldid`, so you do not need an Apple Developer team configured to compile.

---

## Build Instructions

All builds use `scripts/build_and_inject_ipa.sh` from the repository root.

> **Important:** The script redirects all build output to `build_inject.log` in the repository root. Terminal prints nothing while building and exits `0` on success (or non-zero on error). To watch progress, run `tail -f build_inject.log` in a second terminal.

### Non-Jailbroken / Sideload Build (`.ipa`)

Default (expects `Minecraft_1.1.5_decrypted.ipa` in the repo root, writes `Minecraft_1.1.5_MCStorageFix.ipa`):

```bash
./scripts/build_and_inject_ipa.sh
```

Custom input and/or output path (relative to repo root or absolute):

```bash
./scripts/build_and_inject_ipa.sh "Minecraft_1.1.5_decrypted.ipa" "Minecraft_1.1.5_MCStorageFix_Sideload.ipa"
```

If you pass only an input path whose filename is not `Minecraft_1.1.5_decrypted.ipa`, the output defaults to `<basename>_MCStorageFix.ipa`.

### TrollStore Build (`.tipa` / `.ipa`)

Pass `--trollstore` as the **third** argument (both input and output paths must be supplied):

```bash
./scripts/build_and_inject_ipa.sh "Minecraft_1.1.5_decrypted.ipa" "Minecraft_1.1.5_MCStorageFix_TrollStore.tipa" --trollstore
```

Or set `MCFIX_VARIANT=trollstore` (works with 0, 1, or 2 arguments):

```bash
MCFIX_VARIANT=trollstore ./scripts/build_and_inject_ipa.sh "Minecraft_1.1.5_decrypted.ipa" "Minecraft_1.1.5_MCStorageFix_TrollStore.tipa"
```

`.tipa` and `.ipa` outputs use the exact same zip layout (`Payload/` at the archive root).

### Finder Double-Click Wrapper

`BUILD_NOW.command` sets `DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"` and forwards arguments directly to `scripts/build_and_inject_ipa.sh` (with no arguments, it builds the default sideload IPA).

### Script Help

```bash
./scripts/build_and_inject_ipa.sh --help
```

---

## Using FTP to Back Up Worlds & Logs

After launching the patched game at least once (so the VFS folder and FTP listener initialize), connect from a computer on the same local network:

- **Host:** Your Apple TV's local IP address
- **Port:** `2121` (passive data ports: `12000–12999`; supports `PASV`, `EPSV`, and `PORT`)
- **Protocol / Encryption:** Plain FTP, **no TLS** (in FileZilla, select **Only use plain FTP**)
- **Username:** Any non-empty username
- **Password:** Any password (the current `MCFIXFTPServer.m` accepts any `USER` followed by any `PASS`)
- **Root directory:** The resolved persistent `GameData/vfs` root (`Library/Caches/MinecraftStorageFix/GameData/vfs` on sideload, or `Library/Application Support/MinecraftStorageFix/GameData/vfs` on TrollStore)
- **World folder inside FTP root:** `tmp/Temp/games/com.mojang/minecraftWorlds`
- **Supported commands:** `USER`, `PASS`, `PASV`, `EPSV`, `PORT`, `LIST`, `NLST`, `RETR`, `STOR`, `DELE`, `RMD`, `MKD`/`XMKD`, `CWD`/`XCWD`, `CDUP`/`XCUP`, `PWD`, `RNFR`, `RNTO`, `SIZE`, `ABOR`, `NOOP`, `TYPE`, `STRU`, `MODE`, `SYST`, `FEAT`, `OPTS UTF8`, `HELP`, `QUIT`

FTP worker threads set `MCFIXBypassHooksSet(YES)` so transfers access the VFS root directly without re-entering redirect hooks. Path resolution strictly enforces that all paths stay under the VFS root.

> **Note:** An HTTP web server (`MCFIXWebServerManager.m`, `MCFIXWebServerWorldOps.m`, `Vendor/GCDWebServer`, `Vendor/minizip`, `MCFIXUnzip.m`) exists in the repository tree but is **excluded from compilation** in `MinecraftStorageFix.xcodeproj/project.pbxproj` (`membershipExceptions`). Only the FTP server is compiled and active.

---

## Technical Documentation & Reverse-Engineering Reference

### Build Pipeline (`scripts/build_and_inject_ipa.sh`)

1. **APFS staging & sidecar prevention:** Sets `COPYFILE_DISABLE=1` and stages DerivedData and the extracted IPA under `${TMPDIR:-/tmp}/mcfix-dd-${VARIANT}` and `${TMPDIR:-/tmp}/mcfix-ipa-${VARIANT}`. This prevents exFAT AppleDouble (`._*`) sidecars from being zipped into the `.app`, which causes TrollStore to install a blank-icon bundle that refuses to launch.
2. **Compile framework (`xcodebuild`):** Cleans and builds `MinecraftStorageFix.framework` (`-scheme MinecraftStorageFix -configuration Release-appletvos -sdk appletvos`, `CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO`). When `VARIANT=trollstore`, passes `GCC_PREPROCESSOR_DEFINITIONS="$(inherited) MCFIX_TROLLSTORE=1"`.
3. **Unpack IPA & embed framework:** Unzips the input with `unzip -q -X`, deletes any `._*`, `.DS_Store`, and `__MACOSX` entries, removes any legacy `XBLFocusFix.framework` / `SideloadFix.framework`, and copies `MinecraftStorageFix.framework` into `Payload/minecraftappletv.app/Frameworks/`.
4. **Capture entitlements (TrollStore only):** Runs `ldid -e` on the unmodified `minecraftappletv` executable to save its original App Store entitlement blob before rewriting the binary.
5. **Patch game binary (`scripts/patch_game_binary.py`):** Verifies the original 16-byte ARM64 prologue at each offset before writing (exits with an error if the bytes do not match):
   - `sub_1006634DC` (`0x1006634DC`, file offset `0x6634DC`): replaced with `MOV X0, #1 ; RET` (`20 00 80 D2 C0 03 5F D6`) — forces catalog ownership check true.
   - `sub_100369B34` (`0x100369B34`, file offset `0x369B34`): replaced with `MOV X0, #0 ; RET` (`00 00 80 D2 C0 03 5F D6`) — forces skin/pack padlock UI evaluator false.
6. **Inject load command (`scripts/inject_dylib.py`):** Inserts an `LC_LOAD_DYLIB` entry for `@executable_path/Frameworks/MinecraftStorageFix.framework/MinecraftStorageFix` into the zero-padding slack after the Mach-O load commands (idempotent; checks that the padding region is zeroed).
7. **Strip stale signatures & re-sign (`ldid`):** Removes all `_CodeSignature` directories and the temporary `minecraftappletv.bak` file. Re-signs `minecraftappletv` with `ldid -S<orig.entitlements>` (TrollStore, if non-empty) or `ldid -S` (sideload / fallback), signs `MinecraftStorageFix.framework/MinecraftStorageFix` with `ldid -S`, and runs `chmod 755` on `minecraftappletv`.
8. **Verify & repack:** Confirms the load command with `otool -L`, repacks `Payload/` with `COPYFILE_DISABLE=1 zip -qry -X`, and runs an inline Python check that fails if any junk files (`._*`, `.DS_Store`, `__MACOSX`, `.bak`, `_CodeSignature/`) are present, verifies required bundle entries exist (`Info.plist`, `Assets.car`, `minecraftappletv`, `Frameworks/MinecraftStorageFix.framework/MinecraftStorageFix`), and checks that `minecraftappletv` has executable mode bits.

> **Note:** `entitlements.plist` in the repo root is not used by `scripts/build_and_inject_ipa.sh`. TrollStore builds preserve the entitlements extracted directly from the input binary; sideload builds are ad-hoc signed and re-signed by your sideloading tool during installation.

### Startup Sequence (`+[MinecraftStorageFix load]`)

When the game launches and `dyld` loads `MinecraftStorageFix.framework`, `+[MinecraftStorageFix load]` runs in order:

1. **Crash trace:** Installs `MCFIXCrashTraceInstall()` and records the build variant (`trollstore` or `sideload`).
2. **Phase A — POSIX hooks (`fishhook`):** Calls `rebind_symbols()` to rebind libc file I/O imports (`mkdir`, `open`, `openat`, `fopen`, `fopen$DARWIN_EXTSN`, `fclose`, `access`, `stat`, `stat$INODE64`, `lstat`, `lstat$INODE64`, `opendir`, `opendir$INODE64`, `unlink`, `unlinkat`, `rmdir`, `rename`, `renameat`, `chmod`, `chown`, `remove`, `removefile`, `statfs`, `symlink`, `readlink`). On **sideload** builds only, it also rebinds `SecItemAdd`, `SecItemCopyMatching`, `SecItemUpdate`, and `SecItemDelete`.
3. **Marketplace identity bridge:** Swizzles `NSUserDefaults` reads for `MCFIX_MarketplaceIdentity`, `MCFIX_XboxIdentity`, and `last_xuid` to align offline profile identity with `clientId.txt` (`0000000000000000` offline default when no live XUID is captured).
4. **Phase B — Synchronous bootstrap & migration:** Runs before `NSFileManager` swizzles go live to avoid startup races. Ensures persistent storage directories exist, migrates legacy game storage into the persistent VFS, syncs skin/prefs files, writes the 256-byte `catalog_info.json` stub (matching `sub_100854430`'s header check `0x9BCFB9FC`), creates game directories, installs the `Temp/games` symlink to persistent storage, and sets `gMCFIXBootstrapReady = true`.
5. **`NSFileManager` & `NSData` swizzles:** Swizzles filesystem methods for path redirection (`NSFileManagerSwizzle.m`) and traces/redirects world-icon reads (`contentsAtPath:`, `dataWithContentsOfFile:...`, `dataWithContentsOfURL:...`).
6. **VFS world-storage protection:** Patches `iCloudFileSystem` vtable slots `+0x20` (`syncFromCloud`), `+0x28` (`fetchWorld`), `+0x78` (`deleteWorld`), and `+0xB0` (`removeDir`). On **sideload**, also replaces 10 additional `iCloudFileSystem` slots with their original `BaseFileSystem` local equivalents.
7. **iCloud & CloudKit bypass (sideload only):** Swizzles `containerURLForSecurityApplicationGroupIdentifier:`, `URLForUbiquityContainerIdentifier:`, `ubiquityIdentityToken`, `CKContainer` factory methods, `CKQueryOperation` / `CKModifyRecordsOperation` completion setters, `iCloudNotificationListener`, and installs the C++ vtable gate/dispatcher/IO/sync patches (`VtablePatches.m`).
8. **Compatibility & UX fixes (both variants):**
   - `MCFIXInstallSideloadFixes()` — app-group fallback URL, StoreKit `canMakePayments` / `SKReceiptRefreshRequest` shims, and (sideload only) stripping iCloud keys from `LSBundleProxy -entitlements`.
   - `MCFIXInstallXBLFocusFix()` — auto-completes `XBLTVWelcomePageViewController -showLogInState` via `XBLIDPScenario`.
   - `MCFIXInstallKeyboardFix()` — fixes the tvOS 16.5 native system keyboard (see below).
   - Push & user notification registration shims (`registerForRemoteNotifications` no-op and fast notification auth).
   - Late-bind timer (0.25s interval, up to 24 attempts) to hook `XBLServiceManager`, `XBLMSADeviceClient`, and (sideload only) `XBLKeychainStorage` once loaded.
9. **Lifecycle observers & FTP server:** Tracks app resign/background/terminate transitions for persistence snapshots, and starts `MCFIXFTPServer` asynchronously on port `2121`.

### Persistent Storage, VFS & World Deletion Protection

- **Persistent store (`MCFIXPersistentRoot.m`):**
  - Resolves a writable `MinecraftStorageFix/GameData/vfs` root (preferring `Library/Caches` on sideload because tvOS sideload sandboxes deny `Application Support`/`Documents` creation with `EPERM`, and preferring `Library/Application Support` on TrollStore).
  - Excludes the persistent store and migrated world folders from backup (`NSURLIsExcludedFromBackupKey`).
  - Binds `NSTemporaryDirectory()/Temp/games` as a symlink pointing into `<vfs>/tmp/Temp/games`, migrating any existing worlds where the source `level.dat` is newer.
- **Selective path redirect (`PathRedirect.m`):**
  - On **sideload**, only `minecraftWorlds` paths under `Library/games/com.mojang/`, `Documents/games/com.mojang/`, `tmp/Temp/games/com.mojang/`, and `tmp/minecraftpe/games/com.mojang/` are rewritten into `<vfs>/...`. Resource packs and `AchievementIcons` stay on their original paths (and `Temp/games` itself persists via the symlink).
  - On **TrollStore**, path strings are left untouched so native iCloud and the game read the same symlinked directory.
- **Deletion guard (`MCFIXDeleteGuard.m`):**
  - Inspects caller addresses against verified 1.1.5 ranges.
  - Allows explicit user deletions triggered from the Play / Edit World UI (`sub_10032FCDC`, `sub_1003355DC` → `sub_10035DA34` → `WorldStorage::deleteLevel` → `iCloudFS+0x78`), scoped strictly to that single `<worldId>`, plus legitimate LevelDB/DBStorage maintenance and aborted imports with `import_lock`.
  - Blocks CloudKit sync/wipe/cloud-overwrite callers (`iCloudFS+0x20`, `+0x28`, `+0xB0`, etc.) and protects the live `Temp/games` symlink and `com.mojang` roots from accidental deletion or rename.

### World & Achievement Icons

- **World icons (`WorldIcon.m`):** Canonicalizes reads for `world_icon.jpeg` to a single VFS Temp file regardless of which root (`Library/games/...`, `tmp/Temp/games/...`, etc.) the engine probes. Writes land at the redirected path, and a save-rewrite window mirrors canonical bytes back out after close. Includes JPEG magic verification, dual-path snapshots, and delete/UI probe tracing.
- **Achievement icons (`AchievementIcons.m`):** Performs a one-time copy of bundled achievement chrome PNGs into `$HOME/tmp/minecraftpe/AchievementIcons` so placeholder UI chrome renders offline, and provides bi-directional sync between the container path and the VFS mirror. Hashed (Xbox-issued) achievement PNGs are produced by Xbox Live at runtime.

### Native tvOS Keyboard Fix (`KeyboardFix.m`)

Verified on tvOS 16.5 (via IDA Pro 9.3 and hardware telemetry), two bugs break text input in Minecraft tvOS 1.1.5:

1. `minecraftpeAppDelegateBase` never calls `makeKeyAndVisible` / `makeKeyWindow` on its `UIWindow`. On tvOS 16.5, `UIFocusSystem` stays disabled without a key window (`-[_UIFocusActiveSceneObserver_Classic isActive]` requires `[UIWindow _applicationKeyWindow]`), so `UISystemInputViewController` renders visually but neither the keyboard nor its Done button can receive focus.
2. `-[ShowKeyboardView initWithFrame:]` calls `[textField becomeFirstResponder]` while `window == nil`, arming `_becomeFirstResponderWhenPossible` before `keyboardType` (e.g., `NumberPad` vs `Default`) and `startingText` are configured.

`KeyboardFix.m` swizzles `minecraftpeAppDelegateBase`, `minecraftpeViewControllerBase`, `minecraftpeViewController`, `ShowKeyboardView`, `UITextField`, and `UISystemInputViewController` to:
- Ensure the game window is key at launch, `viewDidAppear:`, `didBecomeActive`, keyboard show, and keyboard hide.
- Suppress premature `becomeFirstResponder` calls while `window == nil` or during `insertSubview:` so `keyboardType` and `startingText` are set first.
- Nudge `UIFocusSystem` onto `UISystemInputViewController` after presentation if focus did not land inside the keyboard.
- Guard `Menu` presses while the keyboard is presented so `minecraftpeViewController` does not clear `controllerUserInteractionEnabled` prematurely, and cleanly restore `controllerUserInteractionEnabled = NO` on dismissal.

---

## Project Layout

- `MinecraftStorageFix.xcodeproj` — Xcode project (`PBXFileSystemSynchronizedRootGroup`, excludes web server/minizip files)
- `MinecraftStorageFix/MinecraftStorageFix.m` — `+load` entry point, startup sequence, swizzle/hook orchestration, inline gameplay unlock hooks
- `MinecraftStorageFix/Modules/VFS/` — `MCFIXPersistentRoot`, `PathRedirect`, `PosixHooks`, `NSFileManagerSwizzle`, `Bootstrap`, `MCFIXDeleteGuard`
- `MinecraftStorageFix/Modules/CloudKit/` — `FakeCKContainer`, `CompletionShims`, `VtablePatches`
- `MinecraftStorageFix/Modules/Keyboard/` — `KeyboardFix` (tvOS 16.5 system keyboard & focus restoration)
- `MinecraftStorageFix/Modules/Server/` — `MCFIXFTPServer` (active) and `MCFIXWebServerManager` / `MCFIXWebServerWorldOps` (excluded from build)
- `MinecraftStorageFix/Modules/Icons/` — `WorldIcon` and `AchievementIcons` handling
- `MinecraftStorageFix/Modules/Marketplace/` — `CatalogStub`, `MarketplaceIdentityBridge`, `PurchaseGrant`, `MCFIXEntitlementCatalog`
- `MinecraftStorageFix/Modules/Xbox/` — `XBLFocus`, `XBLKeychain`, `XBLHardening`, `XBLIdentityCapture`
- `MinecraftStorageFix/Modules/Sideload/` — `SideloadFix` (app-group fallback, `LSBundleProxy` entitlement strip, StoreKit shims)
- `MinecraftStorageFix/Modules/Lifecycle/` — `PlatformCapture`
- `MinecraftStorageFix/Modules/Hooks/` — `InlineHook`
- `MinecraftStorageFix/Modules/Log/` — `MCFIXLog` and `MCFIXCrashTrace`
- `MinecraftStorageFix/Modules/Util/` — `MCFIXBypass`, `MCFIXCityHash64`, `MCFIXGameDataVFS`, `MCFIXUnzip` (excluded)
- `MinecraftStorageFix/Modules/Vendor/` — `fishhook`
- `scripts/build_and_inject_ipa.sh` — main build, patch, inject, re-sign, and repack script
- `scripts/inject_dylib.py` — Mach-O `LC_LOAD_DYLIB` injector
- `scripts/patch_game_binary.py` — Minecraft tvOS 1.1.5 ARM64 binary patcher
- `scripts/*_test.m` — standalone test harnesses (path routing, persistent root, delete guard, POSIX regression, world icons, keyboard fix)
- `BUILD_NOW.command` — macOS double-click wrapper for `build_and_inject_ipa.sh`
- `entitlements.plist` — reference entitlements file (not applied by `build_and_inject_ipa.sh`)

---

## Logging & Debugging

- **Always-on VFS diagnostic logs (readable over FTP):**
  - `mcfix-persistence.log` — lifecycle, boot summary, world snapshots, delete guard decisions, FTP listen status, and keyboard trace events (capped at 512 KB, stored in the resolved VFS root).
  - `delete-trace.log` — deletion trace log (capped at 256 KB, stored in the resolved VFS root).
- **Boot trace logs:**
  - `tmp/mcfix_boot_trace.log` — current boot trace (`MCFIXCrashTrace.m`).
  - `Documents/mcfix_last_boot_trace.log` — previous boot trace copy when present.
- **Console / `MCFIXLog`:**
  - `MCFIX_PRODUCTION_SILENT` defaults to `1` in `MinecraftStorageFix/Modules/Log/MCFIXLog.h` (compiles `MCFIXLog*` calls to no-ops).
  - Set `MCFIX_PRODUCTION_SILENT` to `0` and rebuild if you want verbose device Console logs (`MCFIX Boot`, `MCFIX VFS`, `MCFIX CK`, `MCFIX Icon`, `MCFIX XBL`, `MCFIX Err`).
  - `KeyboardFix.m` also logs directly via `os_log` under subsystem `com.mcfix.keyboard`, category `KeyboardFix` (`[MCFIX-KBD]`).

---

## Troubleshooting

### Build seems to hang with no output
`scripts/build_and_inject_ipa.sh` redirects all stdout/stderr to `build_inject.log` in the repo root. Run `tail -f build_inject.log` in another terminal to watch progress.

### TrollStore installs a blank icon that will not launch
Make sure you built with `scripts/build_and_inject_ipa.sh` and `--trollstore` (or `MCFIX_VARIANT=trollstore`). Building directly on an exFAT drive without APFS staging and `COPYFILE_DISABLE=1` / `zip -X` leaks `._*` AppleDouble sidecars into the `.app`, and leaving `_CodeSignature` intact after modifying the binary causes `installd` to reject it.

### Patcher reports a signature mismatch
`scripts/patch_game_binary.py` verifies exact original prologue bytes for Minecraft tvOS 1.1.5 before patching. This error means the input binary is either a different version, encrypted, or already patched.

### `ldid` not found
Install `ldid` (for example `brew install ldid`) and verify `which ldid` resolves on your `PATH`.

### Xcode build fails
Confirm full Xcode is installed at `/Applications/Xcode.app` and the tvOS SDK is available via `xcodebuild -showsdks`.

### Worlds do not appear over FTP
Launch the game once after installing so `MinecraftStorageFix` initializes the persistent VFS root and starts the FTP listener. Then connect to your Apple TV's IP on port `2121` using **plain FTP (no TLS)** with any username and password. Worlds live under `tmp/Temp/games/com.mojang/minecraftWorlds` inside the VFS root.

---

## License & Third-Party Attribution

Original source code in this repository is licensed under the **MIT License** — see [LICENSE](LICENSE) (`Copyright (c) 2026 dxcool222`). Anyone may freely use, modify, and redistribute it provided the copyright and license notice are retained.

Vendored third-party components retain their original licenses and copyright notices:

- **fishhook** (`MinecraftStorageFix/Modules/Vendor/fishhook.{h,c}`) — Copyright (c) 2013, Facebook, Inc. (BSD 3-Clause License).
- **GCDWebServer** (`MinecraftStorageFix/Vendor/GCDWebServer/*`, excluded from build) — Copyright (c) 2012-2019, Pierre-Olivier Latour (BSD 3-Clause License).
- **MiniZip** (`MinecraftStorageFix/Vendor/minizip/*`, excluded from build) — Copyright (C) 1998-2010 Gilles Vollant; Zip64 modifications Copyright (C) 2007-2008 Even Rouault and Copyright (C) 2009-2010 Mathias Svensson; `crypt.h` Copyright (C) 1998-2005 Gilles Vollant (zlib License).

---

## Disclaimer

This is an independent preservation and compatibility project for legally owned copies of Minecraft tvOS. It is not affiliated with, endorsed by, or associated with Mojang Studios, Microsoft, or Apple Inc. Do not distribute game binaries or copyrighted assets.
