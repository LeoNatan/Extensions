#!/bin/zsh -e
xcodebuild -configuration Debug -arch x86_64 -arch arm64 -arch arm64e only_active_arch=no
launchctl unsetenv DYLD_INSERT_LIBRARIES
cp build/Debug/Extensions.framework/Versions/A/Extensions /Users/lnatan/Extensions
launchctl setenv DYLD_INSERT_LIBRARIES /Users/lnatan/Extensions
