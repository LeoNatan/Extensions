//
//  Extensions.m
//  Extensions
//
//  Created by Léo Natan on 4/11/24.
//

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <dlfcn.h>
#import <ptrauth.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <libkern/OSCacheControl.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>


@interface NSImage ()

- (BOOL)_isSymbolImage;
- (NSString*)_symbolName;

@end

@interface NSApplication ()

- (void) alert:(id)arg1 defaultAction:(id)arg2;
- (void) alert:(id)arg1 otherAction:(id)arg2;
- (void) alert:(id)arg1 alternateAction:(id)arg2;

@end

@interface NSMenuItem ()

@property (setter=setHiddenInRepresentation:) BOOL isHiddenInRepresentation;

@end

@protocol LNToolbarPlatterView <NSObject>

@property (readonly) NSRect targetFrame;
@property (readonly) NSView* contentView;

@optional

@property (readonly, getter=isInPaletteView) BOOL inPaletteView;

@end

@protocol LNToolbarPrimaryTitleContainerView <NSObject>

@property (readonly) NSWindow* representedWindow;

@end

// When a toolbar item is inserted into or removed from a glass platter that is
// anchored at its trailing edge (e.g. Safari's temporary Downloads button, which
// shares a platter with New Tab and Tab Overview, or Finder's New Folder button),
// AppKit lays the items out at their final positions right away, while the
// platter's frame animates toward its target frame. The other items jump
// sideways, then ride the platter back.
// While the platter's leading edge has not reached its target, shift the content
// by the remaining distance, so the items stay put and the glass grows or shrinks
// around them.
static void LNToolbarPlatterAlignContent(NSView<LNToolbarPlatterView>* platter)
{
	NSView* contentView = platter.contentView;
	if(contentView == nil)
	{
		return;
	}

	CGFloat originX = NSMinX(platter.frame) - NSMinX(platter.targetFrame);
	// No target to animate toward, or a platter in the customization palette.
	// Or a platter that only moves, without growing or shrinking (e.g. an app animating
	// toolbar items to their new positions after a split view column is shown or hidden):
	// no item was inserted or removed, so the items ride the platter.
	if(NSIsEmptyRect(platter.targetFrame) ||
	   fabs(NSWidth(platter.frame) - NSWidth(platter.targetFrame)) < 0.5 ||
	   ([platter respondsToSelector:@selector(isInPaletteView)] && platter.isInPaletteView))
	{
		originX = 0.0;
	}

	if(contentView.bounds.origin.x != originX)
	{
		[contentView setBoundsOrigin:NSMakePoint(originX, contentView.bounds.origin.y)];
	}
}

static void LNToolbarPlatterAddFrameOverride(Class cls, SEL sel)
{
	Method m = class_getInstanceMethod(NSView.class, sel);
	void (*super_imp)(id, SEL, NSPoint) = (void*)method_getImplementation(m);
	class_addMethod(cls, sel, imp_implementationWithBlock(^(NSView<LNToolbarPlatterView>* _self, NSPoint value) {
		super_imp(_self, sel, value);
		LNToolbarPlatterAlignContent(_self);
	}), method_getTypeEncoding(m));
}

// Terminal sizes its windows to the active shell's rows and columns: -[TTWindowController updateWindowGeometry] sets
// the window's frame to fit the grid, plus the find bar while it is shown. A window that can't grow, e.g. one as tall as
// the screen, keeps its frame when a bar appears, so the grid loses rows to the bar; when the bar goes away, the window
// shrinks to the remaining rows.
// - The find bar: -[TTPane setFindBarVisible:] (and -setFindBarView:, -findBarViewDidChangeHeight) calls
//   -updateWindowGeometry. Keep the window's frame while it runs; it then fits the grid to the window, so the grid gives
//   its rows to the find bar, then takes them back.
// - The tab bar: -[TTWindowController newTab:], -[TTApplication openFolder:inNewTab:] and -[TTWindow toggleTabBar:] set
//   the row count from before the tab bar appeared, growing the window, if it can; when closing one of two tabs,
//   -[TTWindow close] gives the remaining tab the closing tab's row count (or content size, if split), which is short by
//   the tab bar. Put each tab group back in the frame it had before; the grid follows the window as in a live resize.
static NSUInteger LNTerminalFindBarChangeDepth;
static BOOL LNTerminalKeepWindowFrame;

static NSMapTable<NSWindowTabGroup*, NSValue*>* LNTerminalTabGroupFrames(void)
{
	Class windowClass = NSClassFromString(@"TTWindow");
	NSMapTable<NSWindowTabGroup*, NSValue*>* frames = [NSMapTable strongToStrongObjectsMapTable];
	for(NSWindow* window in NSApp.windows)
	{
		if(![window isKindOfClass:windowClass])
		{
			continue;
		}

		NSWindowTabGroup* tabGroup = window.tabGroup;
		NSWindow* selectedWindow = tabGroup.selectedWindow;
		if(selectedWindow == nil || [frames objectForKey:tabGroup] != nil || (selectedWindow.styleMask & NSWindowStyleMaskFullScreen) != 0)
		{
			continue;
		}

		[frames setObject:[NSValue valueWithRect:selectedWindow.frame] forKey:tabGroup];
	}

	return frames;
}

static void LNTerminalRestoreTabGroupFrames(NSMapTable<NSWindowTabGroup*, NSValue*>* frames)
{
	for(NSWindowTabGroup* tabGroup in frames)
	{
		NSWindow* selectedWindow = tabGroup.selectedWindow;
		NSRect frame = [frames objectForKey:tabGroup].rectValue;
		if(selectedWindow != nil && (selectedWindow.styleMask & NSWindowStyleMaskFullScreen) == 0 && !NSEqualRects(selectedWindow.frame, frame))
		{
			[selectedWindow setFrame:frame display:YES];
		}
	}
}

static void LNTerminalKeepTabGroupFramesDuringObjectMethod(Class cls, SEL sel)
{
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL)
	{
		return;
	}

	void (*orig)(id, SEL, id) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^(id _self, id arg) {
		NSMapTable<NSWindowTabGroup*, NSValue*>* frames = LNTerminalTabGroupFrames();
		orig(_self, sel, arg);
		LNTerminalRestoreTabGroupFrames(frames);
	}));
}

static void LNTerminalInstallKeepWindowFrame(void)
{
	Class windowClass = NSClassFromString(@"TTWindow");
	Class paneClass = NSClassFromString(@"TTPane");

	{
		SEL updateSel = NSSelectorFromString(@"updateWindowGeometry");
		SEL frameSel = @selector(setFrame:display:);
		Method updateMethod = class_getInstanceMethod(NSClassFromString(@"TTWindowController"), updateSel);
		Method frameMethod = class_getInstanceMethod(windowClass, frameSel);
		if(updateMethod != NULL && frameMethod != NULL)
		{
			void (*origUpdate)(id, SEL) = (void*)method_getImplementation(updateMethod);
			method_setImplementation(updateMethod, imp_implementationWithBlock(^(id _self) {
				BOOL wasKeeping = LNTerminalKeepWindowFrame;
				LNTerminalKeepWindowFrame = LNTerminalFindBarChangeDepth > 0;
				origUpdate(_self, updateSel);
				LNTerminalKeepWindowFrame = wasKeeping;
			}));

			void (*origFrame)(id, SEL, NSRect, BOOL) = (void*)method_getImplementation(frameMethod);
			method_setImplementation(frameMethod, imp_implementationWithBlock(^(NSWindow* _self, NSRect frame, BOOL display) {
				if(LNTerminalKeepWindowFrame)
				{
					return;
				}

				origFrame(_self, frameSel, frame, display);
			}));

			SEL setVisibleSel = NSSelectorFromString(@"setFindBarVisible:");
			Method setVisibleMethod = class_getInstanceMethod(paneClass, setVisibleSel);
			if(setVisibleMethod != NULL)
			{
				void (*orig)(id, SEL, BOOL) = (void*)method_getImplementation(setVisibleMethod);
				method_setImplementation(setVisibleMethod, imp_implementationWithBlock(^(id _self, BOOL visible) {
					LNTerminalFindBarChangeDepth++;
					orig(_self, setVisibleSel, visible);
					LNTerminalFindBarChangeDepth--;
				}));
			}

			SEL setViewSel = NSSelectorFromString(@"setFindBarView:");
			Method setViewMethod = class_getInstanceMethod(paneClass, setViewSel);
			if(setViewMethod != NULL)
			{
				void (*orig)(id, SEL, id) = (void*)method_getImplementation(setViewMethod);
				method_setImplementation(setViewMethod, imp_implementationWithBlock(^(id _self, id view) {
					LNTerminalFindBarChangeDepth++;
					orig(_self, setViewSel, view);
					LNTerminalFindBarChangeDepth--;
				}));
			}

			SEL heightSel = NSSelectorFromString(@"findBarViewDidChangeHeight");
			Method heightMethod = class_getInstanceMethod(paneClass, heightSel);
			if(heightMethod != NULL)
			{
				void (*orig)(id, SEL) = (void*)method_getImplementation(heightMethod);
				method_setImplementation(heightMethod, imp_implementationWithBlock(^(id _self) {
					LNTerminalFindBarChangeDepth++;
					orig(_self, heightSel);
					LNTerminalFindBarChangeDepth--;
				}));
			}
		}
	}

	LNTerminalKeepTabGroupFramesDuringObjectMethod(NSClassFromString(@"TTWindowController"), NSSelectorFromString(@"newTab:"));
	LNTerminalKeepTabGroupFramesDuringObjectMethod(windowClass, NSSelectorFromString(@"toggleTabBar:"));

	{
		SEL sel = NSSelectorFromString(@"openFolder:inNewTab:");
		Method m = class_getInstanceMethod(NSClassFromString(@"TTApplication"), sel);
		if(m != NULL)
		{
			BOOL (*orig)(id, SEL, id, BOOL) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^BOOL(id _self, id folder, BOOL inNewTab) {
				NSMapTable<NSWindowTabGroup*, NSValue*>* frames = LNTerminalTabGroupFrames();
				BOOL rv = orig(_self, sel, folder, inNewTab);
				LNTerminalRestoreTabGroupFrames(frames);

				return rv;
			}));
		}
	}

	// Skip Terminal's resizing: call NSWindow's implementation, then give the remaining tab the tab group's frame.
	{
		SEL sel = @selector(close);
		Method m = class_getInstanceMethod(windowClass, sel);
		if(m != NULL && m != class_getInstanceMethod(NSWindow.class, sel))
		{
			void (*orig)(id, SEL) = (void*)method_getImplementation(m);
			void (*super_imp)(id, SEL) = (void*)class_getMethodImplementation(NSWindow.class, sel);
			method_setImplementation(m, imp_implementationWithBlock(^(NSWindow* _self) {
				NSArray<NSWindow*>* tabbedWindows = _self.tabbedWindows;
				if((_self.styleMask & NSWindowStyleMaskFullScreen) != 0 || tabbedWindows.count != 2)
				{
					orig(_self, sel);
					return;
				}

				// An unselected tab's frame can be stale; AppKit syncs it when the tab is selected.
				NSWindow* remainingWindow = tabbedWindows.firstObject == _self ? tabbedWindows.lastObject : tabbedWindows.firstObject;
				NSRect frame = (_self.tabGroup.selectedWindow ?: _self).frame;
				super_imp(_self, sel);
				if(remainingWindow.tabbedWindows == nil && !NSEqualRects(remainingWindow.frame, frame))
				{
					[remainingWindow setFrame:frame display:YES];
				}
			}));
		}
	}
}

