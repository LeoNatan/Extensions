//
//  main.c
//  Extensions_WindowsServer_FB26102799
//
//  Created by Léo Natan on 12/24/26.
//

// Works around FB26102799. With Appearance set to Auto, WindowServer creates a "Packages Display … Shield" window for every
// display each time the displays wake, and never stores the windows' IDs. When it later hides the shields, it has no IDs to
// release, so the windows stay until logout. They are never shown either, so not creating them loses nothing.
//
// WindowServer's sandbox doesn't let it load a dylib, so this patches it from outside: it makes SkyLight's
// show_shield_windows return right away, in WindowServer's memory only. Nothing on disk changes, and a new WindowServer
// starts without the patch.
//
// The function is private, so it's found in this process' own SkyLight, through the window title it uses, and only accepted if
// its code has the bug. WindowServer's copy must then be identical to it. If anything differs, nothing is patched.
//
// Usage: Extensions_WindowsServer_FB26102799          Patches the running WindowServer and exits.
//        Extensions_WindowsServer_FB26102799 <uid>    Patches it now and at every login of that user. Runs as root from the
//                                                     com.LeoNatan.Extensions_WindowsServer_FB26102799 LaunchDaemon.

#include <bsm/audit_session.h>
#include <dlfcn.h>
#include <errno.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static const char LNSkyLightPath[] = "/System/Library/PrivateFrameworks/SkyLight.framework/";
// With the terminators around it, so that only the whole string matches.
static const char LNShieldTitle[] = "\0Packages Display %x Shield";

static const uint32_t LNInstructionPACIBSP = 0xd503237f;
static const uint32_t LNInstructionRET = 0xd65f03c0;

// In instructions. The function has 180 in macOS 27.2.1 and 27.4.
enum { LNMaximumFunctionLength = 600 };

typedef struct
{
	const uint32_t* code;
	size_t length;
} LNFunction;

static void LNLog(const char* format, ...)
{
	struct timeval now;
	gettimeofday(&now, NULL);
	char time[32];
	strftime(time, sizeof(time), "%F %T", localtime(&now.tv_sec));
	printf("%s.%03d ", time, (int)(now.tv_usec / 1000));
	va_list args;
	va_start(args, format);
	vprintf(format, args);
	va_end(args);
	printf("\n");
}

static const struct mach_header_64* LNSkyLightHeader(void)
{
	if(dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) == NULL)
	{
		return NULL;
	}

	for(uint32_t idx = 0; idx < _dyld_image_count(); idx++)
	{
		const char* name = _dyld_get_image_name(idx);
		if(strncmp(name, LNSkyLightPath, strlen(LNSkyLightPath)) == 0 && strcmp(strrchr(name, '/'), "/SkyLight") == 0)
		{
			return (const struct mach_header_64*)_dyld_get_image_header(idx);
		}
	}

	return NULL;
}

