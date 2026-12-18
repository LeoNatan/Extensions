//
//  LNOverridesDebugMenu.m
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import "LNOverrides.h"
#import "LNFeatureFlags.h"

// The AppKit Debug menu (enabled with the _NS_4445425547 user default) is built once,
// by -[NSDebugMenu debugMenu]: for each class name in +[NSDebugMenu appKitDebugMenuItemProviders],
// followed by the classes added with +[NSDebugMenu registerMenuItemProvider:], it creates an
// instance of the class, adds its -menuItem to the menu, and keeps the instance alive. Registered providers
// go after AppKit's, so prepend ours to AppKit's list to show "Léo's Overrides" and "Feature Flags" at the top.
@interface LNOverridesDebugMenuProvider : NSObject <NSMenuItemValidation>

- (NSMenuItem*)menuItem;

@end

@interface LNExtFeatureFlagsDebugMenuProvider : NSObject <NSMenuItemValidation>

- (NSMenuItem*)menuItem;

@end

// -[NSApplication finishLaunching] adds the Debug menu (-_addDebugMenuIfNeeded, +[NSDebugMenu createDebugMenuItem]), and
// -[NSDebugMenu debugMenu] builds it then, before the app's first window. Its Runtime Info item
// (-[NSDebugMenuSystemInfoProvider menuItem]) calls +[NSBundle bundleWithIdentifier:], which creates a bundle for every
// loaded image and reads its Info.plist: 150–440 ms on Safari's main thread, in every app while the Debug menu is on.
// Return an empty menu instead, and move the built menu's items into it just before it first opens. The only key
// equivalent in the menu, Command-F12 (Break in Debugger), builds it too; other key presses don't.
@interface LNDeferredDebugMenuDelegate : NSObject <NSMenuDelegate>

@property (nonatomic, copy) NSMenu* (^buildMenu)(void);

@end

@implementation LNDeferredDebugMenuDelegate

- (void)_moveBuiltItemsToMenu:(NSMenu*)menu
{
	NSMenu* builtMenu = self.buildMenu();
	self.buildMenu = nil;
	menu.delegate = nil;

	for(NSMenuItem* item in builtMenu.itemArray.copy)
	{
		[builtMenu removeItem:item];
		[menu addItem:item];
	}
}

- (void)menuNeedsUpdate:(NSMenu*)menu
{
	[self _moveBuiltItemsToMenu:menu];
}

- (BOOL)menuHasKeyEquivalent:(NSMenu*)menu forEvent:(NSEvent*)event target:(id*)target action:(SEL*)action
{
	unichar f12 = NSF12FunctionKey;
	NSString* f12Key = [NSString stringWithCharacters:&f12 length:1];
	if((event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask & ~NSEventModifierFlagFunction) != NSEventModifierFlagCommand ||
	   ![event.charactersIgnoringModifiers isEqualToString:f12Key])
	{
		return NO;
	}

	[self _moveBuiltItemsToMenu:menu];

	for(NSMenuItem* item in menu.itemArray)
	{
		if([item.keyEquivalent isEqualToString:f12Key] && item.keyEquivalentModifierMask == NSEventModifierFlagCommand && item.isEnabled)
		{
			*target = item.target;
			*action = item.action;
			return YES;
		}
	}

	return NO;
}

@end

static const void* LNDeferredDebugMenuKey = &LNDeferredDebugMenuKey;
static const void* LNDeferredDebugMenuDelegateKey = &LNDeferredDebugMenuDelegateKey;

static void LNDebugMenuInstallDeferredBuild(Class debugMenuClass)
{
	SEL sel = NSSelectorFromString(@"debugMenu");
	Method m = class_getInstanceMethod(debugMenuClass, sel);
	if(m == NULL)
	{
		return;
	}

	NSMenu* (*orig)(id, SEL) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^NSMenu*(id _self) {
		NSMenu* menu = objc_getAssociatedObject(_self, LNDeferredDebugMenuKey);
		if(menu == nil)
		{
			menu = [[NSMenu alloc] initWithTitle:@"AppKit Debug"];

			LNDeferredDebugMenuDelegate* delegate = [LNDeferredDebugMenuDelegate new];
			delegate.buildMenu = ^NSMenu*{
				return orig(_self, sel);
			};
			// The menu holds its delegate weakly.
			objc_setAssociatedObject(menu, LNDeferredDebugMenuDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
			menu.delegate = delegate;

			objc_setAssociatedObject(_self, LNDeferredDebugMenuKey, menu, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		}

		return menu;
	}));
}

