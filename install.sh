#!/bin/zsh -e
cd "${0:A:h}"
xcodebuild -configuration Debug -arch x86_64 -arch arm64 -arch arm64e only_active_arch=no
launchctl unsetenv DYLD_INSERT_LIBRARIES
launchctl unsetenv __XPC_DYLD_INSERT_LIBRARIES
# Copy to a new file and rename it over the old one: running processes have the old file mapped, and the kernel keeps its
# code signature, so writing new contents into the same file gets every newly launched process killed.
cp build/Debug/Extensions.framework/Versions/A/Extensions "$HOME/Extensions.new"
mv -f "$HOME/Extensions.new" "$HOME/Extensions"
cp inject.sh "$HOME/Extensions-Inject.sh"
# Runs the injection script at login.
mkdir -p "$HOME/Library/LaunchAgents"
cp com.LeoNatan.Inject.plist "$HOME/Library/LaunchAgents/"
"$HOME/Extensions-Inject.sh"
