// Addons on the device: the catalog (https://github.com/paulstraw/slashplayed-addons, whose README has
// addons.json's schema), GitHub links, a zip reader over zlib, each game's record of what Slashplayed
// installed, and the installs, updates, and removals (spaddons.h). Settings' Addons screen
// (spaddonsscreen.swift) and the start screen's check run them on one serial queue (the device's side, at the
// end), never once a game has started: the game reads its AddOns in this process (sp_addons_hold).
//
// Nothing here hosts or builds an addon: each file is its author's, from the URL the catalog (or the GitHub
// release) gives, checked against the catalog's size and SHA-256 before a byte of it is unpacked. Zips come
// from third parties, so the reader refuses any path that could land outside the folder it names, symlinks,
// and anything it can't check (zip64, encryption, other compression methods), and every entry's size and CRC
// are checked as it's inflated. Each folder is unpacked under Library/ and swapped into AddOns in one rename
// (renamex_np's RENAME_SWAP when it's there already), so a game never sees half a folder.
#import "spaddons.h"
#include <CommonCrypto/CommonDigest.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>
#include <zlib.h>

// A zip that big is no addon (All The Things, among the largest, is 19 MB packed): refused before it's
// read, and its unpacked total too, so a crafted one can't fill the device.
static const NSUInteger max_zip = 300u << 20, max_unpacked = 1u << 30;

// Slashplayed's own addons (sp_addons_place): never listed, installed over, or removed here.
static BOOL ours(NSString *folder) {
    for (NSString *mine in @[@"SPMovie", @"SPHover", @"SPKeyboard"])
        if ([folder caseInsensitiveCompare:mine] == NSOrderedSame) return YES;
    return NO;
}

// A folder name WoW loads and that's safe to make: no separators, no dot names (the catalog's build.py FOLDER).
static BOOL folder_name_ok(NSString *name) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ re = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9!][A-Za-z0-9 _.!+-]*$" options:0 error:nil]; });
    return [name isKindOfClass:NSString.class] && name.length <= 128 &&
           [re numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] == 1;
}

