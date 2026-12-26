// Cloud saves on a Nextcloud server: see save_sync_webdav.h. Which save wins, the backups and the packed file are save_sync.c's, the same as with iCloud Drive; this file only
// carries save.dmsync to and from EmuMadeNative/Switch/<title ID>/ (The move, below) and writes save.txt beside it, a description for people (write_note).
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <TargetConditionals.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>
#include "save_sync_webdav.h"

#define WLOG(...) do { fprintf(stderr, "[dm] save sync: Nextcloud: " __VA_ARGS__); fputc('\n', stderr); } while (0)
#define WRED(...) do { fprintf(stderr, "[dm] [RED] save sync: Nextcloud: " __VA_ARGS__); fputc('\n', stderr); } while (0)
#define IDLE_S 20      // a request with no progress for this long has failed
#define TOTAL_S 120    // and one that has not ended by then

// ---------- the sign-in ----------
static pthread_mutex_t g_auth_mu = PTHREAD_MUTEX_INITIALIZER;
static NSDictionary *g_auth;     // folder, user, password
static NSString *const kFolder = @"cloudSaves.nextcloud";   // the preference with the folder's address, which the launchers show (NextcloudSignIn.swift Nextcloud.key)
static BOOL g_refused;           // the server refused this sign-in (401): not sent again until there is a new one. Nextcloud slows down an address that keeps failing

