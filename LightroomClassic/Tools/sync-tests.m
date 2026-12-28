// Prepares a Lua state the way WichitaFoundation prepares one for its worker threads, and runs a Lua file in it.
// usage: sync-tests <tests.lua> <address of the worker setup function in WichitaFoundation, in hex> [seconds to stay open]
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>

typedef struct lua_State lua_State;
extern lua_State* luaL_newstate(void);
extern int luaL_loadbuffer(lua_State*, const char*, size_t, const char*);
extern int lua_pcall(lua_State*, int, int, int);
extern const char* lua_tolstring(lua_State*, int, size_t*);
extern int lua_cpcall(lua_State*, int (*)(lua_State*), void*);
extern void lua_settop(lua_State*, int);

// What Lightroom Classic 16.1 passes to AgVersionSetup_init. The values are copied from its executable.
struct AgVersion
{
	char build[32];
	const char* version;
	int major, minor;
	const char *a, *product, *code, *b;
	int numbers[8];
};

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		setbuf(stdout, NULL);
		void (*KrInit)(void) = dlsym(RTLD_DEFAULT, "KrInit");
		void (*AgVersionSetup_init)(void*) = dlsym(RTLD_DEFAULT, "AgVersionSetup_init");
		void (*AgSubstrate_init)(void) = dlsym(RTLD_DEFAULT, "AgSubstrate_init");
		intptr_t slide = 0;
		BOOL found = NO;
		for(uint32_t i = 0; i < _dyld_image_count(); i++)
		{
			if(strstr(_dyld_get_image_name(i), "/WichitaFoundation.agtoolkit/") != NULL)
			{
				slide = _dyld_get_image_vmaddr_slide(i);
				found = YES;
			}
		}
		if(KrInit == NULL || AgVersionSetup_init == NULL || AgSubstrate_init == NULL || !found)
		{
			puts("Lightroom's initialization functions not found");
			return 1;
		}

		KrInit();
		struct AgVersion version = { "202612111216-abc68d7a", "16.1", 160, 0, "6.0", "Lightroom", "LTRM", "8.3", { 16, 1, 0, 0, -1, 0, 0, 0 } };
		AgVersionSetup_init(&version);
		AgSubstrate_init();

		lua_State* L = luaL_newstate();
		int (*setUpWorker)(lua_State*) = (void*)(strtoull(argv[2], NULL, 16) + slide);
		if(lua_cpcall(L, setUpWorker, NULL) != 0)
		{
			printf("worker setup: %s\n", lua_tolstring(L, -1, NULL));
			return 1;
		}
		lua_settop(L, 0);

		NSData* tests = [NSData dataWithContentsOfFile:@(argv[1])];
		if(luaL_loadbuffer(L, tests.bytes, tests.length, "=tests") != 0 || lua_pcall(L, 0, 0, 0) != 0)
		{
			printf("tests: %s\n", lua_tolstring(L, -1, NULL));
			return 1;
		}
		if(argc > 3)
		{
			sleep(atoi(argv[3]));
		}
	}
	return 0;
}