// Whether the two instructions at `code` are the adrp and add that load `address`.
static bool LNLoadsAddress(const uint32_t* code, uintptr_t address)
{
	uint32_t adrp = code[0];
	uint32_t add = code[1];
	if((adrp & 0x9f000000) != 0x90000000 || (add & 0xffc00000) != 0x91000000 || (adrp & 0x1f) != ((add >> 5) & 0x1f))
	{
		return false;
	}

	uint64_t pages = ((uint64_t)(adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3);
	int64_t signedPages = (int64_t)(pages << 43) >> 43;
	return ((uintptr_t)code & ~(uintptr_t)0xfff) + signedPages * 4096 + ((add >> 10) & 0xfff) == address;
}

// Finds show_shield_windows in this process' SkyLight. Returns why it couldn't, or NULL if it did.
static const char* LNFindShowShieldWindows(LNFunction* function)
{
	const struct mach_header_64* header = LNSkyLightHeader();
	if(header == NULL)
	{
		return "could not load SkyLight";
	}

	unsigned long stringsSize = 0, objectsSize = 0, textSize = 0;
	const char* strings = (const char*)getsectiondata(header, "__TEXT", "__cstring", &stringsSize);
	const uint64_t* objects = (const uint64_t*)getsectiondata(header, "__AUTH_CONST", "__cfstring", &objectsSize);
	const uint32_t* text = (const uint32_t*)getsectiondata(header, "__TEXT", "__text", &textSize);
	if(strings == NULL || objects == NULL || text == NULL)
	{
		return "SkyLight's sections are missing";
	}

	const char* title = memmem(strings, stringsSize, LNShieldTitle, sizeof(LNShieldTitle));
	if(title == NULL)
	{
		return "the window title is missing";
	}
	title += 1;

	// A constant CFString is four words: class, flags, characters and length.
	uintptr_t titleObject = 0;
	for(size_t idx = 0; idx + 4 <= objectsSize / sizeof(uint64_t); idx += 4)
	{
		if((objects[idx + 2] & 0x7fffffffff) == ((uintptr_t)title & 0x7fffffffff))
		{
			titleObject = (uintptr_t)&objects[idx];
			break;
		}
	}
	if(titleObject == 0)
	{
		return "the window title's CFString is missing";
	}

	size_t textLength = textSize / sizeof(uint32_t);
	size_t reference = 0, references = 0;
	for(size_t idx = 0; idx + 1 < textLength; idx++)
	{
		if(LNLoadsAddress(&text[idx], titleObject))
		{
			reference = idx;
			references += 1;
		}
	}
	if(references != 1)
	{
		return "the window title isn't used exactly once";
	}

	// Functions that call others start with pacibsp.
	size_t start = reference;
	while(start > 0 && reference - start < LNMaximumFunctionLength && text[start] != LNInstructionPACIBSP)
	{
		start -= 1;
	}
	size_t end = reference;
	while(end < textLength && end - start <= LNMaximumFunctionLength && text[end] != LNInstructionPACIBSP)
	{
		end += 1;
	}
	if(text[start] != LNInstructionPACIBSP || end - start > LNMaximumFunctionLength)
	{
		return "the function's bounds weren't found";
	}

	// The bug: of the stores to the array of window IDs (str wN, [x, x, lsl #2]), the only one is of zero, for when a window
	// couldn't be created. Once Apple stores the IDs, this no longer matches.
	size_t zeroStores = 0, valueStores = 0;
	for(size_t idx = start; idx < end; idx++)
	{
		if((text[idx] & 0xffe0fc00) == 0xb8207800)
		{
			if((text[idx] & 0x1f) == 0x1f)
			{
				zeroStores += 1;
			}
			else
			{
				valueStores += 1;
			}
		}
	}
	if(zeroStores != 1 || valueStores != 0)
	{
		return "the function doesn't have the bug";
	}

	function->code = &text[start];
	function->length = end - start;
	return NULL;
}

// Returns 0 if WindowServer isn't running.
static pid_t LNWindowServerPID(void)
{
	pid_t pids[8192];
	int count = proc_listallpids(pids, sizeof(pids));
	for(int idx = 0; idx < count; idx++)
	{
		char path[PROC_PIDPATHINFO_MAXSIZE];
		if(proc_pidpath(pids[idx], path, sizeof(path)) > 0 && strncmp(path, LNSkyLightPath, strlen(LNSkyLightPath)) == 0 && strcmp(strrchr(path, '/'), "/WindowServer") == 0)
		{
			return pids[idx];
		}
	}

	return 0;
}

// Writes the ret. The task must be suspended.
static kern_return_t LNWriteReturn(task_t task, mach_vm_address_t address)
{
	mach_vm_address_t page = address & ~(mach_vm_address_t)(vm_page_size - 1);
	// The page is shared with every process; VM_PROT_COPY gives WindowServer its own.
	kern_return_t result = mach_vm_protect(task, page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
	if(result != KERN_SUCCESS)
	{
		return result;
	}

	kern_return_t writeResult = mach_vm_write(task, address, (vm_offset_t)&LNInstructionRET, sizeof(LNInstructionRET));
	// Also if the write failed: WindowServer can't run without this page.
	result = mach_vm_protect(task, page, vm_page_size, false, VM_PROT_READ | VM_PROT_EXECUTE);
	vm_machine_attribute_val_t flush = MATTR_VAL_CACHE_FLUSH;
	vm_machine_attribute(task, page, vm_page_size, MATTR_CACHE, &flush);

	return writeResult != KERN_SUCCESS ? writeResult : result;
}

// Returns whether WindowServer is patched, by this call or an earlier one.
static bool LNPatchWindowServer(const LNFunction* function)
{
	pid_t pid = LNWindowServerPID();
	if(pid == 0)
	{
		LNLog("WindowServer isn't running");
		return false;
	}

	task_t task = MACH_PORT_NULL;
	kern_return_t result = task_for_pid(mach_task_self(), pid, &task);
	if(result != KERN_SUCCESS)
	{
		LNLog("Could not access WindowServer (%d): %s", pid, mach_error_string(result));
		return false;
	}

	// WindowServer is paused from here until task_resume, so do and log nothing else in between. If this process dies first,
	// the kernel resumes WindowServer.
	uint64_t start = mach_absolute_time();
	result = task_suspend(task);
	if(result != KERN_SUCCESS)
	{
		LNLog("Could not pause WindowServer (%d): %s", pid, mach_error_string(result));
		mach_port_deallocate(mach_task_self(), task);
		return false;
	}

	// SkyLight is in the shared cache, at the same address in every process.
	mach_vm_address_t address = (mach_vm_address_t)function->code;
	size_t size = function->length * sizeof(uint32_t);
	uint32_t code[LNMaximumFunctionLength];
	mach_vm_size_t readSize = 0;
	bool original = false, patched = false, wrote = false;
	result = mach_vm_read_overwrite(task, address, size, (mach_vm_address_t)code, &readSize);
	if(result == KERN_SUCCESS && readSize == size && memcmp(&code[1], &function->code[1], size - sizeof(uint32_t)) == 0)
	{
		original = code[0] == function->code[0];
		patched = code[0] == LNInstructionRET;
	}
	if(original)
	{
		result = LNWriteReturn(task, address);
		wrote = result == KERN_SUCCESS;
	}

	task_resume(task);
	uint64_t duration = mach_absolute_time() - start;
	mach_port_deallocate(mach_task_self(), task);

	mach_timebase_info_data_t timebase;
	mach_timebase_info(&timebase);
	double milliseconds = (double)duration * timebase.numer / timebase.denom / 1e6;

	if(result != KERN_SUCCESS)
	{
		LNLog("Could not %s WindowServer (%d): %s", original ? "patch" : "read", pid, mach_error_string(result));
		return false;
	}
	if(!wrote && !patched)
	{
		LNLog("WindowServer (%d) has different code; not patching it", pid);
		return false;
	}

	LNLog(wrote ? "Patched WindowServer (%d); it was paused for %.3f ms" : "WindowServer (%d) is already patched; it was paused for %.3f ms", pid, milliseconds);
	return true;
}

int main(int argc, char** argv)
{
	if(argc > 2)
	{
		fprintf(stderr, "Usage: %s [uid]\n", argv[0]);
		return 2;
	}

	setvbuf(stdout, NULL, _IOLBF, 0);

	LNFunction function;
	const char* problem = LNFindShowShieldWindows(&function);
	if(problem != NULL)
	{
		LNLog("Not patching WindowServer: %s", problem);
	}

	if(argc == 1)
	{
		return problem == NULL && LNPatchWindowServer(&function) ? 0 : 1;
	}

	if(problem != NULL)
	{
		// It won't be found later either: SkyLight only changes with a restart. launchd leaves the daemon alone after a 0.
		return 0;
	}

	uid_t uid = (uid_t)strtoul(argv[1], NULL, 10);
	au_sdev_handle_t* sessions = au_sdev_open(AU_SDEVF_ALLSESSIONS);
	if(sessions == NULL)
	{
		LNLog("Could not open the audit session device: %s", strerror(errno));
		return 1;
	}

	// Started while the user is logged in, when installed, or at startup, when WindowServer may not be running yet.
	LNPatchWindowServer(&function);

	au_asid_t handledSession = AU_ASSIGN_ASID;
	while(true)
	{
		int event;
		auditinfo_addr_t info;
		if(au_sdev_read_aia(sessions, &event, &info) != 0)
		{
			LNLog("Could not read an audit session event: %s", strerror(errno));
			sleep(1);
			continue;
		}

		if(info.ai_auid != uid || (event != AUE_SESSION_START && event != AUE_SESSION_UPDATE) || info.ai_asid == handledSession)
		{
			continue;
		}

		handledSession = info.ai_asid;
		LNPatchWindowServer(&function);
	}
}
