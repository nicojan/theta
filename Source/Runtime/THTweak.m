#import <os/log.h>
/*
 * Tweak entry point: install all feature hooks (no DRM / license gates).
 */

static void InitializeHooks(void) {
    if (hooksInitialized) return;
    hooksInitialized = YES;

#if defined(THETA_CONTROL) && THETA_CONTROL >= 2
    // Control build, level 2: install no feature hooks at all. Every THRegister* call below
    // swizzles unconditionally and only consults ENABLED() inside the hook body, so level 1
    // leaves the whole swizzle set in place — a clean level-1 capture would exonerate the
    // toggles, not the dylib. Level 2 is the build that puts the dylib's hooking itself on
    // trial while keeping the sideload keychain/container shims that make login possible.
    // The TestFlight nag is the one exception: a re-signed build reads as Instagram Beta and the
    // server's update nudge blocks the whole UI, so without it the control cannot reach the feed.
    // It only dismisses that one view controller, the same class of shim as the keychain ones.
    THRegisterHideTestFlightNagHooks();
    os_log(OS_LOG_DEFAULT, "[Theta] CONTROL BUILD level 2: no feature hooks installed (TestFlight nag shim only)");
    return;
#else
    THRegisterStoryAutoAdvanceHooks();
    THRegisterTabBarHooks();
    THRegisterExternalBrowserHooks();
    THRegisterDateFormatHooks();
    THRegisterLiquidGlassHooks();
    THRegisterTapControlsHooks();
    THRegisterFullLastActiveHooks();
    THRegisterSendFileHooks();
    THRegisterNavigationHooks();
    THRegisterHideAdsCoreHooks();
    THRegisterHideFeedFilteringHooks();
    THRegisterSavePostHook();
    THRegisterHideTypingIndicatorHooks();
    THRegisterKeepDeletedMessagesHooks();
    THRegisterStickerCrashGuardHooks();
    THRegisterSaveProfilePicturesHooks();
    THRegisterScreenshotProtectionProviderHooks();
    THRegisterSundialViewerUFIHooks();
    THRegisterFollowStatusIndicatorHooks();
    THRegisterHideSearchesRecentStoreHooks();
    THRegisterLikeConfirmationHooks();
    THRegisterFollowConfirmationHooks();
    THRegisterLockInstagramHooks();
    THRegisterScreenshotObserverHook();
    THRegisterHideExploreGridHooks();
    THRegisterCallConfirmationHooks();
    THRegisterMarkAsSeenThreadAndReactionHooks();
    THRegisterPrivateVideoGhostHooks();
    THRegisterStorySeenLocalOnlyHooks();
    THRegisterStoryGhostHooks();
    THRegisterHideTabsHooks();
    THRegisterDismissIGDSPromoDialogHooks();
    THRegisterNoBrainrotHooks();
    THRegisterExploreRefreshConfirmationHooks();
    THRegisterBypassCharacterLimitHooks();
    THRegisterMarkAsSeenSeenOnSendHook();
    THRegisterShakeToOpenHooks();
    THRegisterSettingsButtonHooks();
    THRegisterCreateGroupConfirmationHooks();
    THRegisterHideCreateGroupButtonHooks();
    THRegisterBypassReelPasswordHooks();
    THRegisterHideSuggestedReelsHooks();
    THRegisterSaveAudioMessageHooks();
    THRegisterUploadAudioMessageHooks();
    THRegisterHideCreateButtonHooks();
    THRegisterVanishModeConfirmationHooks();
    THRegisterStorySeenOnHooks();
    THRegisterLiveBrowseTweaksHooks();
    THRegisterCommentTextCopyHooks();
    THRegisterGetStoryMentionsHooks();
    THRegisterSaveAudioNotesHooks();
    THRegisterSortUserGridPostsHooks();
    THRegisterFeedUsernameSpoofHooks();
    THRegisterToastDismissHooks();
    THRegisterHideTestFlightNagHooks();

    dispatch_async(dispatch_get_main_queue(), ^{
        THRegisterDeferredDBBHooks();

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (ENABLED(@"Load Banner")) {
                NSString *title = [NSString stringWithFormat:@"Theta %s | Instagram %s", THETA_VERSION, appVersion.UTF8String];
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    UIImage *icon = [ThetaHelper imageFromEmojiString:@"🚀" width:300];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [ThetaHelper showLoadToast:@"Success!" subtitle:title icon:icon autoHide:4 openURL:nil];
                    });
                });
            }
        });

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            // One-shot: mark seen BEFORE presenting so a present/NUX crash cannot loop forever.
            NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];
            if ([defs objectForKey:@"ThetaFirst"]) return;
            [defs setValue:@"ThetaFirst" forKey:@"ThetaFirst"];
            [defs synchronize];

            @try {
                UIViewController *top = [ThetaHelper topViewController];
                if (!top || top.beingPresented || top.isBeingDismissed) return;
                // Avoid stacking on another fullscreen modal (e.g. TestFlight nag).
                if (top.presentedViewController) return;
                NSString *topName = NSStringFromClass(object_getClass(top));
                if ([topName containsString:@"TestFlight"] || [topName containsString:@"SecurityViewController"]) return;

                StoryGesturesNuxViewController *vc = [StoryGesturesNuxViewController new];
                vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
                [top presentViewController:vc animated:YES completion:nil];
            } @catch (NSException *e) {
                NSLog(@"[Theta] NUX presentation failed: %@", e);
            }
        });

        // Log remaining hook misses; don't block launch with an alert.
        // Use UTF8 %s so Console doesn't redact lines as <private>.
        FailedHooksEnsureInit();
        [sFailedHookLock lock];
        NSArray *failed = [sFailedHookLines copy];
        [sFailedHookLines removeAllObjects];
        [sFailedHookLock unlock];
        if (failed.count) {
            // os_log with %{public}s, NOT fprintf: stderr from a sideloaded app never
            // reaches the syslog relay, so these misses were invisible in every device
            // capture. %{public}s is what keeps them from being redacted as <private>.
            os_log(OS_LOG_DEFAULT, "[Theta] %{public}lu hook install miss(es):", (unsigned long)failed.count);
            for (NSString *line in failed) {
                os_log(OS_LOG_DEFAULT, "[Theta] miss: %{public}s", line.UTF8String ?: "(null)");
            }
        }
    });
