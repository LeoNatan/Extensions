//
//  LNOverrides.m
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

#import "LNOverrides.h"
#import "LNFeatureFlags.h"
#import "LNCatalystViewDebugging.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdatomic.h>
@import ActivityKit;

@interface NSButtonCell ()

- (void)_setVisualProviderNeedsRefresh:(BOOL)needsRefresh;

@end

@interface NSStatusBarButton ()

- (NSStatusItem*)_statusItem;

@end

@interface NSButtonCell ()

// _NSThemeWidgetCell
- (NSWindow*)_realWindow;
- (void)invalidateBezelConfigurationForDisplayOrLayout:(BOOL)forLayout;

@end

@interface NSWindow ()

@property (class, nonatomic, readonly) BOOL _shouldZoomOnDoubleClick;
@property (nonatomic, readonly) BOOL _inFullScreen;
@property (nonatomic, readonly) BOOL _zoomButtonIsFullScreenButton;

- (BOOL)_validateWindowControlActionForButtonType:(NSWindowButton)buttonType sender:(id)sender;
- (void)_zoomFill:(id)sender;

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

#pragma mark Green button enlarges

// The green button's action is -[NSWindow _setNeedsZoom:]. For a window that can go full screen
// (-_zoomButtonIsFullScreenButton), it toggles full screen, unless Option is held (the current event's modifier flags),
// the window is not in full screen, and -_validateWindowControlActionForButtonType:sender: says the button's own click
// sent the action: then it zooms (-zoom:) or fills the screen (-_zoomFill:), following the "Double-click a window's
// title bar" setting (+_shouldZoomOnDoubleClick). Swap the two: without Option, take the Option path whenever the
// window is not in full screen; with Option, enter full screen (-toggleFullScreen:). In full screen, the button still
// exits it. The validation reads and clears a flag the click sets (-_setWindowActionInitiatedFromValidButton:), so when
// it fails, the original goes on to full screen, as with Option.
// The button's glyph comes from -[_NSThemeWidgetCell widgetType]: 4 (full screen arrows) for such a window, outside
// full screen, unless +[NSEvent modifierFlags] has Option, then 2 (zoom). Swap those too.
static LNOverride* LNOverrideMakeGreenButtonEnlarges(void)
{
	Class cellClass = NSClassFromString(@"_NSThemeWidgetCell");
	SEL actionSel = NSSelectorFromString(@"_setNeedsZoom:");
	SEL widgetTypeSel = NSSelectorFromString(@"widgetType");
	Method actionMethod = class_getInstanceMethod(NSWindow.class, actionSel);
	Method widgetTypeMethod = class_getInstanceMethod(cellClass, widgetTypeSel);
	if(actionMethod == NULL || widgetTypeMethod == NULL ||
	   ![NSWindow respondsToSelector:@selector(_shouldZoomOnDoubleClick)] ||
	   ![NSWindow instancesRespondToSelector:@selector(_inFullScreen)] ||
	   ![NSWindow instancesRespondToSelector:@selector(_zoomButtonIsFullScreenButton)] ||
	   ![NSWindow instancesRespondToSelector:@selector(_validateWindowControlActionForButtonType:sender:)] ||
	   ![NSWindow instancesRespondToSelector:@selector(_zoomFill:)] ||
	   ![cellClass instancesRespondToSelector:@selector(_realWindow)] ||
	   ![cellClass instancesRespondToSelector:@selector(invalidateBezelConfigurationForDisplayOrLayout:)])
	{
		return nil;
	}

	return [[LNOverride alloc] initWithTitle:@"Green Button Enlarges" defaultsKey:@"LNOverrideGreenButtonEnlarges" install:^(LNOverride* override) {
		__weak LNOverride* weakOverride = override;

		void (*origAction)(id, SEL, id) = (void*)method_getImplementation(actionMethod);
		method_setImplementation(actionMethod, imp_implementationWithBlock(^(NSWindow* _self, id sender) {
			if(weakOverride.isEnabled && _self._zoomButtonIsFullScreenButton && !_self._inFullScreen && [_self _validateWindowControlActionForButtonType:NSWindowZoomButton sender:sender])
			{
				if((NSApp.currentEvent.modifierFlags & NSEventModifierFlagOption) != 0)
				{
					[_self toggleFullScreen:sender];
				}
				else if(NSWindow._shouldZoomOnDoubleClick)
				{
					[_self zoom:sender];
				}
				else
				{
					[_self _zoomFill:sender];
				}

				return;
			}

			origAction(_self, actionSel, sender);
		}));

		NSInteger (*origWidgetType)(id, SEL) = (void*)method_getImplementation(widgetTypeMethod);
		method_setImplementation(widgetTypeMethod, imp_implementationWithBlock(^NSInteger(NSButtonCell* _self) {
			NSInteger widgetType = origWidgetType(_self, widgetTypeSel);
			NSWindow* window = _self._realWindow;
			if((widgetType == 2 || widgetType == 4) && weakOverride.isEnabled && window._zoomButtonIsFullScreenButton && !window._inFullScreen)
			{
				return (NSEvent.modifierFlags & NSEventModifierFlagOption) != 0 ? 4 : 2;
			}

			return widgetType;
		}));
	} changed:^(LNOverride* override) {
		// Existing buttons keep their glyph until their bezel configuration is rebuilt.
		for(NSWindow* window in NSApp.windows)
		{
			NSButton* button = [window standardWindowButton:NSWindowZoomButton];
			if(![button.cell isKindOfClass:cellClass])
			{
				continue;
			}

			[(NSButtonCell*)button.cell invalidateBezelConfigurationForDisplayOrLayout:NO];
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

	return [[LNOverride alloc] initWithTitle:@"Disable Grammar Animation" defaultsKey:@"NSTextViewAnimateAlwaysOnProofreadingSuggestions" enabledValue:@NO install:^(LNOverride* override) {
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

#pragma mark Disable Live Activities

// Two parts, plus hiding a Live Activity's status item fallback (see LNLiveActivitiesInstallFallbackStatusItemHiding()):
// - The MenuBar/LiveActivitiesQFA feature flag, which screencaptureui, ControlCenter, MenuBarAgent and others ask
//   through FeatureFlags.isFeatureEnabled(_:). That calls _os_feature_enabled_impl(), so interpose it and answer NO for
//   this flag in every process. With the flag off, screencaptureui goes back to its old status item with the stop button.
//   The menu bar's Live Activities don't depend on it, though, so:
// - MenuBarAgent (MenuBarLiveActivitiesComponent) and ControlCenter get Live Activities from ActivityKit's
//   ActivityCenter.observeDescriptorContentStates(matching:) and observeDescriptorStates(matching:), which return
//   AnyPublisher<[ActivityDescriptor(Content)State], Error>. Interpose both with wrappers that publish no activities
//   while the override is enabled. AppKit apps load ActivityKit anyway, so linking it costs nothing.
// The interposer also records queries and applies per-app overrides for the Feature Flags window (LNFeatureFlags.h).
// (FEATUREFLAGS_DISABLED doesn't work here: libsystem_featureflags only honors it if it is set when the process starts.)
// Processes that cache the flag's value only see a change after relaunching; the publishers apply a change on the
// next Live Activity update.
extern bool _os_feature_enabled_impl(const char* domain, const char* feature);

static _Atomic bool _liveActivitiesDisabled;

static bool LNLiveActivitiesAreDisabled(void)
{
	return atomic_load_explicit(&_liveActivitiesDisabled, memory_order_relaxed);
}

// Can be called before anything else in this library is set up, so it is plain C.
// Records the system's answer, then applies the overrides: per-app ones from the Feature Flags window win.
static bool LNOverrideFeatureEnabled(const char* domain, const char* feature)
{
	bool enabled = _os_feature_enabled_impl(domain, feature);
	LNFeatureFlagsRecord(domain, feature, enabled);

	if(LNLiveActivitiesAreDisabled() && strcmp(domain, "MenuBar") == 0 && strcmp(feature, "LiveActivitiesQFA") == 0)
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

// ActivityCenter.observeDescriptorStates(matching:) and observeDescriptorContentStates(matching:) (dispatch thunks):
// the predicate is passed indirectly, self in the context register and the error in the error register; the
// AnyPublisher is returned at +1.
#define LN_SWIFTCALL __attribute__((swiftcall))
#define LN_ACTIVITY_CENTER_OBSERVE(name) void* name(const void* predicate, void* __attribute__((swift_context)) center, void** __attribute__((swift_error_result)) error)
extern LN_ACTIVITY_CENTER_OBSERVE(LNActivityCenterObserveDescriptorStates) LN_SWIFTCALL __asm__("_$s11ActivityKit0A6CenterC23observeDescriptorStates8matching7Combine12AnyPublisherVySayAA0aE5StateVGs5Error_pGAA0A9PredicateV_tKFTj");
extern LN_ACTIVITY_CENTER_OBSERVE(LNActivityCenterObserveDescriptorContentStates) LN_SWIFTCALL __asm__("_$s11ActivityKit0A6CenterC30observeDescriptorContentStates8matching7Combine12AnyPublisherVySayAA0aeF5StateVGs5Error_pGAA0A9PredicateV_tKFTj");
// Type metadata accessors for ActivityDescriptorState and ActivityDescriptorContentState.
extern const void* LNActivityDescriptorStateMetadataAccessor(size_t request) LN_SWIFTCALL __asm__("_$s11ActivityKit0A15DescriptorStateVMa");
extern const void* LNActivityDescriptorContentStateMetadataAccessor(size_t request) LN_SWIFTCALL __asm__("_$s11ActivityKit0A22DescriptorContentStateVMa");

// LNLiveActivities.swift
extern void* LNLiveActivitiesFilterDescriptorStates(void* publisher, const void* stateType, bool (*isDisabled)(void));

LN_SWIFTCALL static LN_ACTIVITY_CENTER_OBSERVE(LNOverrideObserveDescriptorStates)
{
	void* publisher = LNActivityCenterObserveDescriptorStates(predicate, center, error);
	if(*error != NULL)
	{
		return publisher;
	}

	return LNLiveActivitiesFilterDescriptorStates(publisher, LNActivityDescriptorStateMetadataAccessor(0), LNLiveActivitiesAreDisabled);
}

LN_SWIFTCALL static LN_ACTIVITY_CENTER_OBSERVE(LNOverrideObserveDescriptorContentStates)
{
	void* publisher = LNActivityCenterObserveDescriptorContentStates(predicate, center, error);
	if(*error != NULL)
	{
		return publisher;
	}

	return LNLiveActivitiesFilterDescriptorStates(publisher, LNActivityDescriptorContentStateMetadataAccessor(0), LNLiveActivitiesAreDisabled);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
	const void* replacement;
	const void* replacee;
} LNOverrideObserveDescriptorStatesInterpose[] = {
	{ (const void*)LNOverrideObserveDescriptorStates, (const void*)LNActivityCenterObserveDescriptorStates },
	{ (const void*)LNOverrideObserveDescriptorContentStates, (const void*)LNActivityCenterObserveDescriptorContentStates },
};

// AXVisualSupportAgent (Accessibility Services) shows its System & App Protection Override indicator as a Live Activity.
// That Live Activity is ephemeral and drawn by the agent's own scene, and MenuBarAgent shows it even though the
// publishers above publish nothing. So in the agent, report Live Activities as disabled: the agent then never requests
// one, and XVSDisplayInUseMenuExtraPresenter shows the indicator as a status item instead (XVSDisplayInUseMenuExtraItem,
// with the autonomous-control symbol). The item creates the status item, then sets itself as the button's target, so
// hide the status item there. -_setVisible:temporary: doesn't hide a scene-backed status item, so this uses -setVisible:,
// which AppKit saves to the agent's defaults; every new item gets its visibility set here, so that is harmless.
// Main thread only.
static NSHashTable<NSStatusItem*>* _liveActivityFallbackStatusItems;
static bool _isAXVisualSupportAgent;

extern bool LNActivityAuthorizationInfoAreActivitiesEnabled(void* __attribute__((swift_context)) info) LN_SWIFTCALL __asm__("_$s11ActivityKit0A17AuthorizationInfoC20areActivitiesEnabledSbvg");

LN_SWIFTCALL static bool LNOverrideAreActivitiesEnabled(void* __attribute__((swift_context)) info)
{
	if(_isAXVisualSupportAgent && LNLiveActivitiesAreDisabled())
	{
		return false;
	}

	return LNActivityAuthorizationInfoAreActivitiesEnabled(info);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
	const void* replacement;
	const void* replacee;
} LNOverrideAreActivitiesEnabledInterpose = { (const void*)LNOverrideAreActivitiesEnabled, (const void*)LNActivityAuthorizationInfoAreActivitiesEnabled };

static void LNLiveActivitiesUpdateFallbackStatusItem(NSStatusItem* statusItem)
{
	statusItem.visible = !LNLiveActivitiesAreDisabled();
}

static void LNLiveActivitiesInstallFallbackStatusItemHiding(void)
{
	if(![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.accessibility.AXVisualSupportAgent"])
	{
		return;
	}

	_isAXVisualSupportAgent = true;

	Class menuExtraItemClass = NSClassFromString(@"_TtC20AXVisualSupportAgent28XVSDisplayInUseMenuExtraItem");
	SEL sel = @selector(setTarget:);
	Method m = class_getInstanceMethod(NSStatusBarButton.class, sel);
	if(menuExtraItemClass == nil || m == NULL || ![NSStatusBarButton instancesRespondToSelector:@selector(_statusItem)])
	{
		return;
	}

	_liveActivityFallbackStatusItems = [NSHashTable weakObjectsHashTable];

	// NSStatusBarButton inherits -setTarget: from NSControl; add an override instead of changing every control.
	void (*orig)(id, SEL, id) = (void*)method_getImplementation(m);
	IMP imp = imp_implementationWithBlock(^(NSStatusBarButton* _self, id target) {
		orig(_self, sel, target);

		if([target isKindOfClass:menuExtraItemClass])
		{
			NSStatusItem* statusItem = _self._statusItem;
			[_liveActivityFallbackStatusItems addObject:statusItem];
			LNLiveActivitiesUpdateFallbackStatusItem(statusItem);
		}
	});
	if(!class_addMethod(NSStatusBarButton.class, sel, imp, method_getTypeEncoding(m)))
	{
		method_setImplementation(m, imp);
	}
}

static LNOverride* LNOverrideMakeDisableLiveActivities(void)
{
	return [[LNOverride alloc] initWithTitle:@"Disable Live Activities" defaultsKey:@"LNOverrideDisableLiveActivities" install:^(LNOverride* override) {
		atomic_store(&_liveActivitiesDisabled, override.isEnabled);
		LNLiveActivitiesInstallFallbackStatusItemHiding();
	} changed:^(LNOverride* override) {
		atomic_store(&_liveActivitiesDisabled, override.isEnabled);

		for(NSStatusItem* statusItem in _liveActivityFallbackStatusItems)
		{
			LNLiveActivitiesUpdateFallbackStatusItem(statusItem);
		}
	}];
}

#pragma mark AppKit view hierarchy for Mac Catalyst

// Xcode only: the view debugger shows the AppKit view hierarchy of Mac Catalyst apps instead of the UIKit one
// (LNCatalystViewDebugging.m).
static LNOverride* LNOverrideMakeCatalystAppKitViewHierarchy(void)
{
	if(![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.dt.Xcode"])
	{
		return nil;
	}

	return [[LNOverride alloc] initWithTitle:@"AppKit View Hierarchy for Catalyst" defaultsKey:@"LNOverrideCatalystAppKitViewHierarchy" install:^(LNOverride* override) {
		__weak LNOverride* weakOverride = override;
		LNCatalystViewDebuggingInstall(^BOOL {
			return weakOverride.isEnabled;
		});
	} changed:^(LNOverride* override) {
		// Apps launched or attached to from now on pick up the change.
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

	LNOverride* greenButtonEnlarges = LNOverrideMakeGreenButtonEnlarges();
	if(greenButtonEnlarges != nil)
	{
		[overrides addObject:greenButtonEnlarges];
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
	[overrides addObject:LNOverrideMakeDisableLiveActivities()];

	LNOverride* catalystAppKitViewHierarchy = LNOverrideMakeCatalystAppKitViewHierarchy();
	if(catalystAppKitViewHierarchy != nil)
	{
		[overrides addObject:catalystAppKitViewHierarchy];
	}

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
