# Extensions

A dylib that is injected into every process on macOS through `DYLD_INSERT_LIBRARIES`, and into apps' XPC services through `__XPC_DYLD_INSERT_LIBRARIES`. When it loads, it fixes bugs and changes behavior in specific system apps and in AppKit itself. Some changes are always on; others are overrides you can toggle from the AppKit Debug menu.

## Requirements

The system has to allow injecting into Apple's processes: SIP off, AMFI relaxed and library validation disabled. The commands are in [Take Control of macOS](https://gist.github.com/LeoNatan/b1cf77e1a0df2558f02631656e596408). Building needs Xcode.

## Install

```bash
[ -d ~/Developer/Extensions ] || git clone https://github.com/LeoNatan/Extensions.git ~/Developer/Extensions; git -C ~/Developer/Extensions pull --ff-only && ~/Developer/Extensions/install.sh
```

This clones the repository into `~/Developer/Extensions`, or updates it if it's already there, then builds and installs. Run the same line again to update.

To update an existing clone:

```bash
git -C ~/Developer/Extensions pull --ff-only && ~/Developer/Extensions/install.sh
```

After changing the code, run `./install.sh` from the clone.

### What `install.sh` does

- Builds the Debug configuration for x86_64, arm64 and arm64e, the architectures set in the project.
- Installs the dylib at `~/Extensions`. It writes a new file and renames it over the old one, because overwriting the file in place gets newly launched processes killed for an invalid code signature.
- Copies `inject.sh` to `~/Extensions-Inject.sh`.
- Installs the `com.LeoNatan.Inject` LaunchDaemon, which sets the variables at every login. A LaunchAgent would run seconds into the login, after the Dock, Finder, login items and restored apps have launched without the dylib. The daemon runs as root from boot, and sets the variables in the new login session as soon as loginwindow creates it, before those launch. Then it restarts any of the agents listed below that launched first anyway. It logs to `/var/log/com.LeoNatan.Inject.log`. Its helper, built from `Inject/main.c`, and its copy of `inject.sh` are in `/Library/PrivilegedHelperTools`.
- Builds `Extensions_WindowsServer_FB26102799/main.c`, installs it at `~/Extensions_WindowsServer_FB26102799` and runs it. It patches WindowServer; see [WindowServer](#windowserver). It also installs the `com.LeoNatan.Extensions_WindowsServer_FB26102799` LaunchDaemon, which does the same at every login, from a copy in `/Library/PrivilegedHelperTools`. It logs to `/var/log/com.LeoNatan.Extensions_WindowsServer_FB26102799.log`.
- Asks for your password only when one of these two daemons isn't loaded or its files changed. Otherwise it leaves them as they are, so installing a new dylib doesn't need the password.
- Runs the script. It sets `DYLD_INSERT_LIBRARIES` and `__XPC_DYLD_INSERT_LIBRARIES` with `launchctl setenv`. Apps' own XPC services, such as the open/save panel service, start with a clean environment; xpcproxy passes them the app's `__XPC_`-prefixed variables without the prefix, which is how the dylib reaches them. The script then restarts the agents that run all the time, so they load the new dylib: MenuBarAgent, Control Center, Notification Center, Finder, Dock, SystemUIServer, AXVisualSupportAgent, TextInputSwitcher, UserNotificationCenter, iconservicesagent, tccd and BackgroundTaskManagementAgent.

Other apps pick up the new dylib the next time they launch.

## Overrides

Overrides are toggled from the AppKit Debug menu, under **Léo's Overrides**. To turn on the Debug menu:

```bash
defaults write -g _NS_4445425547 -bool YES
```

Overrides are stored in the global domain, so a toggle applies to every app, and running apps update right away.

In sandboxed apps, the menu items are disabled, because these apps can read the global domain but not write to it. Toggle overrides in an app that isn't sandboxed, such as Finder. The change applies to every app, including the sandboxed ones.

<img src="Screenshots/overrides-menu.png" width="617" alt="Léo's Overrides in the AppKit Debug menu">

AppKit builds the Debug menu as each app launches, and its Runtime Info item reads the Info.plist of every framework the app has loaded, which delayed Safari's first window by 150–440 ms. The menu is now built the first time it's opened, or when its Command-F12 shortcut (Break in Debugger) is pressed.

| Override | Key | What it does |
| --- | --- | --- |
| Legacy Traffic Lights | `LNOverrideLegacyTrafficLights` | The close, minimize and zoom buttons use their artwork from before Liquid Glass. Their positions and the titlebar's height stay as they are now. |
| Green Button Enlarges | `LNOverrideGreenButtonEnlarges` | Clicking the green button does what Option-clicking it does: it enlarges the window instead of entering full screen. It zooms or fills according to System Settings → Desktop & Dock → "Double-click a window's title bar to". Option-clicking it enters full screen. |
| Wide Alert Layout | `LNOverrideWideAlertLayout` | Alerts always use the wide layout: icon on the left, buttons in a row. If the system default `NSAlertAlwaysUseWideLayout` is already set, alerts already use the wide layout, so the menu item shows as on and is disabled. |
| Disable Grammar Animation | `NSTextViewAnimateAlwaysOnProofreadingSuggestions` | Stops the shimmer animation that plays over each new grammar suggestion as you type. The suggestion's underline is still drawn. |
| Disable Writing Tools | `LNOverrideDisableWritingTools` | Writing Tools is reported as unavailable, which removes it from the Edit menu, context menus (including in web views) and the Writing Tools button that appears next to selected text. |
| Disable Live Activities | `LNOverrideDisableLiveActivities` | The menu bar and Control Center show no Live Activities. While recording the screen, the menu bar shows the older recording item with a stop button instead. The System & App Protection Override indicator is hidden too. A change takes effect once the menu bar and Control Center processes restart, such as after running `~/Extensions-Inject.sh` or logging in again. |
| AppKit View Hierarchy for Catalyst | `LNOverrideCatalystAppKitViewHierarchy` | Xcode only. The view debugger shows the AppKit view hierarchy of Mac Catalyst apps instead of the UIKit one. |

| | Off | On |
| --- | --- | --- |
| Legacy Traffic Lights | <img src="Screenshots/traffic-lights-standard.png" width="310" alt="Standard traffic lights"> | <img src="Screenshots/traffic-lights-legacy.png" width="310" alt="Legacy traffic lights"> |
| Wide Alert Layout | <img src="Screenshots/alert-standard.png" width="240" alt="An alert in the standard layout"> | <img src="Screenshots/alert-wide.png" width="310" alt="The same alert in the wide layout"> |
| Disable Live Activities | <img src="Screenshots/live-activities-on.png" width="310" alt="The menu bar with a Live Activity"> | <img src="Screenshots/live-activities-off.png" width="310" alt="The menu bar without it"> |

The Debug menu also has **Feature Flags**:
- **Record Feature Flag Requests** is a per-app switch that records every feature flag the app queries.
- **Show Requested Feature Flags…** lists the recorded flags with the value the system returned for each. Each flag can be overridden to enabled or disabled for that app; overrides take effect from the next launch.
- Holding Option-Shift while an app launches ignores its feature flag overrides for that launch only; they stay saved.

<img src="Screenshots/feature-flags.png" width="700" alt="Feature flags requested by Finder">

## Fixes

These are always on.

### Finder and open/save panels

- **No dead document-title chevron.** Finder windows no longer show the chevron next to the window title. It appeared because the window has a folder URL, but clicking it did nothing, since a Finder window has no document.
- **Custom folder symbols in the sidebar.** A folder with a custom symbol shows it in the Finder sidebar and in open/save panel sidebars, instead of the generic folder symbol. Filled symbols are drawn as their outline variant, in monochrome.

  <img src="Screenshots/finder-sidebar.png" width="770" alt="Folders with custom symbols, in a Finder window and its sidebar">

- **List view doesn't jump when a drag starts.** In list views grouped by Kind, Date and so on, the first group's header row is hidden and its title shows in the column header instead. Starting a drag used to make that row reappear, pushing every row down, and it stayed visible afterwards. It now stays hidden.

### Safari

- **Toolbar items stay put.** Some toolbar buttons share one glass background, such as New Tab and Tab Overview. When a button appears or disappears in such a group (like the temporary Downloads button), the other buttons used to jump sideways and slide back. They now stay put, and the glass grows or shrinks around them.
- **Bookmarks menu favicons keep their size.** After typing in the address bar, icons in the Bookmarks menu were drawn at the size of the address bar's suggestions. They now stay at menu size.
- **Faster launch with many extensions.** At every launch, Safari checked the code signature of every extension and, once per extension, of its whole app, reading every file of each. With several ad blockers and a password manager, that was about 2 GB and over a second before the first window. Safari still checks each signature, its certificate and revocation, but no longer reads the extension's files.
- **Export certificates.** In the certificate sheet, the **Export** button saves the certificate shown as a PEM, DER or PKCS #7 file. PEM and PKCS #7 files can include its certificate chain, without the root if it comes with macOS. Right-clicking any certificate in the list has the same command.

  <img src="Screenshots/safari-certificate.png" width="440" alt="Safari's certificate sheet with the Export button"> <img src="Screenshots/safari-export.png" width="330" alt="The export panel, with a Format menu">

### Terminal

- **Terminal keeps its window size.** The find bar, new tabs, Open Folder in New Tab, toggling the tab bar and closing a tab no longer resize the window. Full-screen windows are not affected.

  <img src="Screenshots/terminal-window-size.png" width="650" alt="A Terminal window keeping its size as the find bar and the tab bar open and close">

- **Windows resize to any size.** Terminal no longer rounds window sizes to whole rows and columns. Filling the screen, by double-clicking the title bar or with the green button, fills it right away, instead of landing on a size that depends on the window's size before. Dragging an edge resizes smoothly.

### Keychain Access

- **Opens without a Touch ID or password prompt.** Keychain Access asks for Touch ID or your password before showing its main window; that prompt is skipped. Revealing a saved password still asks.
- **Certificates open in a preview window.** Opening a certificate, PKCS #7 or PKCS #12 file shows its certificates in a window with an **Install** button, instead of importing them right away. If the file has more than one certificate, the window lists them all, each under its issuer. PKCS #12 files ask for their password first. Keychains, and files with no certificate to show, are opened as before.

  <img src="Screenshots/keychain-preview.png" width="500" alt="A PKCS #7 file with four certificates, open in a preview window">

### Pages, Numbers and Keynote

- **No Apple Creator Studio.** The subscription's prompts and premium features are turned off, with the setting Apple gives organizations for it (`suppressPrompts`). Nothing is saved in the apps' settings. "Learn About Apple Creator Studio" and "About Premium Features" are removed from the menus. The Content Hub menu items are still there.

### Screenshots

- **Window screenshots of light glass.** In single-window screenshots (Command-Shift-4, then Space), light glass no longer comes out flat dark gray. A window captured on its own has nothing behind it, so its glass looks as it would over black. The window is now captured a second time over white, and the two captures are combined so the glass looks as it does over white. HDR screenshots are handled too.

  | Without | With |
  | --- | --- |
  | <img src="Screenshots/window-screenshot-before.png" width="330" alt="A window screenshot with flat dark gray glass"> | <img src="Screenshots/alert-standard.png" width="330" alt="The same window screenshot with light glass"> |

### Device icons

- **iPhone, iPad, Apple TV and Apple Watch icons.** Device icons, such as in Device Hub and Safari's Develop menu, show the device again instead of a blank document. In macOS 27.4 the icon files of device types are links outside the bundle that declares the types, and icon services ignored them.

### Menu bar

- **Low-battery tint.** On battery, the menu bar on every screen turns amber at 15% or less and red below 7%.

  | 15% or less | Below 7% |
  | --- | --- |
  | <img src="Screenshots/low-battery-amber.png" width="310" alt="The menu bar in amber at 12%"> | <img src="Screenshots/low-battery-red.png" width="310" alt="The menu bar in red at 5%"> |

### Input sources

- **Long-press input source switching sticks.** Choosing an input source from the switcher, by holding the shortcut (such as Option-Space), no longer switches back when you release the modifier.

### Alerts

- **Alerts keep their corner radius.** The `NSConvolutionOverride1` default sets the corner radius of windows, but alerts now ignore it and keep AppKit's 26 points. Their help button is placed by the corner radius, so with a small one it hung out of the window, and with a large one it covered the text.

  | Without, radius 10 | With |
  | --- | --- |
  | <img src="Screenshots/alert-radius-before.png" width="330" alt="An alert whose help button hangs out of the corner"> | <img src="Screenshots/alert-radius-after.png" width="330" alt="The same alert with its default corner radius"> |

- **User notification alerts.** In alerts shown by UserNotificationCenter, the first button is drawn as destructive (red), and the alert becomes the key window, in front of other windows.

  <img src="Screenshots/user-notification-alert.png" width="330" alt="An alert asking to delete a photo, with a red Delete button">

- **Local network access is allowed without asking.** The "Allow … to find devices on local networks?" alert is answered with Allow without being shown, and the answer is saved as if you had clicked Allow. Turning an app off in System Settings → Privacy & Security → Local Network still works. Removing an app there makes it ask again, and that is answered with Allow too.

### Login Items & Extensions

- **No notifications about added items.** "Multiple Extensions Added", "Login Item Added", "App Background Activity" and the other notifications about apps adding extensions, login items and background items are no longer shown. The items are added as before, and are listed in System Settings → General → Login Items & Extensions. The notification that asks whether to allow a daemon still shows, since the daemon doesn't run until you answer.

### Privacy alerts

- **Privacy alerts show with AMFI off.** With AMFI off (`amfi_get_out_of_my_way=1`), the kernel marks every app as part of macOS. macOS refused requests from apps not signed by Apple, such as for the camera or microphone, without showing the alert. The alert now shows, and you allow or deny as usual. Permissions that the system-wide `tccd` handles, such as Input Monitoring, are still refused without an alert.

### System Settings

- **The Accessibility pane from before macOS 27.3.** Privacy & Security → Accessibility is a list of apps with switches again, in place of System & App Protection Override with its review sheet, and the separate Accessibility pane for assistive apps. Only the interface changes: macOS enforces access as before. Per-app access can't be seen or changed in this pane.

  <img src="Screenshots/accessibility.png" width="700" alt="The Accessibility pane, a list of apps with switches">

### WindowServer

- **No leaked windows with Appearance set to Auto (FB26102799).** Each time the displays woke, WindowServer created an invisible "Packages Display … Shield" window for every display and never released it, so they piled up until logout. It no longer creates them. WindowServer's sandbox keeps the dylib out, so a separate binary patches the running WindowServer, in memory only. If WindowServer's code isn't what the patch expects, nothing is patched. Windows that leaked before the patch stay until you log out.

### Xcode

- **Claude agent launches with AMFI off.** With AMFI off (`amfi_get_out_of_my_way=1`), the kernel doesn't report the Claude agent's team identifier, so Xcode's signing check fails and Xcode refuses to launch the agent ("trustValidationError"). That check is patched to pass. If Xcode's check function can't be found, nothing is patched, and the agent still doesn't launch.

### Adobe Photoshop

- **Native menu items.** Photoshop's custom menu item views are not installed, so its menus use standard AppKit menu items.
