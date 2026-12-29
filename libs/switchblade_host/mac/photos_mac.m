// Apple Photos search (libs/switchblade_host/mac/photos_mac.m).
//
// PhotoKit can't search by person, pet, place or scene, so the query goes to Photos itself as its
// scripting command `search for`: the same search as the field in the app. Photos answers with item
// ids; PhotoKit then supplies dates, sizes and pixels. The query is only ever an Apple Event
// parameter, never script source. Blood sees opaque tokens, never a library identifier, and nothing
// here is written to disk.
#if !__has_feature(objc_arc)
#error "libs/switchblade_host/mac requires -fobjc-arc"
#endif
#import <Cocoa/Cocoa.h>
#import <Photos/Photos.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdatomic.h>
#include "switchblade_internal.h"
#include "switchblade_mac_util.h"

#define PHOTOS_BUNDLE     @"com.apple.Photos"
#define PHOTOS_QUERY_MAX  128u
#define PHOTOS_OUT_MAX    240u
#define PHOTOS_COPY_MAX_PX 4096
#define PHOTOS_REPLY_S    12.0

enum { PhotosEventSuite = 'IPXS', PhotosEventSearch = 'srch', PhotosEventShow = 'spot',
       PhotosParamTerm = 'pTrm', PhotosClassItem = 'IPmi' };

static char g_photos_buf[32768];
static G2TsvSlot g_photos_slot = G2_TSV_SLOT_INIT(g_photos_buf, true);
static atomic_uint_fast64_t g_photos_req = 0uLL;
// True while macOS shows a Photos or Automation dialog, so blur never hides the panel under it.
static _Atomic bool g_photos_prompt_active = false;
static _Atomic bool g_photos_refocus = false;

bool gui2_photos_perm_prompt_active(void) { return atomic_load(&g_photos_prompt_active); }
bool gui2_photos_perm_take_refocus(void) { return atomic_exchange(&g_photos_refocus, false); }

static dispatch_queue_t photos_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = g2_serial_queue("com.anomaly.switchblade.photos", QOS_CLASS_USER_INITIATED); });
    return q;
}

// Token n names g_photo_assets[n - 1] for the life of the process, so cached pixels stay valid
// across searches. The table can't outgrow the library.
static pthread_mutex_t g_photo_ids_mu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSString *> *g_photo_assets;
static NSMutableDictionary<NSString *, NSNumber *> *g_photo_tokens;

static uint64_t photos_token(NSString *identifier) {
    pthread_mutex_lock(&g_photo_ids_mu);
    if (!g_photo_assets) {
        g_photo_assets = [NSMutableArray array];
        g_photo_tokens = [NSMutableDictionary dictionary];
    }
    NSNumber *known = g_photo_tokens[identifier];
    if (!known) {
        [g_photo_assets addObject:identifier];
        known = @(g_photo_assets.count);
        g_photo_tokens[identifier] = known;
    }
    pthread_mutex_unlock(&g_photo_ids_mu);
    return known.unsignedLongLongValue;
}

static NSString *photos_identifier(uint64_t token) {
    pthread_mutex_lock(&g_photo_ids_mu);
    NSString *identifier = token && token <= g_photo_assets.count ? g_photo_assets[token - 1] : nil;
    pthread_mutex_unlock(&g_photo_ids_mu);
    return identifier;
}

static bool photos_readable(void) {
    PHAuthorizationStatus s = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    return s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited;
}

static PHAsset *photos_asset(uint64_t token) {
    NSString *identifier = photos_identifier(token);
    if (!identifier || !photos_readable()) return nil;
    return [PHAsset fetchAssetsWithLocalIdentifiers:@[identifier] options:nil].firstObject;
}

static void photos_prompt_begin(void) {
    atomic_store(&g_photos_prompt_active, true);
    dispatch_async(dispatch_get_main_queue(), ^{ [NSApp activateIgnoringOtherApps:YES]; });
}

static void photos_prompt_end(void) {
    atomic_store(&g_photos_refocus, true);
    atomic_store(&g_photos_prompt_active, false);
}

// nil when the library is readable, else the reason. Prompts only when the user opened the view.
static NSString *photos_library_gate(bool may_prompt) {
    PHAuthorizationStatus s = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (s == PHAuthorizationStatusNotDetermined) {
        if (!may_prompt) return @"prompt";
        photos_prompt_begin();
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus got) {
            (void)got;
            dispatch_semaphore_signal(done);
        }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        photos_prompt_end();
        s = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    }
    if (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited) return nil;
    return s == PHAuthorizationStatusNotDetermined ? @"prompt" : @"denied";
}