// Golden Gate dropped the panel behind Control Center's modules and Notification Center's widgets: each one is its own
// glass tile, floating over whatever is behind it. Put a regular glass panel behind them, right below the SwiftUI
// hosting view that draws them.
// SwiftUI animates both without Core Animation animations: it sets layer properties itself on every frame. So update
// the panels on every frame too, while their windows are visible, from a pre-commit handler: after SwiftUI's updates
// and AppKit's layout, before the frame is committed. Each window's content is a SwiftUI hosting view of a generic
// class that only exists once instantiated, so look for the hosting view when the window is ordered in.
// - Control Center (ControlCenterApp.ModuleWindow): the same window also shows the menu bar modules (Wi-Fi, Sound…);
//   only Control Center itself has a BentoBackdrop layer, which SwiftUI takes out while a module's details show or
//   hide. The modules are layers inside the view whose SwiftUI.SDFLayer renders their glass, one level down (in a
//   view-backed group layer). The panel covers them and the header (e.g. "Screenshot recently", a glass layer of its
//   own), padded by the spacing between modules. SwiftUI fades the modules in and out (opening, closing, showing a
//   module's details) by fading their content, so the panel fades with the modules; most of them, as a module can
//   appear or disappear at once (the module whose details show).
// - Notification Center (NotificationCenterApp.NotificationCenterWindow): the widgets and notifications are layers in
//   the HostingScrollView's document view, which slide in and out one by one. The panel spans the screen's height, from
//   the column's left edge (less the column's right margin) to the screen's right edge, and slides with the widgets.
@interface LNGlassPanelView : NSGlassEffectView

@end

@implementation LNGlassPanelView

// Clicks go to whatever is behind the panel, as before it was added.
- (NSView*)hitTest:(NSPoint)point
{
	return nil;
}

@end

@interface CATransaction (LNGlassPanel)

// phase: 1 runs the handler before the transaction commits, after layout.
+ (BOOL)addCommitHandler:(void (^)(void))block forPhase:(int)phase;

@end

static const void* LNGlassPanelKey = &LNGlassPanelKey;
static const void* LNGlassPanelUpdateKey = &LNGlassPanelUpdateKey;
static const void* LNGlassPanelShowsGridKey = &LNGlassPanelShowsGridKey;

static NSHashTable<NSView*>* LNGlassPanelHostingViews;

// Puts the hosting view's glass panel at frame (in the hosting view's coordinates), right below the hosting view in its
// superview. SwiftUI manages the hosting view's subviews and sublayers, and reorders them while it animates; the
// superview's are AppKit's. Everything SwiftUI draws stays above the panel. An empty frame removes it; a zero alpha
// doesn't, as glass takes a few frames to show up once its view is added to a window.
static void LNGlassPanelSet(NSView* hostingView, NSRect frame, CGFloat cornerRadius, CGFloat alpha)
{
	LNGlassPanelView* panel = objc_getAssociatedObject(hostingView, LNGlassPanelKey);
	NSView* superview = hostingView.superview;
	if(superview == nil || NSIsEmptyRect(frame))
	{
		[panel removeFromSuperview];
		return;
	}

	if(panel == nil)
	{
		panel = [LNGlassPanelView new];
		panel.style = NSGlassEffectViewStyleRegular;
		objc_setAssociatedObject(hostingView, LNGlassPanelKey, panel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}

	panel.cornerRadius = cornerRadius;
	panel.alphaValue = alpha;
	frame = [superview convertRect:frame fromView:hostingView];
	if(!NSEqualRects(panel.frame, frame))
	{
		panel.frame = frame;
	}

	NSArray<NSView*>* subviews = superview.subviews;
	NSUInteger index = [subviews indexOfObjectIdenticalTo:hostingView];
	if(index == 0 || subviews[index - 1] != panel)
	{
		[superview addSubview:panel positioned:NSWindowBelow relativeTo:hostingView];
	}
}

static __kindof NSView* LNGlassPanelFindView(NSView* root, BOOL (^predicate)(NSView* view))
{
	NSMutableArray<NSView*>* queue = [NSMutableArray arrayWithObject:root];
	while(queue.count > 0)
	{
		NSView* view = queue.firstObject;
		[queue removeObjectAtIndex:0];
		if(predicate(view))
		{
			return view;
		}

		[queue addObjectsFromArray:view.subviews];
	}

	return nil;
}

static BOOL LNGlassPanelLayerHasSublayerOfClass(CALayer* layer, Class cls)
{
	for(CALayer* sublayer in layer.sublayers)
	{
		if([sublayer isKindOfClass:cls])
		{
			return YES;
		}
	}

	return NO;
}

// Modules are 12 pt apart.
static const CGFloat LNControlCenterModuleSpacing = 12.0;
static const CGFloat LNControlCenterPanelCornerRadius = 15.0;

static void LNControlCenterUpdateGlassPanel(NSView* hostingView)
{
	Class sdfLayerClass = NSClassFromString(@"SwiftUI.SDFLayer");

	CALayer* backdrop = nil;
	for(CALayer* layer in hostingView.layer.sublayers)
	{
		if([NSStringFromClass(layer.class) containsString:@"BentoBackdrop"])
		{
			backdrop = layer;
			break;
		}
	}

	// SwiftUI takes the BentoBackdrop layer out while a module's details show or hide, so remember that the window shows
	// the grid until it is ordered out.
	if(backdrop != nil)
	{
		objc_setAssociatedObject(hostingView, LNGlassPanelShowsGridKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}

	BOOL showsGrid = [objc_getAssociatedObject(hostingView, LNGlassPanelShowsGridKey) boolValue];

	// The grid's glass view: the one with the most modules. The details of a module have glass views of their own, and
	// while they show or hide, SwiftUI puts the grid's in a container of its own.
	__block NSView* glassView = nil;
	__block NSUInteger glassViewModuleCount = 0;
	if(showsGrid)
	{
		LNGlassPanelFindView(hostingView, ^BOOL(NSView* view) {
			if(![view.layer isKindOfClass:sdfLayerClass])
			{
				return NO;
			}

			NSUInteger moduleCount = 0;
			for(CALayer* group in view.layer.sublayers)
			{
				if([group.delegate isKindOfClass:NSView.class])
				{
					moduleCount += group.sublayers.count;
				}
			}

			if(moduleCount > glassViewModuleCount)
			{
				glassView = view;
				glassViewModuleCount = moduleCount;
			}

			return NO;
		});
	}

	if(glassView == nil)
	{
		LNGlassPanelSet(hostingView, NSZeroRect, 0.0, 0.0);
		return;
	}

	// A backing layer's coordinates are its view's. Converting includes the modules' and their container's transforms,
	// which SwiftUI scales while opening and closing.
	NSRect modules = NSZeroRect;
	NSMutableArray<NSNumber*>* visibilities = [NSMutableArray new];
	for(CALayer* group in glassView.layer.sublayers)
	{
		// The SDF layer's own sublayers aren't views' layers.
		if(![group.delegate isKindOfClass:NSView.class])
		{
			continue;
		}

		for(CALayer* module in group.sublayers)
		{
			if(module.isHidden || CGRectIsEmpty(module.bounds))
			{
				continue;
			}

			modules = NSUnionRect(modules, [module convertRect:module.bounds toLayer:hostingView.layer]);

			// How visible the module is: its most opaque content.
			CGFloat visible = module.opacity;
			CGFloat content = 0.0;
			BOOL hasContent = NO;
			for(CALayer* sublayer in module.sublayers)
			{
				if(!sublayer.isHidden)
				{
					hasContent = YES;
					content = MAX(content, sublayer.opacity);
				}
			}

			if(hasContent)
			{
				visible *= content;
			}

			[visibilities addObject:@(visible)];
		}
	}

	if(visibilities.count == 0)
	{
		LNGlassPanelSet(hostingView, NSZeroRect, 0.0, 0.0);
		return;
	}

	[visibilities sortUsingSelector:@selector(compare:)];
	CGFloat alpha = visibilities[visibilities.count / 2].doubleValue;

	// The header: glass of its own, in the hosting view's layer.
	for(CALayer* layer in hostingView.layer.sublayers)
	{
		if(![layer.delegate isKindOfClass:NSView.class] && !layer.isHidden && layer.opacity > 0.0 && LNGlassPanelLayerHasSublayerOfClass(layer, sdfLayerClass))
		{
			modules = NSUnionRect(modules, [layer convertRect:layer.bounds toLayer:hostingView.layer]);
		}
	}

	NSRect frame = NSInsetRect(modules, -LNControlCenterModuleSpacing, -LNControlCenterModuleSpacing);
	LNGlassPanelSet(hostingView, frame, LNControlCenterPanelCornerRadius, alpha);
}

static void LNNotificationCenterUpdateGlassPanel(NSView* hostingView);
// Notification Center's column slides in Core Animation's frame update, not in a run loop iteration, so the pre-commit
// handler doesn't see it. The column's items move together, so follow one of them: when SwiftUI moves it, update the
// panel, in the same frame. (Giving the item a subclass instead makes SwiftUI replace it.)
static __unsafe_unretained CALayer* LNNotificationCenterTrackedLayer;
static __weak NSView* LNNotificationCenterTrackingHostingView;
// The column's margin from the screen's right edge, which the panel keeps on the column's left.
static const CGFloat LNNotificationCenterColumnMargin = 16.0;

static void LNNotificationCenterInstallTracking(void)
{
	SEL sel = @selector(setPosition:);
	Method m = class_getInstanceMethod(CALayer.class, sel);
	void (*orig)(id, SEL, CGPoint) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^(CALayer* _self, CGPoint position) {
		BOOL moved = _self == LNNotificationCenterTrackedLayer && !CGPointEqualToPoint(position, _self.position);
		orig(_self, sel, position);

		if(moved)
		{
			NSView* hostingView = LNNotificationCenterTrackingHostingView;
			if(hostingView.window.isVisible)
			{
				LNNotificationCenterUpdateGlassPanel(hostingView);
			}
		}
	}));
}

