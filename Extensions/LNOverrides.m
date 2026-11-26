//
//  LNOverrides.m
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

#import "LNOverrides.h"
#import "LNFeatureFlags.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>

@interface NSButtonCell ()

- (void)_setVisualProviderNeedsRefresh:(BOOL)needsRefresh;

@end

@interface LNOverride ()

- (instancetype)initWithTitle:(NSString*)title defaultsKey:(NSString*)defaultsKey install:(void (^)(LNOverride* override))install changed:(void (^)(LNOverride* override))changed;
// While enabled, defaultsKey holds enabledValue in the global domain; while disabled, the key is removed.
- (instancetype)initWithTitle:(NSString*)title defaultsKey:(NSString*)defaultsKey enabledValue:(id)enabledValue install:(void (^)(LNOverride* override))install changed:(void (^)(LNOverride* override))changed;
- (void)_reloadEnabled;

@property (nonatomic, copy, nullable) NSString* _Nullable (^forcedEnabledReasonProvider)(void);

@end

// Overrides are stored in the global domain (.GlobalPreferences), so a toggle applies to every app.
// Changes are announced with a distributed notification, and every app reloads its overrides.
static NSString* const LNOverridesDidChangeNotification = @"com.LeoNatan.LNOverridesDidChange";

static BOOL LNOverrideGlobalValueIsEqual(NSString* key, id expectedValue)
{
	id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, kCFPreferencesAnyApplication));

	return [value isEqual:expectedValue];
}

@implementation LNOverride
{
	NSString* _defaultsKey;
	id _enabledValue;
	void (^_changed)(LNOverride* override);
}

- (instancetype)initWithTitle:(NSString*)title defaultsKey:(NSString*)defaultsKey install:(void (^)(LNOverride* override))install changed:(void (^)(LNOverride* override))changed
{
	return [self initWithTitle:title defaultsKey:defaultsKey enabledValue:@YES install:install changed:changed];
}

- (instancetype)initWithTitle:(NSString*)title defaultsKey:(NSString*)defaultsKey enabledValue:(id)enabledValue install:(void (^)(LNOverride* override))install changed:(void (^)(LNOverride* override))changed
{
	self = [super init];
	if(self)
	{
		_title = [title copy];
		_defaultsKey = [defaultsKey copy];
		_enabledValue = enabledValue;
		_changed = [changed copy];
		_enabled = LNOverrideGlobalValueIsEqual(_defaultsKey, _enabledValue);

		install(self);
	}

	return self;
}

- (void)setEnabled:(BOOL)enabled
{
	if(_enabled == enabled || !LNOverrides.canChangeOverrides)
	{
		return;
	}

	_enabled = enabled;
	CFPreferencesSetValue((__bridge CFStringRef)_defaultsKey, enabled ? (__bridge CFPropertyListRef)_enabledValue : NULL, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
	CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);

	_changed(self);

	[NSDistributedNotificationCenter.defaultCenter postNotificationName:LNOverridesDidChangeNotification object:nil userInfo:nil deliverImmediately:YES];
}

- (NSString*)forcedEnabledReason
{
	return _forcedEnabledReasonProvider ? _forcedEnabledReasonProvider() : nil;
}

- (void)_reloadEnabled
{
	BOOL enabled = LNOverrideGlobalValueIsEqual(_defaultsKey, _enabledValue);
	if(_enabled == enabled)
	{
		return;
	}

	_enabled = enabled;

	_changed(self);
}

@end

#pragma mark Legacy traffic lights