static NSString *hex(const uint8_t *b, size_t n) {
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

static NSString *sha256(NSData *d) {
    uint8_t md[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, md);
    return hex(md, sizeof md);
}

// ---- the zip reader: the central directory, then each entry's local header and data (stored or raw deflate)

@interface SPZipEntry : NSObject
@property NSString *name;
@property uint32_t crc, csize, usize, local;
@property uint16_t method;
@end
@implementation SPZipEntry
@end

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t le32(const uint8_t *p) { return le16(p) | (uint32_t)le16(p + 2) << 16; }

// Why `name` can't be unpacked as it stands, or nil (build.py's read_zip refuses the same).
static NSString *unsafe_name(NSString *name) {
    if (!name.length || [name hasPrefix:@"/"] || [name containsString:@"\\"] || [name containsString:@":"] ||
        [name rangeOfString:@"\0"].location != NSNotFound)
        return @"an unsafe path";
    for (NSString *part in [name componentsSeparatedByString:@"/"])
        if ([part isEqual:@"."] || [part isEqual:@".."]) return @"an unsafe path";
    return nil;
}

// Every entry, in the central directory's order; nil and *problem if any one can't be trusted.
static NSArray<SPZipEntry *> *zip_entries(NSData *zip, NSString **problem) {
    const uint8_t *b = zip.bytes;
    NSUInteger n = zip.length;
    NSInteger eocd = -1;
    for (NSInteger i = (NSInteger)n - 22; i >= 0 && i >= (NSInteger)n - 22 - 0xFFFF; i--)
        if (le32(b + i) == 0x06054b50) { eocd = i; break; }
    if (eocd < 0) { *problem = @"it isn't a zip"; return nil; }
    uint16_t count = le16(b + eocd + 10);
    uint32_t cd_size = le32(b + eocd + 12), cd_off = le32(b + eocd + 16);
    if (le16(b + eocd + 4) || le16(b + eocd + 6)) { *problem = @"it's a zip split across files"; return nil; }
    if (count == 0xFFFF || cd_size == 0xFFFFFFFF || cd_off == 0xFFFFFFFF) { *problem = @"it's a zip64, which isn't read here"; return nil; }
    if ((uint64_t)cd_off + cd_size > (uint64_t)eocd) { *problem = @"the zip is damaged"; return nil; }
    NSMutableArray<SPZipEntry *> *entries = [NSMutableArray arrayWithCapacity:count];
    uint64_t unpacked = 0;
    NSUInteger p = cd_off, end = cd_off + cd_size;
    for (uint16_t i = 0; i < count; i++) {
        if (p + 46 > end || le32(b + p) != 0x02014b50) { *problem = @"the zip is damaged"; return nil; }
        uint16_t made = le16(b + p + 4), flags = le16(b + p + 8), method = le16(b + p + 10);
        uint16_t name_len = le16(b + p + 28), extra_len = le16(b + p + 30), comment_len = le16(b + p + 32);
        uint32_t external = le32(b + p + 38);
        if (p + 46 + name_len + extra_len + comment_len > end) { *problem = @"the zip is damaged"; return nil; }
        SPZipEntry *e = [SPZipEntry new];
        e.crc = le32(b + p + 16);
        e.csize = le32(b + p + 20);
        e.usize = le32(b + p + 24);
        e.local = le32(b + p + 42);
        e.method = method;
        e.name = [[NSString alloc] initWithBytes:b + p + 46 length:name_len encoding:NSUTF8StringEncoding];
        p += 46 + name_len + extra_len + comment_len;
        if (!e.name) { *problem = @"a name in the zip isn't UTF-8"; return nil; }
        NSString *why = unsafe_name(e.name);
        if (!why && (made >> 8) == 3 && ((external >> 16) & S_IFMT) == S_IFLNK) why = @"a symlink";
        if (!why && (flags & 1)) why = @"an encrypted file";
        if (!why && (e.csize == 0xFFFFFFFF || e.usize == 0xFFFFFFFF || e.local == 0xFFFFFFFF)) why = @"a zip64 entry";
        if (!why && method != 0 && method != 8) why = [NSString stringWithFormat:@"compression method %u", method];
        if (why) { *problem = [NSString stringWithFormat:@"the zip has %@ (%@)", why, e.name]; return nil; }
        if ((unpacked += e.usize) > max_unpacked) { *problem = @"the zip unpacks to more than 1 GB"; return nil; }
        [entries addObject:e];
    }
    return entries;
}

// An entry's bytes, handed to `sink` a piece at a time, so a file that inflates to a GB never sits in memory; its
// size and CRC are checked at the end. NO and *problem if they're wrong, or if `sink` can't take a piece.
static BOOL zip_each(NSData *zip, SPZipEntry *e, BOOL (^sink)(const void *bytes, size_t length), NSString **problem) {
    const uint8_t *b = zip.bytes;
    uint64_t at = e.local;
    if (at + 30 > zip.length || le32(b + at) != 0x04034b50) { *problem = [@"the zip is damaged at " stringByAppendingString:e.name]; return NO; }
    at += 30 + le16(b + at + 26) + le16(b + at + 28);
    if (at + e.csize > zip.length) { *problem = [@"the zip is cut short at " stringByAppendingString:e.name]; return NO; }
    __block uLong crc = crc32(0, NULL, 0);
    BOOL (^take)(const void *, size_t) = ^BOOL(const void *bytes, size_t length) {
        crc = crc32(crc, bytes, (uInt)length);
        return sink(bytes, length);
    };
    BOOL whole = NO, taken = YES;
    if (e.method == 0) {
        if ((whole = e.csize == e.usize)) taken = take(b + at, e.csize);
    } else {
        uint8_t piece[1 << 15];
        z_stream z = {0};
        if (inflateInit2(&z, -MAX_WBITS) == Z_OK) {
            z.next_in = (Bytef *)b + at;
            z.avail_in = e.csize;
            int r;
            do {
                z.next_out = piece;
                z.avail_out = sizeof piece;
                r = inflate(&z, Z_NO_FLUSH);
                if (z.total_out > e.usize) break;  // more than the size it was let in with
                taken = take(piece, sizeof piece - z.avail_out);
            } while (r == Z_OK && taken);
            // An empty entry may hold no stream at all (Z_BUF_ERROR).
            whole = (r == Z_STREAM_END || (r == Z_BUF_ERROR && !e.usize)) && z.total_out == e.usize;
            inflateEnd(&z);
        }
    }
    if (!taken) *problem = [@"couldn't write " stringByAppendingString:e.name];
    else if (!whole || (uint32_t)crc != e.crc) *problem = [@"the zip is damaged at " stringByAppendingString:e.name];
    else return YES;
    return NO;
}

// A TOC's bytes, in memory: they're a few KB, so a big one is refused rather than read.
static NSData *zip_toc(NSData *zip, SPZipEntry *e, NSString **problem) {
    if (e.usize > 4u << 20) { *problem = [@"the zip has a TOC that's too big at " stringByAppendingString:e.name]; return nil; }
    NSMutableData *out = [NSMutableData dataWithCapacity:e.usize];
    return zip_each(zip, e, ^BOOL(const void *bytes, size_t length) { [out appendBytes:bytes length:length]; return YES; }, problem) ? out : nil;
}

static BOOL zip_write(NSData *zip, SPZipEntry *e, NSString *path, NSString **problem) {
    FILE *f = fopen(path.fileSystemRepresentation, "wb");
    if (!f) { *problem = [@"couldn't write " stringByAppendingString:e.name]; return NO; }
    BOOL ok = zip_each(zip, e, ^BOOL(const void *bytes, size_t length) { return fwrite(bytes, 1, length, f) == length; }, problem);
    if (fclose(f) != 0 && ok) { *problem = [@"couldn't write " stringByAppendingString:e.name]; ok = NO; }  // the disk filled
    return ok;
}

// ---- TOCs

// A TOC's "## Name: value" fields, by lowercased name.
static NSDictionary<NSString *, NSString *> *toc_fields(NSData *data) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
                     ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\uFEFF \t"]];
        if (![line hasPrefix:@"##"]) continue;
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *key = [[line substringWithRange:NSMakeRange(2, colon.location - 2)]
                         stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
        NSString *value = [[line substringFromIndex:NSMaxRange(colon)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (key.length && !fields[key]) fields[key] = value;
    }
    return fields;
}

// The numbers in a field ("11509, 120105").
static NSArray<NSNumber *> *numbers(NSString *text) {
    NSMutableArray *out = [NSMutableArray array];
    NSScanner *s = [NSScanner scannerWithString:text ?: @""];
    s.charactersToBeSkipped = [NSCharacterSet.decimalDigitCharacterSet invertedSet];
    NSInteger n;
    while ([s scanInteger:&n]) [out addObject:@(n)];
    return out;
}

// WoW reads Dependencies, RequiredDeps, and any field starting with Dep as required.
static NSArray<NSString *> *toc_requires(NSDictionary<NSString *, NSString *> *fields) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *key in fields)
        if ([key isEqual:@"dependencies"] || [key isEqual:@"requireddeps"] || [key hasPrefix:@"dep"])
            for (NSString *d in [fields[key] componentsSeparatedByString:@","]) {
                NSString *name = [d stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (name.length) [out addObject:name];
            }
    return out;
}

// A TOC's text without WoW's color and texture escapes (|cffrrggbb, |r, |T...|t).
static NSString *plain(NSString *s) {
    if (!s) return nil;
    NSString *out = [s stringByReplacingOccurrencesOfString:@"\\|c[0-9A-Fa-f]{8}|\\|r|\\|T[^|]*\\|t" withString:@""
                                                    options:NSRegularExpressionSearch range:NSMakeRange(0, s.length)];
    out = [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    return out.length ? out : nil;
}

static NSArray<NSString *> *case_sorted(NSSet<NSString *> *set) {
    return [set.allObjects sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
}

NSArray<NSDictionary *> *sp_zip_addon_folders(NSData *zip, NSArray<NSNumber *> **interfaces_out, NSArray<NSString *> **requires_out,
                                              NSString **problem) {
    NSArray<SPZipEntry *> *entries = zip_entries(zip, problem);
    if (!entries) return nil;
    NSMutableSet<NSString *> *tops = [NSMutableSet set];
    for (SPZipEntry *e in entries) {
        NSRange slash = [e.name rangeOfString:@"/"];
        if (slash.location != NSNotFound) [tops addObject:[e.name substringToIndex:slash.location]];
    }
    NSMutableArray<NSDictionary *> *folders = [NSMutableArray array];
    NSMutableArray<SPZipEntry *> *tocs = [NSMutableArray array];
    for (NSString *top in case_sorted(tops)) {
        NSString *prefix = [top stringByAppendingString:@"/"];
        BOOL addon = NO;
        for (SPZipEntry *e in entries) {
            NSString *rest = [e.name hasPrefix:prefix] ? [e.name substringFromIndex:prefix.length] : nil;
            if (![rest hasSuffix:@".toc"] || [rest containsString:@"/"]) continue;
            [tocs addObject:e];
            if ([rest.stringByDeletingPathExtension hasPrefix:top]) addon = YES;
        }
        if (!addon) continue;
        if (!folder_name_ok(top)) { *problem = [NSString stringWithFormat:@"the zip has a folder WoW can't load (%@)", top]; return nil; }
        [folders addObject:@{@"name": top, @"path": prefix}];
    }
    if (!folders.count) { *problem = @"the zip has no addon folder (one with a TOC named after it)"; return nil; }
    NSMutableSet<NSNumber *> *interfaces = [NSMutableSet set];
    NSMutableSet<NSString *> *deps = [NSMutableSet set], *inside = [NSMutableSet set];
    for (NSDictionary *f in folders) [inside addObject:[f[@"name"] lowercaseString]];
    for (SPZipEntry *e in tocs) {
        if (![inside containsObject:[e.name componentsSeparatedByString:@"/"][0].lowercaseString]) continue;
        NSData *data = zip_toc(zip, e, problem);
        if (!data) return nil;
        NSDictionary *fields = toc_fields(data);
        [interfaces addObjectsFromArray:numbers(fields[@"interface"])];
        for (NSString *d in toc_requires(fields))
            if (![inside containsObject:d.lowercaseString]) [deps addObject:d];
    }
    if (interfaces_out) *interfaces_out = [interfaces.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if (requires_out) *requires_out = case_sorted(deps);
    return folders;
}

BOOL sp_zip_unpack(NSData *zip, NSArray<NSDictionary *> *folders, NSString *into, NSString **problem) {
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *f in folders) {
        if (![f isKindOfClass:NSDictionary.class]) { *problem = @"its folders can't be read"; return NO; }
        NSString *name = f[@"name"], *path = f[@"path"];
        if (!folder_name_ok(name) || ours(name)) {
            *problem = [NSString stringWithFormat:@"it names a folder that can't be installed (%@)", name];
            return NO;
        }
        if (![path isKindOfClass:NSString.class] || ![path hasSuffix:@"/"] || unsafe_name(path)) {
            *problem = [NSString stringWithFormat:@"it names an unsafe path for %@", name];
            return NO;
        }
        // Twice, or twice but for case, they'd be one folder or two depending on the disk.
        if ([seen containsObject:name.lowercaseString]) {
            *problem = [NSString stringWithFormat:@"it names %@ twice", name];
            return NO;
        }
        [seen addObject:name.lowercaseString];
    }
    NSArray<SPZipEntry *> *entries = zip_entries(zip, problem);
    if (!entries) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSDictionary *f in folders) {
        NSString *path = f[@"path"], *dir = [into stringByAppendingPathComponent:f[@"name"]];
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
            *problem = [@"couldn't make a folder for " stringByAppendingString:f[@"name"]];
            return NO;
        }
        NSUInteger files = 0;
        // A pool per entry, so nothing made for one stays until the caller's drains. What went wrong is made in that pool too, and
        // *problem doesn't retain it, so it leaves the pool in a strong variable.
        NSString *why = nil;
        for (SPZipEntry *e in entries) {
            @autoreleasepool {
                if (![e.name hasPrefix:path] || e.name.length == path.length) continue;
                NSString *dest = [dir stringByAppendingPathComponent:[e.name substringFromIndex:path.length]];
                if ([e.name hasSuffix:@"/"]) {
                    [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil];
                    continue;
                }
                NSString *bad = nil;
                [fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
                if (!zip_write(zip, e, dest, &bad)) { why = bad; break; }
                files++;
            }
        }
        if (why) { *problem = why; return NO; }
        if (!files) {
            *problem = [NSString stringWithFormat:@"it has nothing for %@", f[@"name"]];
            return NO;
        }
    }
    return YES;
}

// ---- the catalog

static NSArray *array(id value) { return [value isKindOfClass:NSArray.class] ? value : nil; }

NSDictionary *sp_addons_catalog(NSData *json, NSString **problem) {
    id d = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    if (![d isKindOfClass:NSDictionary.class] || ![d[@"addons"] isKindOfClass:NSArray.class]) {
        *problem = @"The addon catalog couldn't be read.";
        return nil;
    }
    if (![d[@"schema"] isEqual:@1]) {
        *problem = @"The addon catalog needs a newer Slashplayed.";
        return nil;
    }
    return d;
}

NSArray<NSDictionary *> *sp_addons_offered(NSDictionary *catalog, NSString *flavor) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *a in catalog[@"addons"]) {
        if (![a isKindOfClass:NSDictionary.class] || ![a[@"id"] isKindOfClass:NSString.class]) continue;
        for (NSDictionary *f in array(a[@"files"]))
            if ([f isKindOfClass:NSDictionary.class] && [f[@"flavors"] isKindOfClass:NSArray.class] && [f[@"flavors"] containsObject:flavor]) {
                NSMutableDictionary *e = [a mutableCopy];
                e[@"file"] = f;
                e[@"source"] = @"catalog";
                if (![e[@"name"] isKindOfClass:NSString.class]) e[@"name"] = a[@"id"];
                [out addObject:e];
                break;
            }
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return out;
}

// The catalog's addon whose GitHub repo is `repo` ("owner/name"), in any game.
static NSDictionary *catalog_repo(NSDictionary *catalog, NSString *repo) {
    for (NSDictionary *a in catalog[@"addons"]) {
        NSString *r = [a isKindOfClass:NSDictionary.class] && [a[@"recipe"] isKindOfClass:NSDictionary.class] ? a[@"recipe"][@"repo"] : nil;
        if ([r isKindOfClass:NSString.class] && [r caseInsensitiveCompare:repo] == NSOrderedSame) return a;
    }
    return nil;
}

// Whether any of `interfaces` is in the catalog's range for `flavor` ("flavors": {flavor: [low, high]}). YES
// when the catalog doesn't say.
static BOOL interfaces_fit(NSArray<NSNumber *> *interfaces, NSDictionary *catalog, NSString *flavor) {
    NSArray *range = [catalog[@"flavors"] isKindOfClass:NSDictionary.class] ? catalog[@"flavors"][flavor] : nil;
    if (![range isKindOfClass:NSArray.class] || range.count != 2) return YES;
    for (NSNumber *i in interfaces)
        if (i.integerValue >= [range[0] integerValue] && i.integerValue <= [range[1] integerValue]) return YES;
    return NO;
}

// ---- the record

static NSMutableArray<NSMutableDictionary *> *record_read(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    id d = data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil] : nil;
    NSMutableArray *out = [NSMutableArray array];
    if ([d isKindOfClass:NSDictionary.class] && [d[@"addons"] isKindOfClass:NSArray.class])
        for (id a in d[@"addons"])
            if ([a isKindOfClass:NSMutableDictionary.class] && [a[@"id"] isKindOfClass:NSString.class] &&
                [a[@"folders"] isKindOfClass:NSArray.class])
                [out addObject:a];
    return out;
}

