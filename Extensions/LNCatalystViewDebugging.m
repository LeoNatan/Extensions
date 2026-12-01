//
//  LNCatalystViewDebugging.m
//  Extensions
//
//  Created by Léo Natan on 12/1/26.
//

#import "LNCatalystViewDebugging.h"
#import <objc/runtime.h>
#import <os/log.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <spawn.h>
#import <sys/wait.h>
#import <mach-o/dyld.h>
#import <mach-o/fat.h>
#import <mach-o/loader.h>
#import <mach-o/fixup-chains.h>

extern char** environ;

// Xcode decides how to debug a Mac Catalyst app's views in -[IDELaunchSession(DBGAdditions) dbg_usesMacCatalystViewDebugging]
// (DebuggerFoundation): YES when the run destination is macOS and the executable's Mach-O platform is Mac Catalyst.
// With YES, +[DBGViewDebugger viewDescriberClassForLaunchSession:] picks the Mac Catalyst describer, and
// +[DBGViewDebuggerAddition _viewDebuggingDylibPath:] asks for libViewDebuggerSupport_macCatalyst.dylib (UIKit). With NO,
// Xcode debugs the app as an AppKit app, with libViewDebuggerSupport.dylib. Every user of the dylib path (launch-time
// DYLD_INSERT_LIBRARIES, loading on attach) goes through _viewDebuggingDylibPath:.
//
// libViewDebuggerSupport.dylib does not load in a Mac Catalyst process as shipped: dyld resolves /System/Library/Frameworks
// dependencies to their /System/iOSSupport twins first, and the AddressBook and WebKit twins lack ABPeoplePickerView and
// WebView. Its dependency RealityKitInspection (an Xcode framework) also binds macOS-only SwiftUI API. So give Xcode a copy
// with every import marked weak and RealityKitInspection weak-linked and left out (the dylib only weak-imports from it).
// Missing symbols then bind to NULL; they are only used to describe those AppKit-only views.
//
// The copy is cached, along with the identity of the dylib and the Xcode it was made from. A copy made from a different
// Xcode or a different build of the dylib is made again.

static os_log_t LNCatalystViewDebuggingLog(void)
{
	static os_log_t log;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		log = os_log_create("com.LeoNatan.Extensions", "CatalystViewDebugging");
	});

	return log;
}

#pragma mark Mach-O

// Calls block for each slice of a thin or universal binary. Returns NO if the binary is malformed or block returns NO.
static BOOL LNForEachSlice(uint8_t* bytes, size_t length, BOOL (^block)(uint8_t* slice, size_t size))
{
	if(length < sizeof(struct fat_header))
	{
		return NO;
	}

	uint32_t magic = OSSwapBigToHostInt32(((struct fat_header*)bytes)->magic);
	if(magic != FAT_MAGIC && magic != FAT_MAGIC_64)
	{
		return block(bytes, length);
	}

	BOOL is64 = magic == FAT_MAGIC_64;
	uint32_t count = OSSwapBigToHostInt32(((struct fat_header*)bytes)->nfat_arch);
	size_t entrySize = is64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
	if(count == 0 || count > (length - sizeof(struct fat_header)) / entrySize)
	{
		return NO;
	}

	for(uint32_t i = 0; i < count; i++)
	{
		uint8_t* entry = bytes + sizeof(struct fat_header) + i * entrySize;
		uint64_t offset;
		uint64_t size;
		if(is64)
		{
			offset = OSSwapBigToHostInt64(((struct fat_arch_64*)entry)->offset);
			size = OSSwapBigToHostInt64(((struct fat_arch_64*)entry)->size);
		}
		else
		{
			offset = OSSwapBigToHostInt32(((struct fat_arch*)entry)->offset);
			size = OSSwapBigToHostInt32(((struct fat_arch*)entry)->size);
		}

		if(offset > length || size > length - offset || !block(bytes + offset, (size_t)size))
		{
			return NO;
		}
	}

	return YES;
}

// Calls block for each load command of a 64-bit slice. Returns NO if the slice is malformed or block returns NO.
static BOOL LNForEachLoadCommand(uint8_t* slice, size_t size, BOOL (^block)(struct load_command* lc))
{
	if(size < sizeof(struct mach_header_64))
	{
		return NO;
	}

	struct mach_header_64* header = (struct mach_header_64*)slice;
	if(header->magic != MH_MAGIC_64 || header->sizeofcmds > size - sizeof(struct mach_header_64))
	{
		return NO;
	}

	uint8_t* cursor = slice + sizeof(struct mach_header_64);
	uint8_t* end = cursor + header->sizeofcmds;
	for(uint32_t i = 0; i < header->ncmds; i++)
	{
		if((size_t)(end - cursor) < sizeof(struct load_command))
		{
			return NO;
		}

		struct load_command* lc = (struct load_command*)cursor;
		if(lc->cmdsize < sizeof(struct load_command) || lc->cmdsize > (size_t)(end - cursor) || !block(lc))
		{
			return NO;
		}

		cursor += lc->cmdsize;
	}

	return YES;
}