// Each standard window button's cell asks +[_NSThemeWidgetCell _visualProviderClassForBezelConfiguration:]
// for its visual provider. With Solarium fully enabled, AppKit returns
// NSThemeWidgetAquaduckVisualProvider (glass buttons, a SwiftUI ThemeWidgetView);
// otherwise NSThemeWidgetAppearanceBasedVisualProvider (the legacy CoreUI artwork in an
// NSWidgetView). Return the legacy provider whenever it supports the configuration.
// Only the button artwork changes: the titlebar layout (button spacing, titlebar height)
// comes from NSThemeFrame and stays Solarium.
static LNOverride* LNOverrideMakeLegacyTrafficLights(void)
{
	Class cellClass = NSClassFromString(@"_NSThemeWidgetCell");
	Class legacyProviderClass = NSClassFromString(@"NSThemeWidgetAppearanceBasedVisualProvider");
	SEL sel = NSSelectorFromString(@"_visualProviderClassForBezelConfiguration:");
	SEL supportsSel = NSSelectorFromString(@"supportsConfiguration:");
	Method m = class_getClassMethod(cellClass, sel);
	if(m == NULL || ![legacyProviderClass respondsToSelector:supportsSel])
	{
		return nil;
	}

	return [[LNOverride alloc] initWithTitle:@"Legacy Traffic Lights" defaultsKey:@"LNOverrideLegacyTrafficLights" install:^(LNOverride* override) {
		__weak LNOverride* weakOverride = override;
		Class (*orig)(id, SEL, id) = (void*)method_getImplementation(m);
		BOOL (*supports)(id, SEL, id) = (void*)[legacyProviderClass methodForSelector:supportsSel];
		method_setImplementation(m, imp_implementationWithBlock(^Class(id _self, id configuration) {
			if(weakOverride.isEnabled && supports(legacyProviderClass, supportsSel, configuration))
			{
				return legacyProviderClass;
			}

			return orig(_self, sel, configuration);
		}));
	} changed:^(LNOverride* override) {
		// Existing buttons keep their visual provider until told to pick it again.
		for(NSWindow* window in NSApp.windows)
		{
			for(NSWindowButton type = NSWindowCloseButton; type <= NSWindowZoomButton; type++)
			{
				NSButton* button = [window standardWindowButton:type];
				if(![button.cell isKindOfClass:cellClass])
				{
					continue;
				}

				[(NSButtonCell*)button.cell _setVisualProviderNeedsRefresh:YES];
				[button invalidateIntrinsicContentSize];
				button.needsLayout = YES;
				button.needsDisplay = YES;
			}
		}
	}];
}

#pragma mark Wide alert layout

// NSAlert has two constraint-based layouts, picked by its _layoutStyle ivar: 2 is the narrow
// layout (stacked buttons) and 3 is the wide one (icon on the left, buttons in a row). While it is
// 0, -_finishConstraintBasedLayout:… decides: wide if the NSAlertAlwaysUseWideLayout default is set
// or if the narrow panel would be taller than about 1.618 × its minimum width. That default is read
// once per process and cached, so setting it at runtime does nothing. Instead, set _layoutStyle
// to 3 before -layout builds the alert; the decision is then skipped.
static LNOverride* LNOverrideMakeWideAlertLayout(void)
{
	Ivar layoutStyleIvar = class_getInstanceVariable(NSAlert.class, "_layoutStyle");
	SEL sel = @selector(layout);
	Method m = class_getInstanceMethod(NSAlert.class, sel);
	if(layoutStyleIvar == NULL || m == NULL)
	{
		return nil;
	}

	ptrdiff_t layoutStyleOffset = ivar_getOffset(layoutStyleIvar);

	LNOverride* rv = [[LNOverride alloc] initWithTitle:@"Wide Alert Layout" defaultsKey:@"LNOverrideWideAlertLayout" install:^(LNOverride* override) {
		__weak LNOverride* weakOverride = override;
		void (*orig)(id, SEL) = (void*)method_getImplementation(m);
		method_setImplementation(m, imp_implementationWithBlock(^(NSAlert* _self) {
			NSUInteger* layoutStyle = (NSUInteger*)((uint8_t*)(__bridge void*)_self + layoutStyleOffset);
			if(weakOverride.isEnabled && *layoutStyle == 0)
			{
				*layoutStyle = 3;
			}

			orig(_self, sel);
		}));
	} changed:^(LNOverride* override) {
		// Alerts built from now on pick up the change.
	}];

	// AppKit reads this from the standard user defaults (app domain, then global domain).
	rv.forcedEnabledReasonProvider = ^NSString* {
		return [NSUserDefaults.standardUserDefaults boolForKey:@"NSAlertAlwaysUseWideLayout"] ? @"Enabled by the NSAlertAlwaysUseWideLayout user default." : nil;
	};

	return rv;
}