static BOOL record_write(NSString *path, NSArray *addons) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"addons": addons}
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES
                                             attributes:nil error:nil];
    return [data writeToFile:path atomically:YES];
}

static NSMutableDictionary *record_find(NSArray<NSMutableDictionary *> *addons, NSString *ident) {
    for (NSMutableDictionary *a in addons)
        if ([a[@"id"] isEqual:ident]) return a;
    return nil;
}

// ---- what's in AddOns

static NSString *addons_dir(NSString *game) { return [game stringByAppendingPathComponent:@"Interface/AddOns"]; }

// The folders in AddOns, Slashplayed's own and hidden ones left out.
static NSArray<NSString *> *folders_in(NSString *dir) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        BOOL isDir = NO;
        if ([name hasPrefix:@"."] || ours(name) ||
            ![NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:name] isDirectory:&isDir] || !isDir)
            continue;
        [out addObject:name];
    }
    return [out sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
}

// The suffixes a TOC for `flavor` may carry (Folder_Mainline.toc and the like), the game's own first.
static NSArray<NSString *> *toc_suffixes(NSString *flavor) {
    NSDictionary *by = @{@"retail": @[@"Mainline"], @"classic_era": @[@"Vanilla", @"Classic"], @"anniversary": @[@"TBC", @"BCC"],
                         @"classic": @[@"Mists"], @"forever": @[@"Forever"]};
    return by[flavor] ?: @[];
}

// The fields of the TOC the game reads in `folder`: the game's own (Folder_Mainline.toc), else Folder.toc,
// else the first one named after the folder.
static NSDictionary<NSString *, NSString *> *folder_toc(NSString *dir, NSString *folder, NSString *flavor) {
    NSString *path = [dir stringByAppendingPathComponent:folder];
    NSArray *files = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *s in toc_suffixes(flavor)) {
        [names addObject:[NSString stringWithFormat:@"%@_%@.toc", folder, s]];
        [names addObject:[NSString stringWithFormat:@"%@-%@.toc", folder, s]];
    }
    [names addObject:[folder stringByAppendingString:@".toc"]];
    for (NSString *f in files)
        if ([f.pathExtension isEqual:@"toc"] && [f hasPrefix:folder]) [names addObject:f];
    for (NSString *name in names)
        for (NSString *f in files)
            if ([f caseInsensitiveCompare:name] == NSOrderedSame) {
                NSData *d = [NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:f]];
                if (d) return toc_fields(d);
            }
    return @{};
}

static NSString *toc_version(NSDictionary *fields) {
    NSString *v = plain(fields[@"version"]);
    return [v containsString:@"@"] ? nil : v;  // an unpackaged "@project-version@"
}

