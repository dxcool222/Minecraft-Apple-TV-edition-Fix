//
// KeyboardFix.m — Native tvOS system keyboard compatibility & focus restoration.
//
// Verified root causes on tvOS 16.5 (via IDA Pro 9.3 + hardware telemetry):
// 1) minecraftpeAppDelegateBase (`application:didFinishLaunchingWithOptions:`)
//    never calls `-makeKeyAndVisible` / `-makeKeyWindow` on its UIWindow.
//    On tvOS 16.5 UIKitCore, `-[_UIFocusActiveSceneObserver_Classic isActive]`
//    requires `[UIWindow _applicationKeyWindow]` in the scene; otherwise
//    `-[_UIFocusSystemSceneComponent _updateFocusSystemState]` disables
//    UIFocusSystem (`_isEnabled = NO`, `focusedItem = (null)`). The native
//    UISystemInputViewController presents visually, but neither UIKeyboard nor
//    its Done button can receive focus, and presses fall through to
//    ShowKeyboardView / minecraftpeViewController.
// 2) `-[ShowKeyboardView initWithFrame:]` calls `[textField becomeFirstResponder]`
//    while `window == nil`, arming `_becomeFirstResponderWhenPossible`. Inserting
//    ShowKeyboardView inside `showKeyboard:startingText:characterLimit:` then
//    presents `UISystemInputViewController` before `keyboardType` (e.g.
//    NumberPad vs Default) and `startingText` are applied.
// 3) Ensuring key-window status at boot, foregrounding, and keyboard launch,
//    nudging UIFocusSystem onto `UISystemInputViewController` if needed,
//    protecting `controllerUserInteractionEnabled` during presentation, and
//    ensuring clean dismissal + `controllerUserInteractionEnabled = NO` restores
//    both native text entry and post-dismissal gameplay controls.
//

#import "KeyboardFix.h"
#import "../VFS/MCFIXDeleteGuard.h"

#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>

static os_log_t MCFIXKbdOSLog(void) {
    static os_log_t sLog;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sLog = os_log_create("com.mcfix.keyboard", "KeyboardFix");
    });
    return sLog;
}

static void KbdTrace(const char *op, NSString *detail) {
    NSString *msg = detail ?: @"";
    os_log_error(MCFIXKbdOSLog(), "[MCFIX-KBD] %s: %{public}@", op ?: "?", msg);
    MCFIXDiagLogPersistence("KBD", op ?: "?", msg.UTF8String, NULL, "TRACE",
                            [NSThread isMainThread] ? "main" : "bg", 0, 0);
}

static IMP KbdSwizzleInstance(Class cls, SEL sel, IMP replacement, const char *fallbackTypes) {
    if (!cls || !sel || !replacement) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;
    IMP orig = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m) ?: fallbackTypes;
    if (class_addMethod(cls, sel, replacement, types)) {
        return orig;
    }
    return method_setImplementation(m, replacement);
}

static id KbdReadIvarObj(id obj, const char *name) {
    if (!obj || !name) return nil;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return nil;
    ptrdiff_t off = ivar_getOffset(iv);
    void *ptr = *(void **)((uint8_t *)(__bridge void *)obj + off);
    return (__bridge id)ptr;
}

static void KbdWriteIvarBOOL(id obj, const char *name, BOOL value) {
    if (!obj || !name) return;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return;
    ptrdiff_t off = ivar_getOffset(iv);
    *((BOOL *)((uint8_t *)(__bridge void *)obj + off)) = value;
}

static BOOL KbdReadIvarBOOL(id obj, const char *name) {
    if (!obj || !name) return NO;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return NO;
    ptrdiff_t off = ivar_getOffset(iv);
    return *((BOOL *)((uint8_t *)(__bridge void *)obj + off));
}

static int64_t KbdReadIvarS64(id obj, const char *name) {
    if (!obj || !name) return 0;
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) return 0;
    ptrdiff_t off = ivar_getOffset(iv);
    return *((int64_t *)((uint8_t *)(__bridge void *)obj + off));
}

