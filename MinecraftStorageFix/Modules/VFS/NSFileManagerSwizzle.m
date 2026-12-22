// NSFileManager + NSData swizzles routed through MCFIXPathByRedirecting.
//
// The category names below (mcfix_games_* / mcfix_worldIcon_*) are paired
// with stock selectors by method_exchangeImplementations in
// +[MinecraftStorageFix patchNSFileManagerLibraryGamesPathRedirect] /
// patchNSFileManagerWorldIconUITrace. After exchange, the *original* IMP
// lives on the mcfix_* selector, so each implementation calls into its own
// twin to reach the unhooked Foundation behavior.

#import <Foundation/Foundation.h>
#import "PathRedirect.h"
#import "../Icons/WorldIcon.h"
#import "MCFIXLog.h"
#import "MCFIXBypass.h"
#import "MCFIXDeleteGuard.h"

@implementation NSFileManager (MinecraftStorageFix_LibraryGames)

- (BOOL)mcfix_games_createDirectoryAtPath:(NSString *)path
              withIntermediateDirectories:(BOOL)createIntermediates
                               attributes:(NSDictionary *)attributes
                                    error:(NSError **)error {
    NSString *n = MCFIXPathByRedirectingGameStorage(path);
    return [self mcfix_games_createDirectoryAtPath:n
                       withIntermediateDirectories:createIntermediates
                                        attributes:attributes
                                             error:error];
}

- (BOOL)mcfix_games_createDirectoryAtURL:(NSURL *)url
              withIntermediateDirectories:(BOOL)createIntermediates
                               attributes:(NSDictionary *)attributes
                                    error:(NSError **)error {
    if (![url isFileURL]) {
        return [self mcfix_games_createDirectoryAtURL:url
                        withIntermediateDirectories:createIntermediates
                                         attributes:attributes
                                              error:error];
    }
    return [self mcfix_games_createDirectoryAtURL:MCFIXFileURLByRedirectingGameStorage(url)
                        withIntermediateDirectories:createIntermediates
                                         attributes:attributes
                                              error:error];
}

- (BOOL)mcfix_games_fileExistsAtPath:(NSString *)path {
    NSString *n = MCFIXPathByRedirectingGameStorage(path);
    if ([path rangeOfString:@"world_icon"].location != NSNotFound) {
        BOOL ok = [self mcfix_games_fileExistsAtPath:n];
        off_t bytes = -1;
        if (ok && gMCFIXWorldIconUITraceN <= 32) {
            bytes = MCFIXWorldIconFileBytes(n);
        }
        const char *rawC = path.fileSystemRepresentation;
        const char *resC = n.fileSystemRepresentation;
        MCFIXWorldIconTraceUI("nsfm", "probe", "fileExistsAtPath",
                              rawC ?: path.UTF8String, resC ?: n.UTF8String,
                              ok ? 0 : -1, bytes, -1);
        NSString *wid = MCFIXWorldIdFromWorldIconPath(path) ?: MCFIXWorldIdFromWorldIconPath(n);
        if (wid.length) {
            MCFIXWorldIconDualPathSnapshot(ok ? "LIST_PROBE" : "LIST_PROBE_MISS", wid, path);
        }
        return ok;
    }
    return [self mcfix_games_fileExistsAtPath:n];
}

static BOOL MCFIXNSPathIsWorldIcon(NSString *path) {
    return path.length > 0 &&
           ([path rangeOfString:@"world_icon"].location != NSNotFound ||
            [path rangeOfString:@"custom_icon"].location != NSNotFound);
}