NSArray<NSDictionary *> *sp_addons_list(NSString *game, NSString *record, NSDictionary *catalog, NSString *flavor) {
    NSString *dir = addons_dir(game);
    NSArray<NSString *> *present = folders_in(dir);
    NSMutableSet<NSString *> *left = [NSMutableSet setWithArray:present];
    NSMutableArray *rows = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSDictionary *> *offered = [NSMutableDictionary dictionary];
    for (NSDictionary *e in sp_addons_offered(catalog, flavor)) offered[e[@"id"]] = e;
    NSSet *lower = [NSSet setWithArray:[present valueForKey:@"lowercaseString"]];
    NSArray *(^needs)(NSArray *) = ^NSArray *(NSArray *requires) {
        NSMutableArray *out = [NSMutableArray array];
        if (![requires isKindOfClass:NSArray.class]) return out;
        for (NSString *r in requires)
            if ([r isKindOfClass:NSString.class] && ![lower containsObject:r.lowercaseString]) [out addObject:r];
        return out;
    };
    // What Slashplayed installed: a record whose folders are all gone (deleted in Files) isn't listed.
    for (NSDictionary *a in record_read(record)) {
        NSMutableArray *mine = [NSMutableArray array];
        for (NSString *f in a[@"folders"])
            if ([present containsObject:f]) [mine addObject:f];
        if (!mine.count) continue;
        [left minusSet:[NSSet setWithArray:mine]];
        NSMutableDictionary *row = [@{@"id": a[@"id"], @"name": a[@"name"] ?: a[@"id"], @"version": a[@"version"] ?: @"",
                                      @"source": a[@"source"] ?: @"catalog", @"folders": mine,
                                      @"needs": needs(a[@"requires"])} mutableCopy];
        for (NSString *k in @[@"repo", @"updated", @"previous"])
            if (a[k]) row[k] = a[k];
        if ([a[@"source"] isEqual:@"github"]) {
            if ([a[@"latest"] isKindOfClass:NSString.class]) {
                row[@"latest"] = a[@"latest"];
                if (![a[@"latest"] isEqual:a[@"version"]]) row[@"update"] = @YES;
            }
        } else {
            NSDictionary *e = offered[a[@"id"]];
            if (e) {
                row[@"latest"] = e[@"version"] ?: @"";
                if (![e[@"file"][@"sha256"] isEqual:a[@"sha256"]]) row[@"update"] = @YES;
            }
        }
        [rows addObject:row];
    }
    // Folders added by hand that a catalog addon installs: updatable from it.
    for (NSDictionary *e in offered.allValues) {
        NSMutableArray *mine = [NSMutableArray array];
        for (NSDictionary *f in array(e[@"file"][@"folders"]))
            if ([f isKindOfClass:NSDictionary.class] && [left containsObject:f[@"name"]]) [mine addObject:f[@"name"]];
        if (!mine.count) continue;
        [left minusSet:[NSSet setWithArray:mine]];
        NSString *version = toc_version(folder_toc(dir, mine[0], flavor)) ?: @"";
        [rows addObject:@{@"id": [@"hand:" stringByAppendingString:e[@"id"]], @"name": e[@"name"], @"version": version,
                          @"source": @"hand", @"catalog": e[@"id"], @"folders": mine, @"latest": e[@"version"] ?: @"",
                          @"update": @(![version isEqual:e[@"version"]]), @"needs": needs(e[@"file"][@"requires"])}];
    }
    // The rest, updated by hand: one row per folder, with the folders named after another's prefix under it.
    NSArray<NSString *> *rest = case_sorted(left);
    NSMutableDictionary<NSString *, NSMutableArray *> *groups = [NSMutableDictionary dictionary];
    for (NSString *f in rest) {
        NSString *owner = f;
        for (NSString *g in rest)
            if (g.length < owner.length && ([f hasPrefix:[g stringByAppendingString:@"_"]] || [f hasPrefix:[g stringByAppendingString:@"-"]]))
                owner = g;
        groups[owner] = groups[owner] ?: [NSMutableArray array];
        [groups[owner] addObject:f];
    }
    for (NSString *owner in case_sorted([NSSet setWithArray:groups.allKeys])) {
        NSDictionary *toc = folder_toc(dir, owner, flavor);
        [rows addObject:@{@"id": [@"folder:" stringByAppendingString:owner], @"name": plain(toc[@"title"]) ?: owner,
                          @"version": toc_version(toc) ?: @"", @"source": @"hand", @"folders": groups[owner],
                          @"needs": needs(toc_requires(toc))}];
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return rows;
}

// ---- GitHub

// "owner/name" from a link, or nil.
static NSString *github_repo(NSString *link) {
    NSString *s = [link stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for (NSString *p in @[@"https://", @"http://", @"www.", @"github.com/"])
        if ([s.lowercaseString hasPrefix:p]) s = [s substringFromIndex:p.length];
    NSArray<NSString *> *parts = [s componentsSeparatedByString:@"/"];
    if (parts.count < 2) return nil;
    NSString *owner = parts[0], *name = parts[1];
    if ([name.lowercaseString hasSuffix:@".git"]) name = [name substringToIndex:name.length - 4];
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:
                            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."] invertedSet];
    if (!owner.length || !name.length || [owner rangeOfCharacterFromSet:bad].location != NSNotFound ||
        [name rangeOfCharacterFromSet:bad].location != NSNotFound || [name hasPrefix:@"."])
        return nil;
    return [NSString stringWithFormat:@"%@/%@", owner, name];
}

// GitHub answers 60 API requests an hour from one address without a key (a household, or a carrier's many
// phones, shares one), then refuses them with 403 or 429.
static NSString *const refused_text = @"GitHub answers only so many checks an hour from one network, and this one’s are used up.";

BOOL sp_github_refused(NSString *problem) { return [problem hasPrefix:refused_text]; }

NSString *sp_github_refusal(NSHTTPURLResponse *response) {
    NSString *after = [response valueForHTTPHeaderField:@"Retry-After"], *reset = [response valueForHTTPHeaderField:@"X-RateLimit-Reset"];
    BOOL spent = [[response valueForHTTPHeaderField:@"X-RateLimit-Remaining"] isEqual:@"0"];
    // A 403 alone may be one repository's (taken down, or private), which says nothing about the others.
    if (response.statusCode != 429 && !(response.statusCode == 403 && (after || spent))) return nil;
    NSTimeInterval wait = after.doubleValue > 0 ? after.doubleValue : spent ? reset.doubleValue - NSDate.date.timeIntervalSince1970 : 0;
    if (wait <= 0 || wait > 24 * 3600) return [refused_text stringByAppendingString:@" Try again later."];
    // The minute after, since the time shown has no seconds.
    NSString *when = [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSinceNow:wait + 60]
                                                    dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterShortStyle];
    return [refused_text stringByAppendingFormat:@" Try again after %@.", when];
}

SPFetch sp_github_remember(SPFetch fetch) {
    NSMutableDictionary<NSURL *, id> *answers = [NSMutableDictionary dictionary];  // the bytes, or why there are none
    __block NSString *refused = nil;
    return ^NSData *(NSURL *url, NSRange range, NSString **problem) {
        BOOL api = [url.host isEqual:@"api.github.com"];
        @synchronized (answers) {
            id known = answers[url] ?: (api ? refused : nil);
            if ([known isKindOfClass:NSString.class]) *problem = known;
            if (known) return [known isKindOfClass:NSData.class] ? known : nil;
        }
        NSString *why = nil;
        NSData *data = fetch(url, range, &why);
        @synchronized (answers) {
            // Not a dropped connection: the next one to ask may get through.
            if (data || [why hasPrefix:@"HTTP "]) answers[url] = data ?: why;
            if (api && sp_github_refused(why)) refused = why;
        }
        if (!data) *problem = why;
        return data;
    };
}

NSString *sp_github_latest_tag(NSString *repo, SPRedirect redirect, NSString **problem) {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://github.com/%@/releases/latest", repo]];
    for (int hop = 0; hop < 3; hop++) {  // a renamed repository's goes to its new name's first
        NSString *to = redirect(url, problem);
        if (!to) return nil;
        NSURLComponents *next = [NSURLComponents componentsWithURL:[NSURL URLWithString:to relativeToURL:url] ?: url resolvingAgainstBaseURL:YES];
        NSArray<NSString *> *path = [next.percentEncodedPath componentsSeparatedByString:@"/"];  // "", owner, name, "releases", …
        if (![next.scheme isEqual:@"https"] || ![next.host isEqual:@"github.com"] || next.port || path.count < 4 ||
            ![path[3] isEqual:@"releases"])
            break;  // off GitHub, or a sign-in page
        BOOL same = [url.path.lowercaseString hasPrefix:[NSString stringWithFormat:@"/%@/%@/", path[1], path[2]].lowercaseString];
        if (path.count == 4 && same) { *problem = SPCDNNotFound; return nil; }  // the list: there's no latest release
        if (path.count == 5 && [path[4] isEqual:@"latest"]) { url = next.URL; continue; }
        if (path.count < 6 || ![path[4] isEqual:@"tag"] || !same) break;  // another repository's release says nothing of this one's
        // A tag may have slashes of its own.
        NSString *tag = [[path subarrayWithRange:NSMakeRange(5, path.count - 5)] componentsJoinedByString:@"/"].stringByRemovingPercentEncoding;
        if (tag.length) return tag;
        break;
    }
    *problem = @"an unexpected redirect";
    return nil;
}

static id fetch_json(SPFetch fetch, NSString *url, NSString **problem) {
    NSString *why = nil;
    NSURL *from = [url isKindOfClass:NSString.class] ? [NSURL URLWithString:url] : nil;
    if (!from) { *problem = @"no address"; return nil; }
    NSData *d = fetch(from, NSMakeRange(0, 0), &why);
    if (!d) { *problem = why; return nil; }
    id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (!j) *problem = @"not JSON";
    return j;
}

// The BigWigs packager's flavor names, as Slashplayed's games.
static NSString *packager_flavor(NSString *name) {
    return @{@"mainline": @"retail", @"classic": @"classic_era", @"bcc": @"anniversary", @"mists": @"classic",
             @"forever": @"forever"}[name];
}

// Words a zip's name may carry for a game, when a release has a zip per game but no release.json (TipTac).
static NSArray<NSString *> *name_hints(NSString *flavor) {
    return @{@"retail": @[@"mainline", @"retail"], @"classic_era": @[@"vanilla", @"classic-era", @"era"],
             @"anniversary": @[@"tbc", @"bcc", @"anniversary"], @"classic": @[@"mists", @"mop"],
             @"forever": @[@"forever"]}[flavor] ?: @[];
}

// The repository's latest release, from the API. nil and *problem, for the person, unless it's sure what that is.
static NSDictionary *latest_release(NSString *repo, SPFetch fetch, NSString **problem) {
    NSString *why = nil;
    NSDictionary *release = fetch_json(fetch, [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases/latest", repo], &why);
    if ([release isKindOfClass:NSDictionary.class] && [release[@"assets"] isKindOfClass:NSArray.class] &&
        [release[@"tag_name"] isKindOfClass:NSString.class] && [release[@"tag_name"] length])
        return release;
    if (sp_github_refused(why)) *problem = why;
    else *problem = [why isEqual:SPCDNNotFound] ? [NSString stringWithFormat:@"%@ has no release on GitHub.", repo]
                                                : [NSString stringWithFormat:@"GitHub didn’t answer for %@ (%@).", repo, why ?: @"no release"];
    return nil;
}

NSDictionary *sp_addons_github(NSString *link, NSString *flavor, NSDictionary *catalog, SPFetch fetch, NSString **problem) {
    NSString *repo = github_repo(link);
    if (!repo) { *problem = @"That isn’t a GitHub repository. Enter it as owner/repo, or paste its link."; return nil; }
    NSDictionary *known = catalog_repo(catalog, repo);
    if (known) {
        for (NSDictionary *e in sp_addons_offered(catalog, flavor))
            if ([e[@"id"] isEqual:known[@"id"]]) return e;
        *problem = [NSString stringWithFormat:@"%@ is in Slashplayed’s catalog, but has no file for this game.", known[@"name"] ?: repo];
        return nil;
    }
    NSDictionary *release = latest_release(repo, fetch, problem);
    if (!release) return nil;
    NSMutableDictionary<NSString *, NSDictionary *> *assets = [NSMutableDictionary dictionary];
    for (NSDictionary *a in release[@"assets"])
        if ([a isKindOfClass:NSDictionary.class] && [a[@"name"] isKindOfClass:NSString.class]) assets[a[@"name"]] = a;
    NSDictionary *chosen = nil;
    if (assets[@"release.json"]) {
        // The release says which zip is which game's. Without that answer the choice below would be a guess, and
        // could be another game's zip.
        NSString *why = nil;
        NSDictionary *manifest = fetch_json(fetch, assets[@"release.json"][@"browser_download_url"], &why);
        if (![manifest isKindOfClass:NSDictionary.class] || !array(manifest[@"releases"])) {
            *problem = [NSString stringWithFormat:@"GitHub didn’t answer for %@ (release.json: %@).", repo, why ?: @"not a list of files"];
            return nil;
        }
        for (NSDictionary *r in array(manifest[@"releases"])) {
            if (![r isKindOfClass:NSDictionary.class] || ([r[@"nolib"] isKindOfClass:NSNumber.class] && [r[@"nolib"] boolValue])) continue;
            for (NSDictionary *m in array(r[@"metadata"]))
                if ([m isKindOfClass:NSDictionary.class] && [packager_flavor(m[@"flavor"]) isEqual:flavor] && assets[r[@"filename"]])
                    chosen = chosen ?: assets[r[@"filename"]];
        }
        if (!chosen) {
            *problem = [NSString stringWithFormat:@"%@’s latest release (%@) has no file for this game.", repo, release[@"tag_name"]];
            return nil;
        }
    } else {
        NSMutableArray<NSDictionary *> *zips = [NSMutableArray array], *hinted = [NSMutableArray array];
        for (NSDictionary *a in assets.allValues) {
            NSString *n = [a[@"name"] lowercaseString];
            if (![n hasSuffix:@".zip"] || [n containsString:@"nolib"]) continue;
            [zips addObject:a];
            for (NSString *h in name_hints(flavor))
                if ([n containsString:h]) { [hinted addObject:a]; break; }
        }
        chosen = zips.count == 1 ? zips[0] : hinted.count == 1 ? hinted[0] : nil;
        if (!chosen) {
            *problem = zips.count ? [NSString stringWithFormat:@"%@’s latest release has %lu zips, and none says it’s for this game.",
                                                               repo, (unsigned long)zips.count]
                                  : [NSString stringWithFormat:@"%@’s latest release has no zip to install.", repo];
            return nil;
        }
    }
    NSMutableDictionary *file = [@{@"name": chosen[@"name"], @"url": chosen[@"browser_download_url"] ?: @""} mutableCopy];
    if ([chosen[@"size"] isKindOfClass:NSNumber.class]) file[@"size"] = chosen[@"size"];
    NSString *digest = chosen[@"digest"];
    if ([digest isKindOfClass:NSString.class] && [digest hasPrefix:@"sha256:"]) file[@"sha256"] = [digest substringFromIndex:7].lowercaseString;
    return @{@"id": [@"github:" stringByAppendingString:repo.lowercaseString], @"name": [repo componentsSeparatedByString:@"/"][1],
             @"version": release[@"tag_name"], @"source": @"github", @"repo": repo, @"home": [@"https://github.com/" stringByAppendingString:repo],
             @"file": file};
}

// Whether `why` (sp_addons_github's) means GitHub didn't say what the latest release is or has.
static BOOL no_answer(NSString *why) {
    return sp_github_refused(why) || [why hasPrefix:@"GitHub didn’t answer"] || [why hasSuffix:@" has no release on GitHub."];
}

static BOOL is_held(void);

// How many repositories are asked about at once.
static const long github_at_once = 6;

NSString *sp_addons_check_github(NSDictionary<NSString *, NSString *> *records, SPRedirect redirect, SPFetch fetch, NSString **unsure) {
    // Each game's record, and each repository's links in them, so one that several games have is asked about once.
    NSMutableDictionary<NSString *, NSMutableArray<NSMutableDictionary *> *> *games = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSArray *> *> *links = [NSMutableDictionary dictionary];  // [flavor, addon]
    for (NSString *flavor in records) {
        games[flavor] = record_read(records[flavor]);
        for (NSMutableDictionary *a in games[flavor]) {
            if (![a[@"source"] isEqual:@"github"] || ![a[@"repo"] isKindOfClass:NSString.class]) continue;
            NSString *repo = [a[@"repo"] lowercaseString];
            links[repo] = links[repo] ?: [NSMutableArray array];
            [links[repo] addObject:@[flavor, a]];
        }
    }
    NSArray<NSString *> *repos = [links.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableSet<NSString *> *changed = [NSMutableSet set];  // flavors
    __block NSString *no = nil;
    NSMutableSet<NSString *> *unsaids = [NSMutableSet set];  // the addons nothing sure was learned of
    dispatch_queue_t queue = dispatch_queue_create("slashplayed.addons.github", DISPATCH_QUEUE_CONCURRENT);
    dispatch_semaphore_t room = dispatch_semaphore_create(github_at_once);
    dispatch_group_t group = dispatch_group_create();
    for (NSString *key in repos) {
        if (is_held()) break;  // a game started: what's left is the next check's
        dispatch_semaphore_wait(room, DISPATCH_TIME_FOREVER);
        dispatch_group_async(group, queue, ^{
            NSString *unsaid = nil;
            NSString *repo = links[key][0][1][@"repo"];
            NSString *tag = sp_github_latest_tag(repo, redirect, &unsaid);
            for (NSArray *link in links[key]) {
                NSString *flavor = link[0], *why = nil, *latest = nil;
                NSMutableDictionary *a = link[1];
                // The release already known to have a file for the game: nothing to ask the API. Any other answer
                // but no connection is the API's to settle, which says whether a new release has one.
                if (tag && [tag isEqual:a[@"latest"] ?: a[@"version"]]) latest = tag;
                else if ([unsaid hasPrefix:NSURLErrorDomain]) why = [NSString stringWithFormat:@"GitHub didn’t answer (%@)", unsaid];
                else latest = sp_addons_github(repo, flavor, nil, fetch, &why)[@"version"];
                // A release with no file for the game is an answer, and so no update. Anything else isn't.
                BOOL sure = latest || (why && !no_answer(why));
                @synchronized (lines) {
                    [lines addObject:[NSString stringWithFormat:@"%@ %@%@ %@", flavor, repo, latest ? @"" : @":", latest ?: why]];
                    if (sp_github_refused(why)) no = why;
                    if (!sure) [unsaids addObject:[a[@"name"] isKindOfClass:NSString.class] ? a[@"name"] : repo];
                    if (latest && ![a[@"latest"] isEqual:latest]) { a[@"latest"] = latest; [changed addObject:flavor]; }
                }
            }
            dispatch_semaphore_signal(room);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    for (NSString *flavor in changed) record_write(records[flavor], games[flavor]);
    if (unsure) *unsure = no ?: !unsaids.count ? nil : [NSString stringWithFormat:@"Couldn’t check GitHub for updates to %@.",
                                                        [case_sorted(unsaids) componentsJoinedByString:@", "]];
    return lines.count ? [[lines sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "] : @"no GitHub links";
}

// ---- installs and removals

static NSLock *swap_lock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
static BOOL held;

// An install's swaps, undone unless it got to its end. Its folder in staging, <op>, holds the new folders, and
// under swap_lock: each is marked (an attribute naming the op), <op>/.swap.json is written with what's about to
// change and the record as it was, each folder is swapped, the ones the new version drops are moved to
// <op>/old-<name>, and the record is written. Deleting .swap.json then makes it done. So one found later is an
// install the app didn't live to finish, and one that failed is undone the same way: every folder is the old
// one again, and so is the record, which has the update offered again.
static NSString *const swap_file = @".swap.json";
static const char *const swap_mark = "slashplayed.install";
void (^sp_addons_step)(void);

static void step(void) { if (sp_addons_step) sp_addons_step(); }

static BOOL marked(NSString *folder, NSString *op) {
    char v[64];
    const char *want = op.lastPathComponent.UTF8String;
    ssize_t n = getxattr(folder.fileSystemRepresentation, swap_mark, v, sizeof v, 0, XATTR_NOFOLLOW);
    return n == (ssize_t)strlen(want) && !memcmp(v, want, (size_t)n);
}

// `path` from the folder that holds Library (the app's container moves when the app is updated), and back.
static NSString *container(NSString *staging) { return staging.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent; }
static NSString *relative(NSString *path, NSString *staging) {
    NSString *root = [container(staging) stringByAppendingString:@"/"];
    return [path hasPrefix:root] ? [path substringFromIndex:root.length] : path;
}
static NSString *absolute(NSString *path, NSString *staging) {
    return path.isAbsolutePath ? path : [container(staging) stringByAppendingPathComponent:path];
}

// The new folder and the one in place swap in one rename, or the only one there moves.
static BOOL swap(NSString *a, NSString *b) {
    return renamex_np(a.fileSystemRepresentation, b.fileSystemRepresentation, RENAME_SWAP) == 0 ||
           (errno == ENOENT && rename(a.fileSystemRepresentation, b.fileSystemRepresentation) == 0);
}

// With swap_lock held. NO when something couldn't be put back: .swap.json stays, for the next try.
static BOOL undo_swap(NSString *op) {
    NSString *staging = op.stringByDeletingLastPathComponent, *list = [op stringByAppendingPathComponent:swap_file];
    NSData *data = [NSData dataWithContentsOfFile:list];
    if (!data) return access(list.fileSystemRepresentation, F_OK) != 0;
    NSDictionary *was = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    // Written whole before the first swap, so one that isn't has nothing to undo. (This runs at every start: a bad
    // one must be let go, not trip over again.)
    BOOL whole = [was isKindOfClass:NSDictionary.class] && [was[@"dir"] isKindOfClass:NSString.class] &&
                 [was[@"record"] isKindOfClass:NSString.class] && (!was[@"was"] || [was[@"was"] isKindOfClass:NSString.class]);
    for (NSString *key in @[@"folders", @"dropped"]) {
        whole = whole && array(was[key]);
        if (whole)
            for (NSString *f in was[key]) whole = whole && folder_name_ok(f);
    }
    if (!whole) return unlink(list.fileSystemRepresentation) == 0;
    NSString *dir = absolute(was[@"dir"], staging), *record = absolute(was[@"record"], staging);
    BOOL ok = YES;
    for (NSString *f in was[@"folders"]) {
        NSString *dest = [dir stringByAppendingPathComponent:f];
        if (marked(dest, op) && !swap(dest, [op stringByAppendingPathComponent:f])) ok = NO;
        step();
    }
    for (NSString *f in was[@"dropped"]) {
        NSString *dest = [dir stringByAppendingPathComponent:f], *from = [op stringByAppendingPathComponent:[@"old-" stringByAppendingString:f]];
        if (access(from.fileSystemRepresentation, F_OK) == 0 && access(dest.fileSystemRepresentation, F_OK) != 0 &&
            rename(from.fileSystemRepresentation, dest.fileSystemRepresentation) != 0)
            ok = NO;
        step();
    }
    NSData *old = was[@"was"] ? [[NSData alloc] initWithBase64EncodedString:was[@"was"] options:0] : nil;
    NSData *now = [NSData dataWithContentsOfFile:record];
    if (old ? ![old isEqual:now] : now != nil)
        ok = (old ? [old writeToFile:record atomically:YES] : unlink(record.fileSystemRepresentation) == 0) && ok;
    step();
    return ok && unlink(list.fileSystemRepresentation) == 0;
}

// With swap_lock held: undoes any install the app didn't live to finish. A line for the log, or nil when there's none.
static NSString *recover(NSString *staging, BOOL *clean) {
    NSMutableArray *lines = [NSMutableArray array];
    *clean = YES;
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:staging error:nil]) {
        NSString *op = [staging stringByAppendingPathComponent:name];
        if (access([op stringByAppendingPathComponent:swap_file].fileSystemRepresentation, F_OK) != 0) continue;
        BOOL ok = undo_swap(op);
        *clean = *clean && ok;
        [lines addObject:ok ? @"undid an install that was cut short" : @"an install that was cut short couldn't be undone yet"];
        if (ok) [NSFileManager.defaultManager removeItemAtPath:op error:nil];
    }
    return lines.count ? [lines componentsJoinedByString:@", "] : nil;
}

NSString *sp_addons_recover(NSString *staging, BOOL *clean) {
    [swap_lock() lock];
    NSString *line = recover(staging, clean);
    [swap_lock() unlock];
    return line;
}

void sp_addons_hold(void) {
    [swap_lock() lock];
    held = YES;
    [swap_lock() unlock];
}

void sp_addons_unhold(void) {
    [swap_lock() lock];
    held = NO;
    [swap_lock() unlock];
}

static BOOL is_held(void) {
    [swap_lock() lock];
    BOOL h = held;
    [swap_lock() unlock];
    return h;
}

// Moves `folder` out of AddOns into `trash` (deleted with it).
static void retire_folder(NSString *dir, NSString *folder, NSString *trash) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:trash withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *from = [dir stringByAppendingPathComponent:folder];
    if (![fm moveItemAtPath:from toPath:[trash stringByAppendingPathComponent:[@"old-" stringByAppendingString:folder]] error:nil])
        [fm removeItemAtPath:from error:nil];
}

// Folders another recorded addon (not `ident`) has.
static NSSet<NSString *> *others_folders(NSArray<NSDictionary *> *addons, NSString *ident) {
    NSMutableSet *out = [NSMutableSet set];
    for (NSDictionary *a in addons)
        if (![a[@"id"] isEqual:ident]) [out addObjectsFromArray:a[@"folders"]];
    return out;
}

// Whether `old` in `dir` is the same folder as one of `names`, but for case, on a disk that ignores it.
static BOOL same_as_any(NSString *old, NSArray<NSString *> *names, NSString *dir) {
    struct stat a, b;
    if (stat([dir stringByAppendingPathComponent:old].fileSystemRepresentation, &a) != 0) return NO;
    for (NSString *n in names)
        if ([n caseInsensitiveCompare:old] == NSOrderedSame && stat([dir stringByAppendingPathComponent:n].fileSystemRepresentation, &b) == 0 &&
            a.st_dev == b.st_dev && a.st_ino == b.st_ino)
            return YES;
    return NO;
}

NSString *sp_addons_install(NSDictionary *entry, NSString *flavor, NSDictionary *catalog, NSString *game, NSString *record,
                            NSString *staging, SPFetch fetch, NSString **problem) {
    NSString *name = entry[@"name"] ?: entry[@"id"];
    NSDictionary *file = entry[@"file"];
    NSURL *url = [file[@"url"] isKindOfClass:NSString.class] ? [NSURL URLWithString:file[@"url"]] : nil;
    if (![entry[@"id"] isKindOfClass:NSString.class] || ![url.scheme isEqual:@"https"]) {
        *problem = [NSString stringWithFormat:@"%@ has no file to download.", name];
        return nil;
    }
    NSNumber *size = [file[@"size"] isKindOfClass:NSNumber.class] ? file[@"size"] : nil;
    if (size.unsignedLongLongValue > max_zip) { *problem = [NSString stringWithFormat:@"%@’s file is too big to be an addon.", name]; return nil; }
    // Once a game is picked nothing may be swapped in (below, under the lock), so nothing is downloaded or
    // unpacked for it either: that would only take the network, memory, and CPU the game is starting with.
    NSString *started = [NSString stringWithFormat:@"%@ wasn’t installed: a game started.", name];
    if (is_held()) { *problem = started; return nil; }
    NSString *why = nil;
    NSData *zip = fetch(url, NSMakeRange(0, 0), &why);
    if (is_held()) { *problem = started; return nil; }
    if (!zip) { *problem = [NSString stringWithFormat:@"%@ couldn’t be downloaded (%@).", name, why]; return nil; }
    NSString *digest = sha256(zip);
    if ((size && zip.length != size.unsignedLongLongValue) || zip.length > max_zip ||
        ([file[@"sha256"] isKindOfClass:NSString.class] && ![[file[@"sha256"] lowercaseString] isEqual:digest])) {
        *problem = [NSString stringWithFormat:@"%@’s download isn’t the file the %@ lists, so it wasn’t installed.", name,
                                              [entry[@"source"] isEqual:@"github"] ? @"release" : @"catalog"];
        return nil;
    }
    NSArray *folders = file[@"folders"], *requires = file[@"requires"];
    if (![folders isKindOfClass:NSArray.class]) {
        NSArray<NSNumber *> *interfaces = nil;
        folders = sp_zip_addon_folders(zip, &interfaces, &requires, &why);
        if (!folders) { *problem = [NSString stringWithFormat:@"%@ can’t be installed: %@.", name, why]; return nil; }
        if (!interfaces_fit(interfaces, catalog, flavor)) {
            *problem = [NSString stringWithFormat:@"%@ %@ isn’t for this game’s version (its TOCs name %@).", name, entry[@"version"] ?: @"",
                                                  [interfaces componentsJoinedByString:@", "]];
            return nil;
        }
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *op = [staging stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    // Gives up with `text`, deleting what's left in staging.
    NSString *(^fail)(NSString *) = ^NSString *(NSString *text) {
        [fm removeItemAtPath:op error:nil];
        return text;
    };
    if (!sp_zip_unpack(zip, folders, op, &why)) {
        *problem = fail([NSString stringWithFormat:@"%@ can’t be installed: %@.", name, why]);
        return nil;
    }
    NSString *dir = addons_dir(game);
    [swap_lock() lock];
    if (held) {
        [swap_lock() unlock];
        *problem = fail(started);
        return nil;
    }
    // One left undone would be undone later over this one's folders and record.
    BOOL clean;
    recover(staging, &clean);
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *recorded = [NSData dataWithContentsOfFile:record];
    NSMutableArray<NSMutableDictionary *> *addons = record_read(record);
    NSMutableDictionary *was = record_find(addons, entry[@"id"]);
    NSArray<NSString *> *names = [folders valueForKey:@"name"];
    NSSet *keep = others_folders(addons, entry[@"id"]);
    NSMutableArray<NSString *> *dropped = [NSMutableArray array];
    for (NSString *old in was[@"folders"])
        if (folder_name_ok(old) && !ours(old) && ![names containsObject:old] && ![keep containsObject:old] &&
            !same_as_any(old, names, dir))
            [dropped addObject:old];
    NSString *failed = clean ? nil : @"an earlier install couldn’t be undone";
    const char *mark = op.lastPathComponent.UTF8String;
    for (NSString *folder in names)
        if (!failed && setxattr([op stringByAppendingPathComponent:folder].fileSystemRepresentation, swap_mark, mark, strlen(mark), 0, 0) != 0)
            failed = [NSString stringWithFormat:@"%@: %s", folder, strerror(errno)];
    NSMutableDictionary *plan = [@{@"dir": relative(dir, staging), @"record": relative(record, staging), @"folders": names,
                                   @"dropped": dropped} mutableCopy];
    if (recorded) plan[@"was"] = [recorded base64EncodedStringWithOptions:0];
    if (!failed && ![[NSJSONSerialization dataWithJSONObject:plan options:0 error:nil] writeToFile:[op stringByAppendingPathComponent:swap_file]
                                                                                       atomically:YES])
        failed = @"there’s no room to note what’s changing";
    step();
    for (NSString *folder in names) {
        if (!failed && !swap([op stringByAppendingPathComponent:folder], [dir stringByAppendingPathComponent:folder]))
            failed = [NSString stringWithFormat:@"%@: %s", folder, strerror(errno)];
        step();
    }
    for (NSString *old in dropped) {
        NSString *to = [op stringByAppendingPathComponent:[@"old-" stringByAppendingString:old]];
        if (!failed && rename([dir stringByAppendingPathComponent:old].fileSystemRepresentation, to.fileSystemRepresentation) != 0 && errno != ENOENT)
            failed = [NSString stringWithFormat:@"%@: %s", old, strerror(errno)];
        step();
    }
    NSString *previous = was[@"version"];
    NSMutableDictionary *now = [@{@"id": entry[@"id"], @"name": name, @"version": entry[@"version"] ?: @"",
                                  @"source": entry[@"source"] ?: @"catalog", @"file": file[@"name"] ?: url.lastPathComponent,
                                  @"sha256": digest, @"folders": names, @"requires": requires ?: @[]} mutableCopy];
    if (entry[@"repo"]) now[@"repo"] = entry[@"repo"];
    if (was && ![previous isEqual:now[@"version"]]) {
        now[@"previous"] = previous ?: @"";
        now[@"updated"] = [NSISO8601DateFormatter stringFromDate:NSDate.date timeZone:NSTimeZone.systemTimeZone
                                                   formatOptions:NSISO8601DateFormatWithInternetDateTime];
    } else if (was) {
        for (NSString *k in @[@"previous", @"updated"])
            if (was[k]) now[k] = was[k];
    }
    if (was) [addons replaceObjectAtIndex:[addons indexOfObject:was] withObject:now];
    else [addons addObject:now];
    if (!failed && !record_write(record, addons)) failed = @"it couldn’t be recorded";
    step();
    if (!failed && unlink([op stringByAppendingPathComponent:swap_file].fileSystemRepresentation) != 0)
        failed = [NSString stringWithFormat:@"%s", strerror(errno)];
    step();
    BOOL settled = !failed || undo_swap(op);
    [swap_lock() unlock];
    if (settled) [fm removeItemAtPath:op error:nil];  // else kept, to be undone later
    if (failed) {
        *problem = [NSString stringWithFormat:@"%@ wasn’t installed: it couldn’t be moved into place (%@).", name, failed];
        return nil;
    }
    NSString *line = was ? [NSString stringWithFormat:@"updated %@ %@ to %@", entry[@"id"], previous ?: @"?", now[@"version"]]
                         : [NSString stringWithFormat:@"installed %@ %@", entry[@"id"], now[@"version"]];
    line = [line stringByAppendingFormat:@" (%@, %lu bytes)", [names componentsJoinedByString:@" "], (unsigned long)zip.length];
    if (dropped.count) line = [line stringByAppendingFormat:@"; deleted %@", [dropped componentsJoinedByString:@" "]];
    return line;
}

NSString *sp_addons_remove(NSString *ident, NSString *game, NSString *record, NSString *staging, NSString **problem) {
    [swap_lock() lock];
    NSMutableArray<NSMutableDictionary *> *addons = record_read(record);
    NSMutableDictionary *was = record_find(addons, ident);
    if (held || !was) {
        [swap_lock() unlock];
        *problem = held ? @"A game started." : @"Slashplayed didn’t install that addon.";
        return nil;
    }
    NSString *trash = [staging stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSSet *keep = others_folders(addons, ident);
    NSMutableArray *gone = [NSMutableArray array];
    for (NSString *f in was[@"folders"])
        if (![keep containsObject:f] && !ours(f) && folder_name_ok(f) &&
            [NSFileManager.defaultManager fileExistsAtPath:[addons_dir(game) stringByAppendingPathComponent:f]]) {
            retire_folder(addons_dir(game), f, trash);
            [gone addObject:f];
        }
    [addons removeObject:was];
    BOOL wrote = record_write(record, addons);
    [swap_lock() unlock];
    [NSFileManager.defaultManager removeItemAtPath:trash error:nil];
    if (!wrote) { *problem = @"Slashplayed couldn’t update its record of this game’s addons."; return nil; }
    return [NSString stringWithFormat:@"removed %@ (%@)", ident, gone.count ? [gone componentsJoinedByString:@" "] : @"no folders left"];
}

// ---- the device's: paths, the queue, and the start screen's check

static NSString *const catalog_url = @"https://paulstraw.github.io/slashplayed-addons/addons.json";

static NSString *home(NSString *relative) { return [NSHomeDirectory() stringByAppendingPathComponent:relative]; }
static NSString *game_path(NSString *flavor) { return home([NSString stringWithFormat:@"Documents/_%@_", flavor]); }
static NSString *record_path(NSString *flavor) { return home([NSString stringWithFormat:@"Library/spaddons-%@.json", flavor]); }
static NSString *staging_path(void) { return home(@"Library/spaddons-staging"); }
static NSString *catalog_path(void) { return home(@"Library/spaddons-catalog.json"); }

// The launcher's log line (launcher.m's say: stderr, which the libSystem shim tees to Documents/spconsole.log).
static void say(NSString *s) { fprintf(stderr, "[sp:launch] addons: %s\n", s.UTF8String); }

// Every addon operation, in order: a download and the swap after it never interleave with another's.
static dispatch_queue_t addons_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("slashplayed.addons", DISPATCH_QUEUE_SERIAL); });
    return q;
}

// A fetch for the queue: URLSession, with no pump, since it runs off the main thread.
static SPFetch session(void) {
    return sp_cdn_session(nil, 30, nil);
}

// A fetch for the addons' own files, for the queue: to a temporary file that's then mapped, so a zip of tens
// of MB is never all in memory (a data task's is, and malloc may keep the space for the game to start
// with). The file is deleted once it's mapped, and its space freed with the data. Whole files only: it
// ignores the range. A game picked cancels it.
static SPFetch file_session(void) {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 30;  // without data
    config.timeoutIntervalForResource = 600;
    config.waitsForConnectivity = NO;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    return ^NSData *(NSURL *url, NSRange range, NSString **problem) {
        // Set on the session's queue, read here once `done` is signaled.
        __block NSData *body = nil;
        __block NSString *why = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        NSURLSessionDownloadTask *task = [session downloadTaskWithURL:url completionHandler:^(NSURL *file, NSURLResponse *r, NSError *e) {
            NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            NSError *unread = nil;
            if (e) why = [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code];
            else if (status == 404) why = SPCDNNotFound;
            else if (status != 200) why = [NSString stringWithFormat:@"HTTP %ld", (long)status];
            else if (!(body = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedAlways error:&unread]))
                why = [NSString stringWithFormat:@"%@ %ld", unread.domain, (long)unread.code];
            // Here, since the session may leave the last one it made there. What's mapped stays readable.
            if (file) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
            dispatch_semaphore_signal(done);
        }];
        [task resume];
        while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 20)))
            if (is_held()) [task cancel];
        if (!body) *problem = why;
        return body;
    };
}

// Stops every redirect, for github_redirect to read.
@interface SPStay : NSObject <NSURLSessionTaskDelegate>
@end
@implementation SPStay
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

// GitHub's answer to one request, waited for (off the main thread, several at once): *data, or nil and *problem.
static NSHTTPURLResponse *github_ask(NSURLSession *session, NSURLRequest *request, NSData **data, NSString **problem) {
    __block NSData *body = nil;
    __block NSURLResponse *response = nil;
    __block NSError *error = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        body = d; response = r; error = e;
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 20)))
        if (is_held()) [task cancel];
    if (error || ![response isKindOfClass:NSHTTPURLResponse.class]) {
        *problem = [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
        return nil;
    }
    if (data) *data = body;
    return (NSHTTPURLResponse *)response;
}