static id KbdSafeCallId(id obj, const char *selName) {
    if (!obj || !selName) return nil;
    SEL s = NSSelectorFromString([NSString stringWithUTF8String:selName]);
    if (![obj respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

static UIFocusSystem *KbdFocusSystemForWindow(UIWindow *win) {
    if (!win) return nil;
    if (@available(tvOS 12.0, *)) {
        if ([win respondsToSelector:@selector(windowScene)] && win.windowScene) {
            return win.windowScene.focusSystem;
        }
    }
    SEL fsSel = NSSelectorFromString(@"_focusSystem");
    if ([win respondsToSelector:fsSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(win, fsSel);
    }
    return nil;
}

static BOOL KbdFocusSystemIsEnabled(UIFocusSystem *fs) {
    if (!fs) return NO;
    SEL enSel = NSSelectorFromString(@"_isEnabled");
    if ([fs respondsToSelector:enSel]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(fs, enSel);
    }
    return YES;
}

static NSString *KbdSafeObjDesc(id obj) {
    if (!obj) return @"(null)";
    return [NSString stringWithFormat:@"<%@:%p>", NSStringFromClass([obj class]), (__bridge void *)obj];
}

static BOOL KbdIsSystemInputVC(id vc) {
    Class sysCls = NSClassFromString(@"UISystemInputViewController");
    return sysCls && vc && [vc isKindOfClass:sysCls];
}

static BOOL KbdIsTargetTextField(UITextField *tf) {
    Class skvCls = NSClassFromString(@"ShowKeyboardView");
    return skvCls && tf && [tf.delegate isKindOfClass:skvCls];
}

static UIWindow *KbdFindGameWindow(void) {
    id<UIApplicationDelegate> del = [UIApplication sharedApplication].delegate;
    if (del && [del respondsToSelector:@selector(window)]) {
        UIWindow *w = [del window];
        if (w) return w;
    }
    Class mcBase = NSClassFromString(@"minecraftpeViewControllerBase");
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (mcBase && [w.rootViewController isKindOfClass:mcBase]) {
                return w;
            }
        }
    }
    return nil;
}

static void KbdEnsureWindowIsKey(UIWindow *win, const char *reason) {
    if (![NSThread isMainThread] || !win) return;
    BOOL wasKey = win.isKeyWindow;
    BOOL wasHidden = win.hidden;
    if (!wasKey || wasHidden) {
        if (wasHidden) {
            [win makeKeyAndVisible];
        } else {
            [win makeKeyWindow];
        }
        UIFocusSystem *fs = KbdFocusSystemForWindow(win);
        KbdTrace("makeKeyWindow", [NSString stringWithFormat:@"reason=%s win=%p wasKey=%d->%d wasHidden=%d fsEn=%d",
                                   reason ?: "?", (__bridge void *)win, (int)wasKey, (int)win.isKeyWindow,
                                   (int)wasHidden, (int)KbdFocusSystemIsEnabled(fs)]);
    }
}

static void KbdNudgeSystemKeyboardFocus(UIViewController *sysVC, UIWindow *win, const char *reason) {
    if (![NSThread isMainThread] || !KbdIsSystemInputVC(sysVC)) return;
    if (!win) win = sysVC.viewIfLoaded.window;
    KbdEnsureWindowIsKey(win, reason);

    UIFocusSystem *fs = KbdFocusSystemForWindow(win);
    if (!fs) return;
    id focused = fs.focusedItem;
    BOOL inSysVC = ([focused isKindOfClass:[UIView class]] &&
                    sysVC.isViewLoaded &&
                    [(UIView *)focused isDescendantOfView:sysVC.view]);
    if (inSysVC) return;

    [sysVC setNeedsFocusUpdate];
    [sysVC updateFocusIfNeeded];

    id afterUpdate = fs.focusedItem;
    BOOL nowInSysVC = ([afterUpdate isKindOfClass:[UIView class]] &&
                       sysVC.isViewLoaded &&
                       [(UIView *)afterUpdate isDescendantOfView:sysVC.view]);
    if (!nowInSysVC) {
        SEL immSel = NSSelectorFromString(@"_updateFocusImmediatelyToEnvironment:");
        if ([fs respondsToSelector:immSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(fs, immSel, sysVC);
        }
    }

    KbdTrace("nudgeFocus", [NSString stringWithFormat:@"reason=%s winKey=%d fsEn=%d before=%@ after=%@",
                            reason ?: "?", win ? (int)win.isKeyWindow : -1,
                            (int)KbdFocusSystemIsEnabled(fs),
                            KbdSafeObjDesc(focused), KbdSafeObjDesc(fs.focusedItem)]);
}

static NSString *KbdDescribeSysVC(UIViewController *vc) {
    if (!vc) return @"sysVC=(null)";
    if (!KbdIsSystemInputVC(vc)) return KbdSafeObjDesc(vc);
    id kbd = KbdSafeCallId(vc, "keyboard");
    id kbdVC = KbdSafeCallId(vc, "keyboardVC");
    id doneBtn = KbdSafeCallId(vc, "doneButton");
    id persistent = KbdSafeCallId(vc, "persistentDelegate");
    BOOL supportsTouch = NO;
    SEL stSel = NSSelectorFromString(@"supportsTouchInput");
    if ([vc respondsToSelector:stSel]) {
        supportsTouch = ((BOOL (*)(id, SEL))objc_msgSend)(vc, stSel);
    }
    BOOL kbdFocused = (kbd && [kbd respondsToSelector:@selector(isFocused)])
        ? ((BOOL (*)(id, SEL))objc_msgSend)(kbd, @selector(isFocused))
        : NO;
    BOOL doneFocused = ([doneBtn respondsToSelector:@selector(isFocused)] ? [doneBtn isFocused] : NO);
    return [NSString stringWithFormat:@"sysVC=%p win=%p touch=%d kbdFocused=%d doneFocused=%d kbdVC=%@ pers=%@",
            (__bridge void *)vc,
            vc.isViewLoaded ? (__bridge void *)vc.view.window : NULL,
            (int)supportsTouch, (int)kbdFocused, (int)doneFocused,
            KbdSafeObjDesc(kbdVC), KbdSafeObjDesc(persistent)];
}

static void KbdSnapshotVC(UIViewController *vc, NSString *tag) {
    if (!vc || ![NSThread isMainThread]) return;
    UIWindow *win = vc.viewIfLoaded.window;
    UIFocusSystem *fs = KbdFocusSystemForWindow(win);
    id skv = KbdReadIvarObj(vc, "_keyboardView");
    UITextField *tf = KbdReadIvarObj(skv, "textField");
    BOOL ctrlUI = [vc respondsToSelector:@selector(controllerUserInteractionEnabled)]
        ? ((BOOL (*)(id, SEL))objc_msgSend)(vc, @selector(controllerUserInteractionEnabled))
        : NO;
    KbdTrace(tag.UTF8String, [NSString stringWithFormat:@"win=%p(key=%d) ctrlUI=%d fsEn=%d focused=%@ presented=%@ | tf(first=%d,type=%ld,txt='%@')",
                               (__bridge void *)win, win ? (int)win.isKeyWindow : -1,
                               (int)ctrlUI, (int)KbdFocusSystemIsEnabled(fs),
                               KbdSafeObjDesc(fs.focusedItem),
                               KbdDescribeSysVC(vc.presentedViewController),
                               tf ? (int)tf.isFirstResponder : -1,
                               tf ? (long)tf.keyboardType : -1L,
                               tf.text ?: @""]);
}

#pragma mark - State & Originals

static BOOL gKbdSessionActive = NO;
static NSTimeInterval gKbdTraceUntil = 0.0;
static NSUInteger gKbdSessionToken = 0;
static int gKbdSuppressPrematureBecomeDepth = 0;

static BOOL KbdShouldTraceEvents(void) {
    return gKbdSessionActive || ([NSDate date].timeIntervalSince1970 < gKbdTraceUntil);
}

static BOOL (*orig_appDel_didFinishLaunching)(id, SEL, id, id);
static void (*orig_vc_viewDidAppear)(id, SEL, BOOL);
static void (*orig_vc_showKeyboard)(id, SEL, BOOL, id, int64_t);
static void (*orig_vc_hideKeyboard)(id, SEL);
static id   (*orig_skv_initWithFrame)(id, SEL, CGRect);
static void (*orig_skv_showKeyboard)(id, SEL, BOOL, id);
static void (*orig_skv_hideKeyboard)(id, SEL);
static void (*orig_skv_textDidChange)(id, SEL, id);
static void (*orig_skv_didBegin)(id, SEL, id);
static BOOL (*orig_skv_shouldReturn)(id, SEL, id);
static BOOL (*orig_skv_shouldEnd)(id, SEL, id);
static void (*orig_skv_didEnd)(id, SEL, id);
static void (*orig_skv_pressesEnded)(id, SEL, id, id);
static BOOL (*orig_tf_becomeFirstResponder)(id, SEL);
static BOOL (*orig_tf_resignFirstResponder)(id, SEL);
static void (*orig_sysVC_viewDidAppear)(id, SEL, BOOL);
static void (*orig_mc_pressesBegan)(id, SEL, id, id);
static void (*orig_mc_pressesEnded)(id, SEL, id, id);

#pragma mark - Hooks

static BOOL hook_appDel_didFinishLaunching(id self, SEL _cmd, UIApplication *app, NSDictionary *opts) {
    BOOL ok = orig_appDel_didFinishLaunching ? orig_appDel_didFinishLaunching(self, _cmd, app, opts) : YES;
    UIWindow *win = [self respondsToSelector:@selector(window)] ? [(id)self window] : KbdFindGameWindow();
    KbdEnsureWindowIsKey(win, "didFinishLaunching");
    return ok;
}

static void hook_vc_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    if (orig_vc_viewDidAppear) {
        orig_vc_viewDidAppear(self, _cmd, animated);
    }
    if (self.view.window) {
        KbdEnsureWindowIsKey(self.view.window, "vc_viewDidAppear");
    }
}

static void KbdExecuteShowKeyboard(UIViewController *vc, BOOL numbersOnly, NSString *startingText, int64_t limit) {
    if (!vc) return;
    gKbdSessionActive = YES;
    gKbdSessionToken++;
    NSUInteger token = gKbdSessionToken;
    gKbdTraceUntil = [NSDate date].timeIntervalSince1970 + 10.0;

    UIWindow *win = vc.view.window ?: KbdFindGameWindow();
    KbdEnsureWindowIsKey(win, "showKeyboard");

    id skv = KbdReadIvarObj(vc, "_keyboardView");
    UITextField *tf = KbdReadIvarObj(skv, "textField");
    UIViewController *presented = vc.presentedViewController;
    if (KbdIsSystemInputVC(presented) && !tf.isFirstResponder) {
        KbdTrace("stale_sysVC_dismiss", KbdDescribeSysVC(presented));
        [vc dismissViewControllerAnimated:NO completion:nil];
    }

    // Clear stale flags before calling original showKeyboard:.
    if (skv) {
        KbdWriteIvarBOOL(skv, "shouldEndEditing", NO);
        KbdWriteIvarBOOL(skv, "acceptTextEntry", NO);
    }

    KbdTrace("vc_showKeyboard", [NSString stringWithFormat:@"num=%d start='%@' limit=%lld winKey=%d",
                                 (int)numbersOnly, startingText ?: @"", limit,
                                 win ? (int)win.isKeyWindow : -1]);

    // Suppress UIKit's deferred _becomeFirstResponderWhenPossible inside insertSubview:
    // so ShowKeyboardView sets keyboardType & startingText BEFORE becoming first responder.
    gKbdSuppressPrematureBecomeDepth++;
    orig_vc_showKeyboard(vc, NSSelectorFromString(@"showKeyboard:startingText:characterLimit:"),
                         numbersOnly, startingText ?: @"", limit);
    gKbdSuppressPrematureBecomeDepth--;

    KbdSnapshotVC(vc, @"vc_showKeyboard_post");

    __weak UIViewController *weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *strongVC = weakVC;
        if (!strongVC || !gKbdSessionActive || gKbdSessionToken != token) return;
        UIViewController *p = strongVC.presentedViewController;
        if (KbdIsSystemInputVC(p)) {
            KbdNudgeSystemKeyboardFocus(p, strongVC.viewIfLoaded.window, "showKeyboard_0.15s");
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.50 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *strongVC = weakVC;
        if (!strongVC || !gKbdSessionActive || gKbdSessionToken != token) return;
        UIViewController *p = strongVC.presentedViewController;
        if (KbdIsSystemInputVC(p)) {
            KbdNudgeSystemKeyboardFocus(p, strongVC.viewIfLoaded.window, "showKeyboard_0.50s");
        }
        KbdSnapshotVC(strongVC, @"vc_showKeyboard_0.50s");
    });
}

static void hook_vc_showKeyboard(id self, SEL _cmd, BOOL numbersOnly, id startingText, int64_t limit) {
    NSString *safeText = [startingText isKindOfClass:[NSString class]] ? [(NSString *)startingText copy] : @"";
    if (![NSThread isMainThread]) {
        KbdTrace("vc_showKeyboard_bg", @"dispatching to main thread");
        __weak UIViewController *weakVC = (UIViewController *)self;
        dispatch_async(dispatch_get_main_queue(), ^{
            KbdExecuteShowKeyboard(weakVC, numbersOnly, safeText, limit);
        });
        return;
    }
    KbdExecuteShowKeyboard((UIViewController *)self, numbersOnly, safeText, limit);
}

static void KbdExecuteHideKeyboard(UIViewController *vc) {
    if (!vc) return;
    gKbdTraceUntil = [NSDate date].timeIntervalSince1970 + 3.0;
    NSUInteger closedToken = gKbdSessionToken;
    KbdSnapshotVC(vc, @"vc_hideKeyboard_pre");

    orig_vc_hideKeyboard(vc, NSSelectorFromString(@"hideKeyboard"));
    gKbdSessionActive = NO;

    // Ensure controller forwarding reverts to gameplay even if something toggled it.
    if ([vc respondsToSelector:@selector(setControllerUserInteractionEnabled:)]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, @selector(setControllerUserInteractionEnabled:), NO);
    }
    KbdEnsureWindowIsKey(vc.viewIfLoaded.window ?: KbdFindGameWindow(), "hideKeyboard");
    KbdSnapshotVC(vc, @"vc_hideKeyboard_post");

    __weak UIViewController *weakVC = vc;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *strongVC = weakVC;
        if (!strongVC || gKbdSessionActive || gKbdSessionToken != closedToken) return;
        UIViewController *p = strongVC.presentedViewController;
        if (KbdIsSystemInputVC(p) && !p.isBeingDismissed) {
            KbdTrace("hideKeyboard_forceDismiss", KbdDescribeSysVC(p));
            [strongVC dismissViewControllerAnimated:NO completion:nil];
        }
        if ([strongVC respondsToSelector:@selector(setControllerUserInteractionEnabled:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(strongVC, @selector(setControllerUserInteractionEnabled:), NO);
        }
        KbdSnapshotVC(strongVC, @"vc_hideKeyboard_0.65s");
    });
}