static void LNNotificationCenterUpdateGlassPanel(NSView* hostingView)
{
	Class scrollViewClass = NSClassFromString(@"SwiftUI.HostingScrollView");
	NSScrollView* scrollView = LNGlassPanelFindView(hostingView, ^BOOL(NSView* view) {
		return [view isKindOfClass:scrollViewClass];
	});
	NSView* documentView = scrollView.documentView;

	// The hosting view's subview that holds the scroll view is as tall as the screen.
	NSView* container = scrollView;
	while(container.superview != nil && container.superview != hostingView)
	{
		container = container.superview;
	}

	if(documentView == nil || container.superview != hostingView)
	{
		LNGlassPanelSet(hostingView, NSZeroRect, 0.0, 0.0);
		return;
	}

	// The glass of the widgets and notifications, which slide together. Other layers (containers, headers) don't all
	// move with them.
	Class sdfLayerClass = NSClassFromString(@"SwiftUI.SDFLayer");
	NSMutableArray<NSNumber*>* lefts = [NSMutableArray new];
	NSMutableArray<CALayer*>* items = [NSMutableArray new];
	for(NSView* group in documentView.subviews)
	{
		for(CALayer* layer in group.layer.sublayers)
		{
			if(![layer isKindOfClass:sdfLayerClass] || layer.isHidden || CGRectGetWidth(layer.bounds) < 100.0)
			{
				continue;
			}

			[lefts addObject:@(NSMinX([layer convertRect:layer.bounds toLayer:documentView.layer]))];
			[items addObject:layer];
		}
	}

	if(items.count == 0)
	{
		LNGlassPanelSet(hostingView, NSZeroRect, 0.0, 0.0);
		return;
	}

	// Follow the one where most of them are, as one may move on its own (a notification being dismissed).
	NSArray<NSNumber*>* sortedLefts = [lefts sortedArrayUsingSelector:@selector(compare:)];
	NSUInteger trackedIndex = [lefts indexOfObject:sortedLefts[sortedLefts.count / 2]];
	LNNotificationCenterTrackedLayer = items[trackedIndex];
	LNNotificationCenterTrackingHostingView = hostingView;
	CGFloat columnLeft = lefts[trackedIndex].doubleValue - LNNotificationCenterColumnMargin;

	NSRect frame = [hostingView convertRect:container.bounds fromView:container];
	CGFloat left = [hostingView convertPoint:NSMakePoint(columnLeft, 0.0) fromView:documentView].x;
	frame.size.width = NSMaxX(frame) - left;
	frame.origin.x = left;
	LNGlassPanelSet(hostingView, frame, 0.0, 1.0);
}

static void LNGlassPanelUpdateVisible(void)
{
	for(NSView* hostingView in LNGlassPanelHostingViews.allObjects)
	{
		if(!hostingView.window.isVisible)
		{
			continue;
		}

		void (*update)(NSView*) = [objc_getAssociatedObject(hostingView, LNGlassPanelUpdateKey) pointerValue];
		update(hostingView);
	}
}

static void LNGlassPanelInstall(Class windowClass, void (*update)(NSView* hostingView))
{
	SEL sel = @selector(orderWindow:relativeTo:);
	Method m = class_getInstanceMethod(windowClass, sel);
	if(m == NULL || ![CATransaction respondsToSelector:@selector(addCommitHandler:forPhase:)])
	{
		return;
	}

	LNGlassPanelHostingViews = [NSHashTable weakObjectsHashTable];

	void (*orig)(id, SEL, NSWindowOrderingMode, NSInteger) = (void*)method_getImplementation(m);
	id block = ^(NSWindow* _self, NSWindowOrderingMode place, NSInteger otherWindowNumber) {
		orig(_self, sel, place, otherWindowNumber);
		if(place == NSWindowOut)
		{
			for(NSView* hostingView in LNGlassPanelHostingViews.allObjects)
			{
				if(hostingView.window == _self)
				{
					objc_setAssociatedObject(hostingView, LNGlassPanelShowsGridKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
				}
			}

			return;
		}

		NSView* hostingView = LNGlassPanelFindView(_self.contentView, ^BOOL(NSView* view) {
			return [NSStringFromClass(view.class) hasPrefix:@"_TtGC7SwiftUI13NSHostingView"];
		});
		if(hostingView != nil && ![LNGlassPanelHostingViews containsObject:hostingView])
		{
			objc_setAssociatedObject(hostingView, LNGlassPanelUpdateKey, [NSValue valueWithPointer:update], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
			[LNGlassPanelHostingViews addObject:hostingView];
		}
	};
	if(!class_addMethod(windowClass, sel, imp_implementationWithBlock(block), method_getTypeEncoding(m)))
	{
		method_setImplementation(m, imp_implementationWithBlock(block));
	}

	// Just before Core Animation's own observer commits the run loop iteration's transaction (order 2000000), add the
	// handler to it, while a panel's window is visible.
	CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, YES, 1999999, ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
		for(NSView* hostingView in LNGlassPanelHostingViews.allObjects)
		{
			if(hostingView.window.isVisible)
			{
				[CATransaction addCommitHandler:^{
					LNGlassPanelUpdateVisible();
				} forPhase:1];

				return;
			}
		}
	});
	CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
	CFRelease(observer);
}

// Window screenshots (Command-Shift-4, then Space) capture the chosen window on its own, with ScreenCaptureKit. Glass
// samples the windows behind it, and with none in the capture it samples transparent black. Its tint over black is
// opaque, so light glass comes out flat dark gray. A stream configuration's background color is rendered behind the
// window, and glass samples it, so capture the window again over white. Then take the white out wherever it shows
// through: transparent areas and shadows come out as in the screenshot, and light glass as it looks over white. Dark
// glass looks the same over black as in the screenshot, so leave it as captured.
//
// With HDR screenshots on, the screenshot is half float, and screencapture saves it from its surface rather than its
// image, so capture over white in the HDR range too (an SDR capture is 8-bit, whatever its pixel format), and write the
// composite into the surface as well.
//
// ScreenCaptureKit is only loaded in the processes that link it, so reach it through the runtime.
@protocol LNScreenshotConfiguration <NSObject>

@property (readonly) BOOL showsCursor;
@property (readonly) BOOL ignoreShadows;
@property (readonly) BOOL ignoreClipping;
@property (readonly) BOOL includeChildWindows;

@end

@protocol LNStreamConfiguration <NSObject>

@property size_t width;
@property size_t height;
@property BOOL showsCursor;
@property BOOL ignoreShadowsSingleWindow;
@property BOOL ignoreGlobalClipSingleWindow;
@property BOOL includeChildWindows;
@property NSInteger captureResolution;
@property NSInteger captureDynamicRange;
@property CGColorRef backgroundColor;

@end

@protocol LNScreenshotOutput <NSObject>

@property CGImageRef sdrImage;
@property (readonly) IOSurfaceRef sdrSurface;
@property CGImageRef hdrImage;
@property (readonly) IOSurfaceRef hdrSurface;

@end

@protocol LNScreenshotManager <NSObject>

+ (void)captureImageWithFilter:(id)filter configuration:(id)configuration completionHandler:(void (^)(CGImageRef image, NSError* error))completionHandler;

@end

// Where the screenshot is fully transparent, backed must be white: otherwise the two captures don't line up. Where the
// screenshot is opaque but backed is clearly brighter, glass sampled the white: measure how bright that glass is in the
// screenshot, over black.
#define LN_SCREENSHOT_MEASURE(T, LIMIT) \
	for(size_t y = 0; y < height; y++) \
	{ \
		const T* s = (const T*)(screenshotBytes + y * screenshotBytesPerRow); \
		const T* b = (const T*)(backedBytes + y * backedBytesPerRow); \
		for(size_t x = 0; x < width * 4; x += 4) \
		{ \
			double alpha = s[x + 3]; \
			if(alpha <= 0) \
			{ \
				transparent++; \
				if(b[x] < LIMIT - LIMIT / 16 || b[x + 1] < LIMIT - LIMIT / 16 || b[x + 2] < LIMIT - LIMIT / 16) \
				{ \
					mismatched++; \
				} \
			} \
			else if(alpha >= LIMIT) \
			{ \
				double screenshotSum = (double)s[x] + s[x + 1] + s[x + 2]; \
				double backedSum = (double)b[x] + b[x + 1] + b[x + 2]; \
				if(backedSum - screenshotSum > 3 * (LIMIT / 8)) \
				{ \
					glass++; \
					glassBrightness += screenshotSum / (3.0 * LIMIT); \
				} \
			} \
		} \
	}

