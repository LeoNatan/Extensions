#!/bin/zsh
# The agents that run all the time, and so only load a new dylib when restarted.
agents=(com.apple.MenuBarAgent com.apple.controlcenter com.apple.notificationcenterui.agent com.apple.Finder com.apple.Dock.agent com.apple.SystemUIServer.agent com.apple.accessibility.AXVisualSupportAgent com.apple.TextInputSwitcher com.apple.UserNotificationCenterAgent com.apple.iconservices.iconservicesagent com.apple.tccd com.apple.backgroundtaskmanagement.agent)

# inject.sh --missing <uid>: the com.LeoNatan.Inject daemon runs this, as root, from the copy install.sh places next to the
# daemon's helper, once it has set the variables in a new login session. It restarts only the agents that launched before
# that, without the dylib. It waits first, so that an agent still being spawned has become its own process.
if [[ $1 == --missing ]]; then
	uid=$2
	sleep 5
	for j in $agents; do
		pid=$(/bin/launchctl print gui/$uid/$j 2>/dev/null | /usr/bin/awk '$1 == "pid" { print $3; exit }')
		[[ -n $pid ]] || continue
		/bin/ps -E -ww -o command= -p $pid | /usr/bin/grep -q "DYLD_INSERT_LIBRARIES=" && continue
		echo "$(/bin/date '+%F %T') $j ($pid) launched without the dylib; restarting it"
		/bin/launchctl kickstart -k gui/$uid/$j
	done
	exit
fi

# inject.sh: install.sh runs this at the end, from the copy it places next to the dylib. It sets the variables in the current
# login session and restarts the agents, so they load the new dylib.
launchctl setenv DYLD_INSERT_LIBRARIES "$HOME/Extensions"
# An app's own XPC services (such as AppKit's open/save panel service) start with a clean environment; xpcproxy passes
# them the app's __XPC_-prefixed variables, without the prefix.
launchctl setenv __XPC_DYLD_INSERT_LIBRARIES "$HOME/Extensions"
for j in $agents; do /bin/launchctl kickstart -k gui/$(id -u)/$j; done