static void hook_vc_hideKeyboard(id self, SEL _cmd) {
    if (![NSThread isMainThread]) {
        __weak UIViewController *weakVC = (UIViewController *)self;
        dispatch_async(dispatch_get_main_queue(), ^{
            KbdExecuteHideKeyboard(weakVC);
        });
        return;
    }
    KbdExecuteHideKeyboard((UIViewController *)self);
}

static id hook_skv_initWithFrame(id self, SEL _cmd, CGRect frame) {
    // Suppress `[textField becomeFirstResponder]` when `window == nil` so UIView
    // does not defer `_becomeFirstResponderWhenPossible` into `insertSubview:`.
    gKbdSuppressPrematureBecomeDepth++;
    id r = orig_skv_initWithFrame(self, _cmd, frame);
    gKbdSuppressPrematureBecomeDepth--;
    KbdTrace("skv_init", [NSString stringWithFormat:@"skv=%p tf=%p", (__bridge void *)r,
                          (__bridge void *)KbdReadIvarObj(r, "textField")]);
    return r;
}

static void hook_skv_showKeyboard(id self, SEL _cmd, BOOL num, id startText) {
    UITextField *tf = KbdReadIvarObj(self, "textField");
    // Ensure keyboardType and text are ready before `[textField becomeFirstResponder]`
    // triggers `_tvOS_systemInputViewControllerForResponder:`.
    if (tf) {
        tf.keyboardType = num ? UIKeyboardTypeNumberPad : UIKeyboardTypeDefault;
        tf.text = [startText isKindOfClass:[NSString class]] ? startText : @"";
        KbdWriteIvarBOOL(self, "shouldEndEditing", NO);
        KbdWriteIvarBOOL(self, "acceptTextEntry", NO);
    }
    BOOL wasFirst = tf ? tf.isFirstResponder : NO;
    KbdTrace("skv_showKeyboard", [NSString stringWithFormat:@"num=%d start='%@' wasFirst=%d",
                                  (int)num, startText ?: @"", (int)wasFirst]);
    int savedDepth = gKbdSuppressPrematureBecomeDepth;
    gKbdSuppressPrematureBecomeDepth = 0;
    orig_skv_showKeyboard(self, _cmd, num, startText ?: @"");
    gKbdSuppressPrematureBecomeDepth = savedDepth;
    if (wasFirst && tf.isFirstResponder) {
        [tf reloadInputViews];
    }
}

