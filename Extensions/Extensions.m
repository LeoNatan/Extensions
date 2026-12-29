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
#import <mach-o/getsect.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <libkern/OSCacheControl.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <Security/Security.h>
#import "LNCertificates.h"


@interface NSImage ()

- (BOOL)_isSymbolImage;
- (NSString*)_symbolName;

@end

@interface NSApplication ()

- (void) alert:(id)arg1 defaultAction:(id)arg2;
- (void) alert:(id)arg1 otherAction:(id)arg2;
- (void) alert:(id)arg1 alternateAction:(id)arg2;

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

// At launch, Safari checks the code signature of every app extension: the extension
// (-[NSExtension(SafariServicesExtras) sf_untrustedCodeSigningDictionaryFromCodeRef:enforcingCodeSigningRequirement:skipValidityCheck:failedCodeSigningRequirements:])
// and, once per extension, its whole containing app (-[NSExtension(SafariServicesExtras) sf_containingAppIsValidAppBundle]),
// with nested code. That hashes every file of every bundle, on every launch: an app with 17 content blockers is hashed
// 17 times. With a few ad blockers and password managers installed, that is about 2 GB read and 1.3–1.6 s before the
// first window. For these calls only, keep checking the signature, the requirement (signing certificate and
// identifier) and revocation, but skip hashing the executable, resources and nested code. The kernel still checks an
// extension's executable pages when it runs.
static BOOL LNSafariLightCodeSignatureChecks;
static const char* const LNSafariServicesPath = "/System/Library/Frameworks/SafariServices.framework/Versions/A/SafariServices";

static SecCSFlags LNSafariCodeSignatureCheckFlags(SecCSFlags flags, void* caller)
{
	Dl_info info;
	if(!LNSafariLightCodeSignatureChecks || dladdr(caller, &info) == 0 || info.dli_fname == NULL || strcmp(info.dli_fname, LNSafariServicesPath) != 0)
	{
		return flags;
	}

	return (flags & ~kSecCSCheckNestedCode) | kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources;
}

static OSStatus LNSafariStaticCodeCheckValidity(SecStaticCodeRef code, SecCSFlags flags, SecRequirementRef requirement)
{
	return SecStaticCodeCheckValidity(code, LNSafariCodeSignatureCheckFlags(flags, __builtin_return_address(0)), requirement);
}

static OSStatus LNSafariStaticCodeCheckValidityWithErrors(SecStaticCodeRef code, SecCSFlags flags, SecRequirementRef requirement, CFErrorRef* errors)
{
	return SecStaticCodeCheckValidityWithErrors(code, LNSafariCodeSignatureCheckFlags(flags, __builtin_return_address(0)), requirement, errors);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
	const void* replacement;
	const void* replacee;
} LNSafariStaticCodeCheckValidityInterpose[] = {
	{ (const void*)LNSafariStaticCodeCheckValidity, (const void*)SecStaticCodeCheckValidity },
	{ (const void*)LNSafariStaticCodeCheckValidityWithErrors, (const void*)SecStaticCodeCheckValidityWithErrors },
};

// IconServices ignores an icon file whose resolved path is outside the bundle that names it ("Icon resource escapes the
// bundle"), and IFBundle, which restricts resources to the bundle, returns no URL for it; both check with
// -[NSURL _IF_isContainedInDirectory:]. The icons in CoreTypes' MobileDevices.bundle (iPhone, iPad, Apple TV, Apple
// Watch, ...) are symlinks to the same paths under /System/Library/Templates/Data, so every device type gets the blank
// document icon. The check keeps a bundle from naming files elsewhere on disk as its icons; count a file in
// CoreTypes.bundle as contained when it resolves to its own path under /System/Library/Templates/Data, which, like
// CoreTypes.bundle, is on the sealed system volume.
static void LNIconServicesInstallCoreTypesTemplateResources(void)
{
	SEL sel = NSSelectorFromString(@"_IF_isContainedInDirectory:");
	Method m = class_getInstanceMethod(NSURL.class, sel);
	if(m == NULL)
	{
		return;
	}

	NSString* coreTypesPath = @"/System/Library/CoreServices/CoreTypes.bundle/";
	NSString* templatesPath = @"/System/Library/Templates/Data";
	BOOL (*orig)(id, SEL, NSURL*) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^BOOL(NSURL* _self, NSURL* directory) {
		if(orig(_self, sel, directory))
		{
			return YES;
		}

		if(!_self.isFileURL || !directory.isFileURL || ![[directory.path stringByAppendingString:@"/"] hasPrefix:coreTypesPath])
		{
			return NO;
		}

		NSString* path = _self.URLByStandardizingPath.path;
		NSString* resolvedPath = _self.URLByResolvingSymlinksInPath.path;
		return [path hasPrefix:coreTypesPath] && [resolvedPath isEqualToString:[templatesPath stringByAppendingString:path]];
	}));
}