// Start Photos hidden and without taking focus. A user who already has it open sees no change.
static bool photos_ensure_running(void) {
    if (g2_bundle_is_running(PHOTOS_BUNDLE)) return true;
    NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:PHOTOS_BUNDLE];
    if (!url) return false;
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    cfg.activates = NO;
    cfg.hides = YES;
    cfg.addsToRecentItems = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block bool ok = false;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *error) {
        ok = app != nil && error == nil;
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) != 0) return false;
    return ok;
}

static NSString *photos_automation_gate(bool may_prompt) {
    if (!photos_ensure_running()) return @"unavailable";
    OSStatus st = g2_ae_permission(PHOTOS_BUNDLE, false);
    if (g2_ae_decide(st, may_prompt) == G2AeAsk) {
        photos_prompt_begin();
        st = g2_ae_permission(PHOTOS_BUNDLE, true);
        photos_prompt_end();
    }
    if (st == noErr) return nil;
    if (st == errAEEventWouldRequireUserConsent) return @"prompt";
    return st == errAEEventNotPermitted ? @"automation" : @"unavailable";
}

static NSAppleEventDescriptor *photos_event(AEEventID event, AEKeyword key, NSAppleEventDescriptor *param) {
    NSAppleEventDescriptor *ev = [NSAppleEventDescriptor
        appleEventWithEventClass:PhotosEventSuite eventID:event
        targetDescriptor:[NSAppleEventDescriptor descriptorWithBundleIdentifier:PHOTOS_BUNDLE]
        returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
    [ev setParamDescriptor:param forKeyword:key];
    return ev;
}

static NSAppleEventDescriptor *photos_send(NSAppleEventDescriptor *ev) {
    NSError *error = nil;
    NSAppleEventDescriptor *reply = [ev sendEventWithOptions:NSAppleEventSendWaitForReply | NSAppleEventSendNeverInteract
                                                    timeout:PHOTOS_REPLY_S error:&error];
    if (!reply || error || [reply paramDescriptorForKeyword:keyErrorNumber].int32Value != 0) return nil;
    return reply;
}

static NSString *photos_item_id(NSAppleEventDescriptor *item) {
    NSAppleEventDescriptor *rec = [item coerceToDescriptorType:typeAERecord] ?: item;
    NSString *identifier = [rec descriptorForKeyword:keyAEKeyData].stringValue;
    return identifier.length && identifier.length < 256 ? identifier : nil;
}

// Every match's identifier, or nil when Photos didn't answer.
static NSArray<NSString *> *photos_match_ids(NSString *query) {
    NSAppleEventDescriptor *reply = photos_send(photos_event(PhotosEventSearch, PhotosParamTerm,
        [NSAppleEventDescriptor descriptorWithString:query]));
    if (!reply) return nil;
    NSAppleEventDescriptor *found = [reply paramDescriptorForKeyword:keyDirectObject];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    if (!found) return ids;
    if (found.descriptorType != typeAEList) {
        NSString *only = photos_item_id(found);
        if (only) [ids addObject:only];
        return ids;
    }
    for (NSInteger i = 1; i <= found.numberOfItems; i++) {
        @autoreleasepool {
            NSString *identifier = photos_item_id([found descriptorAtIndex:i]);
            if (identifier) [ids addObject:identifier];
        }
    }
    return ids;
}

static NSString *photos_error(uint64_t seq, NSString *why) {
    return [NSString stringWithFormat:@"ERR\t%llu\t%@\n", (unsigned long long)seq, why];
}

// Newest first. `total` counts every match; only the first PHOTOS_OUT_MAX are listed.
static NSString *photos_payload(uint64_t seq, NSArray<PHAsset *> *assets, NSUInteger total) {
    NSMutableString *out = [NSMutableString stringWithFormat:@"OK\t%llu\t%lu\n", (unsigned long long)seq, (unsigned long)total];
    NSUInteger n = MIN(assets.count, (NSUInteger)PHOTOS_OUT_MAX);
    for (NSUInteger i = 0; i < n; i++) {
        PHAsset *a = assets[i];
        double taken = a.creationDate.timeIntervalSince1970;
        [out appendFormat:@"P\t%llu\t%lld\t%lu\t%lu\t%d\t%lld\n", (unsigned long long)photos_token(a.localIdentifier),
            (long long)taken, (unsigned long)a.pixelWidth, (unsigned long)a.pixelHeight,
            a.mediaType == PHAssetMediaTypeVideo ? 1 : 0, (long long)a.duration];
    }
    return out;
}

static NSArray<PHAsset *> *photos_assets(PHFetchResult<PHAsset *> *found) {
    NSMutableArray<PHAsset *> *out = [NSMutableArray arrayWithCapacity:found.count];
    [found enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
        (void)i; (void)stop;
        if (a.mediaType == PHAssetMediaTypeImage || a.mediaType == PHAssetMediaTypeVideo) [out addObject:a];
    }];
    [out sortUsingComparator:^NSComparisonResult(PHAsset *a, PHAsset *b) {
        return [b.creationDate ?: NSDate.distantPast compare:a.creationDate ?: NSDate.distantPast];
    }];
    return out;
}