static void hook_skv_hideKeyboard(id self, SEL _cmd) {
    orig_skv_hideKeyboard(self, _cmd);
    KbdWriteIvarBOOL(self, "shouldEndEditing", NO);
    KbdWriteIvarBOOL(self, "acceptTextEntry", NO);
}

static void hook_skv_textDidChange(id self, SEL _cmd, id note) {
    UITextField *tf = KbdReadIvarObj(self, "textField");
    orig_skv_textDidChange(self, _cmd, note);
    KbdTrace("skv_textDidChange", [NSString stringWithFormat:@"tf='%@' old='%@'",
                                   tf.text ?: @"", KbdReadIvarObj(self, "oldText") ?: @""]);
}

static void hook_skv_didBegin(id self, SEL _cmd, id tf) {
    orig_skv_didBegin(self, _cmd, tf);
    KbdTrace("skv_didBeginEditing", [NSString stringWithFormat:@"txt='%@' limit=%lld",
                                     [(UITextField *)tf text] ?: @"", KbdReadIvarS64(self, "_characterLimit")]);
}

static BOOL hook_skv_shouldReturn(id self, SEL _cmd, id tf) {
    BOOL r = orig_skv_shouldReturn(self, _cmd, tf);
    KbdTrace("skv_shouldReturn", [NSString stringWithFormat:@"r=%d accept=%d txt='%@'",
                                  (int)r, (int)KbdReadIvarBOOL(self, "acceptTextEntry"),
                                  [(UITextField *)tf text] ?: @""]);
    return r;
}