// The LC_UUID of each slice, in slice order.
static NSArray<NSString*>* LNSliceUUIDs(NSData* data)
{
	NSMutableArray<NSString*>* rv = [NSMutableArray new];
	BOOL valid = LNForEachSlice((uint8_t*)data.bytes, data.length, ^BOOL(uint8_t* slice, size_t size) {
		__block NSString* uuid = nil;
		BOOL valid = LNForEachLoadCommand(slice, size, ^BOOL(struct load_command* lc) {
			if(lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command))
			{
				uuid = [[NSUUID alloc] initWithUUIDBytes:((struct uuid_command*)lc)->uuid].UUIDString;
			}

			return YES;
		});

		if(!valid || uuid == nil)
		{
			return NO;
		}

		[rv addObject:uuid];
		return YES;
	});

	return valid ? rv : nil;
}

// Marks every import from a dylib as weak (special ordinals, such as the flat or weak lookups, are left alone), and turns
// the RealityKitInspection dependency into a weak one. Returns NO unless the slice has chained fixups to patch.
static BOOL LNPatchSlice(uint8_t* slice, size_t size)
{
	__block BOOL patchedImports = NO;
	BOOL valid = LNForEachLoadCommand(slice, size, ^BOOL(struct load_command* lc) {
		if(lc->cmd == LC_LOAD_DYLIB)
		{
			struct dylib_command* dc = (struct dylib_command*)lc;
			uint32_t nameOffset = dc->dylib.name.offset;
			if(nameOffset < sizeof(struct dylib_command) || nameOffset >= lc->cmdsize)
			{
				return NO;
			}

			if(strnstr((const char*)lc + nameOffset, "/RealityKitInspection.framework/", lc->cmdsize - nameOffset) != NULL)
			{
				lc->cmd = LC_LOAD_WEAK_DYLIB;
			}

			return YES;
		}

		if(lc->cmd != LC_DYLD_CHAINED_FIXUPS)
		{
			return YES;
		}

		struct linkedit_data_command* ldc = (struct linkedit_data_command*)lc;
		if(ldc->dataoff > size || ldc->datasize > size - ldc->dataoff || ldc->datasize < sizeof(struct dyld_chained_fixups_header))
		{
			return NO;
		}

		uint8_t* fixups = slice + ldc->dataoff;
		struct dyld_chained_fixups_header* fixupsHeader = (struct dyld_chained_fixups_header*)fixups;

		size_t stride;
		switch(fixupsHeader->imports_format)
		{
			case DYLD_CHAINED_IMPORT:
				stride = sizeof(struct dyld_chained_import);
				break;
			case DYLD_CHAINED_IMPORT_ADDEND:
				stride = sizeof(struct dyld_chained_import_addend);
				break;
			case DYLD_CHAINED_IMPORT_ADDEND64:
				stride = sizeof(struct dyld_chained_import_addend64);
				break;
			default:
				return NO;
		}

		if(fixupsHeader->imports_offset > ldc->datasize || fixupsHeader->imports_count > (ldc->datasize - fixupsHeader->imports_offset) / stride)
		{
			return NO;
		}

		uint8_t* imports = fixups + fixupsHeader->imports_offset;
		for(uint32_t i = 0; i < fixupsHeader->imports_count; i++)
		{
			uint8_t* entry = imports + i * stride;
			if(fixupsHeader->imports_format == DYLD_CHAINED_IMPORT_ADDEND64)
			{
				// Ordinals 0xFFF0 and above are special (BIND_SPECIAL_DYLIB_*).
				struct dyld_chained_import_addend64* import = (struct dyld_chained_import_addend64*)entry;
				if(import->lib_ordinal != 0 && import->lib_ordinal < 0xFFF0)
				{
					import->weak_import = 1;
				}
			}
			else
			{
				// dyld_chained_import_addend starts with the same fields as dyld_chained_import.
				// Ordinals 0xF0 and above are special (BIND_SPECIAL_DYLIB_*).
				struct dyld_chained_import* import = (struct dyld_chained_import*)entry;
				if(import->lib_ordinal != 0 && import->lib_ordinal < 0xF0)
				{
					import->weak_import = 1;
				}
			}
		}

		patchedImports = YES;
		return YES;
	});

	return valid && patchedImports;
}

