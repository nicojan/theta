/*
 * Opening a DM thread that holds a sticker crashes 457.1 with
 *   Fatal error: NSArray element failed to match the Swift Array Element type
 * Path: -[IGDirectThreadViewController _loadPreviousMessagesIfSpinnerIsVisible]
 *   -> [listAdapter visibleObjects]
 *   -> +[IGDirectThreadViewListAdapterDataSource containsLoadingSpinnerFromObjects:]
 * The Swift class method bridges its NSArray to [IGListDiffable]; one visible
 * object (the sticker message's model) does not formally conform, so the bridge
 * traps. ObjC IGListKit never checks conformance, which is why only this Swift
 * entry point dies. Drop the non-conforming objects before the bridge: none of
 * them can be the loading spinner the method looks for.
 */

static BOOL (*orig_containsLoadingSpinner)(id self, SEL _cmd, NSArray *objects);
static BOOL hook_containsLoadingSpinner(id self, SEL _cmd, NSArray *objects) {
	static Protocol *diffable;
	static NSMutableSet<NSString *> *logged;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		diffable = objc_getProtocol("IGListDiffable");
		logged = [NSMutableSet new];
	});
	if (!diffable || ![objects isKindOfClass:[NSArray class]]) {
		return orig_containsLoadingSpinner(self, _cmd, objects);
	}

	NSIndexSet *bad = [objects indexesOfObjectsPassingTest:^BOOL(id obj, NSUInteger idx, BOOL *stop) {
		return ![obj conformsToProtocol:diffable];
	}];
	if (bad.count == 0) return orig_containsLoadingSpinner(self, _cmd, objects);

	[objects enumerateObjectsAtIndexes:bad options:0 usingBlock:^(id obj, NSUInteger idx, BOOL *stop) {
		NSString *name = NSStringFromClass([obj class]) ?: @"?";
		if ([logged containsObject:name]) return;
		[logged addObject:name];
		os_log(OS_LOG_DEFAULT, "[Theta] StickerGuard: dropped non-IGListDiffable %{public}@ from containsLoadingSpinnerFromObjects:", name);
	}];

	NSMutableArray *kept = [objects mutableCopy];
	[kept removeObjectsAtIndexes:bad];
	return orig_containsLoadingSpinner(self, _cmd, [kept copy]);
}

void THRegisterStickerCrashGuardHooks(void) {
	Class dataSource = ThetaFirstClass(@[
		@"_TtC39IGDirectThreadViewListAdapterDataSource39IGDirectThreadViewListAdapterDataSource",
		@"IGDirectThreadViewListAdapterDataSource",
	]);
	NullHookMessageIfPresent(dataSource,
		@selector(containsLoadingSpinnerFromObjects:),
		(void *)hook_containsLoadingSpinner,
		&orig_containsLoadingSpinner);
}