static NSString *photos_recent(uint64_t seq) {
    PHFetchOptions *opts = [PHFetchOptions new];
    opts.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    opts.fetchLimit = PHOTOS_OUT_MAX;
    NSArray<PHAsset *> *assets = photos_assets([PHAsset fetchAssetsWithOptions:opts]);
    return photos_payload(seq, assets, assets.count);
}

static NSString *photos_run(uint64_t seq, NSString *query, bool may_prompt) {
    NSString *why = photos_library_gate(may_prompt);
    if (why) return photos_error(seq, why);
    // Ask for both grants while the user is looking at the view, not at their first query.
    if (!query.length && !may_prompt) return photos_recent(seq);
    why = photos_automation_gate(may_prompt);
    if (why) return photos_error(seq, why);
    if (!query.length) return photos_recent(seq);
    if (atomic_load(&g_photos_req) != seq) return nil;
    NSArray<NSString *> *ids = photos_match_ids(query);
    if (!ids) return photos_error(seq, @"unavailable");
    if (!ids.count) return photos_payload(seq, @[], 0);
    NSArray<PHAsset *> *assets = photos_assets([PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil]);
    return photos_payload(seq, assets, assets.count);
}

uint64_t switchblade_mac_photos_search(uint64_t host, uint64_t seq, const uint8_t *query, uint64_t query_len, uint64_t may_prompt) {
    if (seq == 0) {
        atomic_store(&g_photos_req, 0uLL);
        (void)g2_tsv_slot_next_seq(&g_photos_slot);
        uint8_t discard = 0;
        (void)g2_tsv_slot_read(&g_photos_slot, &discard, 1u, true);
        return 1u;
    }
    uint64_t h = switchblade_desktop_live_host(host);
    if (!h || (query_len > 0 && !query)) return 0u;
    NSString *text = query_len ? g2_ns_from_utf8(query, g2_utf8_floor(query, (size_t)query_len, PHOTOS_QUERY_MAX)) : @"";
    if (!text) return 0u;
    atomic_store(&g_photos_req, seq);
    uint64_t slot_seq = g2_tsv_slot_next_seq(&g_photos_slot);
    dispatch_async(photos_queue(), ^{
        @autoreleasepool {
            if (atomic_load(&g_photos_req) != seq) return;
            NSString *payload = photos_run(seq, text, may_prompt != 0);
            if (!payload || !g2_tsv_slot_store(&g_photos_slot, slot_seq, payload)) return;
            switchblade_desktop_notify_host(h, SWITCHBLADE_MENU_PHOTOS_READY);
        }
    });
    return 1u;
}

uint64_t switchblade_mac_photos_read(uint64_t host, uint8_t *buf, uint64_t cap) {
    (void)host;
    return g2_tsv_slot_read(&g_photos_slot, buf, cap, true);
}

// ---------------------------------------------------------------------------------------------
// Pixels
// ---------------------------------------------------------------------------------------------

static CGImageRef photos_copy_cg(NSImage *image) {
    CGImageRef cg = image ? [image CGImageForProposedRect:NULL context:nil hints:nil] : NULL;
    return cg ? CGImageRetain(cg) : NULL;
}

// Runs on the serial thumbnail worker. Local pixels only: an original that lives in iCloud still has
// a local thumbnail, which arrives as the "degraded" result.
CGImageRef switchblade_photo_thumbnail_copy(uint64_t token, uint16_t pw, uint16_t ph) {
    PHAsset *asset = photos_asset(token);
    if (!asset) return NULL;
    PHImageRequestOptions *opts = [PHImageRequestOptions new];
    opts.networkAccessAllowed = NO;
    opts.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    opts.resizeMode = PHImageRequestOptionsResizeModeFast;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSObject *lock = [NSObject new];
    __block NSImage *best = nil;
    __block bool finished = false;
    PHImageRequestID req = [PHImageManager.defaultManager requestImageForAsset:asset targetSize:CGSizeMake(pw, ph)
        contentMode:PHImageContentModeAspectFill options:opts resultHandler:^(NSImage *image, NSDictionary *info) {
            @synchronized (lock) {
                if (finished) return;
                if (image) best = image;
                if ([info[PHImageResultIsDegradedKey] boolValue]) return;
                finished = true;
            }
            dispatch_semaphore_signal(done);
        }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) {
        [PHImageManager.defaultManager cancelImageRequest:req];
    }
    @synchronized (lock) {
        finished = true;
        return photos_copy_cg(best);
    }
}