#pragma mark Proofreading animation

// Writing Tools' always-on proofreading underlines grammar suggestions in blue and plays a shimmer over each new one:
// -[NSTextView _addAnnotations:range:textStorage:removeExistingAnnotations:] calls
// -_addAutoProofreadingShimmerForRange:spellingStateValue: for a suggestion (NSGrammarUUID) it hasn't shimmered yet,
// if -didChangeText found the NSTextViewAnimateAlwaysOnProofreadingSuggestions default on (YES when not set).
// The override sets that default to NO in the global domain. AppKit reads it once per process, so also skip the
// shimmer method, which only starts the effect and tracks it; the underline itself is drawn either way.
static LNOverride* LNOverrideMakeDisableProofreadingAnimation(void)
{
	SEL sel = NSSelectorFromString(@"_addAutoProofreadingShimmerForRange:spellingStateValue:");
	Method m = class_getInstanceMethod(NSTextView.class, sel);
	if(m == NULL)
	{
		return nil;
	}

	return [[LNOverride alloc] initWithTitle:@"Disable Proofreading Animation" defaultsKey:@"NSTextViewAnimateAlwaysOnProofreadingSuggestions" enabledValue:@NO install:^(LNOverride* override) {
		__weak LNOverride* weakOverride = override;
		void (*orig)(id, SEL, NSRange, NSInteger) = (void*)method_getImplementation(m);
		method_setImplementation(m, imp_implementationWithBlock(^(NSTextView* _self, NSRange range, NSInteger spellingStateValue) {
			if(weakOverride.isEnabled)
			{
				return;
			}

			orig(_self, sel, range, spellingStateValue);
		}));
	} changed:^(LNOverride* override) {
		// Suggestions shown from now on pick up the change.
	}];
}

#pragma mark Disable Writing Tools

// Every Writing Tools entry point asks +[WTWritingToolsViewController isAvailable]:
//   • The Edit menu: -[NSApplication _updateLegacyWritingToolsItemsInEditMenu:] asks
//     +[NSWritingToolsCoordinator isWritingToolsAvailable], and removes the items when it is NO.
//   • Text view context menus, the selection affordance and the Writing Tools panel ask
//     +[NSTextView _supportsWritingTools].
//   • WebKit's context menu asks it directly (WebViewImpl::canHandleContextMenuWritingTools()).
// Both AppKit methods check a managed setting, then ask WTWritingToolsViewController. That class lives in
// WritingToolsUI, which AppKit loads lazily. Image load callbacks can't hook it (objc_addLoadImageFunc runs with the
// runtime lock held; _dyld_register_func_for_add_image runs before the classes are registered), so load the framework
// when the app finishes launching, before AppKit updates its menus, and hook it then.
static LNOverride* LNOverrideMakeDisableWritingTools(void)
{
	return [[LNOverride alloc] initWithTitle:@"Disable Writing Tools" defaultsKey:@"LNOverrideDisableWritingTools" install:^(LNOverride* override) {
		__weak LNOverride* weakOverride = override;
		__block id token = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification* note) {
			[NSNotificationCenter.defaultCenter removeObserver:token];
			token = nil;

			dlopen("/System/Library/PrivateFrameworks/WritingToolsUI.framework/WritingToolsUI", RTLD_LAZY);

			SEL sel = NSSelectorFromString(@"isAvailable");
			Method m = class_getClassMethod(NSClassFromString(@"WTWritingToolsViewController"), sel);
			if(m == NULL)
			{
				return;
			}

			BOOL (*orig)(id, SEL) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^BOOL(id _self) {
				if(weakOverride.isEnabled)
				{
					return NO;
				}

				return orig(_self, sel);
			}));
		}];
	} changed:^(LNOverride* override) {
		// Menus pick up the change the next time they are updated.
	}];
}

#pragma mark Legacy screen recording indicator

