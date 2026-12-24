// One device's step against a WebDAV server, for test_save_sync_webdav.py: t_save_sync_webdav <command> <save folder> <title ID>, the server in DM_SAVE_SYNC
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "save_sync.h"
#include "save_sync_webdav.h"

int main(int argc, char **argv) {
    if (argc < 4) return 2;
    const char *cmd = argv[1], *save = argv[2], *title = argv[3];
    if (!strcmp(cmd, "send")) printf("%d\n", save_sync_after_exit(save, title));
    else if (!strcmp(cmd, "play")) { int m = save_sync_mount(save, title); printf("%d %d\n", m, save_sync_flush(5000)); }   // a start, and what it has to send
    else if (!strcmp(cmd, "report")) { char b[1024]; if (save_sync_report(save, title, NULL, 20000, b, sizeof b)) return 1; puts(b); }
    else if (!strcmp(cmd, "race")) {   // both saw the same cloud; argv[4] is stored first
        ss_cloud_id id; const char *url = argv[5]; char got[1024]; snprintf(got, sizeof got, "%s.got", argv[4]);
        int f = front_save_sync_fetch(url, got, &id), a = front_save_sync_store(argv[4], url, &id), b = front_save_sync_store(argv[4], url, &id);
        printf("%d %d %d\n", f, a, b);
    } else if (!strcmp(cmd, "env")) {   // the launcher's: the account in the preferences (here an argument, -cloudSaves.nextcloud <address>), and the sign-in's descriptor for the host
        int r = ss_webdav_env(0); const char *v = getenv("DM_SAVE_SYNC"), *fd = getenv("DM_SAVE_SYNC_AUTH_FD"); char b[512] = "";
        if (fd && pread(atoi(fd), b, sizeof b - 1, 0) < 0) b[0] = 0;
        printf("%d %s %d\n", r, v ? v : "-", strstr(b, "password") != NULL && atoi(fd) != atoi(argv[4]));
    } else return 2;
    return 0;
}
