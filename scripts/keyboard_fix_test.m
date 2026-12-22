// tvOS Simulator regression test for Modules/Keyboard/KeyboardFix.m.
// Verifies non-key window promotion, premature becomeFirstResponder suppression,
// UIFocusSystem activation onto UIKeyboard, text editing, Done & Menu flows,
// NumberPad vs Default keyboard type, and controller gameplay restoration.

#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#import <assert.h>
#import <objc/message.h>
#import <stdio.h>

#import "KeyboardFix.h"

void MCFIXDiagLogPersistence(const char *category,
                             const char *op,
                             const char *rawPath,
                             const char *resolvedPath,
                             const char *decision,
                             const char *reason,
                             int rc,
                             int errnum) {
    (void)resolvedPath; (void)rc; (void)errnum;
    fprintf(stderr, "[%s] op=%s dec=%s reason=%s raw=%s\n",
            category ?: "?", op ?: "?", decision ?: "-", reason ?: "-", rawPath ?: "");
}

static NSMutableArray<NSString *> *gTestEvents = nil;

@interface ShowKeyboardView : UIView <UITextFieldDelegate> {
@public
    NSMutableString *oldText;
    int64_t caretPosBeforeImeComposition;
    float mCurrentKeyboardHeight;
    UITextField *textField;
    BOOL shouldEndEditing;
    BOOL acceptTextEntry;
    int64_t _characterLimit;
}
@property (nonatomic, assign) int64_t characterLimit;
- (void)showKeyboard:(BOOL)num startingText:(NSString *)txt;
- (void)hideKeyboard;
- (void)textDidChange:(NSNotification *)note;
@end

@implementation ShowKeyboardView
@synthesize characterLimit = _characterLimit;

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        textField = [[UITextField alloc] init];
        textField.delegate = self;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(textDidChange:)
                                                     name:UITextFieldTextDidChangeNotification
                                                   object:textField];
        [self addSubview:textField];
        [textField becomeFirstResponder];
    }
    return self;
}

- (void)showKeyboard:(BOOL)num startingText:(NSString *)txt {
    textField.keyboardType = num ? UIKeyboardTypeNumberPad : UIKeyboardTypeDefault;
    textField.text = txt;
    [textField becomeFirstResponder];
    oldText = [NSMutableString stringWithString:textField.text ?: @""];
}

- (void)hideKeyboard {
    shouldEndEditing = YES;
    acceptTextEntry = YES;
    [textField resignFirstResponder];
}

- (void)textDidChange:(NSNotification *)note {
    (void)note;
    [oldText setString:textField.text ?: @""];
    [gTestEvents addObject:[NSString stringWithFormat:@"text:%@", oldText]];
}

- (BOOL)textFieldShouldBeginEditing:(UITextField *)tf { (void)tf; return YES; }

- (void)textFieldDidBeginEditing:(UITextField *)tf {
    (void)tf;
    shouldEndEditing = NO;
    acceptTextEntry = NO;
    [gTestEvents addObject:@"didBegin"];
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    (void)tf;
    acceptTextEntry = YES;
    [gTestEvents addObject:@"shouldReturn"];
    return NO;
}

- (BOOL)textFieldShouldEndEditing:(UITextField *)tf {
    (void)tf;
    if (acceptTextEntry && shouldEndEditing) {
        shouldEndEditing = NO;
        acceptTextEntry = NO;
        return YES;
    }
    if (acceptTextEntry) {
        [gTestEvents addObject:@"commitNewline"];
        acceptTextEntry = NO;
        return NO;
    }
    [gTestEvents addObject:@"cancelEsc"];
    shouldEndEditing = YES;
    return NO;
}

- (void)textFieldDidEndEditing:(UITextField *)tf {
    (void)tf;
    [gTestEvents addObject:@"didEnd"];
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *p in presses) {
        if (p.type == UIPressTypeMenu) {
            [gTestEvents addObject:@"skvMenuEsc"];
            shouldEndEditing = YES;
            acceptTextEntry = NO;
        }
    }
    [super pressesEnded:presses withEvent:event];
}
@end

@interface minecraftpeViewControllerBase : GCEventViewController {
@public
    ShowKeyboardView *_keyboardView;
}
- (void)showKeyboard:(BOOL)num startingText:(NSString *)txt characterLimit:(int64_t)limit;
- (void)hideKeyboard;
@end

@implementation minecraftpeViewControllerBase
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor darkGrayColor];
    _keyboardView = [[ShowKeyboardView alloc] init];
}

- (void)showKeyboard:(BOOL)num startingText:(NSString *)txt characterLimit:(int64_t)limit {
    [self setControllerUserInteractionEnabled:YES];
    if (_keyboardView.superview != self.view) {
        [self.view insertSubview:_keyboardView atIndex:0];
    }
    [_keyboardView setCharacterLimit:limit];
    [_keyboardView showKeyboard:num startingText:txt];
}