static NSURLSessionConfiguration *github_config(void) {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 15;  // without data
    config.timeoutIntervalForResource = 30;  // in all: one that trickles would hold up every addon operation
    config.waitsForConnectivity = NO;
    return config;
}

// Where github.com sends a request, not followed.
static SPRedirect github_redirect(void) {
    static NSURLSession *session;  // one for the app: a session keeps its delegate until it's invalidated
    static dispatch_once_t once;
    dispatch_once(&once, ^{ session = [NSURLSession sessionWithConfiguration:github_config() delegate:[SPStay new] delegateQueue:nil]; });
    return ^NSString *(NSURL *url, NSString **problem) {
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"HEAD";
        NSString *why = nil;
        NSHTTPURLResponse *r = github_ask(session, request, NULL, &why);
        NSString *to = r.statusCode >= 300 && r.statusCode < 400 ? [r valueForHTTPHeaderField:@"Location"] : nil;
        if (!to) *problem = r ? [NSString stringWithFormat:@"HTTP %ld", (long)r.statusCode] : why;
        return to;
    };
}

// The API's answers and releases' release.json, remembered for one operation, with a refusal told from other failures.
static SPFetch github_fetch(void) {
    NSURLSession *session = [NSURLSession sessionWithConfiguration:github_config()];
    return sp_github_remember(^NSData *(NSURL *url, NSRange range, NSString **problem) {
        NSData *data = nil;
        NSString *why = nil;
        NSHTTPURLResponse *r = github_ask(session, [NSURLRequest requestWithURL:url], &data, &why);
        if (r.statusCode == 200) return data;
        *problem = !r ? why : r.statusCode == 404 ? SPCDNNotFound
                 : sp_github_refusal(r) ?: [NSString stringWithFormat:@"HTTP %ld", (long)r.statusCode];
        return nil;
    });
}