static void MCFIXLogWorldIconFoundationRead(const char *iface, const char *op,
                                             NSString *raw, NSString *resolved, NSData *data) {
    if (!MCFIXNSPathIsWorldIcon(raw) && !MCFIXNSPathIsWorldIcon(resolved)) {
        return;
    }
    off_t sz = data.length ? (off_t)data.length : -1;
    int jpeg = (data.length >= 3) ? (MCFIXWorldIconMagicLooksJPEG(data.bytes, data.length) ? 1 : 0) : -1;
    const char *rawC = raw.fileSystemRepresentation ?: raw.UTF8String;
    const char *resC = resolved.fileSystemRepresentation ?: resolved.UTF8String;
    MCFIXWorldIconTraceUI(iface, data.length > 0 ? "read" : "read_miss", op,
                          rawC, resC, data.length > 0 ? 0 : -1, sz, jpeg);

    NSString *wid = MCFIXWorldIdFromWorldIconPath(resolved) ?: MCFIXWorldIdFromWorldIconPath(raw) ?: @"?";
    NSString *key = [NSString stringWithFormat:@"%s:%@:%d", op ?: "?", wid, data.length > 0 ? 1 : 0];
    static NSMutableSet<NSString *> *sLogged;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sLogged = [NSMutableSet set]; });
    BOOL shouldLog = NO;
    @synchronized (sLogged) {
        if (![sLogged containsObject:key]) {
            [sLogged addObject:key];
            shouldLog = YES;
        }
    }
    if (shouldLog) {
        const char *detail = (data.length == 0) ? "nil_data" : (jpeg == 1 ? "jpeg_ok" : "bad_magic");
        MCFIXDiagLogPersistence("ICON", op ?: "nsdata_read", rawC, resC,
                                data.length > 0 ? "OK" : "MISS", detail,
                                (int)data.length, data.length > 0 ? 0 : errno);
    }
}

- (NSData *)mcfix_worldIcon_contentsAtPath:(NSString *)path {
    NSString *red = (!MCFIXBypassHooksActive() && path.length > 0)
        ? MCFIXPathByRedirectingGameStorage(path)
        : path;
    NSData *data = [self mcfix_worldIcon_contentsAtPath:red];
    MCFIXLogWorldIconFoundationRead("nsfm", "contentsAtPath", path, red, data);
    return data;
}

- (BOOL)mcfix_games_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDir {
    return [self mcfix_games_fileExistsAtPath:MCFIXPathByRedirectingGameStorage(path) isDirectory:isDir];
}

- (BOOL)mcfix_games_copyItemAtPath:(NSString *)s toPath:(NSString *)d error:(NSError **)e {
    NSString *src = MCFIXPathByRedirectingGameStorage(s);
    NSString *dst = MCFIXPathByRedirectingGameStorage(d);
    if (!MCFIXBypassHooksActive() && MCFIXCurrentStackIsCloudDownload()) {
        const char *dc = dst.fileSystemRepresentation;
        if (dc && strstr(dc, "minecraftWorlds/") != NULL && [self mcfix_games_fileExistsAtPath:dst]) {
            MCFIXDiagLogPersistence("GUARD", "nsfm_copyPath", s.UTF8String, dc,
                                    "BLOCK", "cloud_overwrite_existing_world", 0, 0);
            if (e) *e = nil;
            return YES;
        }
    }
    return [self mcfix_games_copyItemAtPath:src toPath:dst error:e];
}

- (BOOL)mcfix_games_moveItemAtPath:(NSString *)s toPath:(NSString *)d error:(NSError **)e {
    NSString *src = MCFIXPathByRedirectingGameStorage(s);
    NSString *dst = MCFIXPathByRedirectingGameStorage(d);
    if (!MCFIXBypassHooksActive()) {
        const char *c = src.fileSystemRepresentation;
        const char *dc = dst.fileSystemRepresentation;
        if ((c != NULL && (MCFIXDeleteGuardProtectsLiveRoot(c) || MCFIXDeleteGuardRefuseRemoval(c))) ||
            (MCFIXCurrentStackIsCloudDownload() && dc && strstr(dc, "minecraftWorlds/") != NULL &&
             [self mcfix_games_fileExistsAtPath:dst])) {
            MCFIXDiagLogPersistence("GUARD", "nsfm_movePath", s.UTF8String, c ?: dc,
                                    "BLOCK", "move_protected_world", 0, 0);
            if (e != NULL) *e = nil;
            return YES;
        }
    }
    return [self mcfix_games_moveItemAtPath:src toPath:dst error:e];
}

