#import "PathRedirect.h"

#import <stdio.h>
#import <string.h>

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
    NSString *world = @"/var/mobile/Containers/Data/Application/ABC/tmp/Temp/games/com.mojang/minecraftWorlds/W1/level.dat";
    NSString *icon = @"/var/mobile/Containers/Data/Application/ABC/tmp/minecraftpe/AchievementIcons/0123abcd.png";
    NSString *pack = @"/var/mobile/Containers/Data/Application/ABC/tmp/Temp/games/com.mojang/resource_packs/vanilla/textures/gui/newgui/gamerpic.png";
    NSString *worldOut = MCFIXPathByRedirectingGameStorage(world);
    NSString *iconOut = MCFIXPathByRedirectingGameStorage(icon);
    NSString *packOut = MCFIXPathByRedirectingGameStorage(pack);
    expect([worldOut isEqualToString:world], "TrollStore leaves the world path unchanged");
    expect([iconOut isEqualToString:icon], "TrollStore leaves the achievement icon path unchanged");
    expect([packOut isEqualToString:pack], "TrollStore leaves the vanilla pack path unchanged");
    fprintf(stdout, gFailed == 0 ? "PASS\n" : "FAIL %d\n", gFailed);
    return gFailed == 0 ? 0 : 1;
}