static BOOL hook_skv_shouldEnd(id self, SEL _cmd, id tf) {
    BOOL preShould = KbdReadIvarBOOL(self, "shouldEndEditing");
    BOOL preAccept = KbdReadIvarBOOL(self, "acceptTextEntry");
    BOOL r = orig_skv_shouldEnd(self, _cmd, tf);
    KbdTrace("skv_shouldEndEditing", [NSString stringWithFormat:@"r=%d pre(should=%d,acc=%d) post(should=%d,acc=%d)",
                                      (int)r, (int)preShould, (int)preAccept,
                                      (int)KbdReadIvarBOOL(self, "shouldEndEditing"),
                                      (int)KbdReadIvarBOOL(self, "acceptTextEntry")]);
    return r;
}

static void hook_skv_didEnd(id self, SEL _cmd, id tf) {
    orig_skv_didEnd(self, _cmd, tf);
    KbdTrace("skv_didEndEditing", [NSString stringWithFormat:@"txt='%@'", [(UITextField *)tf text] ?: @""]);
}

static void hook_skv_pressesEnded(id self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
    UIPress *p = presses.anyObject;
    KbdTrace("skv_pressesEnded", [NSString stringWithFormat:@"type=%ld", (long)(p ? p.type : -1)]);
    orig_skv_pressesEnded(self, _cmd, presses, event);
}

