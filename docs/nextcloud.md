# Cloud saves through Nextcloud

This fork adds one thing to [nxnative](https://github.com/seedds/nxnative): a game's save can be shared between iPhone, iPad and Mac through your own Nextcloud instead of iCloud Drive.

## Use

1. In the launcher, under **Cloud saves**, press **Sign In…** in the **Nextcloud** row and enter the server's `https` address.
2. The server's own sign-in page opens, on iPhone and iPad in a window over the launcher, on the Mac in the browser. Sign in and grant access. The window closes by itself, and the row shows the server's name.
3. Do the same on each device, with the same account, once per game (each game is an app of its own).

The app gets an app password of its own, kept in the device's keychain. Your account's password never reaches it. **Sign Out** removes the app password here and asks the server to revoke it; it is also listed in Nextcloud under Settings › Security.

While you are signed in, the folder chosen in **Cloud saves** is not used. When saves come in and go out, what **Play** asks when both devices changed, and the backups are the same as with iCloud Drive ([Cloud saves](settings.md#cloud-saves)).

## On the server

`nxnative Saves/<title ID>/` in your files holds, for each user of the console:

| File | What it is |
|---|---|
| `save.dmsync`, `save_user<N>.dmsync` | The save. Its header has the hash, the time and the device, and nxnative compares only these |
| `save.txt`, `save_user<N>.txt` | The same in words, for you: game, title ID, user, time, device, size and hash. nxnative writes it after each save and never reads it, so it cannot contradict the save: when its hash is not the save's, it is an older note |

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

Everything of this feature is in files of its own: `dm/host/save_sync_webdav.{h,m}`, `dm/ios/Sources/NextcloudSignIn.swift`, their tests (`dm/host/tests/t_save_sync_webdav.m`, `test_save_sync_webdav.py`) and this page. The other files only call in, mostly one line each:

| File | Change |
|---|---|
| `dm/host/save_sync.h` | `etag` in `ss_cloud_id` |
| `dm/host/save_sync.c` | no local folder is made for an address |
| `dm/host/save_sync_apple.m` | fetch and store hand an address over |
| `dm/ios/Sources/CloudSaves.m`, `dm/mac/launcher.c` | `ss_webdav_env` sets `DM_SAVE_SYNC` |
| `dm/ios/Sources/Launcher.swift`, `dm/mac/Launcher.swift` | the Nextcloud row; on iOS also the sign-in's sheet on the outermost view, which outlives a turn of the layout |
| `dm/ios/Sources/SaveSyncReport.swift` | the dialogs name the cloud in use |
| `dm/host/Makefile`, `dm/mac/pack_app.py`, test lists, `docs/env_switches.tsv`, `dm/tools/impact_map.tsv` | the new files are listed |

After a merge, run:

```bash
python3 dm/host/tests/test_save_sync_webdav.py && make -C dm/host/tests save-sync GAME=0100000000010000 && python3 -m unittest dm/ios/tests/test_launcher_storage.py
```