NSDictionary *sp_addons_cached_catalog(void) {
    NSString *problem = nil;
    return sp_addons_catalog([NSData dataWithContentsOfFile:catalog_path()], &problem);
}

// The catalog, fetched and kept in Library/ for the next screen. nil and *problem when it couldn't be.
static NSDictionary *refresh_catalog(SPFetch fetch, NSString **problem) {
    NSString *why = nil;
    NSData *data = fetch([NSURL URLWithString:catalog_url], NSMakeRange(0, 0), &why);
    if (!data) { *problem = [NSString stringWithFormat:@"The addon catalog couldn’t be downloaded (%@).", why]; return nil; }
    NSDictionary *catalog = sp_addons_catalog(data, problem);
    if (catalog) [data writeToFile:catalog_path() atomically:YES];
    return catalog;
}

NSArray<NSDictionary *> *sp_addons_rows(NSString *flavor) {
    return sp_addons_list(game_path(flavor), record_path(flavor), sp_addons_cached_catalog(), flavor);
}

NSArray<NSDictionary *> *sp_addons_browse(NSString *flavor) {
    return sp_addons_offered(sp_addons_cached_catalog(), flavor);
}

NSString *sp_addons_folder(NSString *flavor) { return addons_dir(game_path(flavor)); }

// "Update addons automatically": on by default (sp_addons_auto_default), for every game.
static NSString *const auto_key = @"sp_addons_auto";
static const BOOL sp_addons_auto_default = YES;
BOOL sp_addons_auto(void) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:auto_key];
    return v ? [v boolValue] : sp_addons_auto_default;
}
void sp_addons_set_auto(BOOL on) {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:auto_key];
    say([@"update automatically: " stringByAppendingString:on ? @"on" : @"off"]);
}