- (BOOL)mcfix_games_removeItemAtPath:(NSString *)path error:(NSError **)e {
    if (MCFIXBypassHooksActive()) {
        return [self mcfix_games_removeItemAtPath:path error:e];
    }
    NSString *n = MCFIXPathByRedirectingGameStorage(path);
    const char *c = n.fileSystemRepresentation;
    // removeItem deletes the whole tree inside Foundation. Refuse the same paths
    // as the POSIX guard (including /db inside world folders!).
    if (c != NULL && MCFIXDeleteGuardRefuseRemoval(c)) {
        MCFIXDiagLogPersistence("GUARD", "nsfm_removePath", path.UTF8String, c,
                                "BLOCK", "refuse_removal", 0, 0);
        if (e != NULL) {
            *e = nil;
        }
        return YES;
    }
    BOOL ok = [self mcfix_games_removeItemAtPath:n error:e];
    if (c && strstr(c, "minecraftWorlds") != NULL) {
        MCFIXDiagLogPersistence("NSFM", "nsfm_removePath", path.UTF8String, c,
                                ok ? "ALLOW" : "ERR", "permitted", ok ? 0 : -1, 0);
    }
    return ok;
}

- (NSArray *)mcfix_games_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)e {
    return [self mcfix_games_contentsOfDirectoryAtPath:MCFIXPathByRedirectingGameStorage(path) error:e];
}

- (NSArray *)mcfix_games_subpathsOfDirectoryAtPath:(NSString *)path error:(NSError **)e {
    return [self mcfix_games_subpathsOfDirectoryAtPath:MCFIXPathByRedirectingGameStorage(path) error:e];
}

- (NSDictionary *)mcfix_games_attributesOfItemAtPath:(NSString *)path error:(NSError **)e {
    return [self mcfix_games_attributesOfItemAtPath:MCFIXPathByRedirectingGameStorage(path) error:e];
}

- (BOOL)mcfix_games_createFileAtPath:(NSString *)path contents:(NSData *)data attributes:(NSDictionary *)attr {
    return [self mcfix_games_createFileAtPath:MCFIXPathByRedirectingGameStorage(path) contents:data attributes:attr];
}

- (NSEnumerator *)mcfix_games_enumeratorAtPath:(NSString *)path {
    return [self mcfix_games_enumeratorAtPath:MCFIXPathByRedirectingGameStorage(path)];
}

- (BOOL)mcfix_games_isReadableFileAtPath:(NSString *)path {
    return [self mcfix_games_isReadableFileAtPath:MCFIXPathByRedirectingGameStorage(path)];
}

- (BOOL)mcfix_games_isWritableFileAtPath:(NSString *)path {
    return [self mcfix_games_isWritableFileAtPath:MCFIXPathByRedirectingGameStorage(path)];
}

- (BOOL)mcfix_games_copyItemAtURL:(NSURL *)s toURL:(NSURL *)d error:(NSError **)e {
    NSURL *s2 = [s isFileURL] ? MCFIXFileURLByRedirectingGameStorage(s) : s;
    NSURL *d2 = [d isFileURL] ? MCFIXFileURLByRedirectingGameStorage(d) : d;
    if (!MCFIXBypassHooksActive() && [d2 isFileURL] && MCFIXCurrentStackIsCloudDownload()) {
        const char *dc = d2.path.fileSystemRepresentation;
        if (dc && strstr(dc, "minecraftWorlds/") != NULL && [self mcfix_games_fileExistsAtPath:d2.path]) {
            MCFIXDiagLogPersistence("GUARD", "nsfm_copyURL", d.path.UTF8String, dc,
                                    "BLOCK", "cloud_overwrite_existing_world", 0, 0);
            if (e) *e = nil;
            return YES;
        }
    }
    return [self mcfix_games_copyItemAtURL:s2 toURL:d2 error:e];
}