// Two items: SHARED is the one every nxnative game of this device reads and writes, OWN is one game's, from before there was a shared one. Which apps reach SHARED is the
// system's to decide: on iOS those of the same developer team, through the keychain group the Xcode project asks for (build_ipa.sh; SecItemAdd takes the first group of an app's
// list, and a build without the entitlement, such as an IPA another tool signs, has only its own: its sign-in stays its own); on the Mac see shared_access
enum { SHARED, OWN };
static NSMutableDictionary *keychain_item(int which) {
    NSString *app = NSBundle.mainBundle.bundleIdentifier ?: @"nxnative";
    return [@{(id)kSecClass: (id)kSecClassGenericPassword, (id)kSecAttrService: which == SHARED ? @"org.nxnative.cloud-saves" : [app stringByAppendingString:@".cloud-saves"], (id)kSecAttrAccount: @"nextcloud"} mutableCopy];
}
static NSDictionary *auth_parse(NSData *data) {
    NSDictionary *d = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![d isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *k in @[@"folder", @"user", @"password"]) if (![d[k] isKindOfClass:NSString.class] || ![d[k] length]) return nil;
    return d;
}
static NSData *auth_read_fd(void) {
    const char *v = getenv("DM_SAVE_SYNC_AUTH_FD"); char *end = NULL;
    if (!v || !*v) return nil;
    long fd = strtol(v, &end, 10); char b[8192];
    if (*end || fd < 3) return nil;
    ssize_t n = pread((int)fd, b, sizeof b, 0);   // pread: the host reads it again after it hands over to itself (execve), and the launcher after the host's exit
    NSData *d = n > 0 && n < (ssize_t)sizeof b ? [NSData dataWithBytes:b length:(NSUInteger)n] : nil;
    memset_s(b, sizeof b, 0, sizeof b);
    return d;
}
static NSDictionary *item_read(int which, BOOL *failed) {   // nil with *failed: the keychain did not say whether there is one
    NSMutableDictionary *q = keychain_item(which); CFTypeRef out = NULL;
    q[(id)kSecReturnData] = @YES;
    OSStatus s = SecItemCopyMatching((__bridge CFDictionaryRef)q, &out);
    if (s == errSecSuccess) return auth_parse(CFBridgingRelease(out));
    if (s != errSecItemNotFound) { *failed = YES; WRED("the keychain did not give the sign-in (error %d)", (int)s); }
    return nil;
}
#if TARGET_OS_OSX
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"   // the login keychain has no other way; the groups iOS uses need a provisioning profile, which these apps do not have
// Without this only the app that made the item reads it, and macOS asks the player for each other game. "Any application" is less than it says: macOS also binds an item to its
// maker's signature (the partition list), so it is any app of the same developer team; for another one, and between ad-hoc signed games, macOS asks as before
static id shared_access(void) {
    SecAccessRef access = NULL;
    if (SecAccessCreate(CFSTR("nxnative cloud saves (Nextcloud)"), NULL, &access) != errSecSuccess) return nil;
    for (id acl in CFBridgingRelease(SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt))) SecACLSetContents((__bridge SecACLRef)acl, NULL, CFSTR("nxnative cloud saves (Nextcloud)"), 0);
    return CFBridgingRelease(access);
}
#pragma clang diagnostic pop
#endif
static OSStatus item_write_shared(NSDictionary *a) {
    NSMutableDictionary *q = keychain_item(SHARED);
    SecItemDelete((__bridge CFDictionaryRef)q);
    q[(id)kSecValueData] = [NSJSONSerialization dataWithJSONObject:a options:0 error:nil];
    q[(id)kSecAttrLabel] = @"nxnative cloud saves (Nextcloud)";
#if TARGET_OS_OSX
    id access = shared_access();
    if (access) q[(id)kSecAttrAccess] = access;
#else
    q[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;   // a send may run in the background with the screen locked
#endif
    return SecItemAdd((__bridge CFDictionaryRef)q, NULL);
}
// The sign-in in effect. A game's own from an earlier version becomes the shared one when there is none yet, and is dropped when it is for the shared one's folder. For another
// folder it stays in effect for that game: its save would otherwise move to another account without the player asking for it
static NSDictionary *keychain_auth(BOOL *failed) {
    *failed = NO;
    NSDictionary *own = item_read(OWN, failed), *shared = item_read(SHARED, failed);
    if (*failed || !own) return own ?: shared;
    if (!shared) {
        OSStatus s = item_write_shared(own);
        if (s != errSecSuccess) { WRED("the keychain did not take the sign-in for all games (error %d)", (int)s); return own; }
        WLOG("this game's sign-in now serves all nxnative games on this device");
    } else if (![shared[@"folder"] isEqual:own[@"folder"]]) return own;
    SecItemDelete((__bridge CFDictionaryRef)keychain_item(OWN));
    return shared ?: own;
}
static NSDictionary *auth_load(void) {   // under g_auth_mu
    if (g_auth) return g_auth;
    if ((g_auth = auth_parse(auth_read_fd()))) return g_auth;
    BOOL failed;
    return g_auth = keychain_auth(&failed);
}
static BOOL usable(NSURL *u) {   // https, or http to this machine itself (the tests): the password goes with every request
    if (!u.host.length) return NO;
    return ![u.scheme caseInsensitiveCompare:@"https"] || (![u.scheme caseInsensitiveCompare:@"http"] && ([u.host isEqualToString:@"127.0.0.1"] || [u.host isEqualToString:@"localhost"]));
}
static BOOL same_server(NSURL *a, NSURL *b) {
    return a.host.length && b.host.length && ![a.host caseInsensitiveCompare:b.host] && ![a.scheme caseInsensitiveCompare:b.scheme] && (a.port ?: @0).intValue == (b.port ?: @0).intValue;
}
static NSString *basic(NSDictionary *a) {
    NSData *d = [[NSString stringWithFormat:@"%@:%@", a[@"user"], a[@"password"]] dataUsingEncoding:NSUTF8StringEncoding];
    return [@"Basic " stringByAppendingString:[d base64EncodedStringWithOptions:0]];
}
static NSString *authorization(NSURL *url) {   // nil: none for this server, or it was refused
    if (!usable(url)) { WRED("DM_SAVE_SYNC is not an https address: not used"); return nil; }
    pthread_mutex_lock(&g_auth_mu);
    NSDictionary *a = auth_load(); BOOL refused = g_refused;
    pthread_mutex_unlock(&g_auth_mu);
    if (!a) { WLOG("not signed in: sign in again in the launcher's Cloud saves"); return nil; }
    if (!same_server(url, [NSURL URLWithString:a[@"folder"]])) { WRED("the sign-in is for another server: sign in again in the launcher's Cloud saves"); return nil; }
    if (refused) { WLOG("the server refused the sign-in: sign in again in the launcher's Cloud saves"); return nil; }
    return basic(a);
}

int ss_webdav_auth_save(const char *folder, const char *user, const char *password) {
    @autoreleasepool {
        if (!folder || !user || !password || !usable([NSURL URLWithString:@(folder)])) return errSecParam;
        NSDictionary *a = @{@"folder": @(folder), @"user": @(user), @"password": @(password)};
        OSStatus s = item_write_shared(a);
        if (s != errSecSuccess) { WRED("the keychain did not take the sign-in (error %d)", (int)s); return (int)s; }
        SecItemDelete((__bridge CFDictionaryRef)keychain_item(OWN));
        pthread_mutex_lock(&g_auth_mu); g_auth = a; g_refused = NO; pthread_mutex_unlock(&g_auth_mu);
        return 0;
    }
}

static int g_fd_ours;   // DM_SAVE_SYNC_AUTH_FD is the one hand_over set
void ss_webdav_refresh(void) {
    if (getenv("DM_SAVE_SYNC_AUTH_FD") && !g_fd_ours) return;   // a sign-in handed to this program
    @autoreleasepool {
        BOOL failed;
        pthread_mutex_lock(&g_auth_mu);
        NSDictionary *a = keychain_auth(&failed);
        if (!failed && a != g_auth && ![a isEqual:g_auth]) { g_auth = a; g_refused = NO; }
        pthread_mutex_unlock(&g_auth_mu);
        if (failed) return;   // locked, or the player refused: what is known stays
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults; NSString *was = [d stringForKey:kFolder];
        if (a && ![a[@"folder"] isEqual:was]) [d setObject:a[@"folder"] forKey:kFolder];
        else if (!a && was) { [d removeObjectForKey:kFolder]; WLOG("signed out"); }
    }
}

#if TARGET_OS_OSX
static void hand_over(void) {
    @autoreleasepool {
        pthread_mutex_lock(&g_auth_mu); NSDictionary *a = auth_load(); pthread_mutex_unlock(&g_auth_mu);
        if (!a) { WLOG("not signed in: sign in again in the launcher's Cloud saves"); return; }
        NSData *d = [NSJSONSerialization dataWithJSONObject:a options:0 error:nil];
        char p[PATH_MAX], num[16];
        snprintf(p, sizeof p, "%s", [NSTemporaryDirectory() stringByAppendingPathComponent:@"nxnative.XXXXXX"].fileSystemRepresentation);
        int fd = mkstemp(p);   // 0600, and gone from the folder before anything is in it; no close-on-exec: the host inherits it
        if (fd < 0) { WRED("cannot pass the sign-in to the game (errno=%d)", errno); return; }
        unlink(p);
        if (write(fd, d.bytes, d.length) != (ssize_t)d.length) { WRED("cannot pass the sign-in to the game (errno=%d)", errno); close(fd); return; }
        snprintf(num, sizeof num, "%d", fd); setenv("DM_SAVE_SYNC_AUTH_FD", num, 1); g_fd_ours = 1;
    }
}
#endif

int ss_webdav_env(int from_folder) {
    static int ours;   // DM_SAVE_SYNC is the one this set
    @autoreleasepool {
        const char *now = getenv("DM_SAVE_SYNC");
        if (!now || ours || from_folder) {
            ss_webdav_refresh();
            NSString *a = [NSUserDefaults.standardUserDefaults stringForKey:kFolder];
            if (a.length) { setenv("DM_SAVE_SYNC", a.UTF8String, 1); ours = 1; WLOG("cloud saves through %s", [NSURL URLWithString:a].host.UTF8String ?: "?"); }
            else if (ours) { unsetenv("DM_SAVE_SYNC"); ours = 0; }   // signed out since
        }
#if TARGET_OS_OSX
        if (ss_is_address(getenv("DM_SAVE_SYNC"))) hand_over();
#endif
        return ours;
    }
}

// ---------- requests ----------
@interface DmWebDAVDelegate : NSObject <NSURLSessionTaskDelegate>
@end
@implementation DmWebDAVDelegate
// No redirect is followed: it would take the save, or the password, to an address the player did not enter, and a PUT comes back from one as a GET
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done { done(nil); }
@end

static NSURLSession *session(void) {
    static NSURLSession *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        c.timeoutIntervalForRequest = IDLE_S; c.timeoutIntervalForResource = TOTAL_S;
        c.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData; c.URLCache = nil;
        c.HTTPShouldSetCookies = NO; c.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever; c.URLCredentialStorage = nil;
        s = [NSURLSession sessionWithConfiguration:c delegate:[DmWebDAVDelegate new] delegateQueue:nil];
    });
    return s;
}
static NSMutableURLRequest *request(NSString *method, NSURL *url) {   // nil: not signed in
    NSString *auth = url ? authorization(url) : nil;
    if (!auth) return nil;
    NSMutableURLRequest *q = [NSMutableURLRequest requestWithURL:url];
    q.HTTPMethod = method;
    [q setValue:auth forHTTPHeaderField:@"Authorization"];
    [q setValue:@"nxnative" forHTTPHeaderField:@"User-Agent"];
    [q setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];   // a server that compresses changes the ETag (Apache's "-gzip")
    return q;
}
static _Thread_local CFAbsoluteTime t_until;   // when not 0, the requests of this thread end by then (settle: the game's start waits for them)
// The status (0: no answer). body: a file to send; into: where the answer's contents go when the status is 200
static int perform(NSURLRequest *q, NSURL *body, const char *into, NSHTTPURLResponse **answer) {
    if (!q) { errno = EACCES; return 0; }
    __block int status = 0, err = EIO; __block NSHTTPURLResponse *resp = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    void (^ended)(NSURLResponse *, NSError *) = ^(NSURLResponse *r, NSError *e) {
        if (e) { err = e.code == NSURLErrorTimedOut ? ETIMEDOUT : EIO; WLOG("%s: %s", q.HTTPMethod.UTF8String, e.localizedDescription.UTF8String ?: "no reason given"); }
        else { resp = (NSHTTPURLResponse *)r; status = (int)resp.statusCode; }
    };
    NSURLSessionTask *t;
    if (into) {
        NSString *to = @(into);
        t = [session() downloadTaskWithRequest:q completionHandler:^(NSURL *file, NSURLResponse *r, NSError *e) {
            ended(r, e);
            if (status == 200) {   // the file is gone once this returns
                NSError *moved = nil;
                unlink(to.fileSystemRepresentation);
                if (![NSFileManager.defaultManager moveItemAtURL:file toURL:[NSURL fileURLWithPath:to] error:&moved]) { status = 0; err = EIO; WRED("cannot keep the download: %s", moved.localizedDescription.UTF8String); }
            }
            dispatch_semaphore_signal(sem);
        }];
    } else if (body) {
        t = [session() uploadTaskWithRequest:q fromFile:body completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) { ended(r, e); dispatch_semaphore_signal(sem); }];
    } else {
        t = [session() dataTaskWithRequest:q completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) { ended(r, e); dispatch_semaphore_signal(sem); }];
    }
    [t resume];
    if (t_until && dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(t_until - CFAbsoluteTimeGetCurrent(), 0) * NSEC_PER_SEC)))) { [t cancel]; dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER); }
    else if (!t_until) dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);   // the session's own limits end it (IDLE_S, TOTAL_S)
    if (status == 401) { pthread_mutex_lock(&g_auth_mu); g_refused = YES; pthread_mutex_unlock(&g_auth_mu); WRED("the server refused the sign-in: sign in again in the launcher's Cloud saves"); }
    if (answer) *answer = resp;
    errno = status ? (status == 401 || status == 403 ? EACCES : EIO) : err;
    return status;
}
static BOOL etag_of(NSHTTPURLResponse *r, char *out, size_t n) {
    NSString *e = [r valueForHTTPHeaderField:@"OC-ETag"] ?: [r valueForHTTPHeaderField:@"ETag"];   // OC-ETag: Nextcloud's own, which a proxy in front of it leaves as it is
    out[0] = 0;
    if ([e hasPrefix:@"W/"]) e = [e substringFromIndex:2];
    if (!e.length || strlen(e.UTF8String) + 3 > n) return NO;
    snprintf(out, n, [e hasPrefix:@"\""] ? "%s" : "\"%s\"", e.UTF8String);
    return YES;
}