#endif
}

#ifdef SIDELOAD
static void RunSideloadSetupOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            fakeGroupContainerURL = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/FakeGroupContainers"] isDirectory:YES];
            loadKeychainAccessGroup();
            NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
            NSString *appSupport = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
            if (caches) {
                [ThetaHelper createDirectoryIfNotExists:[NSURL fileURLWithPath:[caches stringByAppendingPathComponent:@"MobileConfig"] isDirectory:YES]];
                [ThetaHelper createDirectoryIfNotExists:[NSURL fileURLWithPath:[caches stringByAppendingPathComponent:@"FBMobileConfig"] isDirectory:YES]];
            }
            if (appSupport) {
                [ThetaHelper createDirectoryIfNotExists:[NSURL fileURLWithPath:[appSupport stringByAppendingPathComponent:@"MobileConfig"] isDirectory:YES]];
                [ThetaHelper createDirectoryIfNotExists:[NSURL fileURLWithPath:[appSupport stringByAppendingPathComponent:@"FBMobileConfig"] isDirectory:YES]];
            }
            // Optional IG/FB classes — silent if absent (avoids noisy "1 miss" + nil-class records).
            NullHookMessageIfPresent(objc_getClass("FBSDKKeychainStore"), @selector(accessGroup), (void *)hook_accessGroup_FBSDKKeychainStore, &orig_accessGroup_FBSDKKeychainStore);
            NullHookMessageIfPresent(objc_getClass("FBKeychainItemController"), @selector(accessGroup), (void *)hook_accessGroup_FBKeychainItemController, &orig_accessGroup_FBKeychainItemController);
            NullHookMessageIfPresent(objc_getClass("UICKeyChainStore"), @selector(accessGroup), (void *)hook_accessGroup_UICKeyChainStore, &orig_accessGroup_UICKeyChainStore);
            NullHookMessageIfPresent(objc_getClass("UICKeyChainStore"), @selector(keyChainStoreWithService:accessGroup:), (void *)hook_UIC_keyChainStoreWithServiceAccessGroup, &orig_UIC_keyChainStoreWithServiceAccessGroup);
            NullHookMessageIfPresent(objc_getClass("LSKeychainItemController"), @selector(initWithServiceID:accessGroup:userID:isSynchronizable:), (void *)hook_LS_initWithServiceIDAccessGroupUserIDSync, &orig_LS_initWithServiceIDAccessGroupUserIDSync);
            NullHookMessageIfPresent(objc_getClass("LSKeychainItemController"), @selector(initWithServiceID:accessGroup:userID:), (void *)hook_LS_initWithServiceIDAccessGroupUserID, &orig_LS_initWithServiceIDAccessGroupUserID);
            NullHookMessageIfPresent(objc_getClass("LSKeychainItemController"), @selector(initSynchronizableItemWithServiceID:accessGroup:userID:), (void *)hook_LS_initSynchronizableItem, &orig_LS_initSynchronizableItem);
            NullHookMessageIfPresent(objc_getClass("FBAppAttestationPendingKeychainController"), NSSelectorFromString(@"initWithServiceID:accessGroup:userID:"), (void *)hook_FBAAPending_initWithServiceIDAccessGroupUserID, &orig_FBAAPending_initWithServiceIDAccessGroupUserID);
            NullHookMessageIfPresent(objc_getClass("FBAppAttestationPendingKeychainController"), NSSelectorFromString(@"initWithServiceID:accessGroup:"), (void *)hook_FBAAPending_initWithServiceIDAccessGroup, &orig_FBAAPending_initWithServiceIDAccessGroup);
            NullHookMessageIfPresent(objc_getClass("NSDictionary"), @selector(queryWithAccessGroupKey:), (void *)hook_NSDictionary_queryWithAccessGroupKey, &orig_NSDictionary_queryWithAccessGroupKey);
            NullHookMessageIfPresent(objc_getClass("FWAFBKeychainSecureStore"), @selector(keychainSecureStoreByInferringBundleIDWithAccessGroup:), (void *)hook_FWA_keychainSecureStoreByInferring, &orig_FWA_keychainSecureStoreByInferring);
            NullHookMessageIfPresent(objc_getClass("IGCloudTrustTokenCloudStore"), @selector(initWithAccessGroup:), (void *)hook_IGCloudTrust_initWithAccessGroup, &orig_IGCloudTrust_initWithAccessGroup);
            // Install mkdir hook before containerURL — containerURL uses orig_createDirectoryAtPath.
            NullHookMessageEx(objc_getClass("NSFileManager"), @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:), (void *)hook_createDirectoryAtPath, &orig_createDirectoryAtPath);
            NullHookMessageEx(objc_getClass("NSFileManager"), @selector(containerURLForSecurityApplicationGroupIdentifier:), (void *)hook_NSFileManager, &orig_NSFileManager);
            if (!orig_NSFileManager || !orig_createDirectoryAtPath) {
                NSLog(@"[Theta] Sideload NSFileManager hooks incomplete (orig_container=%p orig_mkdir=%p)",
                      orig_NSFileManager, orig_createDirectoryAtPath);
            } else {
                NSLog(@"[Theta] Sideload keychain/container hooks installed");
            }
        } @catch (NSException *e) {
            NSLog(@"[Theta] Sideload setup exception: %@", e);
        }
    });
}
#endif

