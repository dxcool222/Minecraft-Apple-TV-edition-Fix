#import "PathRedirect.h"

#import <stdio.h>

static int gFailed = 0;

static void expect(int cond, const char *message) {
    if (cond) {
        fprintf(stdout, "  ok  %s\n", message);
        return;
    }
    fprintf(stderr, "  FAIL %s\n", message);
    gFailed++;
}

int main(void) {
    expect(MCFIXTailNeedsGameVFSCacheRedirect(
               @"tmp/Temp/games/com.mojang/minecraftWorlds/W1/level.dat"),
           "sideload redirects a world save");
    expect(MCFIXTailNeedsGameVFSCacheRedirect(
               @"Library/games/com.mojang/minecraftWorlds/W1"),
           "sideload redirects a Library world");
    expect(!MCFIXTailNeedsGameVFSCacheRedirect(
               @"tmp/minecraftpe/AchievementIcons/0123abcd.png"),
           "achievement icons stay on the live minecraftpe path");
    expect(!MCFIXTailNeedsGameVFSCacheRedirect(
               @"tmp/Temp/games/com.mojang/resource_packs/vanilla/textures/gui/newgui/gamerpic.png"),
           "the vanilla pack stays on the game path");
    expect(!MCFIXTailNeedsGameVFSCacheRedirect(
               @"tmp/Temp/games/com.mojang/minecraftpe/global_resource_packs.json"),
           "the global pack list is not redirected");
    expect(!MCFIXTailNeedsGameVFSCacheRedirect(@"tmp/Temp/internal"),
           "Temp/internal is not redirected");
    expect(!MCFIXTailNeedsGameVFSCacheRedirect(@"tmp/Temp/games"),
           "the games root itself is left to the symlink");
    fprintf(stdout, gFailed == 0 ? "PASS\n" : "FAIL %d\n", gFailed);
    return gFailed == 0 ? 0 : 1;
}