static BOOL LNAdHocSign(NSString* path)
{
	// posix_spawn and waitpid rather than NSTask: -[NSTask waitUntilExit] runs the run loop, which could reenter.
	const char* argv[] = { "/usr/bin/codesign", "--force", "--sign", "-", path.fileSystemRepresentation, NULL };
	posix_spawn_file_actions_t actions;
	posix_spawn_file_actions_init(&actions);
	posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
	posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

	pid_t pid;
	int error = posix_spawn(&pid, argv[0], &actions, NULL, (char* const*)argv, environ);
	posix_spawn_file_actions_destroy(&actions);
	if(error != 0)
	{
		return NO;
	}

	int status;
	while(waitpid(pid, &status, 0) == -1)
	{
		if(errno != EINTR)
		{
			return NO;
		}
	}

	return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

#pragma mark Cache

// Bump when the patch changes, so copies made by an older version are made again.
static const NSInteger LNPatchVersion = 1;

// libViewDebuggerSupport.dylib finds its dependencies through @loader_path/../../../../../../SharedFrameworks and
// @loader_path/../../../../../.. (Xcode.app/Contents). The copy keeps the dylib's path relative to Xcode.app/Contents
// inside its cache folder, next to a SharedFrameworks folder that only holds DebugHierarchyFoundation.
static const NSUInteger LNContentsDepth = 6;

static NSURL* LNCacheURL(void)
{
	NSURL* caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
	return [caches URLByAppendingPathComponent:@"com.LeoNatan.Extensions/CatalystViewDebugging" isDirectory:YES];
}

// What the cached copy must have been made from to be handed to this Xcode.
static NSDictionary* LNCacheInfo(NSString* sourcePath, NSArray<NSString*>* sourceUUIDs)
{
	NSBundle* xcode = NSBundle.mainBundle;
	NSDictionary* versionInfo = [NSDictionary dictionaryWithContentsOfURL:[xcode.bundleURL URLByAppendingPathComponent:@"Contents/version.plist"]];

	return @{
		@"PatchVersion": @(LNPatchVersion),
		@"XcodePath": xcode.bundlePath,
		@"XcodeVersion": [xcode objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"",
		@"XcodeBuild": versionInfo[@"ProductBuildVersion"] ?: @"",
		@"SourcePath": sourcePath,
		@"SourceUUIDs": sourceUUIDs,
	};
}

// Makes a patched copy of sourcePath in a new folder in the cache and points Current at it. Returns the copy's path.
static NSString* LNMakePatchedCopy(NSURL* cacheURL, NSString* sourcePath, NSData* source, NSString* contentsPath, NSString* relativePath, NSDictionary* info)
{
	NSFileManager* fileManager = NSFileManager.defaultManager;
	NSString* folderName = NSUUID.UUID.UUIDString;
	NSURL* folderURL = [cacheURL URLByAppendingPathComponent:folderName isDirectory:YES];
	NSURL* dylibURL = [folderURL URLByAppendingPathComponent:relativePath isDirectory:NO];
	NSURL* sharedFrameworksURL = [folderURL URLByAppendingPathComponent:@"SharedFrameworks" isDirectory:YES];

	NSString* (^fail)(NSString*, NSError*) = ^NSString*(NSString* step, NSError* error) {
		os_log_error(LNCatalystViewDebuggingLog(), "Could not make the patched copy of %{public}@: %{public}@ %{public}@", sourcePath, step, error.localizedDescription ?: @"");
		[fileManager removeItemAtURL:folderURL error:NULL];
		return nil;
	};

	NSError* error;
	if(![fileManager createDirectoryAtURL:dylibURL.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error] ||
	   ![fileManager createDirectoryAtURL:sharedFrameworksURL withIntermediateDirectories:YES attributes:nil error:&error])
	{
		return fail(@"creating the folders failed.", error);
	}

	NSMutableData* patched = [source mutableCopy];
	if(!LNForEachSlice(patched.mutableBytes, patched.length, ^BOOL(uint8_t* slice, size_t size) {
		return LNPatchSlice(slice, size);
	}))
	{
		return fail(@"unexpected Mach-O layout.", nil);
	}

	if(![patched writeToURL:dylibURL options:0 error:&error])
	{
		return fail(@"writing the copy failed.", error);
	}

	if(!LNAdHocSign(dylibURL.path))
	{
		return fail(@"codesign failed.", nil);
	}

	NSString* hierarchyFoundationPath = [contentsPath stringByAppendingPathComponent:@"SharedFrameworks/DebugHierarchyFoundation.framework"];
	if(![fileManager createSymbolicLinkAtURL:[sharedFrameworksURL URLByAppendingPathComponent:hierarchyFoundationPath.lastPathComponent] withDestinationURL:[NSURL fileURLWithPath:hierarchyFoundationPath] error:&error])
	{
		return fail(@"linking DebugHierarchyFoundation failed.", error);
	}

	// Written last: a folder without it is never used.
	if(![info writeToURL:[folderURL URLByAppendingPathComponent:@"Info.plist"] error:&error])
	{
		return fail(@"writing Info.plist failed.", error);
	}

	// Point Current at the new folder atomically, by renaming a new symbolic link over it.
	NSURL* currentURL = [cacheURL URLByAppendingPathComponent:@"Current"];
	NSURL* newCurrentURL = [cacheURL URLByAppendingPathComponent:[@"Current-" stringByAppendingString:folderName]];
	if(![fileManager createSymbolicLinkAtPath:newCurrentURL.path withDestinationPath:folderName error:&error])
	{
		return fail(@"linking Current failed.", error);
	}

	if(rename(newCurrentURL.fileSystemRepresentation, currentURL.fileSystemRepresentation) != 0)
	{
		[fileManager removeItemAtURL:newCurrentURL error:NULL];
		return fail(@"replacing Current failed.", [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]);
	}

	// Remove the copies made from other Xcodes. Apps that already loaded one keep it mapped.
	for(NSURL* url in [fileManager contentsOfDirectoryAtURL:cacheURL includingPropertiesForKeys:nil options:0 error:NULL])
	{
		NSString* name = url.lastPathComponent;
		if(![name isEqualToString:folderName] && ![name isEqualToString:@"Current"])
		{
			[fileManager removeItemAtURL:url error:NULL];
		}
	}

	os_log(LNCatalystViewDebuggingLog(), "Made the patched copy of %{public}@ for Xcode %{public}@ (%{public}@)", sourcePath, info[@"XcodeVersion"], info[@"XcodeBuild"]);

	return dylibURL.path;
}

// Returns the path of a patched copy of sourcePath, the AppKit libViewDebuggerSupport.dylib of the running Xcode, making it
// if the cached copy was made from anything else. Returns nil if the copy cannot be made.
static NSString* LNPatchedViewDebuggerSupportPath(NSString* sourcePath)
{
	static NSObject* lock;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		lock = [NSObject new];
	});

	@synchronized(lock)
	{
		if(![sourcePath.lastPathComponent isEqualToString:@"libViewDebuggerSupport.dylib"])
		{
			os_log_error(LNCatalystViewDebuggingLog(), "Unexpected view debugger dylib: %{public}@", sourcePath);
			return nil;
		}

		NSString* contentsPath = sourcePath;
		for(NSUInteger i = 0; i <= LNContentsDepth; i++)
		{
			contentsPath = contentsPath.stringByDeletingLastPathComponent;
		}

		NSString* hierarchyFoundationPath = [contentsPath stringByAppendingPathComponent:@"SharedFrameworks/DebugHierarchyFoundation.framework"];
		if(![sourcePath hasPrefix:[contentsPath stringByAppendingString:@"/"]] || ![NSFileManager.defaultManager fileExistsAtPath:hierarchyFoundationPath])
		{
			os_log_error(LNCatalystViewDebuggingLog(), "DebugHierarchyFoundation not found next to %{public}@", sourcePath);
			return nil;
		}

		NSString* relativePath = [sourcePath substringFromIndex:contentsPath.length + 1];

		NSError* error;
		NSData* source = [NSData dataWithContentsOfFile:sourcePath options:NSDataReadingMappedIfSafe error:&error];
		NSArray<NSString*>* sourceUUIDs = source != nil ? LNSliceUUIDs(source) : nil;
		if(sourceUUIDs == nil)
		{
			os_log_error(LNCatalystViewDebuggingLog(), "Could not read %{public}@: %{public}@", sourcePath, error.localizedDescription ?: @"unexpected Mach-O layout.");
			return nil;
		}

		NSDictionary* info = LNCacheInfo(sourcePath, sourceUUIDs);

		// The cached copy is used only if it was made from this exact Xcode and dylib, by this version of the patch.
		NSURL* cacheURL = LNCacheURL();
		NSURL* currentURL = [[cacheURL URLByAppendingPathComponent:@"Current" isDirectory:YES] URLByResolvingSymlinksInPath];
		NSString* currentDylibPath = [currentURL URLByAppendingPathComponent:relativePath isDirectory:NO].path;
		NSDictionary* currentInfo = [NSDictionary dictionaryWithContentsOfURL:[currentURL URLByAppendingPathComponent:@"Info.plist"]];
		if([currentInfo isEqualToDictionary:info] && [NSFileManager.defaultManager fileExistsAtPath:currentDylibPath])
		{
			return currentDylibPath;
		}

		if(currentInfo != nil)
		{
			os_log(LNCatalystViewDebuggingLog(), "Cached patched copy was made from %{public}@ (Xcode %{public}@, %{public}@); making a new one", currentInfo[@"SourcePath"], currentInfo[@"XcodeVersion"], currentInfo[@"XcodeBuild"]);
		}

		return LNMakePatchedCopy(cacheURL, sourcePath, source, contentsPath, relativePath, info);
	}
}

