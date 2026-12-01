//
//  Extensions.m
//  Extensions
//
//  Created by Léo Natan on 4/11/24.
//

#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <dlfcn.h>
#import <ptrauth.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <libkern/OSCacheControl.h>


@interface NSImage ()

- (BOOL)_isSymbolImage;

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
	}

	if([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.Terminal"])
	{
		LNTerminalInstallKeepWindowFrame();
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
