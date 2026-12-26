# Cloud saves through Nextcloud

This fork adds one thing to [nxnative](https://github.com/seedds/nxnative): a game's save can be shared between iPhone, iPad and Mac through your own Nextcloud instead of iCloud Drive.

## Use

1. In the launcher, under **Cloud saves**, press **Sign In…** in the **Nextcloud** row and enter the server's `https` address.
2. The server's own sign-in page opens, on iPhone and iPad in a window over the launcher, on the Mac in the browser. Sign in and grant access. The window closes by itself, and the row shows the server's name.
3. Do the same on each device, with the same account. Once per device is enough: the other nxnative games there use the same sign-in, and a game you install later is signed in from its first start.

The games get an app password of their own, kept in the device's keychain. Your account's password never reaches them. **Sign Out of All Games** removes the app password from this device for every game and asks the server to revoke it; it is also listed in Nextcloud under Settings › Security.

### Which games share it

Games signed by the same developer team, built with this version of the fork or a newer one:

- **iPhone, iPad:** the Xcode project (`--prepare-xcode`) asks for the keychain group `org.nxnative.shared`. An unsigned IPA cannot name the team that will sign it, so each of those games has a sign-in of its own, as has a project made with its own `DM_ENTITLEMENTS`.
- **Mac:** with a signing identity that has a team, such as Developer ID. For an ad-hoc signed app macOS asks once per game whether it may use the item; choose **Always Allow**.

A game that was signed in with an earlier version keeps its sign-in: at its first start after the update it becomes the one for all games. When there is one already, the game takes that one if it is for the same folder; if it is for another server or account, the game stays with its own until you sign in again or sign out in it.

While you are signed in, the folder chosen in **Cloud saves** is not used. When saves come in and go out, what **Play** asks when both devices changed, and the backups are the same as with iCloud Drive ([Cloud saves](settings.md#cloud-saves)).

## On the server

`EmuMadeNative/Switch/<title ID>/` in your files holds, for each user of the console:

| File | What it is |
|---|---|
| `save.dmsync`, `save_user<N>.dmsync` | The save. Its header has the hash, the time and the device, and nxnative compares only these |
| `save.txt`, `save_user<N>.txt` | The same in words, for you: game, title ID, user, time, device, size and hash. nxnative writes it after each save and never reads it, so it cannot contradict the save: when its hash is not the save's, it is an older note |
| `save.old-folder.json`, `save_user<N>.old-folder.json` | Only after a move from the earlier folder: which of its saves is already accounted for here. Without it nxnative may ask again which save to keep |
| `save.steps.json`, `save_user<N>.steps.json` | Which save was played on from which, the last 500. Without it nxnative asks before it takes a save from here |

### The earlier folder

Earlier versions of this fork keep the saves in `nxnative Saves/<title ID>/`. This version copies a save from there the first time it looks and from then on uses the new folder. It only reads the earlier folder and never changes or removes it.

Devices need not be updated at the same time. One that still has the earlier version goes on in the earlier folder:

- What it sends there is copied to the new folder, as long as the save there has not changed since the last copy. The updated devices ask before they take it.
- When both changed, the updated device asks which one to keep, before the start. The other is kept in its backups.
- An updated device also asks when it finds a save only in the earlier folder and last synced a different one itself.
- The device with the earlier version does not see what the updated ones play until it is updated itself.

Delete `nxnative Saves` only once every device has a version with the new folder and has started each game once.

## When Play asks

The question marks which save is newer and gives both dates. The one you pick becomes the save for all your devices, and the other is kept in the backups of the device you picked on.

Picking the older one is asked about once more. When the dates cannot tell which is newer (the same, missing, or ahead of the clock), it says so.

Besides two saves that both changed, Play also asks when the save in Nextcloud was not played on from the one here, for example after you picked another one elsewhere. `save.steps.json` tells which save was played on from which. A save from a version before that file, or from the earlier folder, has no entry there and is asked about once on each device. With iCloud Drive such a save comes in without a question.

## How a save is kept from being overwritten

The download gives the file's ETag. The upload sends it back as `If-Match` (or `If-None-Match: *` when there was no save), and the server refuses it (412) when the file changed meanwhile. The next start then decides between the two saves. An answer that is not a file of the server (a login page, maintenance, a redirect) never counts as a save.

## Limits

- `https` with a certificate the device trusts. A self-signed one has to be installed on the device first.
- The start waits 10 s for the save, and so does each send for its comparison. A very large save on a slow connection may not make it; the game then plays on with the device's save, and nothing is replaced.
- A server that forwards to another address is refused: enter the address the browser ends up on.

## Merging a newer nxnative

```bash
git fetch upstream main && git merge upstream/main
```

Everything of this feature is in files of its own: `dm/host/save_sync_webdav.{h,m}`, `dm/ios/Sources/NextcloudSignIn.swift`, their tests (`dm/host/tests/t_save_sync_webdav.m`, `t_webdav_account.m`, `test_save_sync_webdav.py`) and this page. The other files only call in, mostly one line each:

| File | Change |
|---|---|
| `dm/host/save_sync.h` | `etag`, and `fork` and the fields after it for the earlier folder and the steps, in `ss_cloud_id` |
| `dm/host/save_sync.c` | no local folder is made for an address; the three fetches pass the last synced hash along, a `fork` or an `unrelated` save is decided like a first sync, and `<save>.sync` has a `from` line after a choice |
| `dm/host/save_sync_apple.m` | fetch and store hand an address over |
| `dm/ios/Sources/CloudSaves.m`, `dm/mac/launcher.c` | `ss_webdav_env` sets `DM_SAVE_SYNC`; on the Mac also `ss_webdav_refresh` before the window |
| `dm/ios/tools/build_ipa.sh`, `dm/ios/tests/test_entitlements.py` | the keychain group in the Xcode project's entitlements |
| `dm/ios/Sources/Launcher.swift`, `dm/mac/Launcher.swift` | the Nextcloud row; on iOS also the sign-in's sheet on the outermost view, which outlives a turn of the layout |
| `dm/ios/Sources/SaveSyncReport.swift` | the dialogs name the cloud in use and this device, and say which save is newer |
| `dm/host/Makefile`, `dm/mac/pack_app.py`, test lists, `docs/env_switches.tsv`, `dm/tools/impact_map.tsv` | the new files are listed |

After a merge, run:

```bash
python3 dm/host/tests/test_save_sync_webdav.py && make -C dm/host/tests save-sync GAME=0100000000010000 && python3 -m unittest dm/ios/tests/test_launcher_storage.py dm/ios/tests/test_entitlements.py
```