#pragma mark Hooks

static BOOL (^_isEnabled)(void);
// Set while asking Xcode for the AppKit dylib's path, so the Mac Catalyst check answers NO.
static __thread BOOL _resolvingSourcePath;
static Class _viewDebuggerAdditionClass;
static SEL _usesCatalystSel;
static SEL _dylibPathSel;
static BOOL (*_origUsesCatalyst)(id, SEL);
static NSString* (*_origDylibPath)(id, SEL, id);

static NSString* LNPatchedDylibPathForLaunchSession(id launchSession)
{
	_resolvingSourcePath = YES;
	NSString* sourcePath = _origDylibPath(_viewDebuggerAdditionClass, _dylibPathSel, launchSession);
	_resolvingSourcePath = NO;

	return sourcePath != nil ? LNPatchedViewDebuggerSupportPath(sourcePath) : nil;
}

static void LNCatalystViewDebuggingInstallHooks(void)
{
	Class launchSessionClass = NSClassFromString(@"IDELaunchSession");
	_viewDebuggerAdditionClass = NSClassFromString(@"DBGViewDebuggerAddition");
	_usesCatalystSel = NSSelectorFromString(@"dbg_usesMacCatalystViewDebugging");
	_dylibPathSel = NSSelectorFromString(@"_viewDebuggingDylibPath:");
	Method usesCatalystMethod = class_getInstanceMethod(launchSessionClass, _usesCatalystSel);
	Method dylibPathMethod = class_getClassMethod(_viewDebuggerAdditionClass, _dylibPathSel);
	if(usesCatalystMethod == NULL || dylibPathMethod == NULL)
	{
		os_log_error(LNCatalystViewDebuggingLog(), "View debugger methods not found");
		return;
	}

	_origUsesCatalyst = (void*)method_getImplementation(usesCatalystMethod);
	_origDylibPath = (void*)method_getImplementation(dylibPathMethod);

	// Answer NO only when the patched copy is available; otherwise Xcode keeps debugging the app as a Mac Catalyst app.
	method_setImplementation(usesCatalystMethod, imp_implementationWithBlock(^BOOL(id _self) {
		BOOL usesCatalyst = _origUsesCatalyst(_self, _usesCatalystSel);
		if(!usesCatalyst || !_isEnabled())
		{
			return usesCatalyst;
		}

		if(_resolvingSourcePath)
		{
			return NO;
		}

		return LNPatchedDylibPathForLaunchSession(_self) == nil;
	}));

	// With the check answering NO, Xcode returns the AppKit dylib; hand it the patched copy instead.
	method_setImplementation(dylibPathMethod, imp_implementationWithBlock(^NSString*(id _self, id launchSession) {
		NSString* path = _origDylibPath(_self, _dylibPathSel, launchSession);
		if(_resolvingSourcePath || !_isEnabled() || !_origUsesCatalyst(launchSession, _usesCatalystSel))
		{
			return path;
		}

		return LNPatchedDylibPathForLaunchSession(launchSession) ?: path;
	}));
}

static void LNCatalystViewDebuggingAddImage(const struct mach_header* mh, intptr_t slide)
{
	Dl_info info;
	if(dladdr(mh, &info) == 0 || info.dli_fname == NULL || strstr(info.dli_fname, "/DebuggerFoundation.framework/") == NULL)
	{
		return;
	}

	// Xcode loads DebuggerFoundation with its plug-ins, long before it debugs anything. The image's classes and categories
	// are not registered yet when this is called, so hook from the main queue.
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		dispatch_async(dispatch_get_main_queue(), ^{
			LNCatalystViewDebuggingInstallHooks();
		});
	});
}

void LNCatalystViewDebuggingInstall(BOOL (^isEnabled)(void))
{
	_isEnabled = [isEnabled copy];
	_dyld_register_func_for_add_image(LNCatalystViewDebuggingAddImage);
}