// backed has white behind every pixel of screenshot, so where the screenshot is partly transparent, backed holds
// max - alpha on top of what is in front of it. Take it out, and keep the screenshot's alpha.
#define LN_SCREENSHOT_COMPOSITE(T, LIMIT, ROUNDING) \
	for(size_t y = 0; y < height; y++) \
	{ \
		T* s = (T*)(screenshotBytes + y * screenshotBytesPerRow); \
		const T* b = (const T*)(backedBytes + y * backedBytesPerRow); \
		for(size_t x = 0; x < width * 4; x += 4) \
		{ \
			double alpha = s[x + 3]; \
			if(alpha <= 0) \
			{ \
				continue; \
			} \
			for(size_t c = 0; c < 3; c++) \
			{ \
				/* Within rounding of the screenshot, nothing showed through: keep it as captured. */ \
				double value = MAX(0, MIN((double)b[x + c] - (LIMIT - alpha), alpha)); \
				if(fabs(value - (double)s[x + c]) > (double)LIMIT / 64) \
				{ \
					s[x + c] = (T)(value + ROUNDING); \
				} \
			} \
		} \
	}

// Glass with nothing behind it comes out near black in the dark appearance (about 8% brightness), the same as over
// black, and flat gray in the light appearance (about 55%). The window's appearance is what matters, and it can differ
// from the system's, so tell from the screenshot: leave dark glass as captured, and composite light glass over white.
static const double LNScreenshotDarkGlassBrightness = 0.3;

// With decide, composite only if the screenshot has light glass; without it, whenever the captures line up.
static CGImageRef LNScreenshotCreateCompositeImage(CGImageRef screenshot, CGImageRef backed, BOOL decide)
{
	size_t width = CGImageGetWidth(screenshot);
	size_t height = CGImageGetHeight(screenshot);
	if(CGImageGetWidth(backed) != width || CGImageGetHeight(backed) != height)
	{
		return NULL;
	}

	CGColorSpaceRef colorSpace = CGImageGetColorSpace(screenshot);
	if(colorSpace == NULL || CGColorSpaceGetModel(colorSpace) != kCGColorSpaceModelRGB)
	{
		return NULL;
	}

	// Half float and other floating-point screenshots work in single precision, deeper integer ones in 16 bits.
	BOOL floating = (CGImageGetBitmapInfo(screenshot) & kCGBitmapFloatComponents) != 0;
	BOOL deep = !floating && CGImageGetBitsPerComponent(screenshot) > 8;
	size_t bitsPerComponent = floating ? 32 : deep ? 16 : 8;
	CGBitmapInfo bitmapInfo = kCGImageAlphaPremultipliedLast | (floating ? kCGBitmapFloatComponents | kCGBitmapByteOrder32Host : deep ? kCGBitmapByteOrder16Host : kCGBitmapByteOrderDefault);
	CGContextRef screenshotContext = CGBitmapContextCreate(NULL, width, height, bitsPerComponent, 0, colorSpace, bitmapInfo);
	CGContextRef backedContext = CGBitmapContextCreate(NULL, width, height, bitsPerComponent, 0, colorSpace, bitmapInfo);
	CGImageRef composite = NULL;

	if(screenshotContext != NULL && backedContext != NULL)
	{
		CGRect bounds = CGRectMake(0, 0, width, height);
		CGContextSetBlendMode(screenshotContext, kCGBlendModeCopy);
		CGContextDrawImage(screenshotContext, bounds, screenshot);
		CGContextSetBlendMode(backedContext, kCGBlendModeCopy);
		CGContextDrawImage(backedContext, bounds, backed);

		uint8_t* screenshotBytes = CGBitmapContextGetData(screenshotContext);
		const uint8_t* backedBytes = CGBitmapContextGetData(backedContext);
		size_t screenshotBytesPerRow = CGBitmapContextGetBytesPerRow(screenshotContext);
		size_t backedBytesPerRow = CGBitmapContextGetBytesPerRow(backedContext);
		size_t transparent = 0;
		size_t mismatched = 0;
		size_t glass = 0;
		double glassBrightness = 0.0;

		if(floating)
		{
			LN_SCREENSHOT_MEASURE(float, 1.0)
		}
		else if(deep)
		{
			LN_SCREENSHOT_MEASURE(uint16_t, UINT16_MAX)
		}
		else
		{
			LN_SCREENSHOT_MEASURE(uint8_t, UINT8_MAX)
		}

		if(mismatched > transparent / 100)
		{
			os_log_error(OS_LOG_DEFAULT, "Extensions: window screenshot captures don't line up (%zu of %zu transparent pixels)", mismatched, transparent);
		}
		else if(!decide || (glass > 0 && glassBrightness / glass >= LNScreenshotDarkGlassBrightness))
		{
			if(floating)
			{
				LN_SCREENSHOT_COMPOSITE(float, 1.0, 0.0)
			}
			else if(deep)
			{
				LN_SCREENSHOT_COMPOSITE(uint16_t, UINT16_MAX, 0.5)
			}
			else
			{
				LN_SCREENSHOT_COMPOSITE(uint8_t, UINT8_MAX, 0.5)
			}

			composite = CGBitmapContextCreateImage(screenshotContext);
		}
	}

	CGContextRelease(screenshotContext);
	CGContextRelease(backedContext);

	return composite;
}

#undef LN_SCREENSHOT_MEASURE
#undef LN_SCREENSHOT_COMPOSITE

// Draw image over the contents of the screenshot's surface, in the formats screencapture gets: half float RGBA with HDR
// screenshots on, BGRA otherwise.
static void LNScreenshotWriteSurface(IOSurfaceRef surface, CGImageRef image, CGColorSpaceRef colorSpace)
{
	size_t width = IOSurfaceGetWidth(surface);
	size_t height = IOSurfaceGetHeight(surface);
	if(width != CGImageGetWidth(image) || height != CGImageGetHeight(image))
	{
		return;
	}

	size_t bitsPerComponent;
	CGBitmapInfo bitmapInfo;
	switch(IOSurfaceGetPixelFormat(surface))
	{
		case 'RGhA':
			bitsPerComponent = 16;
			bitmapInfo = (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents | kCGBitmapByteOrder16Little;
			break;
		case 'BGRA':
			bitsPerComponent = 8;
			bitmapInfo = (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
			break;
		default:
			return;
	}

	if(IOSurfaceLock(surface, 0, NULL) != kIOReturnSuccess)
	{
		return;
	}

	CGContextRef context = CGBitmapContextCreate(IOSurfaceGetBaseAddress(surface), width, height, bitsPerComponent, IOSurfaceGetBytesPerRow(surface), colorSpace, bitmapInfo);
	if(context != NULL)
	{
		CGContextSetBlendMode(context, kCGBlendModeCopy);
		CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
		CGContextRelease(context);
	}

	IOSurfaceUnlock(surface, 0, NULL);
}

static void (^LNScreenshotCompletionHandler(id filter, id<LNScreenshotConfiguration> configuration, void (^completionHandler)(id, NSError*)))(id, NSError*)
{
	Class streamConfigurationClass = NSClassFromString(@"SCStreamConfiguration");
	Class<LNScreenshotManager> manager = (Class<LNScreenshotManager>)NSClassFromString(@"SCScreenshotManager");
	if(completionHandler == nil || streamConfigurationClass == nil || ![(id)manager respondsToSelector:@selector(captureImageWithFilter:configuration:completionHandler:)] ||
	   ![filter respondsToSelector:NSSelectorFromString(@"individualWindow")] || [filter valueForKey:@"individualWindow"] == nil)
	{
		return completionHandler;
	}

	return ^(id<LNScreenshotOutput> output, NSError* error) {
		CGImageRef screenshot = [output respondsToSelector:@selector(sdrImage)] ? output.sdrImage : NULL;
		if(error != nil || screenshot == NULL)
		{
			completionHandler(output, error);
			return;
		}

		id<LNStreamConfiguration> streamConfiguration = [streamConfigurationClass new];
		streamConfiguration.width = CGImageGetWidth(screenshot);
		streamConfiguration.height = CGImageGetHeight(screenshot);
		streamConfiguration.captureResolution = 1; // SCCaptureResolutionBest
		if([configuration respondsToSelector:@selector(ignoreShadows)])
		{
			streamConfiguration.showsCursor = configuration.showsCursor;
			streamConfiguration.ignoreShadowsSingleWindow = configuration.ignoreShadows;
			streamConfiguration.ignoreGlobalClipSingleWindow = configuration.ignoreClipping;
			streamConfiguration.includeChildWindows = configuration.includeChildWindows;
		}
		streamConfiguration.backgroundColor = CGColorGetConstantColor(kCGColorWhite);
		if((CGImageGetBitmapInfo(screenshot) & kCGBitmapFloatComponents) != 0 && [(id)streamConfiguration respondsToSelector:@selector(setCaptureDynamicRange:)])
		{
			streamConfiguration.captureDynamicRange = 1; // SCCaptureDynamicRangeHDRLocalDisplay
		}

		// With HDR screenshots on, there is often an HDR image too, in the same format, and screencapture may save it
		// instead. Decide from the SDR image, and composite both.
		CGImageRef hdrScreenshot = [output respondsToSelector:@selector(hdrImage)] && [output respondsToSelector:@selector(setHdrImage:)] ? output.hdrImage : NULL;

		CGImageRetain(screenshot);
		CGImageRetain(hdrScreenshot);
		[manager captureImageWithFilter:filter configuration:streamConfiguration completionHandler:^(CGImageRef backed, NSError* backedError) {
			CGImageRef composite = backed != NULL ? LNScreenshotCreateCompositeImage(screenshot, backed, YES) : NULL;
			if(composite != NULL)
			{
				if([output respondsToSelector:@selector(sdrSurface)] && output.sdrSurface != NULL)
				{
					LNScreenshotWriteSurface(output.sdrSurface, composite, CGImageGetColorSpace(screenshot));
				}
				if([output respondsToSelector:@selector(setSdrImage:)])
				{
					output.sdrImage = composite;
				}
				CGImageRelease(composite);

				CGImageRef hdrComposite = hdrScreenshot != NULL ? LNScreenshotCreateCompositeImage(hdrScreenshot, backed, NO) : NULL;
				if(hdrComposite != NULL)
				{
					if([output respondsToSelector:@selector(hdrSurface)] && output.hdrSurface != NULL)
					{
						LNScreenshotWriteSurface(output.hdrSurface, hdrComposite, CGImageGetColorSpace(hdrScreenshot));
					}
					output.hdrImage = hdrComposite;
					CGImageRelease(hdrComposite);
				}
			}
			CGImageRelease(screenshot);
			CGImageRelease(hdrScreenshot);

			completionHandler(output, error);
		}];
	};
}

static void LNScreenshotInstall(void)
{
	Class metaclass = object_getClass(NSClassFromString(@"SCScreenshotManager"));
	if(metaclass == nil)
	{
		return;
	}

	{
		SEL sel = NSSelectorFromString(@"captureScreenshotWithFilter:configuration:completionHandler:");
		Method m = class_getInstanceMethod(metaclass, sel);
		if(m != NULL)
		{
			void (*orig)(id, SEL, id, id, id) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(id _self, id filter, id configuration, void (^completionHandler)(id, NSError*)) {
				orig(_self, sel, filter, configuration, LNScreenshotCompletionHandler(filter, configuration, completionHandler));
			}));
		}
	}

	{
		SEL sel = NSSelectorFromString(@"captureScreenshotWithRect:contentFilter:configuration:completionHandler:");
		Method m = class_getInstanceMethod(metaclass, sel);
		if(m != NULL)
		{
			void (*orig)(id, SEL, CGRect, id, id, id) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(id _self, CGRect rect, id filter, id configuration, void (^completionHandler)(id, NSError*)) {
				orig(_self, sel, rect, filter, configuration, LNScreenshotCompletionHandler(filter, configuration, completionHandler));
			}));
		}
	}
}