// Finder's sidebar shows a server with the symbol of the model it announces over Bonjour (_device-info._tcp), which
// DesktopServicesPriv gets from -[ISTypeIcon symbol]. Synology and other NAS systems announce themselves as "Xserve".
// CoreTypes has only the old sidebar image for Xserve (SidebarXserve.icns), without a symbol name, so there's no symbol
// and Finder shows a document. SF Symbols still has Xserve symbols; use xserve.raid for the rack-mounted Mac types.
@protocol LNIconServicesTypeIcon <NSObject>

@property (readonly) NSString* type;

@end

@protocol LNIconServicesSymbol <NSObject>

- (instancetype)initWithSymbolName:(NSString*)symbolName bundleURL:(NSURL*)bundleURL;

@end

static void LNIconServicesInstallXserveSymbol(void)
{
	Class iconClass = NSClassFromString(@"ISTypeIcon");
	Class symbolClass = NSClassFromString(@"ISSymbol");
	SEL sel = NSSelectorFromString(@"symbol");
	Method m = class_getInstanceMethod(iconClass, sel);
	if(m == NULL || ![iconClass instancesRespondToSelector:@selector(type)] || ![symbolClass instancesRespondToSelector:@selector(initWithSymbolName:bundleURL:)])
	{
		return;
	}

	id (*orig)(id, SEL) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^id(id<LNIconServicesTypeIcon> _self) {
		id symbol = orig(_self, sel);
		if(symbol != nil)
		{
			return symbol;
		}

		NSString* type = _self.type;
		if(![type hasPrefix:@"com.apple.xserve"] && ![type isEqualToString:@"com.apple.mac.rackmount"])
		{
			return nil;
		}

		return [(id<LNIconServicesSymbol>)[symbolClass alloc] initWithSymbolName:@"xserve.raid" bundleURL:nil];
	}));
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

