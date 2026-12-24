// Cloud saves on a Nextcloud server (WebDAV): what save_sync_apple.m hands a cloud path to when it is an address (ss_is_address), and the sign-in the launchers keep for it.
#pragma once
#include <string.h>
#include "save_sync.h"

// This file, save_sync_webdav.m and dm/ios/Sources/NextcloudSignIn.swift hold everything of it: the files around them only call in, one line each, so that merging a newer
// version of them stays easy. Keep it so.

// Whether a DM_SAVE_SYNC value (or a cloud path made from one) is an address instead of a folder on this device. Only https is used (save_sync_webdav.m usable)
static inline int ss_is_address(const char *path) { return path && strstr(path, "://") != NULL; }

// front_save_sync_fetch / front_save_sync_store (save_sync.h) over https. The ETag the fetch saw is the condition of the store (If-Match, or If-None-Match: * when
// there was no save), so the server refuses a send over a save that changed since: SS_STORE_STALE
int ss_webdav_fetch(const char *url, const char *local, ss_cloud_id *id);
int ss_webdav_store(const char *local, const char *url, const ss_cloud_id *expected);

// The sign-in: an app password the server made (dm/ios/Sources/NextcloudSignIn.swift), kept in the keychain, bound to the server it is for, and shared by all nxnative games
// of this device that the same developer team signed (save_sync_webdav.m keychain_item). 0, or the keychain's OSStatus
int ss_webdav_auth_save(const char *folder, const char *user, const char *password);
// Forgets it for all of them, and asks the server to revoke it (in the background, at most once: with no connection it stays listed under the account's devices)
void ss_webdav_auth_forget(void);
// The launchers: takes over what another game signed in to or out of since, into this game's preference cloudSaves.nextcloud
void ss_webdav_refresh(void);
// DM_SAVE_SYNC from the account signed in to in the launcher (its preference cloudSaves.nextcloud, a folder's address). It goes before the chosen folder; a DM_SAVE_SYNC from an
// env file or the launch environment goes before both, `from_folder` saying that the value there is only the chosen folder's. 1: DM_SAVE_SYNC is this account's.
// On the Mac it also passes the sign-in on to the host, another program, whose keychain access macOS would ask the player about: in an unlinked file whose descriptor
// DM_SAVE_SYNC_AUTH_FD names, never in the environment itself
int ss_webdav_env(int from_folder);
