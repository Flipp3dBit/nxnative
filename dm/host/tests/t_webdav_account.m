// The Nextcloud sign-in all games share (save_sync_webdav.m), against a keychain and preferences in memory: the real ones hold the player's own
#import <Foundation/Foundation.h>
#import <Security/Security.h>
static NSMutableDictionary *g_items;   // service → data
static OSStatus g_fail;                // what every read answers instead
static OSStatus fake_copy(CFDictionaryRef q, CFTypeRef *out) {
    if (g_fail) return g_fail;
    NSData *d = g_items[((__bridge NSDictionary *)q)[(id)kSecAttrService]];
    if (d) *out = CFBridgingRetain(d);
    return d ? errSecSuccess : errSecItemNotFound;
}
static OSStatus fake_add(CFDictionaryRef q, CFTypeRef *out) {
    NSDictionary *d = (__bridge NSDictionary *)q; NSString *s = d[(id)kSecAttrService];
    if (g_items[s]) return errSecDuplicateItem;
    g_items[s] = d[(id)kSecValueData]; return errSecSuccess;
}
static OSStatus fake_delete(CFDictionaryRef q) {
    NSString *s = ((__bridge NSDictionary *)q)[(id)kSecAttrService];
    if (!g_items[s]) return errSecItemNotFound;
    [g_items removeObjectForKey:s]; return errSecSuccess;
}
@interface FakeDefaults : NSObject
+ (FakeDefaults *)standardUserDefaults;
@end
static NSMutableDictionary *g_prefs;
@implementation FakeDefaults
+ (FakeDefaults *)standardUserDefaults { static FakeDefaults *d; return d ?: (d = [FakeDefaults new]); }
- (NSString *)stringForKey:(NSString *)k { return g_prefs[k]; }
- (void)setObject:(id)o forKey:(NSString *)k { g_prefs[k] = o; }
- (void)removeObjectForKey:(NSString *)k { [g_prefs removeObjectForKey:k]; }
@end
#define SecItemCopyMatching fake_copy
#define SecItemAdd fake_add
#define SecItemDelete fake_delete
#define NSUserDefaults FakeDefaults
#include "../save_sync_webdav.m"
#undef NSUserDefaults

int ss_read(const char *f, const char *into, ss_meta *m) { return -1; }   // save_sync.c's, not reached here

static int g_n, g_bad;
#define OK(c, what) do { g_n++; if (!(c)) { g_bad++; printf("FAIL %s (line %d)\n", what, __LINE__); } } while (0)
static NSString *const A = @"https://127.0.0.1:1/remote.php/dav/files/a/nxnative%20Saves", *const B = @"https://127.0.0.1:1/remote.php/dav/files/b/nxnative%20Saves";
static NSData *item(NSString *folder, NSString *pw) { return [NSJSONSerialization dataWithJSONObject:@{@"folder": folder, @"user": @"u", @"password": pw} options:0 error:nil]; }
static NSString *own(void) { return keychain_item(OWN)[(id)kSecAttrService]; }
static NSString *shared(void) { return keychain_item(SHARED)[(id)kSecAttrService]; }
static NSString *pw(void) { pthread_mutex_lock(&g_auth_mu); NSDictionary *a = auth_load(); pthread_mutex_unlock(&g_auth_mu); return a[@"password"]; }
static void start(NSDictionary *items, NSString *pref) {   // a new process
    g_auth = nil; g_refused = NO; g_fail = 0; g_fd_ours = 0; unsetenv("DM_SAVE_SYNC_AUTH_FD"); unsetenv("DM_SAVE_SYNC");
    g_items = [items mutableCopy]; g_prefs = [NSMutableDictionary dictionary]; if (pref) g_prefs[kFolder] = pref;
}

int main(void) { @autoreleasepool {
    start(@{}, nil); ss_webdav_refresh(); OK(!g_prefs[kFolder] && !g_items.count, "not signed in: nothing appears");
    OK(![own() isEqual:shared()], "a game's own item is not the shared one");

    start(@{own(): item(A, @"old")}, A); ss_webdav_refresh();
    OK(g_items[shared()] && !g_items[own()] && [pw() isEqual:@"old"] && [g_prefs[kFolder] isEqual:A], "an earlier version's sign-in becomes the shared one and stays in effect");

    start(@{shared(): item(A, @"new")}, nil); ss_webdav_refresh();
    OK([g_prefs[kFolder] isEqual:A] && [pw() isEqual:@"new"], "a game started for the first time is signed in");

    start(@{shared(): item(A, @"new"), own(): item(A, @"old")}, A); ss_webdav_refresh();
    OK(!g_items[own()] && [pw() isEqual:@"new"], "the same folder: the shared one is used");

    start(@{shared(): item(A, @"new"), own(): item(B, @"old")}, B); ss_webdav_refresh();
    OK(g_items[own()] && [pw() isEqual:@"old"] && [g_prefs[kFolder] isEqual:B], "another folder: this game stays where its save is");
    OK(!ss_webdav_auth_save(A.UTF8String, "u", "again") && !g_items[own()] && [pw() isEqual:@"again"], "until the player signs in again");

    start(@{}, A); ss_webdav_refresh(); OK(!g_prefs[kFolder], "signed out in another game: signed out here");

    start(@{shared(): item(A, @"new")}, A); g_fail = errSecInteractionNotAllowed; ss_webdav_refresh();
    OK([g_prefs[kFolder] isEqual:A] && g_items[shared()], "a keychain that does not answer changes nothing");
    start(@{own(): item(A, @"old")}, A); g_fail = errSecAuthFailed; ss_webdav_refresh(); OK(g_items[own()] && !g_items[shared()], "nor moves anything");

    start(@{shared(): item(A, @"1")}, A); ss_webdav_refresh(); g_refused = YES; ss_webdav_refresh(); OK(g_refused, "a refused sign-in stays refused");
    g_items[shared()] = item(A, @"2"); ss_webdav_refresh(); OK(!g_refused && [pw() isEqual:@"2"], "until another game has a new one");

    start(@{shared(): item(A, @"1")}, nil);
    OK(ss_webdav_env(0) == 1 && !strcmp(getenv("DM_SAVE_SYNC"), A.UTF8String) && getenv("DM_SAVE_SYNC_AUTH_FD"), "Play takes the shared sign-in and hands it to the host");
    [g_items removeAllObjects]; OK(ss_webdav_env(0) == 0 && !getenv("DM_SAVE_SYNC"), "and stops when it is gone");

    start(@{shared(): item(A, @"1"), own(): item(B, @"2")}, B); ss_webdav_refresh(); ss_webdav_auth_forget();
    OK(!g_items.count && !pw(), "signing out leaves neither item"); ss_webdav_refresh(); OK(!g_prefs[kFolder], "nor the preference");

    start(@{}, A); setenv("DM_SAVE_SYNC_AUTH_FD", "99", 1); ss_webdav_refresh(); OK([g_prefs[kFolder] isEqual:A], "a program that was handed a sign-in leaves the preference alone");
    printf("t_webdav_account: %d checks, %d failed\n", g_n, g_bad);
    return g_bad != 0;
} }