// Terminal sets each window's content resize increments to its character cell, so that dragging an edge resizes by
// whole rows and columns. Every other resize gets rounded too: filling the screen (a title bar double-click, the green
// button) and tiling keep the content size a whole number of cells away from where it started, rounding past the
// screen's edges, so the window lands at a size that depends on its starting size. Don't set the increments; the grid
// follows the window as in any live resize, as it does when the window keeps its frame for the find bar or tab bar.
static void LNTerminalInstallNoResizeIncrements(void)
{
	Class windowClass = NSClassFromString(@"TTWindow");
	SEL sel = @selector(setContentResizeIncrements:);
	Method m = class_getInstanceMethod(NSWindow.class, sel);
	if(windowClass == nil || m == NULL)
	{
		return;
	}

	class_addMethod(windowClass, sel, imp_implementationWithBlock(^(NSWindow* _self, NSSize increments) {}), method_getTypeEncoding(m));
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

// System Settings' Privacy & Security extension builds its list from TCCServiceList.plist. An entry is either the name of
// a custom service class, or a description of a generic service: an app list with switches, + and −. macOS 27.4 replaced
// Accessibility's generic entry with two classes: TCCServiceAccessibility ("System & App Protection Override", with the
// review sheet and per-app access) and TCCServiceAccessibilityApps ("Accessibility", which only lists assistive apps).
// Put the generic entry back in place of the two. This changes only the interface: TCC keeps enforcing all its services.
static NSArray* LNPrivacySettingsServiceList(NSArray* services)
{
	NSUInteger index = [services indexOfObjectPassingTest:^BOOL(NSDictionary* service, NSUInteger idx, BOOL* stop) {
		return [service isKindOfClass:NSDictionary.class] && [service[@"serviceClass"] isEqual:@"TCCServiceAccessibility"];
	}];
	if(index == NSNotFound)
	{
		return services;
	}

	NSMutableArray* rv = [services mutableCopy];
	rv[index] = @{
		@"requiresAdmin": @YES,
		@"revealElementKeyName": @"Privacy_Accessibility",
		@"serviceIcon-shared": @"com.apple.graphic-icon.accessibility",
		@"serviceName": @"ACCESSIBILITY",
		@"supportsAddDeleteAction": @YES,
		@"tcc": @"kTCCServiceAccessibility",
	};
	[rv removeObject:@{@"serviceClass": @"TCCServiceAccessibilityApps"}];

	return rv;
}

// An initializer: it consumes self and returns a retained object, which a block can't declare for its self.
static NSArray* (*LNPrivacySettingsOrigInitWithContentsOfFile)(__attribute__((ns_consumed)) NSArray*, SEL, NSString*) NS_RETURNS_RETAINED;

static NSArray* LNPrivacySettingsInitWithContentsOfFile(__attribute__((ns_consumed)) NSArray* self, SEL _cmd, NSString* path) NS_RETURNS_RETAINED
{
	NSArray* rv = LNPrivacySettingsOrigInitWithContentsOfFile(self, _cmd, path);
	if(![path.lastPathComponent isEqualToString:@"TCCServiceList.plist"])
	{
		return rv;
	}

	return LNPrivacySettingsServiceList(rv);
}

static void LNPrivacySettingsInstallLegacyAccessibility(void)
{
	{
		Method m = class_getInstanceMethod(object_getClass([NSArray alloc]), @selector(initWithContentsOfFile:));
		if(m == NULL)
		{
			return;
		}

		LNPrivacySettingsOrigInitWithContentsOfFile = (void*)method_getImplementation(m);
		method_setImplementation(m, (IMP)LNPrivacySettingsInitWithContentsOfFile);
	}

	// The generic service's title is the string for its serviceName, which now says "System & App Protection Override".
	// Its other strings (ACCESSIBILITY_SUMMARY, ACCESSIBILITY_EMPTY_APP_LIST) are still the ones from before.
	{
		SEL sel = @selector(localizedStringForKey:value:table:);
		Method m = class_getInstanceMethod(NSBundle.class, sel);
		NSString* (*orig)(id, SEL, NSString*, NSString*, NSString*) = (void*)method_getImplementation(m);
		method_setImplementation(m, imp_implementationWithBlock(^(NSBundle* _self, NSString* key, NSString* value, NSString* table) {
			if([key isEqualToString:@"ACCESSIBILITY"] && _self == NSBundle.mainBundle)
			{
				key = @"ACCESSIBILITY_APPS";
			}

			return orig(_self, sel, key, value, table);
		}));
	}
}

// With AMFI off (amfi_get_out_of_my_way=1), the kernel marks every process as a platform binary. When an app asks for
// access, such as to the camera, tccd refuses without showing an alert if the app has that mark but isn't signed by Apple.
// Hide the mark from tccd while it decides whether to show an alert, so these apps go through the checks they would with
// AMFI on. Only that decision is affected: the user still allows or denies, and tccd's other uses of the mark see it.
static _Thread_local NSUInteger LNTCCPromptingPolicyDepth;

static void LNTCCInstallPrompts(void)
{
	SEL policySel = NSSelectorFromString(@"promptingPolicyForIdentity:accessingService:withAttributionChain:");
	SEL deriveSel = NSSelectorFromString(@"deriveWithAttributionChain:platformBinaryFromApple:signingStatus:entitlements:");
	Method policy = class_getInstanceMethod(NSClassFromString(@"TCCDPlatformMacOS"), policySel);
	Method derive = class_getInstanceMethod(NSClassFromString(@"TCCDAccessIdentity"), deriveSel);
	if(policy == NULL || strcmp(method_getTypeEncoding(policy), "q40@0:8@16@24@32") != 0 ||
	   derive == NULL || strcmp(method_getTypeEncoding(derive), "B48@0:8@16^B24^I32^@40") != 0)
	{
		os_log_error(OS_LOG_DEFAULT, "Extensions: tccd's prompting policy methods not found");
		return;
	}

	NSInteger (*origPolicy)(id, SEL, id, id, id) = (void*)method_getImplementation(policy);
	method_setImplementation(policy, imp_implementationWithBlock(^NSInteger(id _self, id identity, id service, id attributionChain) {
		LNTCCPromptingPolicyDepth++;
		NSInteger rv = origPolicy(_self, policySel, identity, service, attributionChain);
		LNTCCPromptingPolicyDepth--;

		return rv;
	}));

	BOOL (*origDerive)(id, SEL, id, BOOL*, uint32_t*, id __autoreleasing*) = (void*)method_getImplementation(derive);
	method_setImplementation(derive, imp_implementationWithBlock(^BOOL(id _self, id attributionChain, BOOL* platformBinaryFromApple, uint32_t* signingStatus, id __autoreleasing* entitlements) {
		BOOL rv = origDerive(_self, deriveSel, attributionChain, platformBinaryFromApple, signingStatus, entitlements);
		if(rv && LNTCCPromptingPolicyDepth > 0 && !*platformBinaryFromApple)
		{
			const uint32_t platformBinary = 0x04000000; // CS_PLATFORM_BINARY
			*signingStatus &= ~platformBinary;
		}

		return rv;
	}));
}

// BackgroundTaskManagementAgent posts "Multiple Extensions Added", "… Extension Added", "Multiple Items Added" and the other
// Login Items & Extensions notifications, all with this method. Report them as posted without posting them, so that
// backgroundtaskmanagementd marks the items as notified, as usual. The exception is the approval category: it asks whether
// to allow a daemon, which doesn't run until it's answered, so it's still posted.
static void LNBackgroundTaskManagementInstallNoNotifications(void)
{
	Class cls = NSClassFromString(@"UNUserNotificationCenter");
	SEL sel = NSSelectorFromString(@"addNotificationRequest:withCompletionHandler:");
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL)
	{
		return;
	}

	void (*orig)(id, SEL, id, void (^)(NSError*)) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^(id _self, id request, void (^completionHandler)(NSError*)) {
		if([[request valueForKeyPath:@"content.categoryIdentifier"] isEqual:@"com.apple.BackgroundTaskManagement.approval"])
		{
			orig(_self, sel, request, completionHandler);

			return;
		}

		if(completionHandler != nil)
		{
			dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
				completionHandler(nil);
			});
		}
	}));
}

