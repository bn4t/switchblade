// Included by host_sec_tests.m. Pure unit tests for Automation (Apple Events) preflight decision
// policy, browser ordering, and single-prompt-per-pass gating without triggering real TCC dialogs.

static void test_ae_permission_policy(void) {
    // Already granted runs silently whether or not prompting is allowed.
    SEC_CHECK(g2_ae_decide(noErr, false) == G2AeRun);
    SEC_CHECK(g2_ae_decide(noErr, true) == G2AeRun);

    // Undetermined only asks when the caller explicitly permits prompting.
    SEC_CHECK(g2_ae_decide(errAEEventWouldRequireUserConsent, false) == G2AeSkip);
    SEC_CHECK(g2_ae_decide(errAEEventWouldRequireUserConsent, true) == G2AeAsk);

    // Denied, stopped, and malformed targets are always skipped.
    SEC_CHECK(g2_ae_decide(errAEEventNotPermitted, false) == G2AeSkip);
    SEC_CHECK(g2_ae_decide(errAEEventNotPermitted, true) == G2AeSkip);
    SEC_CHECK(g2_ae_decide(procNotFound, false) == G2AeSkip);
    SEC_CHECK(g2_ae_decide(procNotFound, true) == G2AeSkip);
    SEC_CHECK(g2_ae_decide(paramErr, false) == G2AeSkip);
    SEC_CHECK(g2_ae_decide(paramErr, true) == G2AeSkip);

    // Empty or non-running targets return procNotFound before consulting TCC.
    SEC_CHECK(g2_ae_permission(nil, false) == procNotFound);
    SEC_CHECK(g2_ae_permission(@"", true) == procNotFound);
    SEC_CHECK(g2_ae_permission(@"com.anomaly.switchblade.nonexistent.test", true) == procNotFound);

    // Browser ordering keeps table order for nil/unknown and promotes a recognized frontmost browser.
    size_t order[G2_BROWSER_COUNT];
    tabs_build_order(nil, order);
    for (size_t i = 0; i < G2_BROWSER_COUNT; i++) SEC_CHECK(order[i] == i);

    tabs_build_order(@"com.example.unknown", order);
    for (size_t i = 0; i < G2_BROWSER_COUNT; i++) SEC_CHECK(order[i] == i);

    const G2BrowserSpec *table = g2_browsers();
    size_t brave = G2_BROWSER_COUNT, chrome = G2_BROWSER_COUNT, safari = G2_BROWSER_COUNT, arc = G2_BROWSER_COUNT;
    for (size_t i = 0; i < G2_BROWSER_COUNT; i++) {
        if (strcmp(table[i].bundle_id, "com.brave.Browser") == 0) brave = i;
        if (strcmp(table[i].bundle_id, "com.google.Chrome") == 0) chrome = i;
        if (strcmp(table[i].bundle_id, "com.apple.Safari") == 0) safari = i;
        if (strcmp(table[i].bundle_id, "company.thebrowser.Browser") == 0) arc = i;
    }
    SEC_CHECK(brave < G2_BROWSER_COUNT && chrome < G2_BROWSER_COUNT &&
              safari < G2_BROWSER_COUNT && arc < G2_BROWSER_COUNT);

    tabs_build_order(@"com.apple.Safari", order);
    SEC_CHECK(order[0] == safari);
    bool seen[G2_BROWSER_COUNT] = { false };
    for (size_t i = 0; i < G2_BROWSER_COUNT; i++) {
        SEC_CHECK(order[i] < G2_BROWSER_COUNT && !seen[order[i]]);
        seen[order[i]] = true;
    }

    // Three undetermined running browsers: only the preferred one is asked in a single pass.
    OSStatus perms[G2_BROWSER_COUNT];
    for (size_t i = 0; i < G2_BROWSER_COUNT; i++) perms[i] = procNotFound;
    perms[brave] = errAEEventWouldRequireUserConsent;
    perms[chrome] = errAEEventWouldRequireUserConsent;
    perms[safari] = errAEEventWouldRequireUserConsent;

    G2AeDecision plan[G2_BROWSER_COUNT];
    tabs_plan_pass(perms, order, plan);
    SEC_CHECK(plan[safari] == G2AeAsk);
    SEC_CHECK(plan[brave] == G2AeSkip);
    SEC_CHECK(plan[chrome] == G2AeSkip);
    SEC_CHECK(plan[arc] == G2AeSkip);

    // Mixed state: granted runs, denied skips, and only the first undetermined browser asks.
    perms[brave] = noErr;
    perms[chrome] = errAEEventNotPermitted;
    perms[safari] = errAEEventWouldRequireUserConsent;
    perms[arc] = errAEEventWouldRequireUserConsent;
    tabs_plan_pass(perms, order, plan);
    SEC_CHECK(plan[brave] == G2AeRun);
    SEC_CHECK(plan[chrome] == G2AeSkip);
    SEC_CHECK(plan[safari] == G2AeAsk);
    SEC_CHECK(plan[arc] == G2AeSkip);

    // All denied or stopped: nothing runs and nothing asks.
    perms[brave] = errAEEventNotPermitted;
    perms[safari] = errAEEventNotPermitted;
    perms[arc] = procNotFound;
    tabs_plan_pass(perms, order, plan);
    for (size_t i = 0; i < G2_BROWSER_COUNT; i++) SEC_CHECK(plan[i] == G2AeSkip);

    // Blur suppression starts inactive.
    SEC_CHECK(!gui2_tabs_perm_prompt_active());

    // Media AppleScript fallbacks address targets by bundle id to match the preflight check.
    SEC_CHECK([media_music_source(@"com.spotify.client") containsString:@"tell application id \"com.spotify.client\""]);
    SEC_CHECK([media_tab_source(@"com.brave.Browser", false) containsString:@"tell application id \"com.brave.Browser\""]);
}

