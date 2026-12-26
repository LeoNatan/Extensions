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
# Whether a daemon is loaded and its installed files are the same as the new ones, given as pairs of new and installed files.
# Neither needs root, so when nothing changed, the steps that ask for the password are skipped. Those steps unload the daemon
# first and load it last, so a loaded daemon runs the installed files.
isInstalled() {
	launchctl print system/$1 >/dev/null 2>&1 || return 1
	shift
	local new installed
	for new installed in "$@"; do
		cmp -s "$new" "$installed" || return 1
	done
}
# The daemon sets the variables at every login. Its helper and script run as root, so they live where only root can write.
helper=/Library/PrivilegedHelperTools/com.LeoNatan.Inject
plist=com.LeoNatan.Inject.plist
cp $plist "$tmp/"
plutil -replace ProgramArguments -json "[\"$helper\", \"$UID\", \"$HOME/Extensions\", \"$helper.sh\"]" "$tmp/$plist"
if isInstalled com.LeoNatan.Inject "$tmp/com.LeoNatan.Inject" "$helper" inject.sh "$helper.sh" "$tmp/$plist" /Library/LaunchDaemons/$plist; then
	echo "com.LeoNatan.Inject is already installed"
else
	sudo launchctl bootout system/com.LeoNatan.Inject 2>/dev/null || true
	sudo mkdir -p /Library/PrivilegedHelperTools
	sudo install -o root -g wheel -m 755 "$tmp/com.LeoNatan.Inject" "$helper"
	sudo install -o root -g wheel -m 755 inject.sh "$helper.sh"
	sudo install -o root -g wheel -m 644 "$tmp/$plist" /Library/LaunchDaemons/
	sudo launchctl bootstrap system /Library/LaunchDaemons/$plist
fi
# The WindowServer patch has its own daemon, which patches it now and at every login. It runs as root too, so it uses a copy
# that only root can write, not the one in the home folder.
helper=/Library/PrivilegedHelperTools/com.LeoNatan.$windowServerPatch
plist=com.LeoNatan.$windowServerPatch.plist
cp $plist "$tmp/"
plutil -replace ProgramArguments -json "[\"$helper\", \"$UID\"]" "$tmp/$plist"
if isInstalled com.LeoNatan.$windowServerPatch "$tmp/$windowServerPatch" "$helper" "$tmp/$plist" /Library/LaunchDaemons/$plist; then
	# The daemon has already patched the running WindowServer; show its last result.
	echo "com.LeoNatan.$windowServerPatch is already installed"
	tail -n 1 /var/log/com.LeoNatan.$windowServerPatch.log || true
else
	sudo launchctl bootout system/com.LeoNatan.$windowServerPatch 2>/dev/null || true
	sudo mkdir -p /Library/PrivilegedHelperTools
	sudo install -o root -g wheel -m 755 "$tmp/$windowServerPatch" "$helper"
	sudo install -o root -g wheel -m 644 "$tmp/$plist" /Library/LaunchDaemons/
	# Run it once here, to show the result. A macOS version it can't patch doesn't stop the installation.
	sudo "$helper" || true
	sudo launchctl bootstrap system /Library/LaunchDaemons/$plist
fi
rm -rf "$tmp"
"$HOME/Extensions-Inject.sh"