// Pages, Numbers and Keynote have a managed setting, suppressPrompts, that turns off Apple Creator Studio: its prompts,
// premium content and premium features. They read it from the com.apple.configuration.managed dictionary in the user
// defaults, where device management puts it, without checking where it came from. Register it as a default, so it's set in
// these apps without saving anything. Some menu items stay with the setting on, so remove them from the main menu.
static void LNCreatorStudioRemoveMenuItems(NSMenu* menu)
{
	for(NSMenuItem* item in menu.itemArray.copy)
	{
		if(item.action == NSSelectorFromString(@"learnAboutAppleCreator:") ||
		   item.action == NSSelectorFromString(@"showAboutPremiumFeatures:"))
		{
			// An item alone between two separators leaves both next to each other, so remove one of them, too.
			NSInteger index = [menu indexOfItem:item];
			if(index > 0 && [menu itemAtIndex:index - 1].isSeparatorItem &&
			   (index == menu.numberOfItems - 1 || [menu itemAtIndex:index + 1].isSeparatorItem))
			{
				[menu removeItemAtIndex:index - 1];
			}

			[menu removeItem:item];
		}
		else if(item.submenu != nil)
		{
			LNCreatorStudioRemoveMenuItems(item.submenu);
		}
	}
}

static void LNCreatorStudioInstallSuppressed(void)
{
	[NSUserDefaults.standardUserDefaults registerDefaults:@{@"com.apple.configuration.managed": @{@"suppressPrompts": @YES}}];

	[NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification* notification) {
		LNCreatorStudioRemoveMenuItems(NSApp.mainMenu);
	}];
}

// Lightroom Classic opens a photo twice: a preview negative first, then the final one. A photo without develop settings
// gets a placeholder (FetchDefaults) instead, and accepting the preview replaces it with the default settings. When the
// first negative to arrive is already the final one, that step is skipped (CameraRawControllerManageNegativeInfo.lua),
// and the photo stays without settings. It has no process version, so the HDR button is disabled until switching to
// another module and back. After Lightroom accepts a final negative, replace a remaining placeholder the way Lightroom
// does when it reopens a photo, with the controller's own method, which also saves the settings and updates the panels.
// The controller can lag behind the filmstrip: while the selection moves quickly, it has a stand-in for the new photo,
// without settingsText, and still the previous photo's settings. Saving defaults then could replace the new photo's
// edits, so wait until the photo is fully loaded, is still the selected one, has no settings in the catalog and has
// sent its own settings to the controller, which forgets the text it received (settingsText) whenever the photo changes.
// The module is compiled Lua, so wrap it as it's loaded. The wrapper runs in place of the module's chunk, and Lightroom
// may set the chunk's environment after loading it, so the wrapper passes its own on.
static const char LNLightroomNegativeInfoWrapper[] =
	"local chunk = ...\n"
	"local getfenv, setfenv, find = getfenv, setfenv, string.find\n"
	"local function needsDefaults(controller, info, uuid)\n"
	"	local image, settings = controller._libraryImage, controller._crSettings\n"
	"	if not (info and info.negativeType == 'final' and info.negative and info.negative == controller.negative) then return false end\n"
	"	if not (image and image.settingsText and image.fileUuid == uuid and image.id_local == controller.activeImageId) then return false end\n"
	"	if not (image.settingsTable and image.settingsTable.FetchDefaults and settings and settings.FetchDefaults) then return false end\n"
	"	local received = controller._dataServerDevelopSettingsAsText\n"
	"	return received == '' or (received and find(received, 'FetchDefaults', 1, true) ~= nil)\n"
	"end\n"
	"local function wrap(accept)\n"
	"	return function(controller, info, uuid, settingsID)\n"
	"		accept(controller, info, uuid, settingsID)\n"
	"		if needsDefaults(controller, info, uuid) then\n"
	"			controller:_updateSettingsForNegative(true, settingsID)\n"
	"		end\n"
	"	end\n"
	"end\n"
	"return function(...)\n"
	"	setfenv(chunk, getfenv(1))\n"
	"	local module = chunk(...)\n"
	"	module.useNewInfo = wrap(module.useNewInfo)\n"
	"	module.useCachedInfo = wrap(module.useCachedInfo)\n"
	"	return module\n"
	"end\n";

