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
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.createsNewApplicationInstance = YES;
        cfg.addsToRecentItems = NO;
        cfg.arguments = @[ [@"--app-id=" stringByAppendingString:app_id],
                           [@"--app-launch-url-for-shortcuts-menu-item=" stringByAppendingString:u.absoluteString] ];
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:chrome configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *err) {
            (void)app;
            if (err) [[NSWorkspace sharedWorkspace] openURL:u];
        }];
        return 1;
    }
}
