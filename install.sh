#!/bin/zsh -e
cd "${0:A:h}"
xcodebuild -configuration Debug only_active_arch=no
tmp=$(mktemp -d)
xcrun clang -O2 -arch arm64 -o "$tmp/com.LeoNatan.Inject" Inject/main.c -lbsm
windowServerPatch=Extensions_WindowsServer_FB26102799
xcrun clang -O2 -arch arm64 -o "$tmp/$windowServerPatch" $windowServerPatch/main.c -lbsm
launchctl unsetenv DYLD_INSERT_LIBRARIES
launchctl unsetenv __XPC_DYLD_INSERT_LIBRARIES
# Copy to a new file and rename it over the old one: running processes have the old file mapped, and the kernel keeps its
# code signature, so writing new contents into the same file gets every newly launched process killed.
cp build/Debug/Extensions.framework/Versions/A/Extensions "$HOME/Extensions.new"
mv -f "$HOME/Extensions.new" "$HOME/Extensions"
cp inject.sh "$HOME/Extensions-Inject.sh"
cp "$tmp/$windowServerPatch" "$HOME/$windowServerPatch.new"
mv -f "$HOME/$windowServerPatch.new" "$HOME/$windowServerPatch"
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
# The WindowServer patch has its own daemon, which patches it now and at every login. It runs as root too, so it uses a copy
# that only root can write, not the one in the home folder.
helper=/Library/PrivilegedHelperTools/com.LeoNatan.$windowServerPatch
cp com.LeoNatan.$windowServerPatch.plist "$tmp/"
plutil -replace ProgramArguments -json "[\"$helper\", \"$UID\"]" "$tmp/com.LeoNatan.$windowServerPatch.plist"
sudo launchctl bootout system/com.LeoNatan.$windowServerPatch 2>/dev/null || true
sudo install -o root -g wheel -m 755 "$tmp/$windowServerPatch" "$helper"
sudo install -o root -g wheel -m 644 "$tmp/com.LeoNatan.$windowServerPatch.plist" /Library/LaunchDaemons/
# Run it once here, to show the result. A macOS version it can't patch doesn't stop the installation.
sudo "$helper" || true
sudo launchctl bootstrap system /Library/LaunchDaemons/com.LeoNatan.$windowServerPatch.plist
rm -rf "$tmp"
"$HOME/Extensions-Inject.sh"