// Lightroom Classic syncs only smart previews. It marks every photo it adds to the cloud with willNotUploadMaster, and
// its uploader, the one Lightroom has, skips the originals of marked photos. An unmarked photo is the opposite: only its
// original is uploaded. So let the preview upload first, then remove the mark with the uploader's own method, and the
// uploader sends the original to the same cloud photo.
// Photos synced before this was added are left alone, so nothing starts uploading by itself. Photos from other devices
// have no local original until it's in the cloud, so they aren't waiting for one.
#define LN_LIGHTROOM_NEEDS_ORIGINAL \
	"local function needsOriginal(doc, require)\n" \
	"	if not (doc and doc.type == 'asset' and doc.userCreated and doc.userCreated >= '2026-12-28T21:37:39.000Z') then return false end\n" \
	"	if doc._deleted or doc._spaceId then return false end\n" \
	"	local files = doc._localOnly and doc._localOnly.files\n" \
	"	if not (files and files.original and files.original.master) then return false end\n" \
	"	return not require('WFOzDocUtils').isOriginalAvailableOnOz(doc)\n" \
	"end\n"

// The uploader's methods are in the table it passes to Rx's Class, so give the module its own Rx to change them there.
#define LN_LIGHTROOM_UPLOADER_WRAPPER \
	"local chunk = ...\n" \
	"local getfenv, setfenv, setmetatable, pcall = getfenv, setfenv, setmetatable, pcall\n" \
	LN_LIGHTROOM_NEEDS_ORIGINAL \
	"local function uploadOriginal(uploader, id, require)\n" \
	"	uploader._docStore:docValue(id):flatMap(function(doc)\n" \
	"		if needsOriginal(doc, require) and doc.importSource and doc.importSource.willNotUploadMaster then\n" \
	"			return uploader:applyRemoveWillNotUploadMasterOverlay(id)\n" \
	"		end\n" \
	"		return require('Rx').Observable.just(false)\n" \
	"	end):call(require('WFRxRunUntilDone'))\n" \
	"end\n" \
	"return function(...)\n" \
	"	local env = getfenv(1)\n" \
	"	local require = env.require\n" \
	"	local rx = setmetatable({ Class = function(name)\n" \
	"		return function(methods, ...)\n" \
	"			local recordSuccess = methods.recordSuccess\n" \
	"			methods.recordSuccess = function(uploader, id, url, binary, ...)\n" \
	"				recordSuccess(uploader, id, url, binary, ...)\n" \
	"				if binary.type == 'proxy' or binary.type == 'proxy_pano' then\n" \
	"					local ok, message = pcall(uploadOriginal, uploader, id, require)\n" \
	"					if not ok then require('WFLogger')('WFCatBinaryUploader'):warnf('Extensions: %s', message) end\n" \
	"				end\n" \
	"			end\n" \
	"			return require('Rx').Class(name)(methods, ...)\n" \
	"		end\n" \
	"	end }, { __index = require('Rx') })\n" \
	"	setfenv(chunk, setmetatable({ require = function(name)\n" \
	"		if name == 'Rx' then return rx end\n" \
	"		return require(name)\n" \
	"	end }, { __index = env, __newindex = env }))\n" \
	"	return chunk(...)\n" \
	"end\n"