#include "web_app_mac.m"

// Only a Chrome app installed for exactly this https site may take a link.
static void test_web_app_match(void) {
    NSString *app = @"abcdefghijklmnopabcdefghijklmnop";
    NSDictionary *info = @{ @"CrAppModeShortcutID": app, @"CrAppModeShortcutURL": @"https://music.example.com/?source=pwa", @"CrBundleIdentifier": @"com.google.Chrome" };
    SEC_CHECK([web_app_id_for(info, [NSURL URLWithString:@"https://music.example.com/watch?v=a"]) isEqual:app]);
    for (NSString *other in @[ @"http://music.example.com/", @"https://example.com/", @"https://music.example.com.evil.test/",
                               @"https://music.example.com:8443/", @"https://me@music.example.com/", @"file:///music.example.com" ]) {
        SEC_CHECK(web_app_id_for(info, [NSURL URLWithString:other]) == nil);
    }
    NSMutableDictionary *bad = [info mutableCopy];
    bad[@"CrAppModeShortcutID"] = @"--load-extension=/tmp/x";
    SEC_CHECK(web_app_id_for(bad, [NSURL URLWithString:@"https://music.example.com/"]) == nil);
    SEC_CHECK([web_app_reuse_script([NSURL URLWithString:@"https://music.example.com/watch?v=a"]) containsString:@"set URL of tab 1 of w to \"https://music.example.com/watch?v=a\"\n"]);
    SEC_CHECK(![web_app_reuse_script([NSURL URLWithString:@"https://music.example.com/%22%0Aquit"]) containsString:@"\nquit"]);
    SEC_CHECK(web_app_id_for(nil, [NSURL URLWithString:@"https://music.example.com/"]) == nil);
}