static BOOL hook_tf_becomeFirstResponder(UITextField *self, SEL _cmd) {
    if (!KbdIsTargetTextField(self)) {
        return orig_tf_becomeFirstResponder(self, _cmd);
    }
    if (gKbdSuppressPrematureBecomeDepth > 0 && self.window == nil) {
        KbdTrace("tf_becomeFirst_suppressed", @"window=nil");
        return NO;
    }
    if (gKbdSuppressPrematureBecomeDepth > 0 && !self.isFirstResponder) {
        KbdTrace("tf_becomeFirst_deferred_until_showKeyboard", @"suppressed inside insertSubview");
        return NO;
    }
    KbdEnsureWindowIsKey(self.window, "becomeFirstResponder");
    BOOL r = orig_tf_becomeFirstResponder(self, _cmd);
    KbdTrace("tf_becomeFirst", [NSString stringWithFormat:@"r=%d isFirst=%d winKey=%d type=%ld txt='%@'",
                                (int)r, (int)self.isFirstResponder,
                                self.window ? (int)self.window.isKeyWindow : -1,
                                (long)self.keyboardType, self.text ?: @""]);
    return r;
}

static BOOL hook_tf_resignFirstResponder(UITextField *self, SEL _cmd) {
    BOOL isTarget = KbdIsTargetTextField(self);
    BOOL r = orig_tf_resignFirstResponder(self, _cmd);
    if (isTarget) {
        KbdTrace("tf_resignFirst", [NSString stringWithFormat:@"r=%d isFirst=%d", (int)r, (int)self.isFirstResponder]);
    }
    return r;
}

