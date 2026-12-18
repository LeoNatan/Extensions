#!/bin/zsh
# Runs at login (com.LeoNatan.Inject LaunchAgent) and at the end of install.sh, from the copy install.sh places next to
# the dylib: a LaunchAgent cannot read the repository under ~/Desktop.
launchctl setenv DYLD_INSERT_LIBRARIES "$HOME/Extensions"
# An app's own XPC services (such as AppKit's open/save panel service) start with a clean environment; xpcproxy passes
# them the app's __XPC_-prefixed variables, without the prefix.
launchctl setenv __XPC_DYLD_INSERT_LIBRARIES "$HOME/Extensions"
for j in com.apple.MenuBarAgent com.apple.controlcenter com.apple.notificationcenterui.agent com.apple.Finder com.apple.Dock.agent com.apple.SystemUIServer.agent com.apple.accessibility.AXVisualSupportAgent com.apple.TextInputSwitcher com.apple.UserNotificationCenterAgent com.apple.iconservices.iconservicesagent ; do /bin/launchctl kickstart -k gui/$(id -u)/$j; done
