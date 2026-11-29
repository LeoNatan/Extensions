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
// lazily, by -[NSDebugMenu debugMenu]: for each class name in +[NSDebugMenu appKitDebugMenuItemProviders],
// followed by the classes added with +[NSDebugMenu registerMenuItemProvider:], it creates an
// instance of the class, adds its -menuItem to the menu, and keeps the instance alive. Registered providers
// go after AppKit's, so prepend ours to AppKit's list to show "Léo's Overrides" and "Feature Flags" at the top.
@interface LNOverridesDebugMenuProvider : NSObject <NSMenuItemValidation>

- (NSMenuItem*)menuItem;

@end

@interface LNExtFeatureFlagsDebugMenuProvider : NSObject <NSMenuItemValidation>

- (NSMenuItem*)menuItem;

@end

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