static void hook_sysVC_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    if (orig_sysVC_viewDidAppear) {
        orig_sysVC_viewDidAppear(self, _cmd, animated);
    }
    id pers = KbdSafeCallId(self, "persistentDelegate");
    if ([pers isKindOfClass:[UITextField class]] && KbdIsTargetTextField((UITextField *)pers)) {
        KbdNudgeSystemKeyboardFocus(self, self.viewIfLoaded.window, "sysVC_viewDidAppear");
    }
}

static void hook_mc_pressesBegan(UIViewController *self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
    UIPress *p = presses.anyObject;
    if (KbdIsSystemInputVC(self.presentedViewController)) {
        if (KbdShouldTraceEvents()) {
            KbdTrace("mc_pressesBegan_whileKbd", [NSString stringWithFormat:@"type=%ld", (long)(p ? p.type : -1)]);
        }
        // Let UIKit / UISystemInputViewController handle presses while keyboard is visible.
        if (p && p.type == UIPressTypeMenu) {
            return;
        }
    }
    orig_mc_pressesBegan(self, _cmd, presses, event);
}

static void hook_mc_pressesEnded(UIViewController *self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
    UIPress *p = presses.anyObject;
    if (KbdIsSystemInputVC(self.presentedViewController)) {
        if (KbdShouldTraceEvents()) {
            KbdTrace("mc_pressesEnded_whileKbd", [NSString stringWithFormat:@"type=%ld", (long)(p ? p.type : -1)]);
        }
        // Never allow minecraftpeViewController's Menu check to clear controllerUserInteractionEnabled
        // while the system keyboard is still presented.
        if (p && p.type == UIPressTypeMenu) {
            return;
        }
    }
    orig_mc_pressesEnded(self, _cmd, presses, event);
}