// screencaptureui shows a recording as a Live Activity in the menu bar when the MenuBar/LiveActivitiesQFA feature flag
// is on; otherwise it uses its old status item with the stop button. It asks through FeatureFlags.isFeatureEnabled(_:),
// which calls _os_feature_enabled_impl(), so interpose that and answer NO for this flag in screencaptureui.
// The interposer also records queries and applies per-app overrides for the Feature Flags window (LNFeatureFlags.h).
// (FEATUREFLAGS_DISABLED doesn't work here: libsystem_featureflags only honors it if it is set when the process starts.)
// screencaptureui is launched on demand, and asks once it is recording, so a change applies to the next recording.
extern bool _os_feature_enabled_impl(const char* domain, const char* feature);

static BOOL _isScreenCaptureUI;
static __weak LNOverride* _legacyScreenRecordingIndicatorOverride;

// Can be called before anything else in this library is set up, so only touch Objective-C once +load has run.
// Records the system's answer, then applies the overrides: per-app ones from the Feature Flags window win.
static bool LNOverrideFeatureEnabled(const char* domain, const char* feature)
{
	bool enabled = _os_feature_enabled_impl(domain, feature);
	LNFeatureFlagsRecord(domain, feature, enabled);

	if(_isScreenCaptureUI && strcmp(domain, "MenuBar") == 0 && strcmp(feature, "LiveActivitiesQFA") == 0 && _legacyScreenRecordingIndicatorOverride.isEnabled)
	{
		enabled = false;
	}

	LNFeatureFlagsApplyOverride(domain, feature, &enabled);

	return enabled;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
	const void* replacement;
	const void* replacee;
} LNOverrideFeatureEnabledInterpose = { (const void*)LNOverrideFeatureEnabled, (const void*)_os_feature_enabled_impl };

static LNOverride* LNOverrideMakeLegacyScreenRecordingIndicator(void)
{
	return [[LNOverride alloc] initWithTitle:@"Legacy Screen Recording Indicator" defaultsKey:@"LNOverrideLegacyScreenRecordingIndicator" install:^(LNOverride* override) {
		_legacyScreenRecordingIndicatorOverride = override;
		_isScreenCaptureUI = [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.screencaptureui"];
	} changed:^(LNOverride* override) {
		// Applies to the next recording.
	}];
}

#pragma mark -

@implementation LNOverrides

static NSArray<LNOverride*>* _allOverrides;

+ (void)load
{
	NSMutableArray<LNOverride*>* overrides = [NSMutableArray new];

	LNOverride* legacyTrafficLights = LNOverrideMakeLegacyTrafficLights();
	if(legacyTrafficLights != nil)
	{
		[overrides addObject:legacyTrafficLights];
	}

	LNOverride* wideAlertLayout = LNOverrideMakeWideAlertLayout();
	if(wideAlertLayout != nil)
	{
		[overrides addObject:wideAlertLayout];
	}

	LNOverride* disableProofreadingAnimation = LNOverrideMakeDisableProofreadingAnimation();
	if(disableProofreadingAnimation != nil)
	{
		[overrides addObject:disableProofreadingAnimation];
	}

	[overrides addObject:LNOverrideMakeDisableWritingTools()];
	[overrides addObject:LNOverrideMakeLegacyScreenRecordingIndicator()];

	_allOverrides = [overrides copy];

	// Only apps need to follow changes made in other apps; don't connect every process to distnoted.
	__block id token = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification* note) {
		[NSNotificationCenter.defaultCenter removeObserver:token];
		token = nil;

		// Apps suspend distributed notifications while inactive; deliver anyway, so background windows update too.
		[NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(_overridesDidChange:) name:LNOverridesDidChangeNotification object:nil suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
	}];
}

+ (void)_overridesDidChange:(NSNotification*)note
{
	CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);

	for(LNOverride* override in _allOverrides)
	{
		[override _reloadEnabled];
	}
}

+ (NSArray<LNOverride*>*)allOverrides
{
	return _allOverrides;
}

// Sandboxed apps can read the global domain but not write to it.
+ (BOOL)canChangeOverrides
{
	static BOOL canChange;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		canChange = getenv("APP_SANDBOX_CONTAINER_ID") == NULL;
	});

	return canChange;
}

@end
