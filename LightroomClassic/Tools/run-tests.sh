#!/bin/zsh
# Tests the Lightroom Classic changes offline, with Lightroom's own code: no network, and files are only written to a
# temporary folder. Runs everything without the library first, to show which cases depend on it.
# usage: run-tests.sh [library, ~/Extensions if not given]
# With HOLD=<seconds>, the last sync test stays open that long, for trying the memory tools on it instead of on Lightroom.
tools="${0:A:h}"
library="${${1:-$HOME/Extensions}:A}"
app="/Applications/Adobe Lightroom Classic/Adobe Lightroom Classic.app/Contents"
frameworks="$app/Frameworks"
wichita="$frameworks/WichitaFoundation.agtoolkit/Versions/A/WichitaFoundation"
[[ -f "$library" ]] || { echo "no library at $library"; exit 1; }
tmp=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
echo "Lightroom Classic $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Info.plist"), tested with 16.1"

# The library only changes a process with Lightroom Classic's bundle identifier.
mkdir -p "$tmp/Tests.app/Contents/MacOS"
ln -s "$frameworks" "$tmp/Tests.app/Contents/Frameworks"
plutil -create xml1 "$tmp/Tests.app/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string com.adobe.LightroomClassicCC7 "$tmp/Tests.app/Contents/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$tmp/Tests.app/Contents/Info.plist"
for name in hdr-tests sync-tests; do
	link=("$frameworks/AgKernel.framework/AgKernel" "$frameworks/AgSubstrate.framework/AgSubstrate")
	[[ $name = sync-tests ]] && link+=("$wichita")
	clang -arch arm64 -fobjc-arc -framework Foundation "$tools/$name.m" $link -o "$tmp/Tests.app/Contents/MacOS/$name" || exit 1
	codesign -f -s - "$tmp/Tests.app/Contents/MacOS/$name" 2>/dev/null
done

# The function that prepares a worker's Lua state is private: it's what's passed to lua_cpcall right after luaL_newstate.
# Lightroom Classic 16.1 has one such function.
setup=$("$tools/find-worker-setup.sh" "$wichita") 
[[ "$setup" =~ '^[0-9a-f]+$' ]] || { echo "expected one worker setup function, found: ${setup:-none}. See \"The worker setup changed\" in Maintenance.md."; exit 1; }
echo "worker setup function at 0x$setup"

print "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"$tmp\") (literal \"/dev/null\") (literal \"/dev/tty\"))" > "$tmp/sandbox"
cd "$tmp"
for lib in "" "$library"; do
	echo "\n######## ${lib:-without the library}"
	echo "== HDR button"
	sandbox-exec -f sandbox env DYLD_INSERT_LIBRARIES="$lib" Tests.app/Contents/MacOS/hdr-tests "$tools/hdr-tests.lua" "$app/PlugIns/Develop.lrmodule" 2>&1
	echo "== Sync"
	sandbox-exec -f sandbox env DYLD_INSERT_LIBRARIES="$lib" Tests.app/Contents/MacOS/sync-tests "$tools/sync-tests.lua" $setup ${lib:+$HOLD} 2>&1
done
