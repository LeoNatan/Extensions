#!/bin/zsh -e
xcodebuild -configuration Debug -arch x86_64 -arch arm64 -arch arm64e only_active_arch=no
# Every new process loads /Users/lnatan/Extensions (DYLD_INSERT_LIBRARIES), cp and mv included,
# so the file must never be missing: copy next to it, then rename over it in one step.
# Running processes keep the old file.
cp build/Debug/Extensions.framework/Versions/A/Extensions /Users/lnatan/Extensions.new
mv -f /Users/lnatan/Extensions.new /Users/lnatan/Extensions
