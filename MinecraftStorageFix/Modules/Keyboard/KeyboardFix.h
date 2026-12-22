#pragma once

#import <Foundation/Foundation.h>

/// Restores native tvOS system keyboard compatibility (`ShowKeyboardView`,
/// `minecraftpeViewControllerBase`, `UISystemInputViewController`, and focus
/// handoff) on newer tvOS versions including tvOS 16.5.
void MCFIXInstallKeyboardFix(void);
