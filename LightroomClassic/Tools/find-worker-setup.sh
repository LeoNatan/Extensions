#!/bin/zsh
# Prints the address of the function that prepares a worker's Lua state, given the WichitaFoundation binary.
otool -arch arm64 -tV "$1" | awk '
	/stub for: _luaL_newstate/ { seen = 25 }
	seen > 0 { seen--
		if($2 == "adrp" && $3 == "x1,") page = $NF
		if($2 == "add" && $3 == "x1," && $4 == "x1,") offset = substr($5, 2)
		if(/stub for: _lua_cpcall/) { print page, offset; seen = 0 } }' | sort -u | while read page offset; do
	printf '%x\n' $((page + offset))
done
