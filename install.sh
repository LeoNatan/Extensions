#!/bin/zsh -e
xcodebuild -configuration Debug -arch x86_64 -arch arm64 -arch arm64e only_active_arch=no
rm -f /Users/lnatan/Extensions | true
cp build/Debug/Extensions.framework/Versions/A/Extensions /Users/lnatan/Extensions