#!/bin/zsh -e
# Builds snapshot, hooks and tables into a folder. snapshot was only used with System Integrity Protection off.
# usage: build-memory-tools.sh <output folder>
tools="${0:A:h}"
mkdir -p "$1"
clang -O2 -o "$1/snapshot" "$tools/snapshot.c"
clang -O2 -o "$1/hooks" "$tools/hooks.c"
clang -O2 -o "$1/tables" "$tools/tables.c"
plutil -create xml1 "$1/debugger.plist"
plutil -insert 'com\.apple\.security\.cs\.debugger' -bool true "$1/debugger.plist"
codesign -f -s - --entitlements "$1/debugger.plist" "$1/snapshot"
rm "$1/debugger.plist"