static int get(NSURL *url, const char *local, ss_cloud_id *id) {   // 1 = there, 0 = none, -1 = failed
    @autoreleasepool {
        NSHTTPURLResponse *r = nil; char etag[sizeof id->etag];
        int s = perform(request(@"GET", url), nil, local, &r);
        if (s == 404) return 0;
        if (s != 200) { int e = errno; if (s) WLOG("reading the save failed (HTTP %d)", s); errno = e; return -1; }
        // An answer with no ETag is not the WebDAV server's (a login or maintenance page): taken as a save it would read as a damaged one, which is replaced
        if (!etag_of(r, etag, sizeof etag)) { WRED("the answer is not a file of the server (no ETag)"); unlink(local); errno = EIO; return -1; }
        if (id) { struct stat st; id->present = 1; id->size = stat(local, &st) ? 0 : (int64_t)st.st_size; memcpy(id->etag, etag, sizeof etag); }
        return 1;
    }
}

static BOOL make_folder(NSURL *dir, int depth) {   // MKCOL, with the folders above it when they are missing
    int s = perform(request(@"MKCOL", dir), nil, NULL, NULL);
    if (s == 201 || s == 405) return YES;   // 405: it is there
    if ((s != 409 && s != 404) || depth <= 0) { WLOG("making the folder failed (HTTP %d)", s); return NO; }
    return make_folder(dir.URLByDeletingLastPathComponent, depth - 1) && (s = perform(request(@"MKCOL", dir), nil, NULL, NULL), s == 201 || s == 405);
}