- (void)hideKeyboard {
    [self setControllerUserInteractionEnabled:NO];
    [_keyboardView setCharacterLimit:0];
    [_keyboardView hideKeyboard];
    [_keyboardView removeFromSuperview];
}
@end

@interface minecraftpeViewController : minecraftpeViewControllerBase
@end
@implementation minecraftpeViewController
@end

@interface minecraftpeAppDelegateBase : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) minecraftpeViewController *viewController;
@end

@interface KbdTestBootstrap : NSObject
@end
@implementation KbdTestBootstrap
+ (void)load {
    MCFIXInstallKeyboardFix();
}
@end

@implementation minecraftpeAppDelegateBase
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application; (void)launchOptions;
    gTestEvents = [NSMutableArray array];

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.viewController = [[minecraftpeViewController alloc] init];
    // Original game intentionally omits -makeKeyAndVisible!
    self.window.rootViewController = self.viewController;
    self.window.hidden = NO;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self runTests];
    });
    return YES;
}

- (void)runTests {
    // 1. Key window must already be promoted at boot.
    assert(self.window.isKeyWindow == YES);
    UIFocusSystem *fs = self.window.windowScene.focusSystem;
    assert(fs != nil);
    BOOL fsEn = ((BOOL (*)(id, SEL))objc_msgSend)(fs, NSSelectorFromString(@"_isEnabled"));
    assert(fsEn == YES);
    NSLog(@"TEST 1 PASS: keyWindow & UIFocusSystem enabled at boot");

    // 2. Open text keyboard from off-main thread to test main-thread dispatch too.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self.viewController showKeyboard:NO startingText:@"My World" characterLimit:30];
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id sys1 = self.viewController.presentedViewController;
        assert(sys1 != nil);
        assert([NSStringFromClass([sys1 class]) isEqualToString:@"UISystemInputViewController"]);
        assert(self.viewController.controllerUserInteractionEnabled == YES);
        assert(self.viewController->_keyboardView->textField.isFirstResponder == YES);
        id kbd1 = [sys1 valueForKey:@"keyboard"];
        BOOL kbd1Focused = ((BOOL (*)(id, SEL))objc_msgSend)(kbd1, @selector(isFocused));
        assert(kbd1Focused == YES);
        assert([fs.focusedItem isKindOfClass:[UIView class]]);
        NSLog(@"TEST 2 PASS: UISystemInputViewController focused UIKeyboard (kbdFocused=1)");

        // Simulate typing into UITextField
        UITextField *tf = self.viewController->_keyboardView->textField;
        tf.text = @"My World 2";
        [[NSNotificationCenter defaultCenter] postNotificationName:UITextFieldTextDidChangeNotification object:tf];
        assert([gTestEvents containsObject:@"text:My World 2"]);

        // Simulate Done button
        ((void (*)(id, SEL))objc_msgSend)(sys1, NSSelectorFromString(@"_returnButtonPressed"));
        assert([gTestEvents containsObject:@"shouldReturn"]);
        assert([gTestEvents containsObject:@"commitNewline"]);
        [self.viewController hideKeyboard];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            assert(self.viewController.presentedViewController == nil);
            assert(self.viewController.controllerUserInteractionEnabled == NO);
            assert(self.viewController->_keyboardView->textField.isFirstResponder == NO);
            assert(self.window.isKeyWindow == YES);
            NSLog(@"TEST 3 PASS: Done edit & dismissal restored controller gameplay state");

            // 4. Open NumberPad keyboard (seed/port) and cancel with Menu
            [self.viewController showKeyboard:YES startingText:@"42" characterLimit:20];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                id sys2 = self.viewController.presentedViewController;
                assert(sys2 != nil);
                assert(self.viewController->_keyboardView->textField.keyboardType == UIKeyboardTypeNumberPad);
                assert([[sys2 valueForKey:@"textInputTraits"] keyboardType] == UIKeyboardTypeNumberPad);
                id kbd2 = [sys2 valueForKey:@"keyboard"];
                BOOL kbd2Focused = ((BOOL (*)(id, SEL))objc_msgSend)(kbd2, @selector(isFocused));
                assert(kbd2Focused == YES);
                NSLog(@"TEST 4 PASS: NumberPad traits preserved & focused (kbdFocused=1)");

                ((void (*)(id, SEL))objc_msgSend)(
                    self.viewController->_keyboardView->textField,
                    NSSelectorFromString(@"_nonDestructivelyResignFirstResponder"));
                assert([gTestEvents containsObject:@"cancelEsc"]);
                [self.viewController hideKeyboard];

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    assert(self.viewController.presentedViewController == nil);
                    assert(self.viewController.controllerUserInteractionEnabled == NO);
                    assert(self.window.isKeyWindow == YES);
                    NSLog(@"TEST 5 PASS: Menu cancel dismissed cleanly & gameplay restored");
                    printf("ALL KEYBOARD FIX TESTS PASSED\n");
                    exit(0);
                });
            });
        });
    });
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, @"minecraftpeAppDelegateBase");
    }
}
