# Lightroom Classic changes: how they work and how to repair them

This is for whoever has to fix these changes after a Lightroom Classic update, most likely an agent with no memory of how they were made. It covers two changes in `Extensions/Extensions.m`:

- **HDR button:** Lightroom Classic no longer leaves the HDR button disabled for some unedited photos.
- **Sync originals:** Lightroom Classic uploads the original of each photo you sync, not only its smart preview.

They were made on December 28 and 29, 2026, with Lightroom Classic 16.1 (build `202612111216-abc68d7a`), Lightroom 10.1 and macOS 27.4 on Apple silicon. Function positions such as `main/117` and addresses are from that version. Names are more likely to survive an update than positions, so search by name first.

## Start here

1. Run the offline tests. They run Adobe's own code from the installed Lightroom Classic with made-up photos, without network access, so they can't touch a catalog or an Adobe account.

   ```sh
   LightroomClassic/Tools/run-tests.sh
   ```

   They run twice: without the library, then with `~/Extensions`. The expected result with 16.1 is:

   | | HDR button | Sync |
   |---|---|---|
   | Without the library | 3 `FAIL`, 9 `ok` | 4 `FAIL` (the cases marked `*`) |
   | With the library | 12 `ok` | `ALL OK` |

2. Compare the result with [What broke](#what-broke).
3. Read [Rules for working on this](#rules-for-working-on-this) before touching the running app, the catalog or the sync databases.

## Rules for working on this

- Don't edit the catalog or the sync databases. Read copies made with `cp -c`, including the `-wal` files, which have the latest changes, and delete the copies afterwards.
- Don't contact Adobe's servers and don't use the account's login or tokens. Lightroom Classic does all uploading itself, with its own uploader. The account is the owner's real one, so avoid anything that could make it retry quickly or upload many photos at once.
- Ask the owner before launching, quitting or attaching to Lightroom. A library change only takes effect after a restart, which the owner does.
- Test an upload with one photo first, chosen by the owner, and check that its original arrived before more are synced.
- If you find Lightroom in a rare broken state, keep it that way. Read its memory with the `snapshot` tool, which doesn't attach or pause it, and try your steps on another process first.
- Never widen the sync change so that it starts uploading photos that were already synced. The owner asked for that explicitly.

## How Lightroom Classic is built

Most of Lightroom Classic is Lua 5.1, compiled and stripped, in `.lua` files inside its frameworks and plug-ins. In 16.1, all paths are relative to `/Applications/Adobe Lightroom Classic/Adobe Lightroom Classic.app/Contents`:

| Part | Where | What it's for |
|---|---|---|
| AgKernel | `Frameworks/AgKernel.framework` | Lua itself, with its C functions exported |
| AgSubstrate | `Frameworks/AgSubstrate.framework` | Loads Lightroom's own modules (`AgToolkit`, `loadScript_L:`) |
| Develop module | `PlugIns/Develop.lrmodule/Contents/Resources` | `CameraRawController…` and `DevelopBasicPanel` |
| WichitaFoundation | `Frameworks/WichitaFoundation.agtoolkit/Versions/A` | The sync engine, shared with Lightroom |
| WFOzClient | `Frameworks/WFOzClient.framework/Versions/A/Resources` inside WichitaFoundation | `WFCatBinaryUploader`, `LrClassicSyncStatus`, `WFOzDocUtils`, `WFCatFileSpec` |
| WFCore | `Frameworks/WFCore.framework/Versions/A/Resources` inside WichitaFoundation | `Rx`, `KSTableUtils` |

"Oz" is Adobe's name for the cloud, "proxy" is a smart preview, and "master" is an original.

**There are two separate ways to load a module, and mixing them up cost two failed attempts:**

1. **Lightroom's own Lua states** load modules through AgSubstrate, which compiles each one with `AgLua_loadChunkFromBuffer`. The HDR change hooks this. These states also have `AgWFCodeLoader`, which loads WichitaFoundation's modules, but **the uploader doesn't run there**, even though its code can be present.
2. **WichitaFoundation's worker states** do the actual syncing. They use Lua's plain `require` with `package.loaders`. The sync change hooks this. One function prepares every such state. It sets `package.path` with `lua_setfield(L, -2, "path")`, at `0x17b3e8`, called from `0x17c91c` and `0x19fa70` in WichitaFoundation's arm64 code.

## How the hooks are installed

All of it is in `Extensions/Extensions.m`. Search for `LNLightroom`.

- `LNLightroomInstallModuleWrappers` runs when the library loads in a process with the bundle identifier `com.adobe.LightroomClassicCC7`. It looks up the Lua functions with `dlsym`. If one is missing, it stops **without logging anything**, and neither change is active.
- `LNLightroomReplaceImport` replaces one function pointer in the `__DATA,__la_symbol_ptr` section of an image, so only that image's calls are redirected:

  | Image | Import | Replacement | Used for |
  |---|---|---|---|
  | AgSubstrate | `AgLua_loadChunkFromBuffer` | `LNLightroomLoadChunkFromBuffer` | HDR button |
  | WichitaFoundation | `lua_setfield` | `LNLightroomSetField` | Sync originals |

- **Wrappers:** each change is a piece of Lua source in a C string. It receives Adobe's compiled chunk, runs it, and changes some of the functions that it returns. If a wrapper can't be created, Adobe's module is used unchanged.
- **Environments:** Lightroom may set a chunk's environment after loading it, so each wrapper passes its own environment on with `setfenv`. Without that, the module can't find `import` or `require`.

Errors are logged as `Extensions: …`:

```sh
/usr/bin/log show --last 1h --predicate 'process == "Adobe Lightroom Classic" AND eventMessage BEGINSWITH "Extensions: "' --style compact
```

| Message | Meaning |
|---|---|
| `Lightroom's Lua loader import not found` | The HDR hook isn't installed |
| `Lightroom's Lua import for the sync modules not found` | The sync hook isn't installed |
| `could not wrap Lightroom's module …` | The HDR wrapper failed to compile or run |
| `could not add a package loader to Lightroom's Lua state` | The sync loader failed to compile or run |

No message doesn't prove that a hook works. A missing `dlsym` function, a renamed module, or a wrapper that `LNLightroomPackageLoader` had to skip isn't logged. A failure while removing the mark goes to Lightroom's own log (`WFLogger`, `WFCatBinaryUploader`) instead.

## HDR button

### The problem

The button in `DevelopBasicPanel` is enabled only when `changesPermitted` is true and `adjustments.ProcessVersion` is 2012 or newer. A photo without develop settings starts with a placeholder, `{ FetchDefaults = "saved" }`, which has no process version.

Lightroom normally opens a photo twice, first a preview negative and then the final one. In `CameraRawControllerManageNegativeInfo`, accepting the preview replaces the placeholder with the default settings. If the first negative to arrive is already the final one, that step is skipped. The photo keeps the placeholder, so the button stays disabled until switching to another module and back.

A likely trigger is that Lightroom had already loaded the final negative ahead of time. That comes from reading the code and wasn't seen happening.

### The fix

`LNLightroomNegativeInfoWrapper` wraps `useNewInfo` and `useCachedInfo`. After Adobe's function runs, it calls the controller's own `_updateSettingsForNegative(true, settingsID)`, the way Lightroom does when it reopens a photo. That also saves the defaults to the catalog and updates the panels.

**`needsDefaults` has to stay strict.** Develop can lag behind the filmstrip: while the selection moves quickly, the controller has a stand-in for the new photo (without `settingsText`) and still the previous photo's settings. Filling in defaults at that moment could replace a photo's edits. So all of these must be true:

- The negative is final and is the one the controller uses.
- The photo is fully loaded, has the same `fileUuid`, and is still the selected one (`activeImageId`).
- Both the photo's settings and the controller's have `FetchDefaults`.
- The controller has received this photo's own settings since the switch (`_dataServerDevelopSettingsAsText`), and they're empty or a placeholder.

The `UNSAFE` cases in `hdr-tests.lua` cover this. Don't remove a condition to make another case pass.

### Limits

- The bug was intermittent, and the fix hasn't been caught acting on a stuck photo in the app. The tests reproduce the bug with Adobe's own module and show the fix working there.
- Sometimes selecting a photo in the filmstrip doesn't change the photo in Develop. This change doesn't fix that. An unconfirmed lead: Develop marks a photo as selected before it has loaded, and ignores another click on the same photo.

## Sync originals

### The problem

Lightroom Classic has the same uploader as Lightroom, which can upload originals. But it marks every photo it adds to the cloud with `importSource.willNotUploadMaster = true` (`LrCatAssetOperations`), and `WFCatBinaryUploader` skips the originals of marked photos.

An unmarked photo is the opposite: only its original is uploaded, not its preview. So the mark can't simply be left out from the start.

### The fix

1. `LNLightroomSetField` waits for WichitaFoundation to set `package.path` in a Lua state. It then runs `LNLightroomPackageLoader`, once per state (`package.LNExtensions` is the flag).
2. That adds a function at the start of `package.loaders`. For the two modules below, it finds the module through the other loaders and returns it wrapped.
3. **`WFCatBinaryUploader`** (`LN_LIGHTROOM_UPLOADER_WRAPPER`): the uploader's methods are only reachable in the table it passes to `Rx.Class`, so the module gets its own `Rx`, whose `Class` replaces `recordSuccess`. After a `proxy` or `proxy_pano` upload is recorded, it calls the uploader's own `applyRemoveWillNotUploadMasterOverlay(id)`. The uploader then queues the original for the same cloud photo by itself.
4. **`LrClassicSyncStatus`** (`LN_LIGHTROOM_SYNC_STATUS_WRAPPER`): without the mark, Lightroom would show a photo as synced while its original is still uploading. `getAssetSyncStatus` returns `uploading` instead of `synced` until the original is in the cloud.

`LN_LIGHTROOM_NEEDS_ORIGINAL` decides which photos this applies to. All of these must be true:

- The photo was added to the cloud since the change was first installed (`userCreated >= '2026-12-28T21:37:39.000Z'`, UTC). **This is what keeps older photos from uploading by themselves. Don't move it back.**
- It isn't deleted and has no `_spaceId`, which seems to mean that it belongs to a shared space.
- This Mac has a record of its original (`_localOnly.files.original.master`). Photos added on other devices don't, until their original is in the cloud.
- The cloud doesn't have the original yet (`WFOzDocUtils.isOriginalAvailableOnOz`).

### What Lightroom does with errors

- **Failed upload:** it waits about 10 seconds. After three failures, it leaves that photo alone for five minutes and then tries again, for as long as it's open. This is from reading the code.
- **The file changed during its upload:** Adobe's server rejects it, and the record gets `importSource.status.error.all.reason.sha256 = 'does not match'`. The link to the original is marked `invalid`. Lightroom then uploads the changed file again by itself, and the old link stays in `_localOnly.binaryUploadErrors` as `corrupt upload`. This happened with a DNG that was rewritten while its original was uploading, and it was fixed without help after about three minutes.
- **`_localOnly.localOriginalError = 'InvalidLocalOriginal'`:** Lightroom has given up on that original.

A DNG usually changes because **Catalog Settings > Metadata > Automatically write changes into XMP** is on, which stores edits in the DNG itself. The setting can stay on. Waiting for the green checkmark before editing only avoids uploading a photo twice.

### Results

- More than 20 photos synced this way have their originals in both apps' records: DNG, HEIC, JPEG and a 269 MB PSD, including virtual copies. Each virtual copy uploads the original again.
- For the first photo, the file's SHA-256 was the same as the one that both apps recorded. The cloud copy itself was never downloaded and compared.

### Not known

- Syncing a photo whose file is only in iCloud wasn't observed. Lightroom has to download it first.
- About 735 originals that were synced before this change, mostly in May 2024, have a link marked `invalid`, and all of them still have the `willNotUploadMaster` mark. `isOriginalAvailableOnOz` counts such an original as available, so both apps show these photos as synced. They probably changed after their upload and couldn't be replaced because of the mark, so the cloud may have older files. That's a guess based on two photos. **Don't delete local originals because the cloud has a copy.**
- Stacks in Lightroom Classic aren't synced to Lightroom. According to the code, stacks made in Lightroom are separate records that don't change the photos, and Lightroom Classic ignores them. That wasn't tried.

### Syncing a photo again

This is the way to upload an original that was skipped or is out of date. The cloud treats it as a new photo, so its shared links and comments are lost. Edits in Lightroom Classic aren't.

1. Remove the photo from **All Synced Photographs** in the Catalog panel. Removing it from a synced collection isn't enough.
2. Wait until it's gone from Lightroom.
3. **Restart Lightroom Classic.** Without this, it uses the old, deleted cloud ID again and gets stuck.
4. Add the photo to a synced collection again.

To find photos that aren't synced, make a smart collection with **Source > Collection > doesn't contain** and the synced collection's name.

## What broke

| Symptom | Likely cause | What to do |
|---|---|---|
| Neither change works | The library isn't loaded, or a Lua function is no longer exported | [Check the running app](#check-the-running-app), then `nm -gU` on AgKernel for each `LN_LIGHTROOM_LUA_LOAD` name |
| `import not found` in the log | The image was renamed, no longer uses that function, or has its imports elsewhere | [Imports moved](#imports-moved) |
| HDR tests fail with the library | The module, its functions or the controller's fields changed | Disassemble `CameraRawControllerManageNegativeInfo` and compare it with `needsDefaults` |
| HDR tests pass without the library | Adobe fixed the bug, or the test no longer reproduces it | Check the module. If Adobe fixed it, the change can be removed |
| The tests stop at `expected one worker setup function` | The setup code changed | [The worker setup changed](#the-worker-setup-changed) |
| The sync tests stop at `the uploader has changed` | `recordSuccess` or the method that removes the mark was renamed, or the module no longer uses `Rx.Class` | Search `WFCatBinaryUploader` for `willNotUploadMaster` and `Class` |
| Only the uploader cases marked `*` fail | The module is loaded, but the wrapper isn't used or doesn't apply | Check that it still calls `Rx.Class` and that `recordSuccess` still has the parameters `(self, id, url, binary, …)` |
| Only the status cases marked `*` fail | `getAssetSyncStatus` or the status names changed | Disassemble `LrClassicSyncStatus` |
| The tests pass, but only previews are uploaded | The real uploader is loaded in another way than in the tests | [Check the running app](#check-the-running-app) with the memory tools. This is how the first two versions failed |
| A photo stays on `uploading` | A real upload, an error, or no storage left | [Check a photo](#check-a-photo) |
| Lightroom crashes at launch | Possibly a hook, but not necessarily | [Go back](#go-back) first, then look at the crash report |

### Imports moved

`LNLightroomReplaceImport` only looks in `__DATA,__la_symbol_ptr`. An app linked with a newer deployment target has its imports in `__got` or `__auth_got`, usually in `__DATA_CONST`, instead:

```sh
otool -arch arm64 -l "<image>" | grep -A1 'sectname.*\(la_symbol_ptr\|got\)'
```

Then the function has to search those sections too, and make the page writable for the change (`vm_protect` with `VM_PROT_COPY`), since `__DATA_CONST` is read-only. Pointers in `__auth_got` are also signed in an arm64e image.

### The worker setup changed

`find-worker-setup.sh` looks for the function that's passed to `lua_cpcall` right after `luaL_newstate`. In 16.1 that's `0x19fa0c`, which calls the shared setup at `0x17b3e8`. To find them by hand:

```sh
otool -arch arm64 -tV "<WichitaFoundation>" > wf.s
grep -n 'literal pool for: "path"\|literal pool for: "loaders"\|stub for: _luaL_newstate\|stub for: _lua_cpcall' wf.s
```

The string `path` is used in several places. The one in the shared setup is at `0x17b520`.

The hook itself doesn't use an address. It needs WichitaFoundation to call `lua_setfield(L, -2, "path")` on `package`, when `package.loaders` exists and before any module is loaded. If that's no longer how it works, look for another call that happens once per worker state at that point.

`sync-tests.m` also passes Lightroom's version to `AgVersionSetup_init`, with values copied from the 16.1 executable. If the test program crashes before it prints anything, check that structure and the order `KrInit`, `AgVersionSetup_init`, `AgSubstrate_init`.

## Tools

They're all in `LightroomClassic/Tools`.

| Tool | What it does |
|---|---|
| `run-tests.sh [library]` | Runs all offline tests, with the given library or `~/Extensions` |
| `find-worker-setup.sh` | Finds the worker setup function. `run-tests.sh` uses it |
| `luadis.py <module.lua>` | Disassembles a compiled Lua module and follows what each register holds |
| `sync-status.py <catalog.lrcat>` | Shows what both apps recorded about synced photos, from copies |
| `build-memory-tools.sh <folder>` | Builds `snapshot`, `hooks` and `tables` |
| `snapshot <pid> <output>` | Copies a process's memory without attaching to it or pausing it |
| `hooks <snapshot> <library>` | Shows which of the library's Lua functions exist in a snapshot |
| `tables <snapshot>`, then `luaheap.py <snapshot> <key> [keys]` | Prints the Lua tables in a snapshot that have a key |

The tests and tools were made for arm64 and only tried on Apple silicon. In their current form, `sync-status.py` was only tried on a made-up database, and the memory tools only on the test program. Earlier versions of them, with the same logic, were used on the real databases and on Lightroom Classic.

### Read Adobe's code

```sh
app="/Applications/Adobe Lightroom Classic/Adobe Lightroom Classic.app/Contents"
find "$app" -name WFCatBinaryUploader.lua
LightroomClassic/Tools/luadis.py "<path>" > uploader.txt
grep -n "willNotUploadMaster\|recordSuccess" uploader.txt
```

`main/35` in the uploader decides whether to upload an original, `main/117` is `recordSuccess`, and `main/126` removes the mark. In `LrClassicSyncStatus`, `main/7` is `getAssetSyncStatus`. In `CameraRawControllerManageNegativeInfo`, `main/10` does the work of `useCachedInfo` (`main/12`) and `useNewInfo` (`main/13`). If a file isn't readable as Lua 5.1, check its header: it should start with `1b 4c 75 61 51`.

### Check a photo

```sh
LightroomClassic/Tools/sync-status.py "<catalog>.lrcat" --name DSC00001
LightroomClassic/Tools/sync-status.py "<catalog>.lrcat" --problems
```

A photo is done when both apps show `original: yes` with no `error`, and it isn't in the upload queue. `earlier upload errors` can stay after a problem was fixed.

The sync databases are SQLite, with MessagePack records:

- **Lightroom Classic:** `<catalog> Sync.lrdata/<cloud catalog ID>/Managed Catalog.mcat` (records) and `.wfindex` (indexes, such as `needsBinaryUpload` and `classic_asset_sync_status`), next to the catalog.
- **Lightroom:** the same two files in `~/Pictures/Lightroom Library.lrlibrary/<cloud catalog ID>`.
- **A record** is the winning revision's `content` in `revs`, merged with the `annotation` in `docs`, which has what's only local and the links that the server provided.
- **From the catalog to the cloud:** `AgLibraryImageOzAssetIds` in the `.lrcat` has each photo's cloud ID (`image`, `ozAssetId`).

### Check a stuck HDR button

Ask the owner to leave Lightroom as it is, since restarting or switching modules loses the state. [Take a snapshot](#check-the-running-app), then print the Develop controller:

```sh
"<folder>/tables" "<folder>/lightroom"
LightroomClassic/Tools/luaheap.py "<folder>/lightroom" _crSettings activeImageId _changesPermitted _crSettings.ProcessVersion _crSettings.FetchDefaults _libraryImage.id_local _libraryImage.settingsText _dataServerDevelopSettingsAsText
```

There can be more than one controller. Look for the one whose photo is the one on screen (`_libraryImage.id_local` is `Adobe_images.id_local` in the catalog).

- **`_crSettings.FetchDefaults` is there and `ProcessVersion` isn't:** it's this bug, so the fix didn't run or one of its conditions wasn't true. Compare the values with `needsDefaults`.
- **`_changesPermitted` is false:** the photo hasn't finished loading. That's another problem. See `CameraRawControllerManageActiveImage`, which waits for `settingsReady` and `renderReady`.
- **Neither:** start from `DevelopBasicPanel` again.

### Check the running app

First see whether the running app has the installed library. The two numbers must be the same:

```sh
lsof -p $(pgrep -x "Adobe Lightroom Classic") | grep "$HOME/Extensions"
stat -f %i ~/Extensions
```

If they differ, the app was started before the library was installed and has to be restarted. If the library isn't listed, see `inject.sh` and `install.sh`.

If the tests pass but the change does nothing in the app, look at its memory. Sync a photo first, so that the uploader has been loaded. The snapshot can take 10 GB, so check the free space, and delete it afterwards, since it has private data.

```sh
LightroomClassic/Tools/build-memory-tools.sh "<folder>"
"<folder>/snapshot" $(pgrep -x "Adobe Lightroom Classic") "<folder>/lightroom"
"<folder>/hooks" "<folder>/lightroom" ~/Extensions
```

Delete `<folder>` when you're done.

The sync hook is in place only if the function that starts with `methods.recordSuccess = function` has **live closures**. Code that's loaded, or live closures of `local function load(name)` alone, only shows that the loader was added. The second version of this change was declared working because of that mistake.

For the HDR change, look for the function that starts with `return function(controller, info, uuid, settingsID)`, after Develop has been opened. According to the code, it has two live closures for each state that loaded the module.

To try the tools on something other than Lightroom, run `HOLD=60 LightroomClassic/Tools/run-tests.sh` and take a snapshot of `sync-tests` while it stays open.

`snapshot` was only used with System Integrity Protection off. It probably doesn't work on Lightroom with it on.

## Build, install and go back

Build into Xcode's default folder, not into the repository:

```sh
xcodebuild -project Extensions.xcodeproj -scheme Extensions -configuration Debug ONLY_ACTIVE_ARCH=NO build
products=$(xcodebuild -project Extensions.xcodeproj -scheme Extensions -configuration Debug -showBuildSettings 2>/dev/null | awk '$1 == "BUILT_PRODUCTS_DIR" { print $3 }')
library="$products/Extensions.framework/Versions/A/Extensions"
lipo -archs "$library"
LightroomClassic/Tools/run-tests.sh "$library"
```

It must have `x86_64 arm64 arm64e`, because the library is loaded into every app. Test it before installing it, and keep the old one:

```sh
cp ~/Extensions ~/Extensions.previous
cp "$library" ~/Extensions.new && mv -f ~/Extensions.new ~/Extensions
DYLD_INSERT_LIBRARIES=~/Extensions /usr/bin/true && echo loads
```

**Never copy over `~/Extensions` directly.** Running apps have it mapped, and every app launched afterwards would be killed. `install.sh` also installs correctly, but it does more than this needs, such as restarting the Finder and the Dock.

Then ask the owner to restart Lightroom Classic.

### Go back

```sh
mv -f ~/Extensions.previous ~/Extensions
```

To turn off only these changes, remove the call to `LNLightroomInstallModuleWrappers` and build again. Nothing in the catalog has to be undone. Photos whose original hasn't been uploaded yet, but whose mark was already removed, would still upload it, since that's Adobe's own code.

## What was tried and didn't work

1. **Wrapping the sync modules in AgSubstrate's loader**, like the HDR module. They aren't loaded there.
2. **Wrapping `AgWFCodeLoader`**, which does load WichitaFoundation's modules in Lightroom's own states. The hook was present in all 77 of those states, but the uploader runs in the worker states.
3. **Tests with stand-ins for Adobe's loader and helpers.** They passed with both versions above. That's why `sync-tests.m` runs Adobe's own worker setup. Keep it that way.

`KSTableUtils.derefOpt` and other helpers are native code, so the sync modules can't run in a plain Lua interpreter.