- (BOOL)mcfix_games_moveItemAtURL:(NSURL *)s toURL:(NSURL *)d error:(NSError **)e {
    NSURL *s2 = [s isFileURL] ? MCFIXFileURLByRedirectingGameStorage(s) : s;
    NSURL *d2 = [d isFileURL] ? MCFIXFileURLByRedirectingGameStorage(d) : d;
    if (!MCFIXBypassHooksActive() && [s2 isFileURL]) {
        const char *c = s2.path.fileSystemRepresentation;
        const char *dc = [d2 isFileURL] ? d2.path.fileSystemRepresentation : NULL;
        if ((c != NULL && (MCFIXDeleteGuardProtectsLiveRoot(c) || MCFIXDeleteGuardRefuseRemoval(c))) ||
            (MCFIXCurrentStackIsCloudDownload() && dc && strstr(dc, "minecraftWorlds/") != NULL &&
             [self mcfix_games_fileExistsAtPath:d2.path])) {
            MCFIXDiagLogPersistence("GUARD", "nsfm_moveURL", s.path.UTF8String, c ?: dc,
                                    "BLOCK", "move_protected_world", 0, 0);
            if (e != NULL) *e = nil;
            return YES;
        }
    }
    return [self mcfix_games_moveItemAtURL:s2 toURL:d2 error:e];
}

- (BOOL)mcfix_games_replaceItemAtURL:(NSURL *)originalItemURL
                       withItemAtURL:(NSURL *)newItemURL
                      backupItemName:(NSString *)backupItemName
                             options:(NSFileManagerItemReplacementOptions)options
                    resultingItemURL:(NSURL **)resultingURL
                               error:(NSError **)error {
    NSURL *orig2 = [originalItemURL isFileURL] ? MCFIXFileURLByRedirectingGameStorage(originalItemURL) : originalItemURL;
    NSURL *new2 = [newItemURL isFileURL] ? MCFIXFileURLByRedirectingGameStorage(newItemURL) : newItemURL;
    if (!MCFIXBypassHooksActive() && [orig2 isFileURL] && MCFIXCurrentStackIsCloudDownload()) {
        const char *oc = orig2.path.fileSystemRepresentation;
        if (oc && strstr(oc, "minecraftWorlds/") != NULL && [self mcfix_games_fileExistsAtPath:orig2.path]) {
            MCFIXDiagLogPersistence("GUARD", "nsfm_replaceURL", originalItemURL.path.UTF8String, oc,
                                    "BLOCK", "cloud_overwrite_existing_world", 0, 0);
            if (resultingURL) *resultingURL = orig2;
            if (error) *error = nil;
            return YES;
        }
    }
    return [self mcfix_games_replaceItemAtURL:orig2
                                withItemAtURL:new2
                               backupItemName:backupItemName
                                      options:options
                             resultingItemURL:resultingURL
                                        error:error];
}

- (BOOL)mcfix_games_removeItemAtURL:(NSURL *)u error:(NSError **)e {
    if (![u isFileURL]) {
        return [self mcfix_games_removeItemAtURL:u error:e];
    }
    if (MCFIXBypassHooksActive()) {
        return [self mcfix_games_removeItemAtURL:u error:e];
    }
    NSURL *n = MCFIXFileURLByRedirectingGameStorage(u);
    const char *c = n.path.fileSystemRepresentation;
    if (c != NULL && MCFIXDeleteGuardRefuseRemoval(c)) {
        MCFIXDiagLogPersistence("GUARD", "nsfm_removeURL", u.path.UTF8String, c,
                                "BLOCK", "refuse_removal", 0, 0);
        if (e != NULL) {
            *e = nil;
        }
        return YES;
    }
    BOOL ok = [self mcfix_games_removeItemAtURL:n error:e];
    if (c && strstr(c, "minecraftWorlds") != NULL) {
        MCFIXDiagLogPersistence("NSFM", "nsfm_removeURL", u.path.UTF8String, c,
                                ok ? "ALLOW" : "ERR", "permitted", ok ? 0 : -1, 0);
    }
    return ok;
}

