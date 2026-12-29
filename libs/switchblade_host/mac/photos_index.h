// Search in the Photos library's own index, without starting Photos (photos_mac.m).
//
// Photos keeps the words its search knows in `database/search/leo.sqlite`: `lexicon` has one row per
// name, place, scene, date or text seen in a picture, and each `items` row lists the numbers of its
// words. The format is Apple's and undocumented, so every surprise reads as "unavailable". The file
// is only ever opened read-only, and nothing from it is kept after a search.
#pragma once
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <sqlite3.h>
#include <unistd.h>

#define PHOTOS_INDEX_WORDS  8u
#define PHOTOS_INDEX_LEXEMES (1u << 22)
#define PHOTOS_INDEX_ASSET  1
#define PHOTOS_INDEX_TEXT   4120 // words read out of a picture, the noisiest kind

// How well a lexicon entry fits a word, one bit each. A word uses only its best kind, so "ben" finds
// the person and not "bench", while an unfinished "zür" still finds Zürich.
enum { PhotosFitWord = 1, PhotosFitPrefix = 2, PhotosFitText = 4, PhotosFitTextPrefix = 8 };

static NSString *photos_index_fold(NSString *s) {
    return [s stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
}

static NSArray<NSString *> *photos_index_words(NSString *s) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *w in [photos_index_fold(s) componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet]) {
        if (w.length && out.count < PHOTOS_INDEX_WORDS) [out addObject:w];
    }
    return out;
}

static uint8_t photos_index_fit(NSArray<NSString *> *entry, NSString *word, bool last, bool text) {
    uint8_t fit = 0;
    for (NSString *w in entry) {
        if ([w isEqualToString:word]) return text ? PhotosFitText : PhotosFitWord;
        if (last && word.length >= (text ? 4u : 2u) && [w hasPrefix:word]) fit = text ? PhotosFitTextPrefix : PhotosFitPrefix;
    }
    return fit;
}

static sqlite3 *photos_index_open(NSURL *file) {
    for (NSString *mode in @[ @"?mode=ro", @"?immutable=1" ]) {
        // A write-ahead log nobody has open can't be joined read-only; the file by itself still reads.
        sqlite3 *db = NULL;
        NSString *uri = [file.absoluteString stringByAppendingString:mode];
        if (sqlite3_open_v2(uri.UTF8String, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL) == SQLITE_OK) {
            sqlite3_busy_timeout(db, 250);
            if (sqlite3_exec(db, "select 1 from items limit 1", NULL, NULL, NULL) == SQLITE_OK) return db;
        }
        sqlite3_close(db);
    }
    return NULL;
}

// Mark which lexemes fit each word: fits[word * stride + lexeme].
static bool photos_index_lexemes(sqlite3 *db, NSArray<NSString *> *words, uint8_t *fits, size_t stride) {
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db, "select lexeme_id, category, content from lexicon where content <> ''", -1, &st, NULL) != SQLITE_OK) return false;
    int rc;
    while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
        @autoreleasepool {
            sqlite3_int64 id = sqlite3_column_int64(st, 0);
            const char *raw = (const char *)sqlite3_column_text(st, 2);
            NSString *content = raw ? [NSString stringWithUTF8String:raw] : nil;
            if (!content || id <= 0 || (size_t)id >= stride) continue;
            bool text = sqlite3_column_int(st, 1) == PHOTOS_INDEX_TEXT;
            NSArray<NSString *> *entry = photos_index_words(content);
            for (NSUInteger w = 0; w < words.count; w++) {
                fits[w * stride + (size_t)id] |= photos_index_fit(entry, words[w], w + 1 == words.count, text);
            }
        }
    }
    sqlite3_finalize(st);
    return rc == SQLITE_DONE;
}

/// Whether macOS denies reading the index, as opposed to it not being there.
static bool photos_index_refused(NSURL *file) {
    int fd = open(file.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) close(fd);
    return fd < 0 && (errno == EPERM || errno == EACCES);
}

/// The library identifiers of every photo and video matching all of `query`'s words, or nil with
/// `*why` set to "files" (macOS refuses the file) or "unavailable".
static NSArray<NSString *> *photos_index_search(NSURL *file, NSString *query, NSString **why) {
    *why = photos_index_refused(file) ? @"files" : @"unavailable";
    NSArray<NSString *> *words = photos_index_words(query);
    sqlite3 *db = photos_index_open(file);
    if (!db) return nil;
    NSMutableArray<NSString *> *out = nil, *ids = [NSMutableArray array];
    uint8_t best[PHOTOS_INDEX_WORDS] = {0};
    int rc = SQLITE_ERROR;
    sqlite3_stmt *st = NULL;
    uint8_t *fits = NULL;
    size_t stride = 0;
    if (sqlite3_prepare_v2(db, "select max(lexeme_id) from lexicon", -1, &st, NULL) == SQLITE_OK && sqlite3_step(st) == SQLITE_ROW) {
        sqlite3_int64 top = sqlite3_column_int64(st, 0);
        if (top >= 0 && top < PHOTOS_INDEX_LEXEMES) stride = (size_t)top + 1;
    }
    sqlite3_finalize(st);
    st = NULL;
    if (stride) fits = calloc(words.count + 1, stride);
    if (!fits || !photos_index_lexemes(db, words, fits, stride)) goto done;
    for (NSUInteger w = 0; w < words.count; w++) {
        uint8_t seen = 0;
        for (size_t i = 0; i < stride; i++) seen |= fits[w * stride + i];
        best[w] = (uint8_t)(seen & -seen);
    }
    if (sqlite3_prepare_v2(db, "select identifier, lexeme_ids from items where type = ?", -1, &st, NULL) != SQLITE_OK) goto done;
    sqlite3_bind_int(st, 1, PHOTOS_INDEX_ASSET);
    while ((rc = sqlite3_step(st)) == SQLITE_ROW) {
        const uint8_t *blob = sqlite3_column_blob(st, 1);
        size_t n = (size_t)sqlite3_column_bytes(st, 1) / 4;
        bool all = blob && words.count > 0;
        for (NSUInteger w = 0; all && w < words.count; w++) {
            bool hit = false;
            for (size_t i = 0; !hit && i < n; i++) {
                uint32_t id;
                memcpy(&id, blob + i * 4, 4);
                hit = id < stride && (fits[w * stride + id] & best[w]) != 0;
            }
            all = hit;
        }
        const char *uuid = all ? (const char *)sqlite3_column_text(st, 0) : NULL;
        if (uuid && strlen(uuid) == 36) [ids addObject:[NSString stringWithFormat:@"%s/L0/001", uuid]];
    }
    if (rc == SQLITE_DONE) out = ids;
done:
    sqlite3_finalize(st);
    free(fits);
    sqlite3_close(db);
    return out;
}