// A folder's icon can be customized with a symbol (Get Info, or Finder's folder customization), stored in its
// com.apple.icon.folder#S extended attribute and read through the _NSURLIconSymbolNameKey resource key. IconServices
// draws it on the folder's icon, but Finder's sidebar shows the symbol of the folder's type (ISIcon.symbol), which
// ignores the customization: every ordinary folder shows "folder". Show the folder's own symbol instead.
// -[TSidebarItemCell image] calls the icon getter Finder gave the cell, and -updateNameAndIcon sets the result on the
// cell's image view; the cell has no object for its node (a C++ TFENode), so remember the sidebar item the outline
// view's delegate returns the cell for. Sidebar items are proxies: their previewItemURL is a file reference URL to the
// folder, or an x-applefinder-vnode: URL for virtual items (Network, Trash, tags).
static const void* LNFinderSidebarItemKey = &LNFinderSidebarItemKey;

@protocol LNFinderSidebarItemCell <NSObject>

- (void)updateNameAndIcon;

@end

@protocol LNFinderSidebarItem <NSObject>

@property (readonly) NSURL* previewItemURL;

@end

// The sidebar shows outline symbols, but folder customizations often pick filled ones. SFSymbols maps each outline
// symbol to its filled variant (kCoreGlyphsNoFillToFill, and kCoreGlyphsPrivateNoFillToFill for private symbols); no
// filled name comes from two outline names, so the inverted maps give the outline symbol. The fill is not always a
// suffix (folder.badge.gearshape -> folder.fill.badge.gearshape), so the name cannot just be trimmed.
static NSString* LNUnfilledSymbolName(NSString* symbolName)
{
	static NSDictionary<NSString*, NSString*>* fillToNoFill;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		NSMutableDictionary<NSString*, NSString*>* inverted = [NSMutableDictionary new];
		void* handle = dlopen("/System/Library/PrivateFrameworks/SFSymbols.framework/SFSymbols", RTLD_NOW | RTLD_NOLOAD);
		if(handle == NULL)
		{
			handle = dlopen("/System/Library/PrivateFrameworks/SFSymbols.framework/SFSymbols", RTLD_NOW);
		}
		for(NSString* mapName in @[@"kCoreGlyphsNoFillToFill", @"kCoreGlyphsPrivateNoFillToFill"])
		{
			void* address = handle != NULL ? dlsym(handle, mapName.UTF8String) : NULL;
			NSDictionary<NSString*, NSString*>* map = address != NULL ? (__bridge NSDictionary*)*(void**)address : nil;
			if(![map isKindOfClass:NSDictionary.class])
			{
				continue;
			}
			[map enumerateKeysAndObjectsUsingBlock:^(NSString* noFill, NSString* fill, BOOL* stop) {
				inverted[fill] = noFill;
			}];
		}
		fillToNoFill = inverted;
	});

	return fillToNoFill[symbolName] ?: symbolName;
}

static NSImage* LNFinderSidebarCustomFolderImage(NSImage* image, id<LNFinderSidebarItem> item)
{
	// Only where Finder shows a plain folder: special folders, volumes and others keep their own symbol.
	if(![image respondsToSelector:@selector(_symbolName)] || !image._isSymbolImage || ![image._symbolName isEqualToString:@"folder"] ||
	   ![item respondsToSelector:@selector(previewItemURL)])
	{
		return image;
	}

	NSURL* url = item.previewItemURL;
	if(!url.isFileURL)
	{
		return image;
	}

	// The same URL object can come back for each update; read the attribute as it is now.
	[url removeCachedResourceValueForKey:@"_NSURLIconSymbolNameKey"];
	NSString* symbolName = nil;
	if(![url getResourceValue:&symbolName forKey:@"_NSURLIconSymbolNameKey" error:NULL] || ![symbolName isKindOfClass:NSString.class] || symbolName.length == 0)
	{
		return image;
	}

	NSImage* symbolImage = [NSImage imageWithSystemSymbolName:LNUnfilledSymbolName(symbolName) accessibilityDescription:image.accessibilityDescription];
	if(symbolImage == nil)
	{
		symbolImage = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:image.accessibilityDescription];
	}
	if(symbolImage == nil)
	{
		return image;
	}

	// Some symbols (tv, display) default to hierarchical rendering, which shades their inner layer and makes the outline
	// look half filled; the sidebar's configuration names no rendering mode, so ask for monochrome on top of it.
	NSImageSymbolConfiguration* configuration = NSImageSymbolConfiguration.configurationPreferringMonochrome;
	if(image.symbolConfiguration != nil)
	{
		configuration = [image.symbolConfiguration configurationByApplyingConfiguration:configuration];
	}
	symbolImage = [symbolImage imageWithSymbolConfiguration:configuration];
	symbolImage.template = image.isTemplate;

	return symbolImage;
}

static void LNFinderSidebarInstallCustomFolderSymbols(Class controllerClass, Class cellClass)
{
	SEL viewSel = @selector(outlineView:viewForTableColumn:item:);
	SEL imageSel = NSSelectorFromString(@"image");
	SEL updateSel = @selector(updateNameAndIcon);
	Method viewMethod = class_getInstanceMethod(controllerClass, viewSel);
	Method imageMethod = class_getInstanceMethod(cellClass, imageSel);
	if(viewMethod == NULL || imageMethod == NULL || ![cellClass instancesRespondToSelector:updateSel])
	{
		return;
	}

	NSView* (*origView)(id, SEL, NSOutlineView*, NSTableColumn*, id) = (void*)method_getImplementation(viewMethod);
	method_setImplementation(viewMethod, imp_implementationWithBlock(^NSView*(id _self, NSOutlineView* outlineView, NSTableColumn* tableColumn, id item) {
		NSView* view = origView(_self, viewSel, outlineView, tableColumn, item);
		if([view isKindOfClass:cellClass])
		{
			// The cell already has its icon, from its previous item if it was reused; update it for this one.
			objc_setAssociatedObject(view, LNFinderSidebarItemKey, item, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
			[(NSView<LNFinderSidebarItemCell>*)view updateNameAndIcon];
		}

		return view;
	}));

	NSImage* (*origImage)(id, SEL) = (void*)method_getImplementation(imageMethod);
	method_setImplementation(imageMethod, imp_implementationWithBlock(^NSImage*(NSView* _self) {
		return LNFinderSidebarCustomFolderImage(origImage(_self, imageSel), objc_getAssociatedObject(_self, LNFinderSidebarItemKey));
	}));
}

// An open/save panel shows FinderKit's copy of Finder's sidebar, FI_TSidebarViewController and FI_TSidebarItemCell,
// with the same structure and the same symbol lookup. The panel service (com.apple.appkit.xpc.openAndSavePanelService)
// links FinderKit, so its classes exist already. An app's in-process panel (NSUseRemoteSavePanel disabled) loads
// FinderKit only when it first builds a panel's browser, in -[NSLocalSavePanel _makeFinderKitView], so install the
// sidebar hooks after that returns. Either way, once.
static void LNSavePanelInstallCustomFolderSymbolsOnce(void)
{
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		LNFinderSidebarInstallCustomFolderSymbols(NSClassFromString(@"FI_TSidebarViewController"), NSClassFromString(@"FI_TSidebarItemCell"));
	});
}