// Theta's own profile-image prefetch is a network fetch the stock app never makes. A control
// build must not add traffic of its own to a capture, so level 2 skips it.
static void THPrefetchProfileImageUnlessControl(void) {
#if !defined(THETA_CONTROL) || THETA_CONTROL < 2
    [THProfileAnalyzerViewController prefetchProfileImageIfNeeded];
#endif
}

static void StartTweakWhenReady(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplicationState state = UIApplication.sharedApplication.applicationState;
        if (state == UIApplicationStateBackground) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                StartTweakWhenReady();
            });
            return;
        }
        InitializeHooks();
    });
}

static void ObserveAppLifecycle(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        StartTweakWhenReady();
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        StartTweakWhenReady();
        THPrefetchProfileImageUnlessControl();
    }];
    StartTweakWhenReady();
#ifdef SIDELOAD
    RunSideloadSetupOnce();
#endif
    THPrefetchProfileImageUnlessControl();
}

__attribute__((constructor))
static void ThetaLoad(void) {
#ifdef SIDELOAD
    install_fishhook_rebindings();
    RunSideloadSetupOnce();
    dispatch_async(dispatch_get_main_queue(), ^{ RunSideloadSetupOnce(); });
#endif

#if !defined(THETA_CONTROL) || THETA_CONTROL < 2
    THRegisterLiquidGlassTabBarEarlyHooks();
#endif

    appVersion = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *thetaProject = [NSString stringWithUTF8String:THETA_PROJECT];
    if ([thetaProject hasPrefix:@"theta "]) {
        thetaProject = [thetaProject substringFromIndex:6];
    }
    NSLog(@"Theta %@ | Instagram %s | Hello!", thetaProject, appVersion.UTF8String);

#if !defined(THETA_CONTROL) || THETA_CONTROL < 2
    [ThetaHelper cleanupTemporaryMediaFiles];
#endif

    dispatch_async(dispatch_get_main_queue(), ^{
        ObserveAppLifecycle();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        THPrefetchProfileImageUnlessControl();
    });
}

__attribute__((destructor))
static void ThetaUnload(void) {
    NSLog(@"Theta %s | Instagram %s | Goodbye!", THETA_VERSION, appVersion.UTF8String);
}
