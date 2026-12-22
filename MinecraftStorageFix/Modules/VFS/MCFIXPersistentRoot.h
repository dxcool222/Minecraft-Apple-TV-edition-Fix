#pragma once

#import <Foundation/Foundation.h>

/// Resolves the writable persistent VFS root directory (`GameData/vfs`).
/// On tvOS app sandboxes (where Library/Application Support and Documents are
/// kernel-denied), falls back to Library/Caches/MinecraftStorageFix/GameData/vfs.
/// NSURLIsExcludedFromBackupKey is set on the MinecraftStorageFix directory.
FOUNDATION_EXPORT NSString *MCFIXResolvePersistentVFSRoot(void);
FOUNDATION_EXPORT const char *MCFIXPersistentRootResolutionSummary(void);

/// Point `liveLink` at `persistentDir`. World folders under each games root in
/// `migrationSources` are copied first. A source level.dat replaces the stored
/// world only when its modification date is strictly newer. The live path is
/// replaced with a symlink only after those copies succeed.
FOUNDATION_EXPORT BOOL MCFIXBindLiveDirectoryToPersistent(NSString *liveLink,
                                                           NSString *persistentDir,
                                                           NSArray<NSString *> *migrationSources);

/// `vfs` is the GameData/vfs directory. Legacy games roots are read only until
/// the migration marker exists, so a world deleted after that is not copied back.
/// A real directory at `liveLink` is still merged (newer level.dat wins).
FOUNDATION_EXPORT BOOL MCFIXInstallPersistentWorldStorageAt(NSString *vfs,
                                                             NSString *liveLink,
                                                             NSArray<NSString *> *legacyGamesRoots);

/// Create the persistent store, migrate every known world location into
/// vfs/tmp/Temp/games, and symlink NSTemporaryDirectory()/Temp/games at it.
/// IDA sub_100C9BCEC / sub_1006E64E0 store that Temp path as the external root.
/// sub_100798E84 mkdir's it only when access() fails, and access() follows the
/// symlink, so the game keeps using this path. sub_100C73FEC renames level.dat
/// into the world folder during save, which writes through the symlink.
FOUNDATION_EXPORT void MCFIXInstallPersistentWorldStorage(void);

/// backupd exclusion. Does not change CloudKit or the ubiquity container.
FOUNDATION_EXPORT BOOL MCFIXExcludeItemFromBackup(NSURL *url);
