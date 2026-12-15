#import <os/log.h>
#import <objc/runtime.h>
#import "Include/ThetaHelper.h"

// 457: the Swift IGFollowController's ObjC entry points (didPressFollowButtonWith: from the button,
// didPressFollowButtonFromControlEvent from target-action) call the native Swift toggle directly,
// so a hook on -tryToggleFriendship alone never fires on a tap. Gate every entry point; while one
// of them is running its original, the others pass straight through so a tap prompts at most once.
static BOOL theta_followPassThrough = NO;

static BOOL theta_followNeedsConfirm(id controller) {
    if (theta_followPassThrough || !ENABLED(@"Follow Confirmation")) return NO;
    // 447+: `_user` is a Swift stored property, not reliably KVC-visible; read the ivar first.
    id user = nil;
    Ivar userIvar = class_getInstanceVariable([controller class], "_user");
    if (userIvar) user = object_getIvar(controller, userIvar);
    if (!user) user = ThetaValueForKey(controller, @"user");
    NSInteger status = [ThetaValueForKey(user, @"followStatus") integerValue];
    os_log(OS_LOG_DEFAULT, "[Theta] FollowConfirm: tap user=%{public}s status=%ld",
           user ? class_getName([user class]) : "nil", (long)status);
    return status == 2;
}

static void theta_followRunOriginal(void (^original)(void)) {
    BOOL previous = theta_followPassThrough;
    theta_followPassThrough = YES;
    original();
    theta_followPassThrough = previous;
}

static void theta_followConfirmThen(void (^original)(void)) {
    [ThetaHelper showCustomAlertWithActions:@"✋ Woah! Hold up!" description:@"Are you sure you want to follow this user?" actions:@[
        @{
            @"title": @"Yes, follow them!",
            @"handler": ^(id sender) { theta_followRunOriginal(original); }
        },
        @{
            @"title": @"No, I'm good.",
            @"handler": ^(id sender) {}
        }
    ]];
}

static void (*orig_followToggle)(id self, SEL _cmd);
static void hook_followToggle(id self, SEL _cmd) {
    if (!orig_followToggle) return;
    void (^original)(void) = ^{ orig_followToggle(self, _cmd); };
    if (theta_followNeedsConfirm(self)) theta_followConfirmThen(original);
    else theta_followRunOriginal(original);
}

static void (*orig_followControlEvent)(id self, SEL _cmd);
static void hook_followControlEvent(id self, SEL _cmd) {
    if (!orig_followControlEvent) return;
    void (^original)(void) = ^{ orig_followControlEvent(self, _cmd); };
    if (theta_followNeedsConfirm(self)) theta_followConfirmThen(original);
    else theta_followRunOriginal(original);
}

static void (*orig_followPressWith)(id self, SEL _cmd, id arg);
static void hook_followPressWith(id self, SEL _cmd, id arg) {
    if (!orig_followPressWith) return;
    void (^original)(void) = ^{ orig_followPressWith(self, _cmd, arg); };
    if (theta_followNeedsConfirm(self)) theta_followConfirmThen(original);
    else theta_followRunOriginal(original);
}

void THRegisterFollowConfirmationHooks(void) {
    // <=446: ObjC IGFollowController -_didPressFollowButton. 447+: Swift IGFollowing.IGFollowController.
    Class swiftCls = ThetaFirstClass(@[ @"_TtC11IGFollowing18IGFollowController", @"IGFollowing.IGFollowController" ]);
    NullHookMessageIfPresent(swiftCls, NSSelectorFromString(@"didPressFollowButtonWith:"), (void *)hook_followPressWith, &orig_followPressWith);
    NullHookMessageIfPresent(swiftCls, NSSelectorFromString(@"didPressFollowButtonFromControlEvent"), (void *)hook_followControlEvent, &orig_followControlEvent);
    NullHookMessageIfPresent(swiftCls, NSSelectorFromString(@"tryToggleFriendship"), (void *)hook_followToggle, &orig_followToggle);
    if (!orig_followToggle) {
        NullHookMessageIfPresent(objc_getClass("IGFollowController"), NSSelectorFromString(@"_didPressFollowButton"), (void *)hook_followToggle, &orig_followToggle);
    }
}
