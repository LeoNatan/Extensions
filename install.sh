#!/bin/zsh -e
cd "${0:A:h}"
xcodebuild -configuration Debug -arch arm64 -arch arm64e only_active_arch=no
tmp=$(mktemp -d)
xcrun clang -O2 -arch arm64 -o "$tmp/com.LeoNatan.Inject" Inject/main.c -lbsm
launchctl unsetenv DYLD_INSERT_LIBRARIES
launchctl unsetenv __XPC_DYLD_INSERT_LIBRARIES
# Copy to a new file and rename it over the old one: running processes have the old file mapped, and the kernel keeps its
# code signature, so writing new contents into the same file gets every newly launched process killed.
cp build/Debug/Extensions.framework/Versions/A/Extensions "$HOME/Extensions.new"
mv -f "$HOME/Extensions.new" "$HOME/Extensions"
cp inject.sh "$HOME/Extensions-Inject.sh"
# Earlier versions set the variables at login from a LaunchAgent, which ran too late.
launchctl bootout gui/$UID/com.LeoNatan.Inject 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.LeoNatan.Inject.plist"
# The daemon sets the variables at every login. Its helper and script run as root, so they live where only root can write.
helper=/Library/PrivilegedHelperTools/com.LeoNatan.Inject
cp com.LeoNatan.Inject.plist "$tmp/"
plutil -replace ProgramArguments -json "[\"$helper\", \"$UID\", \"$HOME/Extensions\", \"$helper.sh\"]" "$tmp/com.LeoNatan.Inject.plist"
sudo launchctl bootout system/com.LeoNatan.Inject 2>/dev/null || true
sudo mkdir -p /Library/PrivilegedHelperTools
sudo install -o root -g wheel -m 755 "$tmp/com.LeoNatan.Inject" "$helper"
sudo install -o root -g wheel -m 755 inject.sh "$helper.sh"
sudo install -o root -g wheel -m 644 "$tmp/com.LeoNatan.Inject.plist" /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/com.LeoNatan.Inject.plist
rm -rf "$tmp"
"$HOME/Extensions-Inject.sh"