- (NSArray *)mcfix_games_contentsOfDirectoryAtURL:(NSURL *)url
                       includingPropertiesForKeys:(NSArray *)keys
                                         options:(NSDirectoryEnumerationOptions)mask
                                           error:(NSError **)e {
    NSURL *u2 = ([url isFileURL]) ? MCFIXFileURLByRedirectingGameStorage(url) : url;
    return [self mcfix_games_contentsOfDirectoryAtURL:u2
                           includingPropertiesForKeys:keys
                                             options:mask
                                               error:e];
}

- (NSDirectoryEnumerator *)mcfix_games_enumeratorAtURL:(NSURL *)url
                            includingPropertiesForKeys:(NSArray *)keys
                                              options:(NSDirectoryEnumerationOptions)mask
                                         errorHandler:(BOOL (^)(NSURL *, NSError *))handler {
    NSURL *u2 = ([url isFileURL]) ? MCFIXFileURLByRedirectingGameStorage(url) : url;
    return [self mcfix_games_enumeratorAtURL:u2
                  includingPropertiesForKeys:keys
                                    options:mask
                                errorHandler:handler];
}

@end

// Redirect NSData class file-reading APIs used by AppPlatform_ios_tvOS::readAssetFile
// (IDA sub_1006E74CC calls +[NSData dataWithContentsOfFile:]). Without this, RawPath
// texture loads (world_icon.jpeg / custom_icon.jpeg) bypass fishhook inside Foundation
// and return nil when NSTemporaryDirectory()/Temp/games is not a symlink to the VFS store.
@implementation NSData (MinecraftStorageFix_WorldIcon)

+ (instancetype)mcfix_worldIcon_dataWithContentsOfFile:(NSString *)path {
    NSString *red = (!MCFIXBypassHooksActive() && path.length > 0)
        ? MCFIXPathByRedirectingGameStorage(path)
        : path;
    NSData *data = [self mcfix_worldIcon_dataWithContentsOfFile:red];
    MCFIXLogWorldIconFoundationRead("nsdata", "dataWithContentsOfFile", path, red, data);
    return data;
}

+ (instancetype)mcfix_worldIcon_dataWithContentsOfFile:(NSString *)path
                                               options:(NSDataReadingOptions)opts
                                                 error:(NSError **)err {
    NSString *red = (!MCFIXBypassHooksActive() && path.length > 0)
        ? MCFIXPathByRedirectingGameStorage(path)
        : path;
    NSData *data = [self mcfix_worldIcon_dataWithContentsOfFile:red options:opts error:err];
    MCFIXLogWorldIconFoundationRead("nsdata", "dataWithContentsOfFileOpts", path, red, data);
    return data;
}

+ (instancetype)mcfix_worldIcon_dataWithContentsOfURL:(NSURL *)url {
    NSURL *redUrl = (!MCFIXBypassHooksActive() && [url isFileURL])
        ? MCFIXFileURLByRedirectingGameStorage(url)
        : url;
    NSData *data = [self mcfix_worldIcon_dataWithContentsOfURL:redUrl];
    if ([url isFileURL]) {
        MCFIXLogWorldIconFoundationRead("nsdata", "dataWithContentsOfURL", url.path, redUrl.path, data);
    }
    return data;
}

+ (instancetype)mcfix_worldIcon_dataWithContentsOfURL:(NSURL *)url
                                              options:(NSDataReadingOptions)opts
                                                error:(NSError **)err {
    NSURL *redUrl = (!MCFIXBypassHooksActive() && [url isFileURL])
        ? MCFIXFileURLByRedirectingGameStorage(url)
        : url;
    NSData *data = [self mcfix_worldIcon_dataWithContentsOfURL:redUrl options:opts error:err];
    if ([url isFileURL]) {
        MCFIXLogWorldIconFoundationRead("nsdata", "dataWithContentsOfURLOpts", url.path, redUrl.path, data);
    }
    return data;
}

@end