static void LNSavePanelInstallCustomFolderSymbols(void)
{
	if(NSClassFromString(@"FI_TSidebarItemCell") != nil)
	{
		LNSavePanelInstallCustomFolderSymbolsOnce();
		return;
	}

	Class cls = NSClassFromString(@"NSLocalSavePanel");
	SEL sel = NSSelectorFromString(@"_makeFinderKitView");
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL)
	{
		return;
	}

	id (*orig)(id, SEL) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^id(id _self) {
		id rv = orig(_self, sel);
		LNSavePanelInstallCustomFolderSymbolsOnce();

		return rv;
	}));
}

// When Finder's list view groups its items, it hides the first group's header row and shows the group's title in the
// column header instead: -[TListViewController reconcileFirstGroupDividerVisibility] hides row 0 with
// -hideRowsAtIndexes:withAnimation:. A drag replaces the table's hidden rows, ignoring the ones the app hid: NSTableRowData
// sets them to the dragged rows (or to none) as the drag begins, and clears them as it ends. The header row then appears
// as soon as a drag starts, pushing every row down, and stays. Those NSTableRowData methods are direct, so hook the
// NSTableView methods that call them, and have the list's controller hide the row again after each. Open/save panels
// show FinderKit's copy of the list (FI_TListViewController), with the same method, so check any table's delegate.
@protocol LNFinderListViewController <NSObject>

- (void)reconcileFirstGroupDividerVisibility;

@end

static void LNFinderListReconcileFirstGroupRow(NSTableView* tableView)
{
	id<LNFinderListViewController> delegate = (id)tableView.delegate;
	if([delegate respondsToSelector:@selector(reconcileFirstGroupDividerVisibility)])
	{
		[delegate reconcileFirstGroupDividerVisibility];
	}
}

static void LNFinderListInstallKeepFirstGroupRowHidden(void)
{
	Class cls = NSTableView.class;

	// The drag begins (-[NSTableRowData draggingBeginWithRowIndexes:startRow:]).
	{
		SEL sel = NSSelectorFromString(@"_beginGapFeedbackDragIfNeededForRows:startRow:");
		Method m = class_getInstanceMethod(cls, sel);
		if(m != NULL)
		{
			void (*orig)(id, SEL, NSIndexSet*, NSInteger) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(NSTableView* _self, NSIndexSet* rows, NSInteger startRow) {
				orig(_self, sel, rows, startRow);
				LNFinderListReconcileFirstGroupRow(_self);
			}));
		}
	}

	// The drag ends (-[NSTableRowData draggingSessionEndedAtPoint:operation:]).
	{
		SEL sel = @selector(draggingSession:endedAtPoint:operation:);
		Method m = class_getInstanceMethod(cls, sel);
		if(m != NULL)
		{
			void (*orig)(id, SEL, NSDraggingSession*, NSPoint, NSDragOperation) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(NSTableView* _self, NSDraggingSession* session, NSPoint screenPoint, NSDragOperation operation) {
				orig(_self, sel, session, screenPoint, operation);
				LNFinderListReconcileFirstGroupRow(_self);
			}));
		}
	}
}

// Opening a certificate file (Finder double-click, open, Quick Look's "Open with Keychain Access") hands it to Keychain
// Access, which imports it: -[KeychainApp application:openFiles:] keeps the paths and, once launched, passes them to
// -[KeychainApp processPassedInFiles:]; on launch, the kept paths go there too. Show each certificate in a window of its
// own instead, with Quick Look's preview (QLPreviewView) and an Install button that passes the file on as before. Other
// files (keychains, PKCS #12 archives) go on directly. Keychain Access doesn't link Quartz, so load it here, and only
// here, rather than linking it into every process.
@protocol LNQuickLookPreviewView <NSObject>

- (instancetype)initWithFrame:(NSRect)frame style:(NSInteger)style;

@property (strong) id previewItem;

- (void)close;

@end

@interface LNCertificateWindowController : NSWindowController <NSWindowDelegate>

@property (nonatomic, readonly) NSString* path;

@end

static NSMutableArray<LNCertificateWindowController*>* LNKeychainAccessCertificateWindowControllers;
static Class LNKeychainAccessPreviewViewClass;
static void (^LNKeychainAccessInstallFile)(NSString* path);

@implementation LNCertificateWindowController
{
	NSView<LNQuickLookPreviewView>* _previewView;
}

- (instancetype)initWithPath:(NSString*)path
{
	NSURL* url = [NSURL fileURLWithPath:path];

	// The size Security.qlgenerator asks for (QLPreviewWidth, QLPreviewHeight).
	NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 800) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:YES];
	window.releasedWhenClosed = NO;
	window.title = url.lastPathComponent;
	window.representedURL = url;

	self = [super initWithWindow:window];
	if(self)
	{
		_path = path.copy;
		window.delegate = self;

		_previewView = [[LNKeychainAccessPreviewViewClass alloc] initWithFrame:NSZeroRect style:0];
		_previewView.translatesAutoresizingMaskIntoConstraints = NO;
		_previewView.previewItem = url;

		NSButton* installButton = [NSButton buttonWithTitle:@"Install" target:self action:@selector(install:)];
		installButton.translatesAutoresizingMaskIntoConstraints = NO;

		NSView* contentView = window.contentView;
		[contentView addSubview:_previewView];
		[contentView addSubview:installButton];

		[NSLayoutConstraint activateConstraints:@[
			[_previewView.topAnchor constraintEqualToAnchor:contentView.topAnchor],
			[_previewView.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor],
			[_previewView.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor],
			[installButton.topAnchor constraintEqualToAnchor:_previewView.bottomAnchor constant:12],
			[installButton.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-20],
			[installButton.bottomAnchor constraintEqualToAnchor:contentView.bottomAnchor constant:-12],
		]];
	}

	return self;
}

- (void)install:(id)sender
{
	LNKeychainAccessInstallFile(self.path);
}

- (void)windowWillClose:(NSNotification*)notification
{
	[_previewView close];
	[LNKeychainAccessCertificateWindowControllers removeObject:self];
}

@end

static BOOL LNKeychainAccessIsCertificate(NSURL* url)
{
	UTType* type = nil;
	[url getResourceValue:&type forKey:NSURLContentTypeKey error:NULL];

	return [type conformsToType:[UTType typeWithIdentifier:@"public.x509-certificate"]] ||
	[type conformsToType:[UTType typeWithIdentifier:@"public.x509-printable-encoded-archive"]];
}

static void LNKeychainAccessInstallPreviewCertificates(void)
{
	Class cls = NSClassFromString(@"KeychainApp");
	SEL sel = NSSelectorFromString(@"processPassedInFiles:");
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL || dlopen("/System/Library/Frameworks/Quartz.framework/Quartz", RTLD_LAZY) == NULL)
	{
		return;
	}

	LNKeychainAccessPreviewViewClass = NSClassFromString(@"QLPreviewView");
	if(LNKeychainAccessPreviewViewClass == nil)
	{
		return;
	}

	LNKeychainAccessCertificateWindowControllers = [NSMutableArray new];

	void (*orig)(id, SEL, NSArray<NSString*>*) = (void*)method_getImplementation(m);
	LNKeychainAccessInstallFile = ^(NSString* path) {
		orig(NSApp, sel, @[path]);
	};

	__block NSPoint cascadePoint = NSZeroPoint;
	method_setImplementation(m, imp_implementationWithBlock(^(NSApplication* _self, NSArray<NSString*>* files) {
		NSMutableArray<NSString*>* certificates = [NSMutableArray new];
		NSMutableArray<NSString*>* others = [NSMutableArray new];
		for(NSString* file in files)
		{
			if(LNKeychainAccessIsCertificate([NSURL fileURLWithPath:file]))
			{
				[certificates addObject:file];
			}
			else
			{
				[others addObject:file];
			}
		}

		if(others.count > 0 || certificates.count == 0)
		{
			orig(_self, sel, others);
		}

		if(certificates.count == 0)
		{
			return;
		}

		// On launch, the paths come before the main window is ordered in, which would cover the windows.
		dispatch_async(dispatch_get_main_queue(), ^{
			[_self activate];

			for(NSString* path in certificates)
			{
				LNCertificateWindowController* controller = nil;
				for(LNCertificateWindowController* existing in LNKeychainAccessCertificateWindowControllers)
				{
					if([existing.path isEqualToString:path])
					{
						controller = existing;
						break;
					}
				}

				if(controller == nil)
				{
					controller = [[LNCertificateWindowController alloc] initWithPath:path];
					// The first window is centered; the others cascade from it.
					if(LNKeychainAccessCertificateWindowControllers.count == 0)
					{
						[controller.window center];
						cascadePoint = NSMakePoint(NSMinX(controller.window.frame), NSMaxY(controller.window.frame));
					}
					cascadePoint = [controller.window cascadeTopLeftFromPoint:cascadePoint];
					[LNKeychainAccessCertificateWindowControllers addObject:controller];
				}

				[controller showWindow:nil];
			}
		});
	}));
}

// Keychain Access authenticates the user before it opens its main window: it evaluates LAPolicyDeviceOwnerAuthentication
// through -[LAContext evaluatePolicy:options:reply:], passing the reason "Keychain Access is trying to access information
// saved in your keychains.", and quits if it fails. Approve that one evaluation, so the window opens without a password
// or Touch ID. Scope it to that reason (carried as a value in the options dictionary), so any other evaluation the app
// makes, such as revealing a saved password, still authenticates.
static NSString* const LNKeychainAccessOpenReason = @"Keychain Access is trying to access information saved in your keychains.";

static void LNKeychainAccessDropOpenAuthentication(void)
{
	Class cls = NSClassFromString(@"LAContext");
	SEL sel = @selector(evaluatePolicy:options:reply:);
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL)
	{
		return;
	}

	void (*orig)(id, SEL, NSInteger, NSDictionary*, void (^)(BOOL, NSError*)) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^(id _self, NSInteger policy, NSDictionary* options, void (^reply)(BOOL, NSError*)) {
		if([options.allValues containsObject:LNKeychainAccessOpenReason])
		{
			if(reply != nil)
			{
				reply(YES, nil);
			}

			return;
		}

		orig(_self, sel, policy, options, reply);
	}));
}