void sp_addons_refresh(NSString *flavor, void (^done)(NSString *problem, NSString *unsure)) {
    dispatch_async(addons_queue(), ^{
        NSString *problem = nil, *unsure = nil;
        refresh_catalog(session(), &problem);
        say([@"github: " stringByAppendingString:sp_addons_check_github(@{flavor: record_path(flavor)}, github_redirect(), github_fetch(), &unsure)]);
        dispatch_async(dispatch_get_main_queue(), ^{ done(problem, unsure); });
    });
}

// Each row that has an update, as what to install: the catalog's entry, or the GitHub link's latest release.
static NSArray<NSDictionary *> *updates(NSString *flavor, NSDictionary *catalog, SPFetch github, NSArray<NSString *> *only,
                                        BOOL recorded, NSMutableArray<NSString *> *problems) {
    NSMutableArray *out = [NSMutableArray array];
    NSArray *offered = sp_addons_offered(catalog, flavor);
    for (NSDictionary *row in sp_addons_list(game_path(flavor), record_path(flavor), catalog, flavor)) {
        if (![row[@"update"] boolValue] || (only && ![only containsObject:row[@"id"]])) continue;
        if (recorded && row[@"catalog"]) continue;  // hand-added folders update only on a tap
        NSString *why = nil;
        NSDictionary *e = nil;
        if ([row[@"source"] isEqual:@"github"]) e = sp_addons_github(row[@"repo"], flavor, catalog, github, &why);
        else
            for (NSDictionary *o in offered)
                if ([o[@"id"] isEqual:row[@"catalog"] ?: row[@"id"]]) e = o;
        if (e) { [out addObject:e]; continue; }
        why = why ?: [NSString stringWithFormat:@"%@ isn’t in the catalog any more.", row[@"name"]];
        if (![problems containsObject:why]) [problems addObject:why];  // a refusal is every link's
    }
    return out;
}