// Without the mark, Lightroom shows a photo as synced while its original is still uploading.
#define LN_LIGHTROOM_SYNC_STATUS_WRAPPER \
	"local chunk = ...\n" \
	"local getfenv, setfenv = getfenv, setfenv\n" \
	LN_LIGHTROOM_NEEDS_ORIGINAL \
	"return function(...)\n" \
	"	local require = getfenv(1).require\n" \
	"	setfenv(chunk, getfenv(1))\n" \
	"	local module = chunk(...)\n" \
	"	local getAssetSyncStatus, statuses = module.getAssetSyncStatus, module.getAssetSyncStatusList()\n" \
	"	module.getAssetSyncStatus = function(doc)\n" \
	"		local status = getAssetSyncStatus(doc)\n" \
	"		if status == statuses.synced and needsOriginal(doc, require) then return statuses.uploading end\n" \
	"		return status\n" \
	"	end\n" \
	"	return module\n" \
	"end\n"

// The modules that sync run in Lua states of WichitaFoundation's worker threads, which load them with Lua's own require.
// It asks each function in package.loaders for the module, so add one before the others that wraps what they find.
static const char LNLightroomPackageLoader[] =
	"local package = ...\n"
	"local getfenv, setfenv, ipairs, pcall, type = getfenv, setfenv, ipairs, pcall, type\n"
	"local loaders = type(package) == 'table' and package.loaders\n"
	"if type(loaders) ~= 'table' or package.LNExtensions then return end\n"
	"package.LNExtensions = true\n"
	"local wrappers = {\n"
	"WFCatBinaryUploader = function(...)\n" LN_LIGHTROOM_UPLOADER_WRAPPER "end,\n"
	"LrClassicSyncStatus = function(...)\n" LN_LIGHTROOM_SYNC_STATUS_WRAPPER "end,\n"
	"}\n"
	"local function load(name)\n"
	"	local wrapper = wrappers[name]\n"
	"	if not wrapper then return nil end\n"
	"	for _, loader in ipairs(loaders) do\n"
	"		local module = loader ~= load and loader(name)\n"
	"		if type(module) == 'function' then\n"
	"			local ok, wrapped = pcall(function() return setfenv(wrapper(module), getfenv(module)) end)\n"
	"			return ok and wrapped or module\n"
	"		end\n"
	"	end\n"
	"end\n"
	"table.insert(loaders, 1, load)\n";

typedef struct lua_State lua_State;

// Exported by Lightroom's AgKernel framework, which includes Lua 5.1.
static struct {
	int (*AgLua_loadChunkFromBuffer)(lua_State* L, const char* buffer, size_t size, const char* name);
	int (*luaL_loadbuffer)(lua_State* L, const char* buffer, size_t size, const char* name);
	int (*lua_checkstack)(lua_State* L, int extra);
	int (*lua_pcall)(lua_State* L, int nargs, int nresults, int errfunc);
	void (*lua_pushvalue)(lua_State* L, int idx);
	void (*lua_remove)(lua_State* L, int idx);
	void (*lua_settop)(lua_State* L, int idx);
	void (*lua_getfenv)(lua_State* L, int idx);
	int (*lua_setfenv)(lua_State* L, int idx);
	void (*lua_setfield)(lua_State* L, int idx, const char* k);
} LNLightroomLua;

static const struct {
	const char* module;
	const char* source;
	size_t size;
} LNLightroomWrappers[] = {
	{ "CameraRawControllerManageNegativeInfo", LNLightroomNegativeInfoWrapper, sizeof(LNLightroomNegativeInfoWrapper) - 1 },
};

// The name can have a path before the module and an extension after it.
static BOOL LNLightroomIsModule(const char* name, const char* module)
{
	const char* match = name == NULL ? NULL : strstr(name, module);
	if(match == NULL)
	{
		return NO;
	}

	char next = match[strlen(module)];
	return (match == name || !isalnum(match[-1])) && (next == 0 || next == '.');
}