// Tints the menu bar of every screen while the Mac runs on a low battery: amber at 15% or less, red under 7%. Each screen
// gets a borderless window just below the menu bar's level, so the menu bar draws over it; on AC power, or above the
// thresholds, the windows are closed. The window server picks light or dark menu bar items from the desktop picture,
// not from these windows, so both colors are dark enough for light items, and still read with dark ones.
static const NSInteger LNBatteryMenuBarAmberPercent = 15;
static const NSInteger LNBatteryMenuBarRedPercent = 7;

// AppKit moves windows out of the menu bar's area when they are ordered in or moved; keep these where they are put.
@interface LNBatteryMenuBarWindow : NSWindow @end
@implementation LNBatteryMenuBarWindow

- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen*)screen
{
	return frameRect;
}

@end

static NSMutableArray<NSWindow*>* LNBatteryMenuBarWindows;

static NSColor* LNBatteryMenuBarColor(void)
{
	CFTypeRef info = IOPSCopyPowerSourcesInfo();
	if(info == NULL)
	{
		return nil;
	}

	NSColor* color = nil;
	NSArray* sources = CFBridgingRelease(IOPSCopyPowerSourcesList(info));
	for(id source in sources)
	{
		NSDictionary* description = (__bridge NSDictionary*)IOPSGetPowerSourceDescription(info, (__bridge CFTypeRef)source);
		if(![description[@kIOPSTypeKey] isEqualToString:@kIOPSInternalBatteryType] ||
		   ![description[@kIOPSPowerSourceStateKey] isEqualToString:@kIOPSBatteryPowerValue])
		{
			continue;
		}

		NSInteger current = [description[@kIOPSCurrentCapacityKey] integerValue];
		NSInteger max = [description[@kIOPSMaxCapacityKey] integerValue];
		if(max <= 0)
		{
			continue;
		}

		NSInteger percent = current * 100 / max;
		if(percent < LNBatteryMenuBarRedPercent)
		{
			color = NSColor.systemRedColor;
		}
		else if(percent <= LNBatteryMenuBarAmberPercent)
		{
			color = [NSColor colorWithSRGBRed:0.78 green:0.45 blue:0.0 alpha:1.0];
		}
		break;
	}

	CFRelease(info);
	return color;
}

// The menu bar's area of a screen. With the menu bar shown, it is what the visible frame leaves out at the top; with
// it hidden automatically, the visible frame reaches the top, so use the notch's height, or the status bar's.
static NSRect LNBatteryMenuBarFrame(NSScreen* screen)
{
	NSRect frame = screen.frame;
	CGFloat height = NSMaxY(frame) - NSMaxY(screen.visibleFrame);
	if(height <= 0.0)
	{
		height = MAX(screen.safeAreaInsets.top, NSStatusBar.systemStatusBar.thickness);
	}

	return NSMakeRect(NSMinX(frame), NSMaxY(frame) - height, NSWidth(frame), height);
}

static void LNBatteryMenuBarUpdate(void)
{
	NSColor* color = LNBatteryMenuBarColor();
	NSArray<NSScreen*>* screens = color != nil ? NSScreen.screens : @[];

	while(LNBatteryMenuBarWindows.count > screens.count)
	{
		[LNBatteryMenuBarWindows.lastObject close];
		[LNBatteryMenuBarWindows removeLastObject];
	}

	[screens enumerateObjectsUsingBlock:^(NSScreen* screen, NSUInteger idx, BOOL* stop) {
		NSRect frame = LNBatteryMenuBarFrame(screen);
		NSWindow* window;
		if(idx < LNBatteryMenuBarWindows.count)
		{
			window = LNBatteryMenuBarWindows[idx];
			[window setFrame:frame display:NO];
		}
		else
		{
			window = [[LNBatteryMenuBarWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
			window.releasedWhenClosed = NO;
			window.ignoresMouseEvents = YES;
			window.hasShadow = NO;
			window.opaque = YES;
			window.animationBehavior = NSWindowAnimationBehaviorNone;
			window.excludedFromWindowsMenu = YES;
			window.level = NSMainMenuWindowLevel - 1;
			window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
			[LNBatteryMenuBarWindows addObject:window];
		}

		window.backgroundColor = color;
		[window orderFrontRegardless];
	}];
}

static void LNBatteryMenuBarPowerSourcesChanged(void* context)
{
	LNBatteryMenuBarUpdate();
}

static void LNBatteryMenuBarInstall(void)
{
	LNBatteryMenuBarWindows = [NSMutableArray new];

	// Windows need the app's connection to the window server, so start once the app has finished launching.
	__block id launchObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
		[NSNotificationCenter.defaultCenter removeObserver:launchObserver];
		launchObserver = nil;

		// Posted on every change to a power source: its charge, and plugging in or unplugging.
		CFRunLoopSourceRef source = IOPSNotificationCreateRunLoopSource(LNBatteryMenuBarPowerSourcesChanged, NULL);
		if(source != NULL)
		{
			CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
			CFRelease(source);
		}

		// Screens connecting, disconnecting or changing size, and the menu bar's height changing.
		[NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
			LNBatteryMenuBarUpdate();
		}];

		LNBatteryMenuBarUpdate();
	}];
}

void NSMenuItemSetHiddenFromRep(NSMenu* menu)
{
	for(NSMenuItem* item in menu.itemArray)
	{
		if(item.isSeparatorItem && item.isHiddenInRepresentation)
		{
			item.hidden = YES;
		}
		
		if(item.submenu != nil)
		{
			NSMenuItemSetHiddenFromRep(item.submenu);
		}
	}
}

// With AMFI off (amfi_get_out_of_my_way=1), the kernel does not populate the
// team identifier or the developer_id validation category for third-party
// binaries. Xcode's IDEIntelligenceFoundation reads those kernel values via
// ASBBinaryIdentity and compares them in NSTask.signingIdentityMatches(_:);
// the mismatch surfaces as AgentSupervisorEvent.LaunchError.signingIdentityMismatch
// and Xcode reports it as "trustValidationError", refusing to launch the
// (genuinely Anthropic-signed) claude agent. Force that one comparison to true.
//
// Swift extension method on NSTask, so it has no ObjC selector to swizzle; patch
// the function prologue to `mov w0, #1; ret` instead, which covers every caller.
//
// Resolve it by scanning the image symbol table for the human-readable name
// fragment "signingIdentityMatches" rather than a hard-coded mangled string or
// offset: that fragment survives Swift signature-mangling drift across Xcode
// updates, so only a literal method rename breaks this (and it fails closed —
// no patch means the agent simply does not launch, as before).
#define LN_TRUST_NAME_FRAGMENT "signingIdentityMatches"