void MCFIXInstallKeyboardFix(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class appDelCls = NSClassFromString(@"minecraftpeAppDelegateBase");
        Class vcBase = NSClassFromString(@"minecraftpeViewControllerBase");
        Class vcSub = NSClassFromString(@"minecraftpeViewController");
        Class skvCls = NSClassFromString(@"ShowKeyboardView");
        Class tfCls = [UITextField class];
        Class sysVCCls = NSClassFromString(@"UISystemInputViewController");

        orig_appDel_didFinishLaunching = (BOOL (*)(id, SEL, id, id))KbdSwizzleInstance(
            appDelCls, @selector(application:didFinishLaunchingWithOptions:),
            (IMP)hook_appDel_didFinishLaunching, "B@:@@");

        orig_vc_viewDidAppear = (void (*)(id, SEL, BOOL))KbdSwizzleInstance(
            vcBase, @selector(viewDidAppear:), (IMP)hook_vc_viewDidAppear, "v@:B");
        orig_vc_showKeyboard = (void (*)(id, SEL, BOOL, id, int64_t))KbdSwizzleInstance(
            vcBase, NSSelectorFromString(@"showKeyboard:startingText:characterLimit:"),
            (IMP)hook_vc_showKeyboard, "v@:B@q");
        orig_vc_hideKeyboard = (void (*)(id, SEL))KbdSwizzleInstance(
            vcBase, NSSelectorFromString(@"hideKeyboard"), (IMP)hook_vc_hideKeyboard, "v@:");

        orig_skv_initWithFrame = (id (*)(id, SEL, CGRect))KbdSwizzleInstance(
            skvCls, @selector(initWithFrame:),
            (IMP)hook_skv_initWithFrame, "@@:{CGRect={CGPoint=dd}{CGSize=dd}}");
        orig_skv_showKeyboard = (void (*)(id, SEL, BOOL, id))KbdSwizzleInstance(
            skvCls, NSSelectorFromString(@"showKeyboard:startingText:"),
            (IMP)hook_skv_showKeyboard, "v@:B@");
        orig_skv_hideKeyboard = (void (*)(id, SEL))KbdSwizzleInstance(
            skvCls, NSSelectorFromString(@"hideKeyboard"), (IMP)hook_skv_hideKeyboard, "v@:");
        orig_skv_textDidChange = (void (*)(id, SEL, id))KbdSwizzleInstance(
            skvCls, NSSelectorFromString(@"textDidChange:"), (IMP)hook_skv_textDidChange, "v@:@");
        orig_skv_didBegin = (void (*)(id, SEL, id))KbdSwizzleInstance(
            skvCls, @selector(textFieldDidBeginEditing:), (IMP)hook_skv_didBegin, "v@:@");
        orig_skv_shouldReturn = (BOOL (*)(id, SEL, id))KbdSwizzleInstance(
            skvCls, @selector(textFieldShouldReturn:), (IMP)hook_skv_shouldReturn, "B@:@");
        orig_skv_shouldEnd = (BOOL (*)(id, SEL, id))KbdSwizzleInstance(
            skvCls, @selector(textFieldShouldEndEditing:), (IMP)hook_skv_shouldEnd, "B@:@");
        orig_skv_didEnd = (void (*)(id, SEL, id))KbdSwizzleInstance(
            skvCls, @selector(textFieldDidEndEditing:), (IMP)hook_skv_didEnd, "v@:@");
        orig_skv_pressesEnded = (void (*)(id, SEL, id, id))KbdSwizzleInstance(
            skvCls, @selector(pressesEnded:withEvent:), (IMP)hook_skv_pressesEnded, "v@:@@");

        orig_tf_becomeFirstResponder = (BOOL (*)(id, SEL))KbdSwizzleInstance(
            tfCls, @selector(becomeFirstResponder), (IMP)hook_tf_becomeFirstResponder, "B@:");
        orig_tf_resignFirstResponder = (BOOL (*)(id, SEL))KbdSwizzleInstance(
            tfCls, @selector(resignFirstResponder), (IMP)hook_tf_resignFirstResponder, "B@:");

        orig_sysVC_viewDidAppear = (void (*)(id, SEL, BOOL))KbdSwizzleInstance(
            sysVCCls, @selector(viewDidAppear:), (IMP)hook_sysVC_viewDidAppear, "v@:B");

        orig_mc_pressesBegan = (void (*)(id, SEL, id, id))KbdSwizzleInstance(
            vcSub, @selector(pressesBegan:withEvent:), (IMP)hook_mc_pressesBegan, "v@:@@");
        orig_mc_pressesEnded = (void (*)(id, SEL, id, id))KbdSwizzleInstance(
            vcSub, @selector(pressesEnded:withEvent:), (IMP)hook_mc_pressesEnded, "v@:@@");

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *n) {
            KbdEnsureWindowIsKey(KbdFindGameWindow(), "didBecomeActive");
        }];
        [nc addObserverForName:UIFocusDidUpdateNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *n) {
            if (!KbdShouldTraceEvents()) return;
            UIFocusUpdateContext *ctx = n.userInfo[UIFocusUpdateContextKey];
            KbdTrace("focus_update", [NSString stringWithFormat:@"prev=%@ next=%@",
                                      KbdSafeObjDesc(ctx.previouslyFocusedItem),
                                      KbdSafeObjDesc(ctx.nextFocusedItem)]);
        }];

        KbdTrace("install", [NSString stringWithFormat:@"appDel=%d vcBase=%d skv=%d sysVC=%d",
                             appDelCls != Nil, vcBase != Nil, skvCls != Nil, sysVCCls != Nil]);
    });
}