// save.txt beside save.dmsync (save_user2.txt beside save_user2.dmsync): which save this is, for someone looking at the folder. It is made from the header of the file just
// sent and nothing reads it back, so it can be missing or old without a save being mistaken: the packed file alone decides. Its hash line says which file it describes.
static void write_note(const char *local, NSURL *save, NSString *etag) {
    ss_meta m;
    if (ss_read(local, NULL, &m)) return;
    if (etag) {   // another device may have sent its save since: its note is the one to keep
        NSHTTPURLResponse *r = nil; char now[128];
        if (perform(request(@"HEAD", save), nil, NULL, &r) != 200 || !etag_of(r, now, sizeof now) || ![etag isEqualToString:@(now)]) return;
    }
    NSString *file = save.lastPathComponent, *stem = file.stringByDeletingPathExtension;
    NSString *user = [stem hasPrefix:@"save_user"] ? [stem substringFromIndex:9] : @"1";
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *game = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    NSISO8601DateFormatter *f = [NSISO8601DateFormatter new];
    NSMutableString *t = [NSMutableString string];
    if (game.length) [t appendFormat:@"Game:     %@\n", game];
    [t appendFormat:@"Title ID: %s\nUser:     %@\nSaved:    %@\nDevice:   %s\nFiles:    %d\nSize:     %lld bytes\nHash:     %s\n\n", m.title, user,
        [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)m.saved]], m.device, m.files, (long long)m.bytes, m.hash];
    [t appendFormat:@"Describes %@, the save itself. This text is for you to read: nxnative does not use it, and editing or deleting it changes nothing.\n", file];
    NSMutableURLRequest *q = request(@"PUT", [save.URLByDeletingLastPathComponent URLByAppendingPathComponent:[stem stringByAppendingPathExtension:@"txt"]]);
    [q setValue:@"text/plain; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    q.HTTPBody = [t dataUsingEncoding:NSUTF8StringEncoding];
    int s = perform(q, nil, NULL, NULL);
    if (s < 200 || s > 299) WLOG("the save is sent, but its description (save.txt) is not (HTTP %d)", s);
}