@implementation LNOverridesDebugMenuProvider

+ (void)load
{
	Class debugMenuClass = NSClassFromString(@"NSDebugMenu");
	SEL sel = NSSelectorFromString(@"appKitDebugMenuItemProviders");
	Method m = class_getClassMethod(debugMenuClass, sel);
	if(m == NULL)
	{
		return;
	}

	NSArray* (*orig)(id, SEL) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^NSArray*(id _self) {
		return [@[NSStringFromClass(LNOverridesDebugMenuProvider.class), NSStringFromClass(LNExtFeatureFlagsDebugMenuProvider.class)] arrayByAddingObjectsFromArray:orig(_self, sel)];
	}));

	LNDebugMenuInstallDeferredBuild(debugMenuClass);
}

- (NSMenuItem*)menuItem
{
	NSMenu* menu = [[NSMenu alloc] initWithTitle:@"Léo's Overrides"];
	for(LNOverride* override in LNOverrides.allOverrides)
	{
		NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:override.title action:@selector(_toggleOverride:) keyEquivalent:@""];
		item.target = self;
		item.representedObject = override;
		[menu addItem:item];
	}

	NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:menu.title action:NULL keyEquivalent:@""];
	item.submenu = menu;

	return item;
}

- (void)_toggleOverride:(NSMenuItem*)sender
{
	LNOverride* override = sender.representedObject;
	override.enabled = !override.isEnabled;
}

- (BOOL)validateMenuItem:(NSMenuItem*)menuItem
{
	LNOverride* override = menuItem.representedObject;
	NSString* forcedEnabledReason = override.forcedEnabledReason;
	menuItem.state = override.isEnabled || forcedEnabledReason != nil ? NSControlStateValueOn : NSControlStateValueOff;
	menuItem.toolTip = forcedEnabledReason;

	return LNOverrides.canChangeOverrides && forcedEnabledReason == nil;
}

@end

// Recording is off by default and set per app, since hashing every feature flag query slows down launch.
// Overrides are per app too, and apply whether recording is on or not.
@implementation LNExtFeatureFlagsDebugMenuProvider

- (NSMenuItem*)menuItem
{
	NSMenu* menu = [[NSMenu alloc] initWithTitle:@"Feature Flags"];

	NSMenuItem* recordItem = [[NSMenuItem alloc] initWithTitle:@"Record Feature Flag Requests" action:@selector(_toggleRecording:) keyEquivalent:@""];
	recordItem.target = self;
	[menu addItem:recordItem];

	NSMenuItem* showItem = [[NSMenuItem alloc] initWithTitle:@"Show Requested Feature Flags…" action:@selector(_showFeatureFlags:) keyEquivalent:@""];
	showItem.target = self;
	[menu addItem:showItem];

	NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:menu.title action:NULL keyEquivalent:@""];
	item.submenu = menu;

	return item;
}

- (void)_toggleRecording:(NSMenuItem*)sender
{
	LNExtFeatureFlags.recordingEnabled = !LNExtFeatureFlags.isRecordingEnabled;
}

- (void)_showFeatureFlags:(NSMenuItem*)sender
{
	[LNExtFeatureFlags showWindow];
}

- (BOOL)validateMenuItem:(NSMenuItem*)menuItem
{
	if(menuItem.action == @selector(_toggleRecording:))
	{
		menuItem.state = LNExtFeatureFlags.isRecordingEnabled ? NSControlStateValueOn : NSControlStateValueOff;
		return YES;
	}

	// With recording off, the window still shows and edits the overrides.
	return YES;
}

@end