// PNG of the photo at up to 4096 px. The re-encode drops location and camera metadata.
static NSData *photos_png(PHAsset *asset) {
    PHImageRequestOptions *opts = [PHImageRequestOptions new];
    opts.synchronous = YES;
    opts.networkAccessAllowed = YES;
    __block NSData *raw = nil;
    [PHImageManager.defaultManager requestImageDataAndOrientationForAsset:asset options:opts
        resultHandler:^(NSData *data, NSString *uti, CGImagePropertyOrientation o, NSDictionary *info) {
            (void)uti; (void)o; (void)info;
            raw = data;
        }];
    CGImageSourceRef src = raw.length ? CGImageSourceCreateWithData((__bridge CFDataRef)raw, NULL) : NULL;
    if (!src) return nil;
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(PHOTOS_COPY_MAX_PX),
    });
    CFRelease(src);
    if (!cg) return nil;
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    bool ok = false;
    if (dst) {
        CGImageDestinationAddImage(dst, cg, NULL);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CGImageRelease(cg);
    return ok ? png : nil;
}

static bool photos_copy(uint64_t token) {
    PHAsset *asset = photos_asset(token);
    if (!asset || asset.mediaType != PHAssetMediaTypeImage) return false;
    NSData *png = photos_png(asset);
    if (!png) return false;
    __block bool ok = false;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        ok = [pb setData:png forType:NSPasteboardTypePNG];
    });
    return ok;
}

static NSAppleEventDescriptor *photos_item_specifier(NSString *identifier) {
    NSAppleEventDescriptor *rec = [NSAppleEventDescriptor recordDescriptor];
    [rec setDescriptor:[NSAppleEventDescriptor descriptorWithTypeCode:PhotosClassItem] forKeyword:keyAEDesiredClass];
    [rec setDescriptor:[NSAppleEventDescriptor nullDescriptor] forKeyword:keyAEContainer];
    [rec setDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:formUniqueID] forKeyword:keyAEKeyForm];
    [rec setDescriptor:[NSAppleEventDescriptor descriptorWithString:identifier] forKeyword:keyAEKeyData];
    return [rec coerceToDescriptorType:typeObjectSpecifier];
}

static bool photos_open(uint64_t token) {
    NSString *identifier = photos_identifier(token);
    NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:PHOTOS_BUNDLE];
    if (!identifier || !url || photos_automation_gate(false)) return false;
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    dispatch_semaphore_t up = dispatch_semaphore_create(0);
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:cfg completionHandler:^(NSRunningApplication *app, NSError *error) {
        (void)app; (void)error;
        dispatch_semaphore_signal(up);
    }];
    (void)dispatch_semaphore_wait(up, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    return photos_send(photos_event(PhotosEventShow, keyDirectObject, photos_item_specifier(identifier))) != nil;
}

uint64_t switchblade_mac_photos_action(uint64_t host, uint64_t token, uint64_t op) {
    uint64_t h = switchblade_desktop_live_host(host);
    if (!h) return 0u;
    if (op == SWITCHBLADE_PHOTOS_OP_LIBRARY_SETTINGS) {
        return desktop_open_pref_pane(@"x-apple.systempreferences:com.apple.preference.security?Privacy_Photos");
    }
    if (op == SWITCHBLADE_PHOTOS_OP_AUTOMATION_SETTINGS) {
        return desktop_open_pref_pane(@"x-apple.systempreferences:com.apple.preference.security?Privacy_Automation");
    }
    if (!photos_identifier(token) || (op != SWITCHBLADE_PHOTOS_OP_OPEN && op != SWITCHBLADE_PHOTOS_OP_COPY)) return 0u;
    // Not the search queue: a slow iCloud download must not hold up the next search.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            bool ok = op == SWITCHBLADE_PHOTOS_OP_OPEN ? photos_open(token) : photos_copy(token);
            // b is the operation when it worked and its negative when it didn't; 0 means new results.
            switchblade_desktop_notify_b(h, SWITCHBLADE_MENU_PHOTOS_READY, ok ? (int32_t)op : -(int32_t)op);
        }
    });
    return 1u;
}
