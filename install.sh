#!/bin/zsh -e
xcodebuild -configuration Debug -arch x86_64 -arch arm64 -arch arm64e only_active_arch=no
launchctl unsetenv DYLD_INSERT_LIBRARIES
# Copy to a new file and rename it over the old one: running processes have the old file mapped, and the kernel keeps its
# code signature, so writing new contents into the same file gets every newly launched process killed.
cp build/Debug/Extensions.framework/Versions/A/Extensions /Users/lnatan/Extensions.new
mv -f /Users/lnatan/Extensions.new /Users/lnatan/Extensions
launchctl setenv DYLD_INSERT_LIBRARIES /Users/lnatan/Extensions
for j in com.apple.MenuBarAgent com.apple.controlcenter com.apple.notificationcenterui.agent com.apple.Finder com.apple.Dock.agent com.apple.SystemUIServer.agent com.apple.accessibility.AXVisualSupportAgent com.apple.TextInputSwitcher com.apple.UserNotificationCenterAgent ; do /bin/launchctl kickstart -k gui/$(id -u)/$j; done