static int put(const char *local, NSURL *u, const ss_cloud_id *expected) {
    @autoreleasepool {
        if (!local || !u || !expected || (expected->present && !*expected->etag)) { errno = EINVAL; return SS_STORE_ERR; }
        NSMutableURLRequest *q = request(@"PUT", u);
        [q setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
        if (expected->present) [q setValue:@(expected->etag) forHTTPHeaderField:@"If-Match"];
        else [q setValue:@"*" forHTTPHeaderField:@"If-None-Match"];
        NSHTTPURLResponse *r = nil; NSURL *file = [NSURL fileURLWithPath:@(local)];
        int s = perform(q, file, NULL, &r);
        if ((s == 409 || s == 404) && !expected->present && make_folder(u.URLByDeletingLastPathComponent, 4)) s = perform(q, file, NULL, &r);   // the game's first save
        if (s == 412) return SS_STORE_STALE;
        if (s != 200 && s != 201 && s != 204) { int e = errno; WLOG("sending the save failed (HTTP %d)%s", s, s == 507 ? ": no space left in the account" : s == 413 ? ": larger than the server takes" : s == 423 ? ": locked by another device" : ""); errno = e; return SS_STORE_ERR; }
        char etag[128];
        write_note(local, u, etag_of(r, etag, sizeof etag) ? @(etag) : nil);
        return SS_STORE_OK;
    }
}

// PUT of a small file beside the save, over nothing but what was read (own: its ETag, "" for none). The status
static int put_beside(NSURL *u, NSDictionary *content, const char *own) {
    NSMutableURLRequest *q = request(@"PUT", u);
    [q setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (*own) [q setValue:@(own) forHTTPHeaderField:@"If-Match"]; else [q setValue:@"*" forHTTPHeaderField:@"If-None-Match"];
    q.HTTPBody = [NSJSONSerialization dataWithJSONObject:content options:NSJSONWritingSortedKeys error:nil];
    int s = perform(q, nil, NULL, NULL);
    if ((s == 409 || s == 404) && !*own && make_folder(u.URLByDeletingLastPathComponent, 4)) s = perform(q, nil, NULL, NULL);
    return s;
}
static NSDictionary *get_beside(NSURL *u, const char *tmp, char *own, int *known) {   // own: the ETag to put over; *known 0: could not be read now. A damaged file reads as an empty one
    ss_cloud_id id = {0}; int r = get(u, tmp, &id);
    *known = r >= 0; memcpy(own, id.etag, sizeof id.etag);
    if (r <= 0) return nil;
    NSData *b = [NSData dataWithContentsOfFile:@(tmp)]; unlink(tmp);
    NSDictionary *d = b ? [NSJSONSerialization JSONObjectWithData:b options:0 error:nil] : nil;
    return [d isKindOfClass:NSDictionary.class] ? d : nil;
}

// ---------- Steps ----------
// <save>.steps.json says which save was played on from which: [save, from] with the first 16 digits of their hashes, oldest first. The step goes there before its save, so a save sent
// by this version always has one, unless its device had never synced. A device takes the cloud's save without a question only when steps lead from it back to the device's own.
// A save from the old folder has none, nor has one from a version before the steps: such a save is asked about once on each device
#define STEPS_MAX 500
#define STEP_DIGITS 16
static NSURL *steps_of(NSURL *save) { return [save.URLByDeletingPathExtension URLByAppendingPathExtension:@"steps.json"]; }
static NSString *step_id(const char *hash) { return [@(hash) substringToIndex:MIN(strlen(hash), STEP_DIGITS)]; }
static NSMutableArray<NSArray *> *steps_read(NSURL *save, const char *tmp, char *own, int *known) {
    NSMutableArray *out = [NSMutableArray array]; NSArray *a = get_beside(steps_of(save), tmp, own, known)[@"steps"];
    if ([a isKindOfClass:NSArray.class]) for (NSArray *s in a)
        if ([s isKindOfClass:NSArray.class] && s.count == 2 && [s[0] isKindOfClass:NSString.class] && [s[1] isKindOfClass:NSString.class]) [out addObject:s];
    return out;
}
static BOOL steps_lead(NSArray<NSArray *> *steps, NSString *save, NSString *to) {
    NSMutableSet *seen = [NSMutableSet setWithObject:save]; NSMutableArray *next = [NSMutableArray arrayWithObject:save];
    while (next.count) {
        NSString *at = next.lastObject; [next removeLastObject];
        if ([at isEqual:to]) return YES;
        for (NSArray *s in steps) if ([s[0] isEqual:at] && ![seen containsObject:s[1]]) { [seen addObject:s[1]]; [next addObject:s[1]]; }
    }
    return NO;
}
static BOOL step_add(NSURL *save, const char *local, const char *from) {
    ss_meta m; char tmp[PATH_MAX], own[128]; int known, s = 0;
    if (!*from) return YES;
    if (ss_read(local, NULL, &m) != SS_READ_OK) return NO;
    NSArray *step = @[step_id(m.hash), step_id(from)];
    if ([step[0] isEqual:step[1]]) return YES;
    snprintf(tmp, sizeof tmp, "%s.steps", local);
    for (int i = 0; i < 4; i++) {
        NSMutableArray *all = steps_read(save, tmp, own, &known);
        if (!known) return NO;
        if ([all containsObject:step]) return YES;
        [all addObject:step];
        if (all.count > STEPS_MAX) [all removeObjectsInRange:NSMakeRange(0, all.count - STEPS_MAX)];
        s = put_beside(steps_of(save), @{@"about": @"Which save was played on from which. Without this file nxnative asks before it takes a save from here.", @"steps": all}, own);
        if (s >= 200 && s < 300) return YES;
        if (s != 412) break;   // 412: another device added one meanwhile
    }
    WLOG("where the save comes from was not written (HTTP %d): the save is not sent yet", s);
    return NO;
}

// ---------- The move ----------
// Earlier versions keep the saves in "nxnative Saves/<title ID>"; this one in "EmuMadeNative/Switch/<title ID>". The sign-in and the preference go on naming the old folder, since
// games of both versions on one device share them; in_use turns such an address into the folder in use.
// The old folder is only read, never written or removed: a device with an earlier version still plays from it and sends to it. <save>.old-folder.json in the new folder says which of
// its saves is already accounted for there (ETag and hash). One that is not is news, and goes in by itself only when that loses nothing: when the new folder has no save, or still
// the one that came from there. Each write has the ETag it was compared with as its condition, so of two devices moving at once one finds the other's. When both folders' saves
// went on, the player decides, on a device that has one of them (ss_cloud_id.fork, save_sync.h); any other device first takes the new folder's as always, and then has one.
// What a move cut off leaves is a save without its record, which the next fetch, comparing the two hashes, writes.
#define OLD_FOLDER @"/nxnative%20Saves/"
#define NEW_FOLDER @"/EmuMadeNative/Switch/"
#define SETTLE_S 10   // the longest the game's start waits for its answer to reach the server

static NSURL *in_use(const char *url, NSURL **old) {   // *old: the same save in the old folder, nil for a folder that is neither
    NSString *s = @(url); NSRange r = [s rangeOfString:OLD_FOLDER options:NSBackwardsSearch];
    *old = r.length ? [NSURL URLWithString:s] : nil;
    return [NSURL URLWithString:r.length ? [s stringByReplacingCharactersInRange:r withString:NEW_FOLDER] : s];
}
static NSURL *record_of(NSURL *save) { return [save.URLByDeletingPathExtension URLByAppendingPathExtension:@"old-folder.json"]; }
typedef struct { char etag[128], hash[SS_HASH + 1], own[128]; } record;   // the old folder's save, and the record's own ETag: what the next write of it was compared with
static int record_read(NSURL *save, const char *tmp, record *rec) {   // 0, all "" when there is none; -1: not known now
    int known;
    memset(rec, 0, sizeof *rec);
    NSDictionary *d = get_beside(record_of(save), tmp, rec->own, &known);
    if (!known) return -1;
    if (![d[@"etag"] isKindOfClass:NSString.class] || ![d[@"hash"] isKindOfClass:NSString.class]) return 0;   // damaged: as none, so at worst the player is asked
    snprintf(rec->etag, sizeof rec->etag, "%s", [d[@"etag"] UTF8String]); snprintf(rec->hash, sizeof rec->hash, "%s", [d[@"hash"] UTF8String]);
    return 0;
}
static BOOL record_write(NSURL *save, const char *etag, const char *hash, const char *own) {   // only over the record that was read (own; "": none): another device may have a later one
    int s = put_beside(record_of(save), @{@"about": @"The save in the folder 'nxnative Saves' that is already accounted for here. Without this file nxnative asks which save to keep.", @"etag": @(etag), @"hash": @(hash)}, own);
    if (s < 200 || s > 299) { WLOG("the record of the old folder's save was not written (HTTP %d)", s); return NO; }
    return YES;
}

// One look at both folders. As ss_webdav_fetch, or 2: something was moved, look again (which also reads back what was sent)
static int look(NSURL *u, NSURL *old, const char *local, const char *theirs, const char *base, ss_cloud_id *id) {
    int r = get(u, local, id);
    if (r < 0 || !old) return r;
    NSHTTPURLResponse *h = nil; record rec; char now[128];
    int s = perform(request(@"HEAD", old), nil, NULL, &h);
    if (s == 404) return r;
    if (s != 200 || !etag_of(h, now, sizeof now)) { WLOG("the old folder cannot be read now (HTTP %d)", s); errno = EIO; return -1; }
    if (record_read(u, theirs, &rec)) return -1;
    if (!strcmp(rec.etag, now)) return r;
    ss_cloud_id was = {0}; ss_meta o, n; int g = get(old, theirs, &was);
    if (g <= 0) return g ? -1 : r;
    int rr = ss_read(theirs, NULL, &o);
    if (rr == SS_READ_UNAVAILABLE) return -1;
    if (rr == SS_READ_MALFORMED || !o.files || strcasecmp(o.title, old.URLByDeletingLastPathComponent.lastPathComponent.UTF8String)) { WRED("the old folder's save is damaged or another game's: left where it is"); return r; }
    BOOL fork = NO, has_old = !strcmp(base, o.hash);
    if (r) {
        if (ss_read(local, NULL, &n) != SS_READ_OK || !n.files) return r;   // save_sync.c's to judge
        if (!strcmp(n.hash, o.hash) || !strcmp(rec.hash, o.hash)) { record_write(u, was.etag, o.hash, rec.own); return r; }
        fork = strcmp(rec.hash, n.hash) != 0;
        if (fork && !has_old && strcmp(base, n.hash)) return r;
    } else fork = *base && !has_old;   // this device last synced another save: one from the new folder that is gone now, perhaps, and then the old folder's is a step back
    if (fork) {
        WLOG("the old folder's save (from %s) and the one last synced here may each have what the other lacks: not decided without the start", o.device);
        if (!(r && has_old) && rename(theirs, local)) return -1;
        id->fork = 1; memcpy(id->old_hash, o.hash, sizeof id->old_hash); memcpy(id->old_etag, was.etag, sizeof id->old_etag); memcpy(id->record_etag, rec.own, sizeof id->record_etag);
        return 1;
    }
    s = put(theirs, u, id);
    if (s == SS_STORE_ERR) { WLOG("the old folder's save could not be copied to the new one; tried again at the next comparison"); return -1; }
    if (s == SS_STORE_OK) { WLOG("copied the save from the old folder (from %s) to EmuMadeNative/Switch", o.device); record_write(u, was.etag, o.hash, rec.own); }
    return 2;
}
int ss_webdav_fetch(const char *url, const char *local, ss_cloud_id *id) {
    @autoreleasepool {
        ss_cloud_id got; char base[SS_HASH + 1] = "", theirs[PATH_MAX]; NSURL *old, *u = in_use(url, &old); int r = 2;
        if (id) memcpy(base, id->base, sizeof base);
        snprintf(theirs, sizeof theirs, "%s.old", local);
        for (int i = 0; i < 4 && r == 2; i++) { memset(&got, 0, sizeof got); r = look(u, old, local, theirs, base, &got); }
        ss_meta m;
        if (r == 1 && *base && !got.fork && ss_read(local, NULL, &m) == SS_READ_OK && strcmp(m.hash, base)) {
            char own[128]; int known; NSArray *steps = steps_read(u, theirs, own, &known);
            if (!known) { r = -1; errno = EIO; } else got.unrelated = !steps_lead(steps, step_id(m.hash), step_id(base));
        }
        int e = errno;
        unlink(theirs);
        if (r != 1) unlink(local);
        if (id) { if (r == 1) *id = got; else memset(id, 0, sizeof *id); }
        errno = r == 2 ? EAGAIN : e;
        return r == 2 ? -1 : r;
    }
}
int ss_webdav_store(const char *local, const char *url, const ss_cloud_id *expected) {
    @autoreleasepool {
        if (!url || !expected) { errno = EINVAL; return SS_STORE_ERR; }
        NSURL *old, *u = in_use(url, &old);
        if (!expected->fork) return local && step_add(u, local, expected->from) ? put(local, u, expected) : SS_STORE_ERR;
        t_until = CFAbsoluteTimeGetCurrent() + SETTLE_S;
        int r = put(local, u, expected);
        if (r == SS_STORE_OK && !record_write(u, expected->old_etag, expected->old_hash, expected->record_etag)) r = SS_STORE_ERR;
        t_until = 0;
        return r;
    }
}

static void revoke_password(NSDictionary *a) {
    NSRange dav = [a[@"folder"] rangeOfString:@"/remote.php/"];
    if (!a || dav.location == NSNotFound) return;
    NSMutableURLRequest *q = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[[a[@"folder"] substringToIndex:dav.location] stringByAppendingString:@"/ocs/v2.php/core/apppassword"]]];
    q.HTTPMethod = @"DELETE";
    [q setValue:basic(a) forHTTPHeaderField:@"Authorization"];
    [q setValue:@"true" forHTTPHeaderField:@"OCS-APIRequest"];
    [[session() dataTaskWithRequest:q completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (e || ((NSHTTPURLResponse *)r).statusCode != 200) WLOG("the server did not revoke the app password; it can be removed under Settings > Security");
    }] resume];
}
void ss_webdav_auth_forget(void) {
    @autoreleasepool {
        BOOL failed = NO;
        pthread_mutex_lock(&g_auth_mu);
        NSDictionary *own = item_read(OWN, &failed), *shared = item_read(SHARED, &failed);
        g_auth = nil; g_refused = NO;
        SecItemDelete((__bridge CFDictionaryRef)keychain_item(OWN)); SecItemDelete((__bridge CFDictionaryRef)keychain_item(SHARED));
        pthread_mutex_unlock(&g_auth_mu);
        if (g_fd_ours) { unsetenv("DM_SAVE_SYNC_AUTH_FD"); g_fd_ours = 0; }
        revoke_password(shared);
        if (![own isEqual:shared]) revoke_password(own);
    }
}