// Lightroom also loads modules on its worker threads, each with its own Lua state.
static int LNLightroomLoadChunkFromBuffer(lua_State* L, const char* buffer, size_t size, const char* name)
{
	int rv = LNLightroomLua.AgLua_loadChunkFromBuffer(L, buffer, size, name);
	if(rv != 0)
	{
		return rv;
	}

	for(size_t i = 0; i < sizeof(LNLightroomWrappers) / sizeof(*LNLightroomWrappers); i++)
	{
		if(!LNLightroomIsModule(name, LNLightroomWrappers[i].module))
		{
			continue;
		}

		if(!LNLightroomLua.lua_checkstack(L, 3))
		{
			break;
		}

		// The chunk is on top of the stack. Leave it there if anything fails, or replace it with its wrapper.
		if(LNLightroomLua.luaL_loadbuffer(L, LNLightroomWrappers[i].source, LNLightroomWrappers[i].size, "=Extensions") == 0)
		{
			LNLightroomLua.lua_pushvalue(L, -2);
			if(LNLightroomLua.lua_pcall(L, 1, 1, 0) == 0)
			{
				LNLightroomLua.lua_getfenv(L, -2);
				LNLightroomLua.lua_setfenv(L, -2);
				LNLightroomLua.lua_remove(L, -2);

				break;
			}
		}

		os_log_error(OS_LOG_DEFAULT, "Extensions: could not wrap Lightroom's module %{public}s", LNLightroomWrappers[i].module);
		LNLightroomLua.lua_settop(L, -2);

		break;
	}

	return rv;
}

// WichitaFoundation sets package.path once in each Lua state it prepares, when package is complete and before it loads
// any module.
static void LNLightroomSetField(lua_State* L, int idx, const char* k)
{
	LNLightroomLua.lua_setfield(L, idx, k);

	if(idx != -2 || k == NULL || strcmp(k, "path") != 0 || !LNLightroomLua.lua_checkstack(L, 2))
	{
		return;
	}

	// The table is on top of the stack now.
	if(LNLightroomLua.luaL_loadbuffer(L, LNLightroomPackageLoader, sizeof(LNLightroomPackageLoader) - 1, "=Extensions") == 0)
	{
		LNLightroomLua.lua_pushvalue(L, -2);
		if(LNLightroomLua.lua_pcall(L, 1, 0, 0) == 0)
		{
			return;
		}
	}

	os_log_error(OS_LOG_DEFAULT, "Extensions: could not add a package loader to Lightroom's Lua state");
	LNLightroomLua.lua_settop(L, -2);
}

// Interposing sections would need every process this library is loaded in to have the functions.
static BOOL LNLightroomReplaceImport(const char* image, void* function, void* replacement)
{
	for(uint32_t i = 0; i < _dyld_image_count(); i++)
	{
		const char* path = _dyld_get_image_name(i);
		if(path == NULL || strstr(path, image) == NULL)
		{
			continue;
		}

		unsigned long size = 0;
		void** imports = (void**)getsectiondata((const struct mach_header_64*)_dyld_get_image_header(i), "__DATA", "__la_symbol_ptr", &size);
		for(unsigned long j = 0; imports != NULL && j < size / sizeof(void*); j++)
		{
			if(imports[j] == function)
			{
				imports[j] = replacement;

				return YES;
			}
		}
	}

	return NO;
}

static void LNLightroomInstallModuleWrappers(void)
{
#define LN_LIGHTROOM_LUA_LOAD(name) if((LNLightroomLua.name = dlsym(RTLD_DEFAULT, #name)) == NULL) { return; }
	LN_LIGHTROOM_LUA_LOAD(AgLua_loadChunkFromBuffer);
	LN_LIGHTROOM_LUA_LOAD(luaL_loadbuffer);
	LN_LIGHTROOM_LUA_LOAD(lua_checkstack);
	LN_LIGHTROOM_LUA_LOAD(lua_pcall);
	LN_LIGHTROOM_LUA_LOAD(lua_pushvalue);
	LN_LIGHTROOM_LUA_LOAD(lua_remove);
	LN_LIGHTROOM_LUA_LOAD(lua_settop);
	LN_LIGHTROOM_LUA_LOAD(lua_getfenv);
	LN_LIGHTROOM_LUA_LOAD(lua_setfenv);
	LN_LIGHTROOM_LUA_LOAD(lua_setfield);
#undef LN_LIGHTROOM_LUA_LOAD

	// AgSubstrate loads Lightroom's own modules.
	if(!LNLightroomReplaceImport("/AgSubstrate.framework/", LNLightroomLua.AgLua_loadChunkFromBuffer, LNLightroomLoadChunkFromBuffer))
	{
		os_log_error(OS_LOG_DEFAULT, "Extensions: Lightroom's Lua loader import not found");
	}

	if(!LNLightroomReplaceImport("/WichitaFoundation.agtoolkit/", LNLightroomLua.lua_setfield, LNLightroomSetField))
	{
		os_log_error(OS_LOG_DEFAULT, "Extensions: Lightroom's Lua import for the sync modules not found");
	}
}

@interface NSWindow ()

- (BOOL)_isAlertWindow;

@end