void sp_addons_run(NSString *flavor, NSString *action, NSString *argument, void (^done)(NSString *problem)) {
    dispatch_async(addons_queue(), ^{
        SPFetch files = file_session(), github = github_fetch();
        NSString *problem = nil;
        NSDictionary *catalog = sp_addons_cached_catalog();
        NSMutableArray<NSString *> *problems = [NSMutableArray array];
        NSMutableArray<NSDictionary *> *install = [NSMutableArray array];
        if ([action isEqual:@"remove"]) {
            NSString *line = sp_addons_remove(argument, game_path(flavor), record_path(flavor), staging_path(), &problem);
            say([NSString stringWithFormat:@"%@: %@", flavor, line ?: problem]);
        } else if ([action isEqual:@"link"]) {
            NSDictionary *e = sp_addons_github(argument, flavor, catalog, github, &problem);
            if (e) [install addObject:e];
            else say([NSString stringWithFormat:@"%@: link: %@", flavor, problem]);
        } else if ([action isEqual:@"install"]) {
            for (NSDictionary *o in sp_addons_offered(catalog, flavor))
                if ([o[@"id"] isEqual:argument]) [install addObject:o];
            if (!install.count) problem = @"That addon isn’t in the catalog for this game.";
        } else if ([action isEqual:@"update"] || [action isEqual:@"update-all"]) {
            [install addObjectsFromArray:updates(flavor, catalog, github, [action isEqual:@"update"] ? @[argument] : nil, NO, problems)];
        }
        for (NSDictionary *e in install) {
            @autoreleasepool {  // each install's memory goes before the next one
                NSString *why = nil;
                NSString *line = sp_addons_install(e, flavor, catalog, game_path(flavor), record_path(flavor), staging_path(), files, &why);
                say([NSString stringWithFormat:@"%@: %@", flavor, line ?: why]);
                if (!line) [problems addObject:why];
            }
        }
        if (problems.count) problem = [problems componentsJoinedByString:@"\n\n"];
        dispatch_async(dispatch_get_main_queue(), ^{ done(problem); });
    });
}

void sp_addons_settle(void) {
    BOOL clean;
    NSString *undone = sp_addons_recover(staging_path(), &clean);
    if (undone) say(undone);
    // What a killed download or unpack left, now that nothing in it is needed.
    if (clean) dispatch_async(addons_queue(), ^{ [NSFileManager.defaultManager removeItemAtPath:staging_path() error:nil]; });
}

// The start screen's check, at most every 3 hours: the catalog, then each game's GitHub links, and with
// "Update addons automatically" on, every addon Slashplayed installed that has a newer file. In the
// background; it never holds up the start screen, and says nothing on the screen (offline included).
// A game picked first stops it, and takes the 3 hours back: the next start does what's left. They start before
// the updates, so one that takes the app down with it (or an app closed meanwhile) isn't tried at every start.
void sp_addons_background(NSArray<NSString *> *flavors) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDate *last = [defaults objectForKey:@"sp_addons_checked"];
    NSTimeInterval age = [last isKindOfClass:NSDate.class] ? -last.timeIntervalSinceNow : -1;
    if (age >= 0 && age < 3 * 3600) return;
    NSMutableArray *games = [NSMutableArray array];
    for (NSString *f in flavors)
        if (record_read(record_path(f)).count) [games addObject:f];
    BOOL automatic = sp_addons_auto();
    dispatch_async(addons_queue(), ^{
        SPFetch fetch = session(), files = file_session(), github = github_fetch();
        NSString *problem = nil;
        NSDictionary *catalog = refresh_catalog(fetch, &problem);
        if (!catalog) { say([@"check: " stringByAppendingString:problem]); return; }
        say([NSString stringWithFormat:@"check: catalog of %@, %lu addons; %lu games with addons Slashplayed installed",
                                       catalog[@"generated"], (unsigned long)[catalog[@"addons"] count], (unsigned long)games.count]);
        [defaults setObject:NSDate.date forKey:@"sp_addons_checked"];
        void (^stopped)(void) = ^{
            [defaults removeObjectForKey:@"sp_addons_checked"];
            say(@"check: stopped, a game started");
        };
        if (is_held()) { stopped(); return; }
        NSMutableDictionary<NSString *, NSString *> *records = [NSMutableDictionary dictionary];
        for (NSString *flavor in games) records[flavor] = record_path(flavor);
        say([@"github: " stringByAppendingString:sp_addons_check_github(records, github_redirect(), github, NULL)]);
        for (NSString *flavor in games) {
            if (is_held()) { stopped(); return; }
            NSMutableArray *problems = [NSMutableArray array];
            NSArray *pending = updates(flavor, catalog, github, nil, YES, problems);
            say([NSString stringWithFormat:@"%@: %lu with updates%@", flavor, (unsigned long)pending.count,
                                           pending.count && !automatic ? @" (updating automatically is off)" : @""]);
            if (!automatic) continue;
            for (NSDictionary *e in pending) {
                @autoreleasepool {  // each install's memory goes before the next one
                    NSString *why = nil;
                    NSString *line = sp_addons_install(e, flavor, catalog, game_path(flavor), record_path(flavor), staging_path(), files, &why);
                    say([NSString stringWithFormat:@"%@: %@", flavor, line ?: why]);
                    if (!line && is_held()) { stopped(); return; }
                }
            }
        }
    });
}
