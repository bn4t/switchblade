// Opens a link in the Chrome app the user installed for that site (libs/switchblade_host/mac/web_app_mac.m).
#import <Cocoa/Cocoa.h>
#include "switchblade_internal.h"
#include "switchblade_mac_util.h"

// The Chrome app ID in a web app launcher's Info.plist when that app is `url`'s site, else nil.
static NSString *web_app_id_for(NSDictionary *info, NSURL *url) {
    NSString *app_id = info[@"CrAppModeShortcutID"], *start = info[@"CrAppModeShortcutURL"];
    if (![app_id isKindOfClass:[NSString class]] || ![start isKindOfClass:[NSString class]]) return nil;
    if (![info[@"CrBundleIdentifier"] isEqual:@"com.google.Chrome"]) return nil;
    NSURL *site = [NSURL URLWithString:start];
    if (![url.scheme.lowercaseString isEqualToString:@"https"] || ![site.scheme isEqualToString:@"https"]) return nil;
    if (!url.host || url.user || url.port || site.port || [url.host caseInsensitiveCompare:site.host ?: @""] != NSOrderedSame) return nil;
    NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnop"].invertedSet;
    return app_id.length == 32 && [app_id rangeOfCharacterFromSet:other].location == NSNotFound ? app_id : nil;
}

bool gui2_tabs_run_ok(NSString *bundle, NSString *script);

// Loads `url` in the first one-tab window already on its site: Chrome lists an app's window like any
// other, but it never has a second tab. nil for a URL that could end the script's string.
static NSString *web_app_reuse_script(NSURL *url) {
    NSString *s = url.absoluteString;
    if (!url.host || [s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\"\\\r\n"]].location != NSNotFound) return nil;
    return [NSString stringWithFormat:
        @"if application id \"com.google.Chrome\" is running then\n"
        @"tell application id \"com.google.Chrome\"\n"
        @"repeat with w in windows\n"
        @"if (count of tabs of w) is 1 and (URL of tab 1 of w) starts with \"https://%@/\" then\n"
        @"set URL of tab 1 of w to \"%@\"\n"
        @"set index of w to 1\n"
        @"return \"ok\"\n"
        @"end if\n"
        @"end repeat\n"
        @"end tell\n"
        @"end if\n"
        @"return \"none\"", url.host.lowercaseString, s];
}

static void web_app_launch(NSURL *chrome, NSString *app_id, NSURL *u) {
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    cfg.createsNewApplicationInstance = YES;
    cfg.addsToRecentItems = NO;
    cfg.arguments = @[ [@"--app-id=" stringByAppendingString:app_id],
                       [@"--app-launch-url-for-shortcuts-menu-item=" stringByAppendingString:u.absoluteString] ];
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:chrome configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *err) {
        (void)app;
        if (err) [[NSWorkspace sharedWorkspace] openURL:u];
    }];
}

// Open `url` in the Chrome app installed for its site. 0 when there is none, so the caller can use
// the browser. Chrome drops web links handed to the app's own launcher; these switches are how it
// opens an app's shortcut menu items, and a running Chrome takes them over from the new process.
uint64_t switchblade_mac_open_web_app_url(const uint8_t *url, uint64_t url_len) {
    if (!url || url_len == 0 || url_len >= 4096) return 0;
    @autoreleasepool {
        NSString *s = g2_ns_from_utf8(url, url_len);
        NSURL *u = s ? [NSURL URLWithString:s] : nil;
        NSURL *chrome = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:@"com.google.Chrome"];
        if (!u || !chrome) return 0;
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/Chrome Apps.localized"];
        NSString *app_id = nil;
        for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name.pathExtension isEqualToString:@"app"]) continue;
            NSString *plist = [[dir stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"Contents/Info.plist"];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
            if ((app_id = web_app_id_for(info, u))) break;
        }
        if (!app_id) return 0;
        // The switches always make a new window, so an app that is already open gets the link by script.
        NSRunningApplication *open_app = [NSRunningApplication runningApplicationsWithBundleIdentifier:[@"com.google.Chrome.app." stringByAppendingString:app_id]].firstObject;
        NSString *reuse = open_app ? web_app_reuse_script(u) : nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            bool reused = reuse && gui2_tabs_run_ok(@"com.google.Chrome", reuse);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (reused) [open_app activateWithOptions:0];
                else web_app_launch(chrome, app_id, u);
            });
        });
        return 1;
    }
}
