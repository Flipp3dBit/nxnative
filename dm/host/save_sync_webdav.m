// Cloud saves on a Nextcloud server: see save_sync_webdav.h. Which save wins, the backups and the packed file are save_sync.c's, the same as with iCloud Drive; this file only
// carries save.dmsync to and from <folder>/<title ID>/ and writes save.txt beside it, a description for people (write_note).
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
static BOOL g_refused;           // the server refused this sign-in (401): not sent again until there is a new one. Nextcloud slows down an address that keeps failing

static NSMutableDictionary *keychain_item(void) {
    NSString *app = NSBundle.mainBundle.bundleIdentifier ?: @"nxnative";
    return [@{(id)kSecClass: (id)kSecClassGenericPassword, (id)kSecAttrService: [app stringByAppendingString:@".cloud-saves"], (id)kSecAttrAccount: @"nextcloud"} mutableCopy];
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
static NSDictionary *auth_load(void) {   // under g_auth_mu
    if (g_auth) return g_auth;
    if ((g_auth = auth_parse(auth_read_fd()))) return g_auth;
    NSMutableDictionary *q = keychain_item(); CFTypeRef out = NULL;
    q[(id)kSecReturnData] = @YES;
    OSStatus s = SecItemCopyMatching((__bridge CFDictionaryRef)q, &out);
    if (s == errSecSuccess) g_auth = auth_parse(CFBridgingRelease(out));
    else if (s != errSecItemNotFound) WRED("the keychain did not give the sign-in (error %d)", (int)s);
    return g_auth;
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
        NSData *data = [NSJSONSerialization dataWithJSONObject:a options:0 error:nil];
        NSMutableDictionary *q = keychain_item();
        SecItemDelete((__bridge CFDictionaryRef)q);
        q[(id)kSecValueData] = data;
        q[(id)kSecAttrLabel] = @"nxnative cloud saves (Nextcloud)";
#if !TARGET_OS_OSX
        q[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;   // a send may run in the background with the screen locked
#endif
        OSStatus s = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
        if (s != errSecSuccess) { WRED("the keychain did not take the sign-in (error %d)", (int)s); return (int)s; }
        pthread_mutex_lock(&g_auth_mu); g_auth = a; g_refused = NO; pthread_mutex_unlock(&g_auth_mu);
        return 0;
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
        snprintf(num, sizeof num, "%d", fd); setenv("DM_SAVE_SYNC_AUTH_FD", num, 1);
    }
}
#endif

int ss_webdav_env(int from_folder) {
    static int ours;   // DM_SAVE_SYNC is the one this set
    @autoreleasepool {
        const char *now = getenv("DM_SAVE_SYNC");
        if (!now || ours || from_folder) {
            NSString *a = [NSUserDefaults.standardUserDefaults stringForKey:@"cloudSaves.nextcloud"];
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
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);   // the session's own limits end it (IDLE_S, TOTAL_S)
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

int ss_webdav_fetch(const char *url, const char *local, ss_cloud_id *id) {
    @autoreleasepool {
        if (id) memset(id, 0, sizeof *id);
        NSHTTPURLResponse *r = nil; char etag[sizeof id->etag];
        int s = perform(request(@"GET", [NSURL URLWithString:@(url)]), nil, local, &r);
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

int ss_webdav_store(const char *local, const char *url, const ss_cloud_id *expected) {
    @autoreleasepool {
        if (!local || !url || !expected || (expected->present && !*expected->etag)) { errno = EINVAL; return SS_STORE_ERR; }
        NSURL *u = [NSURL URLWithString:@(url)];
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

void ss_webdav_auth_forget(void) {
    @autoreleasepool {
        pthread_mutex_lock(&g_auth_mu);
        NSDictionary *a = auth_load(); g_auth = nil; g_refused = NO;
        pthread_mutex_unlock(&g_auth_mu);
        SecItemDelete((__bridge CFDictionaryRef)keychain_item());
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
}