static void LNPatchReturnTrue(void* signedFn)
{
	if(signedFn == NULL)
	{
		return;
	}

	void* fn = ptrauth_strip(signedFn, ptrauth_key_function_pointer);

#if defined(__arm64__)
	// mov w0, #1 ; ret
	const uint8_t patch[] = { 0x20, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6 };
#elif defined(__x86_64__)
	// mov eax, 1 ; ret   (only reached if an x86_64 Xcode ever loads this slice)
	const uint8_t patch[] = { 0xb8, 0x01, 0x00, 0x00, 0x00, 0xc3 };
#else
	#error "Unsupported architecture for trust-check patch"
#endif

	uintptr_t addr = (uintptr_t)fn;
	uintptr_t page = addr & ~((uintptr_t)PAGE_SIZE - 1);
	mach_vm_size_t span = (addr + sizeof(patch)) - page;

	if(vm_protect(mach_task_self(), page, span, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
	{
		os_log_error(OS_LOG_DEFAULT, "Extensions: could not make trust check writable");
		return;
	}

	memcpy(fn, patch, sizeof(patch));

	vm_protect(mach_task_self(), page, span, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
	sys_icache_invalidate(fn, sizeof(patch));

	os_log(OS_LOG_DEFAULT, "Extensions: patched agent trust check");
}

// Walk the image's symbol table and return the address of the defined function
// whose (mangled) name contains the fragment. Thunks and partial applies also
// contain it, so prefer the shortest matching name: the base function symbol is
// shorter than the wrappers that reference it.
static void* LNFindFunctionContaining(const struct mach_header* mh, intptr_t slide, const char* fragment)
{
	const struct mach_header_64* header = (const struct mach_header_64*)mh;
	if(header->magic != MH_MAGIC_64)
	{
		return NULL;
	}

	const struct symtab_command* symtab = NULL;
	uintptr_t linkeditBase = 0;
	BOOL haveLinkedit = NO;

	const struct load_command* lc = (const struct load_command*)((const uint8_t*)header + sizeof(struct mach_header_64));
	for(uint32_t i = 0; i < header->ncmds; i++)
	{
		if(lc->cmd == LC_SEGMENT_64)
		{
			const struct segment_command_64* seg = (const struct segment_command_64*)lc;
			if(strcmp(seg->segname, SEG_LINKEDIT) == 0)
			{
				linkeditBase = (uintptr_t)slide + seg->vmaddr - seg->fileoff;
				haveLinkedit = YES;
			}
		}
		else if(lc->cmd == LC_SYMTAB)
		{
			symtab = (const struct symtab_command*)lc;
		}
		lc = (const struct load_command*)((const uint8_t*)lc + lc->cmdsize);
	}

	if(symtab == NULL || !haveLinkedit)
	{
		return NULL;
	}

	const struct nlist_64* symbols = (const struct nlist_64*)(linkeditBase + symtab->symoff);
	const char* strings = (const char*)(linkeditBase + symtab->stroff);

	void* best = NULL;
	size_t bestLength = SIZE_MAX;

	for(uint32_t i = 0; i < symtab->nsyms; i++)
	{
		if((symbols[i].n_type & N_TYPE) != N_SECT || symbols[i].n_value == 0)
		{
			continue;
		}

		uint32_t strx = symbols[i].n_un.n_strx;
		if(strx == 0 || strx >= symtab->strsize)
		{
			continue;
		}

		const char* name = strings + strx;
		if(strstr(name, fragment) == NULL)
		{
			continue;
		}

		size_t length = strlen(name);
		if(length < bestLength)
		{
			bestLength = length;
			best = (void*)((uintptr_t)slide + symbols[i].n_value);
		}
	}

	return best;
}

static void LNClaudeTrustAddImage(const struct mach_header* mh, intptr_t slide)
{
	Dl_info info;
	if(dladdr(mh, &info) == 0 || info.dli_fname == NULL)
	{
		return;
	}

	if(strstr(info.dli_fname, "IDEIntelligenceFoundation") == NULL)
	{
		return;
	}

	void* fn = LNFindFunctionContaining(mh, slide, LN_TRUST_NAME_FRAGMENT);
	if(fn == NULL)
	{
		os_log_error(OS_LOG_DEFAULT, "Extensions: agent trust check symbol not found");
		return;
	}

	LNPatchReturnTrue(fn);
}

__attribute__((constructor))
static void __start(void)
{
	{
		NSString* processName = NSProcessInfo.processInfo.processName;
		if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.dt.Xcode"] ||
		   [processName isEqualToString:@"agentfileaccesssupervisor"])
		{
			// Fires for already-loaded images and every future one, so it catches
			// IDEIntelligenceFoundation whenever Xcode loads the plug-in.
			_dyld_register_func_for_add_image(LNClaudeTrustAddImage);
		}
	}

//	{
//		Class cls = NSView.class;
//		SEL sel = @selector(_addInteraction:);
//		Method m = class_getInstanceMethod(cls, sel);
//		void (*orig)(id, SEL, id) = (void*)method_getImplementation(m);
//		method_setImplementation(m, imp_implementationWithBlock(^(NSView* _self, id interaction) {
//			if([NSStringFromClass(_self.class) containsString:@"NSScrollPocket"])
//			{
//				return;
//			}
//			orig(_self, sel, interaction);
//		}));
//	}
	
//	{
//		Class cls = NSClassFromString(@"NSCocoaMenuImpl");
//		SEL sel = NSSelectorFromString(@"viewWillAppear");
//		Method m = class_getInstanceMethod(cls, sel);
//		void (*orig)(id, SEL) = (void*)method_getImplementation(m);
//		method_setImplementation(m, imp_implementationWithBlock(^(NSView* self) {
//			orig(self, sel);
//			
//			NSMenu* menu = self.menu;
//			NSMenuItemSetHiddenFromRep(menu);
//		}));
//	}

	// Safari's favicon provider caches one NSImage per favicon file
	// (-[WBSFaviconProviderPersistenceController _imageFromURL:]) and hands that same
	// instance to every request, then sets its size to the request's icon size
	// (-[WBSFaviconProvider _getIconForRequest:withCompletionHandler:]). The Bookmarks
	// menu requests 16x16 icons, but the address bar's completion list requests 26x26
	// for the same sites, resizing the images the menu items already hold. After typing
	// in the address bar, matching bookmarks show large icons in the menu.
	// Hand each request its own copy, so setting its size doesn't affect the others.
	{
		Class cls = NSClassFromString(@"WBSFaviconProviderPersistenceController");
		SEL sel = NSSelectorFromString(@"_imageFromURL:");
		Method m = class_getInstanceMethod(cls, sel);
		if(m != NULL)
		{
			NSImage* (*orig)(id, SEL, NSURL*) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(id _self, NSURL* url) {
				return [orig(_self, sel, url) copy];
			}));
		}
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.Safari"])
	{
		Class cls = NSClassFromString(@"NSToolbarPlatterView");
		if(cls != nil &&
		   [cls instancesRespondToSelector:@selector(targetFrame)] &&
		   [cls instancesRespondToSelector:@selector(contentView)])
		{
			// NSPoint and NSSize have the same layout, so one override shape covers both.
			LNToolbarPlatterAddFrameOverride(cls, @selector(setFrameOrigin:));
			LNToolbarPlatterAddFrameOverride(cls, @selector(setFrameSize:));

			// The items are laid out for the new target frame before the platter's frame
			// starts moving, so align as soon as the target changes, too.
			SEL sel = @selector(setTargetFrame:);
			Method m = class_getInstanceMethod(cls, sel);
			if(m != NULL)
			{
				void (*orig)(id, SEL, NSRect) = (void*)method_getImplementation(m);
				method_setImplementation(m, imp_implementationWithBlock(^(NSView<LNToolbarPlatterView>* _self, NSRect targetFrame) {
					orig(_self, sel, targetFrame);
					LNToolbarPlatterAlignContent(_self);
				}));
			}
		}
	}

	// Finder sets a represented URL on its browser windows (for the proxy icon), and
	// the title layout then adds the document-title chevron (NSDocumentAutosaveButton).
	// Its popover needs the window controller's document, which Finder windows don't
	// have, so clicking it does nothing. Don't add the chevron to document-less windows.
	// Finder only: in document apps, this can run before the window controller has its
	// document, and the chevron would be dropped.
	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.finder"])
	{
		Class cls = NSClassFromString(@"NSToolbarPrimaryTitleContainerView");
		SEL sel = NSSelectorFromString(@"_configureForShowingAutosave:nonModalError:");
		Method m = class_getInstanceMethod(cls, sel);
		if(m != NULL && [cls instancesRespondToSelector:@selector(representedWindow)])
		{
			void (*orig)(id, SEL, BOOL, id) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(NSView<LNToolbarPrimaryTitleContainerView>* _self, BOOL showAutosave, id nonModalError) {
				NSWindow* window = _self.representedWindow;
				if(window.windowController.document == nil)
				{
					showAutosave = NO;
				}

				orig(_self, sel, showAutosave, nonModalError);
			}));
		}

		LNFinderSidebarInstallCustomFolderSymbols(NSClassFromString(@"TSidebarViewController"), NSClassFromString(@"TSidebarItemCell"));
	}

	LNSavePanelInstallCustomFolderSymbols();

	LNFinderListInstallKeepFirstGroupRowHidden();

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.Terminal"])
	{
		LNTerminalInstallKeepWindowFrame();
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.keychainaccess"])
	{
		LNKeychainAccessDropOpenAuthentication();
		LNKeychainAccessInstallPreviewCertificates();
	}

	if([NSProcessInfo.processInfo.processName isEqualToString:@"screencapture"])
	{
		LNScreenshotInstall();
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.controlcenter"])
	{
		LNBatteryMenuBarInstall();
	}

//	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.controlcenter"])
//	{
//		LNGlassPanelInstall(NSClassFromString(@"ControlCenterApp.ModuleWindow"), LNControlCenterUpdateGlassPanel);
//	}
//
//	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.notificationcenterui"])
//	{
//
//		LNGlassPanelInstall(NSClassFromString(@"NotificationCenterApp.NotificationCenterWindow"), LNNotificationCenterUpdateGlassPanel);
//		LNNotificationCenterInstallTracking();
//	}

	// Long-pressing the input source shortcut (e.g. Option-Space) shows the switcher HUD. Releasing the modifier
	// commits the HUD's selection and hides the HUD, but switching the input source then posts a flags-changed event
	// with keyCode 0 and no window. With the HUD hidden, the app delegate treats it as the end of a quick press
	// (-fakeCommandSpace) and switches back to the most recent other source, undoing the selection. A real modifier
	// release always has the modifier's key code, so drop these events.
	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.TextInputSwitcher"])
	{
		Class cls = NSClassFromString(@"IMSwitcherApplicationDelegate");
		SEL sel = @selector(flagsChanged:);
		Method m = class_getInstanceMethod(cls, sel);
		if(m != NULL)
		{
			void (*orig)(id, SEL, NSEvent*) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(id _self, NSEvent* event) {
				if(event.type == NSEventTypeFlagsChanged && event.keyCode == 0)
				{
					return;
				}

				orig(_self, sel, event);
			}));
		}
	}

	if([NSProcessInfo.processInfo.processName hasPrefix:@"Adobe Photoshop"])
	{
		Class cls = NSMenuItem.class;
		Method m = class_getInstanceMethod(cls, @selector(setView:));
		void (*orig)(id, SEL, id) = (void*)method_getImplementation(m);
		method_setImplementation(m, imp_implementationWithBlock(^(NSMenuItem* _self, NSView* view) {
			if([NSStringFromClass(view.class) containsString:@"PSCocoaMenuItemView"])
			{
				return;
			}

			orig(_self, @selector(setView:), view);
		}));
	}
	
	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.UserNotificationCenter"])
	{
		{
			Class cls = NSClassFromString(@"UNCUserNotificationAlert");
			SEL sel = NSSelectorFromString(@"show:");
			Method m = class_getInstanceMethod(cls, sel);
			void (*orig)(NSObject*, SEL, NSObject*) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(NSAlert* self, __kindof NSApplication* application) {
//				if([self.messageText containsString:@"Photo Library"])
//				{
//					NSURL* url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.LeoNatan.PhotosApp"];
//					if(url != nil)
//					{
//						NSImage* icon = [NSWorkspace.sharedWorkspace iconForFile:url.path];
//						self.icon = icon;
//					}
//					
//					NSButton* button = self.buttons.firstObject;
//					button.hasDestructiveAction = YES;
//					
//					[application alert:self defaultAction:self.buttons.firstObject];
//					
//					return;
//				}
				orig(self, sel, application);
				
				dispatch_async(dispatch_get_main_queue(), ^{
					[self.window makeKeyAndOrderFront:nil];
				});
			}));
		}
	}
}