// Photos: opaque tokens and closed gates, without asking for the library or messaging Photos.
// A made-up index: the search never needs the real library here.
static void test_photos_index(void) {
    NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"sb index %d.sqlite", getpid()]]];
    sqlite3 *db = NULL;
    SEC_CHECK(sqlite3_open(file.fileSystemRepresentation, &db) == SQLITE_OK);
    SEC_CHECK(sqlite3_exec(db,
        "create table lexicon(pk integer primary key, lexeme_id integer, category integer, content text);"
        "create table items(pk integer primary key, identifier text, type integer, lexeme_ids blob);"
        "insert into lexicon(lexeme_id,category,content) values(1,3000,'Ada Example'),(2,2050,'Zürich'),(3,4000,'Bench'),"
        "(4,4120,'ada'),(5,4120,'invoice'),(6,4000,'Golden Retriever'),(1,3000,'Addie'),(9,3000,'');"
        "insert into items(identifier,type,lexeme_ids) values"
        "('00000000-0000-0000-0000-00000000000A',1,x'0100000002000000'),('00000000-0000-0000-0000-00000000000B',1,x'0300000004000000'),"
        "('00000000-0000-0000-0000-00000000000C',1,x'0500000006000000FFFFFFFF'),('00000000-0000-0000-0000-00000000000D',2,x'01000000'),"
        "('short',1,x'01000000'),('00000000-0000-0000-0000-00000000000E',1,x'0100');", NULL, NULL, NULL) == SQLITE_OK);
    sqlite3_close(db);
    NSDictionary<NSString *, NSString *> *want = @{
        @"ada": @"A", @"ADD": @"A", @"zur": @"A", @"ada zürich": @"A", @"be": @"B", @"example bench": @"", @"golden retr": @"C",
        @"invo": @"C", @"inv": @"", @"nothing": @"", @"' or 1=1 --": @"", @"%": @"",
    };
    for (NSString *q in want) {
        NSString *why = nil, *got = @"";
        for (NSString *found in photos_index_search(file, q, &why)) got = [got stringByAppendingString:[found substringWithRange:NSMakeRange(35, 1)]];
        SEC_CHECK([got isEqual:want[q]]);
    }
    NSString *why = nil;
    [[NSData dataWithBytes:"not a database" length:14] writeToURL:file atomically:NO];
    SEC_CHECK(photos_index_search(file, @"ada", &why) == nil && [why isEqual:@"unavailable"]);
    chmod(file.fileSystemRepresentation, 0);
    SEC_CHECK(photos_index_search(file, @"ada", &why) == nil && [why isEqual:@"files"]);
    unlink(file.fileSystemRepresentation);
    SEC_CHECK(photos_index_search(file, @"ada", &why) == nil && [why isEqual:@"unavailable"]);
}

static void test_photos_tokens(void) {
    test_photos_index();
    uint64_t a = photos_token(@"AAAA/L0/001");
    uint64_t b = photos_token(@"BBBB/L0/001");
    SEC_CHECK(a != 0 && b != 0 && a != b);
    SEC_CHECK(photos_token(@"AAAA/L0/001") == a);
    SEC_CHECK([photos_identifier(b) isEqual:@"BBBB/L0/001"]);
    SEC_CHECK(photos_identifier(0) == nil && photos_identifier(b + 1) == nil);

    NSAppleEventDescriptor *spec = photos_item_specifier(@"AAAA/L0/001");
    SEC_CHECK(spec.descriptorType == typeObjectSpecifier);
    NSAppleEventDescriptor *ev = photos_event(PhotosEventShow, keyDirectObject, spec);
    SEC_CHECK(ev.eventClass == PhotosEventSuite && ev.eventID == PhotosEventShow);

    SEC_CHECK([photos_payload(7, @[], 0) isEqual:@"OK\t7\t0\n"]);
    SEC_CHECK([photos_error(7, @"denied") isEqual:@"ERR\t7\tdenied\n"]);
    SEC_CHECK(switchblade_mac_photos_search(0, 1, NULL, 0, 0) == 0);
    SEC_CHECK(switchblade_mac_photos_action(0, a, SWITCHBLADE_PHOTOS_OP_OPEN) == 0);
    SEC_CHECK(switchblade_mac_photos_search(0, 0, NULL, 0, 0) == 1);
}