// The NSConvolutionOverride1 default sets the corner radius of windows. NSAlert centers its help button on the center
// of the window's corner curve, so with a small radius the button hangs out of the alert, and with a large one it covers
// the text. Ignore the default in alerts, so they keep AppKit's radius for them.
static void LNAlertInstallDefaultCornerRadius(void)
{
	Class cls = NSClassFromString(@"NSThemeFrame");
	SEL sel = NSSelectorFromString(@"_convolutionOverride");
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL || ![NSWindow instancesRespondToSelector:@selector(_isAlertWindow)])
	{
		return;
	}

	CGFloat (*orig)(id, SEL) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^CGFloat(NSView* _self) {
		return _self.window._isAlertWindow ? 0 : orig(_self, sel);
	}));
}

@protocol LNUNCUserNotificationConfiguration <NSObject>

@property (nonatomic, readonly, nullable) NSString* iconPath;

@end

@protocol LNUNCUserNotificationAlert <NSObject>

@property (nonatomic, readonly) id<LNUNCUserNotificationConfiguration> configuration;

@end

@protocol LNUNCApplication <NSObject>

- (void)alert:(NSAlert*)alert defaultAction:(id)sender;

@end

static void LNStart(void)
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
		LNSafariLightCodeSignatureChecks = YES;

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

		LNCertificatesInstallSafariExport();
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

	LNAlertInstallDefaultCornerRadius();

	LNSavePanelInstallCustomFolderSymbols();

	LNFinderListInstallKeepFirstGroupRowHidden();

	LNIconServicesInstallCoreTypesTemplateResources();

	LNIconServicesInstallXserveSymbol();

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.Terminal"])
	{
		LNTerminalInstallKeepWindowFrame();
		LNTerminalInstallNoResizeIncrements();
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.keychainaccess"])
	{
		LNKeychainAccessDropOpenAuthentication();
		LNCertificatesInstallKeychainAccessPreview();
	}

	if([@[@"com.apple.Pages", @"com.apple.Numbers", @"com.apple.Keynote"] containsObject:NSBundle.mainBundle.bundleIdentifier ?: @""])
	{
		LNCreatorStudioInstallSuppressed();
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.settings.PrivacySecurity.extension"])
	{
		LNPrivacySettingsInstallLegacyAccessibility();
	}

	if([NSProcessInfo.processInfo.processName isEqualToString:@"tccd"])
	{
		LNTCCInstallPrompts();
	}

	if([NSProcessInfo.processInfo.processName isEqualToString:@"BackgroundTaskManagementAgent"])
	{
		LNBackgroundTaskManagementInstallNoNotifications();
	}

	if([NSProcessInfo.processInfo.processName isEqualToString:@"screencapture"])
	{
		LNScreenshotInstall();
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.controlcenter"])
	{
		LNBatteryMenuBarInstall();
	}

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
	
	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.adobe.LightroomClassicCC7"])
	{
		LNLightroomInstallModuleWrappers();
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.UserNotificationCenter"])
	{
		{
			Class cls = NSClassFromString(@"UNCUserNotificationAlert");
			SEL sel = NSSelectorFromString(@"show:");
			Method m = class_getInstanceMethod(cls, sel);
			void (*orig)(NSObject*, SEL, NSObject*) = (void*)method_getImplementation(m);
			method_setImplementation(m, imp_implementationWithBlock(^(NSAlert<LNUNCUserNotificationAlert>* self, __kindof NSApplication<LNUNCApplication>* application) {
				// The local network alert ("Allow “<app>” to find devices on local networks?") comes from nehelper,
				// with Allow as its default button and NetworkExtension's LocalNetworkPrivacy.png as its icon, which
				// identifies it in every language. Answer it as if Allow was clicked, without showing it: nehelper
				// saves the answer.
				NSString* iconPath = self.configuration.iconPath;
				if([iconPath.lastPathComponent isEqualToString:@"LocalNetworkPrivacy.png"] && [iconPath containsString:@"/NetworkExtension.framework/"])
				{
					[application alert:self defaultAction:self.buttons.firstObject];

					return;
				}

				NSButton* button = self.buttons.firstObject;
				button.hasDestructiveAction = YES;

				orig(self, sel, application);

				dispatch_async(dispatch_get_main_queue(), ^{
					[self.window makeKeyAndOrderFront:nil];
				});
			}));
		}
	}
}

// Initializers run with no autorelease pool. Some daemons, such as fileproviderd, run with
// OBJC_DEBUG_MISSING_POOLS=halt, which aborts the process at the first autorelease without one.
__attribute__((constructor))
static void __start(void)
{
	@autoreleasepool
	{
		LNStart();
	}
}
