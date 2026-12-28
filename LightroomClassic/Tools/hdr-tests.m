// Runs Lightroom's own CameraRawControllerManageNegativeInfo module, loaded by its own loader, against hdr-tests.lua.
// usage: hdr-tests <tests.lua> <Develop.lrmodule>
#import <Foundation/Foundation.h>
#import <objc/message.h>

typedef struct lua_State lua_State;
extern lua_State* luaL_newstate(void);
extern void luaL_openlibs(lua_State*);
extern int luaL_loadbuffer(lua_State*, const char*, size_t, const char*);
extern int lua_pcall(lua_State*, int, int, int);
extern void lua_settop(lua_State*, int);
extern int lua_type(lua_State*, int);
extern const char* lua_tolstring(lua_State*, int, size_t*);
extern void lua_pushvalue(lua_State*, int);
extern void lua_getfield(lua_State*, int, const char*);
extern void lua_pushstring(lua_State*, const char*);
extern void lua_setfield(lua_State*, int, const char*);
#define LUA_GLOBALSINDEX (-10002)
#define LUA_TFUNCTION 6

static int fail(lua_State* L, const char* step)
{
	printf("%s: %s\n", step, lua_tolstring(L, -1, NULL));
	return 1;
}

int main(int argc, char** argv)
{
	@autoreleasepool
	{
		setbuf(stdout, NULL);
		lua_State* L = luaL_newstate();
		luaL_openlibs(L);
		NSData* tests = [NSData dataWithContentsOfFile:@(argv[1])];
		if(luaL_loadbuffer(L, tests.bytes, tests.length, "=tests") != 0 || lua_pcall(L, 0, 1, 0) != 0)
		{
			return fail(L, "tests");
		}
		lua_setfield(L, LUA_GLOBALSINDEX, "runTests");

		id toolkit = [NSClassFromString(@"AgToolkit") alloc];
		toolkit = ((id(*)(id, SEL, id))objc_msgSend)(toolkit, NSSelectorFromString(@"initWithNSBundle:"), [NSBundle bundleWithPath:@(argv[2])]);
		lua_settop(L, 0);
		lua_pushstring(L, "self");
		lua_pushstring(L, "CameraRawControllerManageNegativeInfo.lua");
		lua_getfield(L, LUA_GLOBALSINDEX, "testEnv");
		((int(*)(id, SEL, lua_State*))objc_msgSend)(toolkit, NSSelectorFromString(@"loadScript_L:"), L);
		if(lua_type(L, -1) != LUA_TFUNCTION)
		{
			return fail(L, "loadScript_L:");
		}

		lua_getfield(L, LUA_GLOBALSINDEX, "runTests");
		lua_pushvalue(L, -2);
		return lua_pcall(L, 1, 0, 0) != 0 ? fail(L, "run") : 0;
	}
}
