# Extensions

Extensions fixes bugs and adds options to AppKit, Finder, Safari and other macOS apps. It's a dynamic library that loads into apps, their XPC services and background agents in your login session.

[Fixes and improvements](#fixes--improvements) are always on. You can toggle the overrides in the [Feature Flags & Overrides](#feature-flags--overrides).

## Installation

**Before installing the Extensions dylib**, make sure to switch all existing permissions in **Privacy & Security → Accessibility** to be global using the retarded Apple scary sheet. You will not be able to change them after reverting to the old UI.

Building Extensions requires Xcode. To load it into Apple apps, disable SIP and library validation and relax AMFI as described in [Take Control of macOS](https://gist.github.com/LeoNatan/b1cf77e1a0df2558f02631656e596408).

**Extensions grants apps local network access without asking.** Review the [privacy and security changes](#privacy-and-security) before installing.

Run these commands to install or update Extensions.

```bash
[ -d ~/Developer/Extensions ] || git clone https://github.com/LeoNatan/Extensions.git ~/Developer/Extensions
git -C ~/Developer/Extensions pull --ff-only && ~/Developer/Extensions/install.sh
```

If you cloned the repo elsewhere, run `./install.sh` there after pulling or making changes.

The installer copies the library to `~/Extensions` and sets up two LaunchDaemons that run as root. One configures your login session to load the library. The other patches [WindowServer](#windowserver) in memory to prevent a window leak.

Finder, the Dock and several background services restart during installation. Relaunch other apps to pick up the changes.

## Fixes & Improvements

### Privacy and security

- **Local network access** is automatic. To block an app, switch it off in **System Settings → Privacy & Security → Local Network**. If you remove it from the list, it gets access again on its next request.
- **Keychain Access** opens without a Touch ID or password prompt. Revealing a saved password still requires authentication.
- **Safari** launches faster by skipping file hashes for extensions and their containing apps. It still checks signatures, signing certificates and revocation.
- **Xcode** bypasses a signing identity check so the Claude agent can launch with AMFI off.
- **Camera and microphone prompts** work again with AMFI off. Some requests, including Input Monitoring, still fail silently.
- **Login items, background items and extensions** no longer trigger notifications when added. macOS still asks you to approve daemons that need permission to run.

### Finder

Custom folder symbols appear in the sidebar in Finder and in Open and Save dialogs.

<img src="Screenshots/finder-sidebar.png" width="770" alt="Custom folder symbols in a Finder window and its sidebar">

Finder now shows a server icon in the sidebar for NAS devices that identify themselves as an Xserve, including Synology models.

Finder hides the unused chevron next to the window title. In grouped lists, the rows no longer jump when you start dragging an item.

### Safari

Clearing the Downloads list removes its button from the toolbar. Normally, the buttons next to it jump to the left, then slide back. Now they stay where they are.

<img src="Screenshots/safari-toolbar-before.gif" width="270" alt="The toolbar buttons jump to the left and slide back as the Downloads button disappears">

<img src="Screenshots/safari-toolbar-after.gif" width="270" alt="The toolbar buttons stay in place as the Downloads button disappears">



Icons in the Bookmarks menu keep their size after you type in the address bar.

Click **Export** in the certificate viewer to save a certificate as PEM, DER or PKCS #7. PEM and PKCS #7 can include the certificate chain.

<img src="Screenshots/safari-certificate.png" width="440" alt="Safari's certificate viewer with the Export button"> <img src="Screenshots/safari-export.png" width="330" alt="Certificate export formats">

### Keychain Access

Opening a certificate, PKCS #7 or PKCS #12 file brings up a preview. Click **Install** to import the certificates.

<img src="Screenshots/keychain-preview.png" width="500" alt="Preview of four certificates in a PKCS #7 file">

### Terminal

The window keeps its size when you open or close tabs or toggle the find bar. You can resize it smoothly or fill the screen without snapping to whole rows and columns.

<img src="Screenshots/terminal-window-size.png" width="650" alt="Terminal keeps its size as the find bar and tab bar open and close">

### Screenshots

Light glass no longer turns dark gray in single-window screenshots (**Command-Shift-4**, then **Space**), including HDR captures.

| Before | After |
| --- | --- |
| <img src="Screenshots/window-screenshot-before.png" width="330" alt="Window with dark gray glass"> | <img src="Screenshots/alert-standard.png" width="330" alt="Same window with light glass"> |

### Menu bar

When your Mac is running on battery, the menu bar on every display turns amber at 15% and red below 7%.

<img src="Screenshots/low-battery-amber.png" width="310" alt="Amber menu bar at 12%"> <img src="Screenshots/low-battery-red.png" width="310" alt="Red menu bar at 5%">

### Alerts

Alerts ignore the `NSConvolutionOverride1` corner radius setting so the help button stays in place.

<img src="Screenshots/alert-radius-after.png" width="330" alt="Help button inside the alert corner">

System alerts, such as when attempting to delete a photo from Apple's library, are now made key and their accept button is set as destructive.

<img src="Screenshots/user-notification-alert.png" width="330" alt="Photo deletion alert with a destructive Delete button">

### System Settings

**Privacy & Security → Accessibility** returns to a single list of apps with switches. macOS still enforces per-app access rules, but you can't view or edit them here.

<img src="Screenshots/accessibility.png" width="700" alt="Accessibility settings with a list of apps and switches">

### WindowServer

With Appearance set to **Auto**, WindowServer leaves an invisible window behind each time a display wakes (FB26102799). The patch prevents this on macOS builds it recognizes. Logging out clears any windows that accumulated before installation.

### Other changes

- The input source you select stays active when you release the shortcut keys.
- Device Hub and Safari's Develop menu show device icons again (Apple broke it in 27.4 b1).
- Pages, Numbers and Keynote hide Apple Creator Studio prompts and disable premium features.
- Photoshop uses standard AppKit menus.
- Lightroom Classic no longer grays out the HDR button for some unedited photos.
- Lightroom Classic uploads the original of each photo you sync, not only its smart preview.
- AppKit builds the Debug menu, if enabled, the first time you use it, which speeds up app launch.

## Feature Flags & Overrides

To use these, first enable the AppKit debug menu:

```bash
defaults write -g _NS_4445425547 -bool YES
```

The menu will appear the next time you launch an app.

### Overrides

Open **AppKit Debug → Léo's Overrides** in Finder. Changes apply to all apps. In sandboxed apps, the menu is read-only and overrides cannot be modified from that app; instead, use something like Finder.

<img src="Screenshots/overrides-menu.png" width="617" alt="Léo's Overrides in the AppKit Debug menu">

| Override | Effect |
| --- | --- |
| Legacy Traffic Lights | Restores the window buttons from before Liquid Glass. |
| Green Button Enlarges | Click to zoom or fill the window, depending on your title bar setting in **Desktop & Dock**. Option-click to enter full screen. |
| Wide Alert Layout | Puts the icon on the left and the buttons in a row. |
| Disable Grammar Animation | Underlines grammar suggestions without the shimmer. |
| Disable Writing Tools | Removes Writing Tools from menus and hides the button next to selected text. |
| Disable Live Activities | Hides Live Activities and the System & App Protection Override indicator. Screen recordings use the old stop button in the menu bar. |
| AppKit View Hierarchy for Catalyst | Switches the view debugger from UIKit to AppKit for Mac Catalyst apps. Only available in Xcode. |

Most changes take effect immediately. After toggling **Disable Live Activities**, run `~/Extensions-Inject.sh` or log out and back in.

| | Off | On |
| --- | --- | --- |
| Legacy Traffic Lights | <img src="Screenshots/traffic-lights-standard.png" width="310" alt="Standard traffic lights"> | <img src="Screenshots/traffic-lights-legacy.png" width="310" alt="Legacy traffic lights"> |
| Wide Alert Layout | <img src="Screenshots/alert-standard.png" width="240" alt="Standard alert"> | <img src="Screenshots/alert-wide.png" width="310" alt="Wide alert"> |
| Disable Live Activities | <img src="Screenshots/live-activities-on.png" width="310" alt="Menu bar with a Live Activity"> | <img src="Screenshots/live-activities-off.png" width="310" alt="Menu bar without the Live Activity"> |

### Feature Flags

In the app you want to change, choose **AppKit Debug → Feature Flags → Record Feature Flag Requests**. Relaunch the app to record flags it checks at startup.

Choose **Show Requested Feature Flags…** to review the flags and turn them on or off. Changes take effect the next time you open that app.

If the app stops working, hold **Option-Shift** while opening it. This skips overrides for one launch so you can change them or remove the overrides.

<img src="Screenshots/feature-flags.png" width="700" alt="Feature flags requested by Finder">
