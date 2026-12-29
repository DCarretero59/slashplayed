// Addons on the device: the catalog (https://github.com/paulstraw/slashplayed-addons, whose README has
// addons.json's schema), GitHub links (pinned by immutable repository ID and per-tag SHA-256), a hardened zip
// reader over zlib, hardened HTTPS transport checks, each game's record of what Slashplayed installed, and the
// installs, updates, and removals (spaddons.h). Settings' Addons screen (spaddonsscreen.swift) and the start
// screen's check run them on one serial queue (the device's side, at the end), never once a game has started:
// the game reads its AddOns in this process (sp_addons_hold).
//
// Nothing here hosts or builds an addon: each file is its author's, from the URL the catalog (or the GitHub
// release) gives, fetched with redirect, content-type, and wire-size limits and checked against its expected
// size and SHA-256 before a byte of it is unpacked. Zips come from third parties, so the reader refuses any
// path that could land outside the folder it names, duplicate or colliding paths (under APFS equivalence),
// overlapping or out-of-bounds local records, symlinks, special files, zip64, encryption, other compression
// methods, and archives exceeding entry-count or unpacked-size caps; every entry's local header, data
// descriptor, actual inflated byte count, complete deflate consumption, and CRC are checked, and files are
// written with O_NOFOLLOW | O_EXCL. Each folder is unpacked under Library/ and swapped into AddOns under
// swap_lock() with ownership checks and transactional rollback if any swap or manifest write fails.
#import "spaddons.h"
#import <Security/Security.h>
#include <CommonCrypto/CommonDigest.h>
#include <TargetConditionals.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

// Safety caps for third-party addon zips (All The Things, among the largest WoW addons, is ~19 MB packed,
// ~110 MB unpacked, ~3,000 files): refused before reading or inflating so a crafted zip bomb can't exhaust
// memory, storage, or inodes on a mobile device.
const NSUInteger SPAddonsMaxZipBytes = 100u << 20;
const uint64_t SPAddonsMaxUnpackedBytes = 256u << 20;
const uint32_t SPAddonsMaxEntryBytes = 64u << 20;
const NSUInteger SPAddonsMaxZipEntries = 16384;

static const NSUInteger max_json_bytes = 16u << 20;
static const NSUInteger max_release_json_bytes = 4u << 20;
static const NSUInteger max_path_bytes = 512;
static const NSUInteger max_path_depth = 32;
static const NSUInteger max_tag_pins = 64;
static const NSInteger max_redirects = 5;
static const NSTimeInterval github_answer_seconds = 30;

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

// Case-folded, canonically decomposed key for comparing filenames across APFS volumes (conservative on
// case-sensitive iOS APFS, and matching case-insensitive macOS APFS).
static NSString *apfs_key(NSString *s) {
    return [s.decomposedStringWithCanonicalMapping
            stringByFoldingWithOptions:NSCaseInsensitiveSearch
                                locale:nil];
}

static NSString *hex(const uint8_t *b, size_t n) {
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

// Chunked SHA-256 so large buffers never truncate a 32-bit CC_LONG length.
static NSString *sha256(NSData *d) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    const uint8_t *p = d.bytes;
    NSUInteger left = d.length;
    while (left > 0) {
        CC_LONG step = (CC_LONG)MIN(left, (NSUInteger)(1u << 28));
        CC_SHA256_Update(&ctx, p, step);
        p += step;
        left -= step;
    }
    uint8_t md[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(md, &ctx);
    return hex(md, sizeof md);
}

static BOOL is_sha256(id value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *s = (NSString *)value;
    if (s.length != 64) return NO;
    static NSCharacterSet *notHex;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ notHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet]; });
    return [s rangeOfCharacterFromSet:notHex].location == NSNotFound;
}

// A non-negative whole number from JSON: rejects booleans, negatives, floats, and oversized values.
static NSNumber *whole_number(id value) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return nil;
    NSString *s = [(NSNumber *)value stringValue];
    static NSCharacterSet *notDigit;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ notDigit = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet]; });
    if (!s.length || s.length > 19 || [s rangeOfCharacterFromSet:notDigit].location != NSNotFound) return nil;
    return (NSNumber *)value;
}

static NSNumber *positive_id(id value) {
    NSNumber *n = whole_number(value);
    return (n && n.unsignedLongLongValue > 0) ? n : nil;
}

// An optional JSON boolean (absent -> NO; true/false -> value; null/array/dict/string/number -> rejected).
static BOOL parse_json_bool(id value, BOOL *out) {
    if (!value) { *out = NO; return YES; }
    if ([value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
        *out = [(NSNumber *)value boolValue];
        return YES;
    }
    return NO;
}

// Parses a GitHub Release API asset `digest` field ("sha256:<64 hex>"). Only absent or JSON null sets
// *present = NO (valid for legacy GitHub releases). An explicit empty string or any malformed/non-SHA-256
// value fails closed.
static NSString *parse_github_digest(id raw, BOOL *present, NSString **problem) {
    if (present) *present = NO;
    if (!raw || raw == NSNull.null) return nil;
    if (present) *present = YES;
    if (![raw isKindOfClass:NSString.class]) {
        *problem = @"an unreadable digest field";
        return nil;
    }
    NSString *s = (NSString *)raw;
    if (!s.length) {
        *problem = @"an empty digest field";
        return nil;
    }
    if (![s hasPrefix:@"sha256:"]) {
        *problem = @"an unsupported digest format";
        return nil;
    }
    NSString *digest = [s substringFromIndex:7];
    if (!is_sha256(digest)) {
        *problem = @"an invalid SHA-256 digest";
        return nil;
    }
    return digest.lowercaseString;
}

static BOOL has_control_chars(NSString *s) {
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar ch = [s characterAtIndex:i];
        if (ch < 0x20 || ch == 0x7f) return YES;
    }
    return NO;
}

// ---- transport validation & hardened fetch

// Returns a syntactically valid, lowercased non-local ASCII DNS hostname (trailing dots removed), or nil
// for percent-encoded, non-DNS, local/internal, or bare-IP hosts.
static NSString *normalized_public_host(NSURLComponents *c) {
    NSString *encoded = c.percentEncodedHost;
    if (!encoded.length || encoded.length > 255 || [encoded containsString:@"%"] || has_control_chars(encoded)) return nil;
    NSString *host = encoded.lowercaseString;
    if ([host rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return nil;
    while ([host hasSuffix:@"."]) host = [host substringToIndex:host.length - 1];
    if (!host.length || host.length > 253 || ![host containsString:@"."]) return nil;
    for (NSString *suffix in @[@".localhost", @".local", @".internal", @".lan", @".home.arpa", @".onion"])
        if ([host hasSuffix:suffix]) return nil;
    if ([host isEqualToString:@"localhost"]) return nil;
    // Reject bare IPv4 (including shorthand, octal, hex, and integer forms) and IPv6 literals: addon hosts
    // always use public DNS names with TLS certificates, never literal IPs.
    struct in_addr v4;
    if (inet_aton(host.UTF8String, &v4) == 1) return nil;
    struct in6_addr v6;
    if (inet_pton(AF_INET6, host.UTF8String, &v6) == 1) return nil;
    NSArray<NSString *> *labels = [host componentsSeparatedByString:@"."];
    for (NSString *label in labels) {
        if (!label.length || label.length > 63 || [label hasPrefix:@"-"] || [label hasSuffix:@"-"]) return nil;
        for (NSUInteger i = 0; i < label.length; i++) {
            unichar ch = [label characterAtIndex:i];
            BOOL ok = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '-';
            if (!ok) return nil;
        }
    }
    // RFC 1123 / ICANN: top-level domain cannot be all numeric.
    NSString *tld = labels.lastObject;
    BOOL tldHasLetter = NO;
    for (NSUInteger i = 0; i < tld.length; i++) {
        unichar ch = [tld characterAtIndex:i];
        if (ch >= 'a' && ch <= 'z') { tldHasLetter = YES; break; }
    }
    return tldHasLetter ? host : nil;
}

static BOOL is_github_asset_cdn_host(NSString *host) {
    static NSSet<NSString *> *hosts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hosts = [NSSet setWithArray:@[
            @"objects.githubusercontent.com",
            @"objects-origin.githubusercontent.com",
            @"release-assets.githubusercontent.com",
            @"github-releases.githubusercontent.com",
        ]];
    });
    return [hosts containsObject:host];
}

static BOOL is_github_download_host(NSString *host) {
    return [host isEqualToString:@"github.com"] ||
           [host isEqualToString:@"www.github.com"] ||
           [host isEqualToString:@"codeload.github.com"] ||
           is_github_asset_cdn_host(host);
}

// Forward declaration for GitHub owner/repo validation used by is_github_api_asset_url.
static NSString *github_repo(NSString *link);

static BOOL is_ascii_digits(NSString *s) {
    if (![s isKindOfClass:NSString.class] || !s.length || s.length > 20) return NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar ch = [s characterAtIndex:i];
        if (ch < '0' || ch > '9') return NO;
    }
    return YES;
}

// Strict allowlist for private GitHub Release asset API URLs:
//   https://api.github.com/repos/<owner>/<name>/releases/assets/<id>
//   https://api.github.com/repositories/<repo_id>/releases/assets/<id>
// Never allows arbitrary api.github.com endpoints, query strings, or fragments.
static BOOL is_github_api_asset_url(NSURL *url) {
    NSString *why = nil;
    if (!sp_addons_url_ok(url, &why)) return NO;
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:YES];
    if (!c || c.query != nil || c.fragment != nil) return NO;
    NSString *host = normalized_public_host(c);
    if (![host isEqualToString:@"api.github.com"]) return NO;
    NSString *path = c.path;
    if (![path hasPrefix:@"/"]) return NO;
    NSArray<NSString *> *parts = [[path substringFromIndex:1] componentsSeparatedByString:@"/"];
    if (parts.count == 6 &&
        [parts[0] isEqualToString:@"repos"] &&
        [parts[3] isEqualToString:@"releases"] &&
        [parts[4] isEqualToString:@"assets"] &&
        is_ascii_digits(parts[5])) {
        NSString *pair = [NSString stringWithFormat:@"%@/%@", parts[1], parts[2]];
        return github_repo(pair) != nil;
    }
    if (parts.count == 5 &&
        [parts[0] isEqualToString:@"repositories"] &&
        is_ascii_digits(parts[1]) &&
        [parts[2] isEqualToString:@"releases"] &&
        [parts[3] isEqualToString:@"assets"] &&
        is_ascii_digits(parts[4])) {
        return YES;
    }
    return NO;
}

static BOOL is_provider_domain(NSString *host, NSString *domain) {
    return [host isEqualToString:domain] || [host hasSuffix:[@"." stringByAppendingString:domain]];
}

BOOL sp_addons_url_ok(NSURL *url, NSString **problem) {
    if (![url isKindOfClass:NSURL.class]) {
        *problem = @"an invalid URL";
        return NO;
    }
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:YES];
    if (!c || [c.scheme caseInsensitiveCompare:@"https"] != NSOrderedSame) {
        *problem = @"a non-HTTPS URL";
        return NO;
    }
    if (c.percentEncodedUser != nil || c.percentEncodedPassword != nil) {
        *problem = @"a URL with embedded credentials";
        return NO;
    }
    if (c.port != nil && c.port.integerValue != 443) {
        *problem = @"a URL on a non-standard port";
        return NO;
    }
    if (!normalized_public_host(c)) {
        *problem = @"a disallowed host";
        return NO;
    }
    return YES;
}

BOOL sp_addons_redirect_ok(NSURL *from, NSURL *to, NSString **problem) {
    if (!sp_addons_url_ok(from, problem)) return NO;
    NSString *why = nil;
    if (!sp_addons_url_ok(to, &why)) {
        *problem = [NSString stringWithFormat:@"an unexpected redirect (%@)", why];
        return NO;
    }
    NSString *fromHost = normalized_public_host([NSURLComponents componentsWithURL:from resolvingAgainstBaseURL:YES]);
    NSString *toHost = normalized_public_host([NSURLComponents componentsWithURL:to resolvingAgainstBaseURL:YES]);
    if ([fromHost isEqualToString:toHost]) return YES;
    if (is_github_api_asset_url(from) && is_github_asset_cdn_host(toHost)) return YES;
    if (is_github_download_host(fromHost) && is_github_download_host(toHost)) return YES;
    if (is_provider_domain(fromHost, @"wowinterface.com") && is_provider_domain(toHost, @"wowinterface.com")) return YES;
    if (is_provider_domain(fromHost, @"tukui.org") && is_provider_domain(toHost, @"tukui.org")) return YES;
    *problem = [NSString stringWithFormat:@"an unexpected redirect from %@ to %@", fromHost, toHost];
    return NO;
}

BOOL sp_addons_content_type_ok(NSString *contentType, SPAddonsExpectedKind kind, NSString **problem) {
    NSString *mime = nil;
    if ([contentType isKindOfClass:NSString.class]) {
        NSString *head = [[contentType componentsSeparatedByString:@";"].firstObject
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
        if (head.length) mime = head;
    }
    if (!mime) {
        *problem = @"an unexpected content type (missing)";
        return NO;
    }
    BOOL jsonOK = [mime isEqualToString:@"application/json"] || [mime isEqualToString:@"text/json"];
    if (!jsonOK && [mime hasPrefix:@"application/"] && [mime hasSuffix:@"+json"] && mime.length > 17) {
        NSString *sub = [mime substringWithRange:NSMakeRange(12, mime.length - 17)];
        jsonOK = sub.length > 0 && ![sub containsString:@"/"] &&
                 [sub rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound;
    }
    BOOL ok = NO;
    switch (kind) {
    case SPAddonsExpectedKindJSON:
        ok = jsonOK;
        break;
    case SPAddonsExpectedKindJSONAsset:
        ok = jsonOK || [mime isEqualToString:@"application/octet-stream"] || [mime isEqualToString:@"binary/octet-stream"];
        break;
    case SPAddonsExpectedKindZip:
        ok = [mime isEqualToString:@"application/zip"] ||
             [mime isEqualToString:@"application/x-zip"] ||
             [mime isEqualToString:@"application/x-zip-compressed"] ||
             [mime isEqualToString:@"application/octet-stream"] ||
             [mime isEqualToString:@"binary/octet-stream"] ||
             [mime isEqualToString:@"application/force-download"] ||
             [mime isEqualToString:@"application/x-download"];
        break;
    }
    if (!ok) *problem = [NSString stringWithFormat:@"an unexpected content type (%@)", mime];
    return ok;
}

// ---- optional GitHub token in Keychain (for private addon repositories; never logged)

static NSString *const github_token_service = @"Slashplayed GitHub Addons";
static NSString *const github_token_account = @"token";

static NSString *validated_github_token(NSString *raw, NSString **problem) {
    if (![raw isKindOfClass:NSString.class]) {
        if (problem) *problem = @"Enter a GitHub personal access token.";
        return nil;
    }
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) {
        if (problem) *problem = @"Enter a GitHub personal access token.";
        return nil;
    }
    if (trimmed.length > 512) {
        if (problem) *problem = @"That GitHub token is too long.";
        return nil;
    }
    for (NSUInteger i = 0; i < trimmed.length; i++) {
        unichar ch = [trimmed characterAtIndex:i];
        if (ch <= 0x20 || ch >= 0x7F) {
            if (problem) *problem = @"GitHub tokens cannot contain spaces or control characters.";
            return nil;
        }
    }
    return trimmed;
}

static NSString *load_github_token(void) {
#if TARGET_OS_IPHONE
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef) @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: github_token_service,
        (__bridge id)kSecAttrAccount: github_token_account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    }, &out);
    NSData *data = CFBridgingRelease(out);
    if (st != errSecSuccess || !data.length) return nil;
    NSString *raw = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return validated_github_token(raw, NULL);
#else
    return nil;
#endif
}

BOOL sp_addons_has_github_token(void) {
#if TARGET_OS_IPHONE
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef) @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: github_token_service,
        (__bridge id)kSecAttrAccount: github_token_account,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    }, NULL);
    return st == errSecSuccess;
#else
    return NO;
#endif
}

BOOL sp_addons_clear_github_token(void) {
#if TARGET_OS_IPHONE
    OSStatus st = SecItemDelete((__bridge CFDictionaryRef) @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: github_token_service,
        (__bridge id)kSecAttrAccount: github_token_account,
    });
    if (st == errSecSuccess) fprintf(stderr, "[sp:launch] addons: github token cleared\n");
    return st == errSecSuccess || st == errSecItemNotFound;
#else
    return YES;
#endif
}

NSString *sp_addons_set_github_token(NSString *token) {
    NSString *why = nil;
    NSString *clean = validated_github_token(token, &why);
    if (!clean) return why;
#if TARGET_OS_IPHONE
    NSMutableData *buf = [[clean dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    if (!buf.length) return @"That GitHub token couldn’t be encoded.";
    SecItemDelete((__bridge CFDictionaryRef) @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: github_token_service,
        (__bridge id)kSecAttrAccount: github_token_account,
    });
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef) @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: github_token_service,
        (__bridge id)kSecAttrAccount: github_token_account,
        (__bridge id)kSecValueData: buf,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        (__bridge id)kSecAttrSynchronizable: @NO,
    }, NULL);
    memset_s(buf.mutableBytes, buf.length, 0, buf.length);
    if (st != errSecSuccess) {
        return [NSString stringWithFormat:@"Couldn’t save the GitHub token to the keychain (%d).", (int)st];
    }
    fprintf(stderr, "[sp:launch] addons: github token saved\n");
    return nil;
#else
    return nil;
#endif
}

static void apply_github_api_headers(NSMutableURLRequest *request, SPAddonsExpectedKind kind, NSString *githubToken) {
    NSString *accept = (kind == SPAddonsExpectedKindJSON) ? @"application/vnd.github+json" : @"application/octet-stream";
    [request setValue:accept forHTTPHeaderField:@"Accept"];
    [request setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    if (githubToken.length) {
        [request setValue:[@"Bearer " stringByAppendingString:githubToken] forHTTPHeaderField:@"Authorization"];
    }
}

// Per-request URLSession delegate enforcing redirect policy, response status, Content-Type, and a streaming
// wire-size cap before returning bytes. Never forwards GitHub credentials to any host other than api.github.com.
@interface SPAddonsFetchDelegate : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURL *originalURL;
@property (nonatomic) SPAddonsExpectedKind kind;
@property (nonatomic) NSUInteger maxBytes;
@property (nonatomic, copy, nullable) NSString *githubToken;
@property (nonatomic) NSInteger redirects;
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic, strong) NSData *body;
@property (nonatomic) int zipFD;
@property (nonatomic) NSUInteger received;
@property (nonatomic, copy, nullable) NSString *problem;
@property (nonatomic, strong) dispatch_semaphore_t done;
@end

@implementation SPAddonsFetchDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *_Nullable))completionHandler {
    (void)session;
    NSString *why = nil;
    NSURL *currentURL = response.URL ?: task.currentRequest.URL ?: self.originalURL;
    if (self.redirects >= max_redirects) {
        why = @"too many redirects";
    } else if (![[request.HTTPMethod uppercaseString] isEqualToString:@"GET"]) {
        why = @"an unexpected redirect method";
    } else if (!sp_addons_redirect_ok(self.originalURL, request.URL, &why) ||
               !sp_addons_redirect_ok(currentURL, request.URL, &why)) {
        // why set by sp_addons_redirect_ok
    }
    if (why) {
        if (!self.problem) self.problem = why;
        completionHandler(nil);
        [task cancel];
        return;
    }
    self.redirects++;
    // Fresh request strips Authorization and API headers on cross-host redirects (e.g. to release-assets).
    NSMutableURLRequest *next = [NSMutableURLRequest requestWithURL:request.URL];
    next.HTTPMethod = @"GET";
    NSString *nextHost = normalized_public_host([NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:YES]);
    if ([nextHost isEqualToString:@"api.github.com"]) {
        apply_github_api_headers(next, self.kind, self.githubToken);
    }
    completionHandler(next);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    (void)dataTask;
    if (self.problem) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (![response isKindOfClass:NSHTTPURLResponse.class]) {
        self.problem = @"not an HTTP response";
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    NSString *why = nil;
    if (http.URL && !sp_addons_redirect_ok(self.originalURL, http.URL, &why)) {
        self.problem = why;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (http.statusCode == 404) {
        self.problem = SPCDNNotFound;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (http.statusCode != 200) {
        self.problem = ([http.URL.host isEqual:@"api.github.com"] ? sp_github_refusal(http) : nil)
            ?: [NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    NSString *ct = [http valueForHTTPHeaderField:@"Content-Type"];
    if (!sp_addons_content_type_ok(ct, self.kind, &why)) {
        self.problem = why;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (http.expectedContentLength > 0 && (uint64_t)http.expectedContentLength > (uint64_t)self.maxBytes) {
        self.problem = @"the download exceeds the size limit";
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (self.kind == SPAddonsExpectedKindZip) {
        // Keep the streaming size and redirect checks, but let the OS evict pages of the packed file.
        // Unlink it immediately so cancellation or a killed app cannot leave a staged download behind.
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        self.zipFD = open(path.fileSystemRepresentation, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (self.zipFD < 0 || unlink(path.fileSystemRepresentation) != 0) {
            self.problem = @"couldn’t create a temporary file for the download";
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
    } else {
        self.buffer = [NSMutableData data];
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    (void)session;
    if (self.problem) {
        [dataTask cancel];
        return;
    }
    if (data.length > self.maxBytes || self.received > self.maxBytes - data.length) {
        self.problem = @"the download exceeds the size limit";
        self.buffer = nil;
        [dataTask cancel];
        return;
    }
    self.received += data.length;
    if (self.zipFD < 0) {
        [self.buffer appendData:data];
        return;
    }
    const uint8_t *bytes = data.bytes;
    for (NSUInteger left = data.length; left;) {
        ssize_t n = write(self.zipFD, bytes, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            self.problem = @"couldn’t save the addon download";
            [dataTask cancel];
            return;
        }
        bytes += n;
        left -= n;
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    if (error && !self.problem) {
        self.problem = [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
        self.buffer = nil;
    } else if (self.problem) {
        self.buffer = nil;
    }
    if (self.zipFD >= 0) {
        if (!self.problem && self.received) {
            void *bytes = mmap(NULL, self.received, PROT_READ, MAP_PRIVATE, self.zipFD, 0);
            if (bytes == MAP_FAILED) self.problem = @"couldn’t read the downloaded addon";
            else self.body = [[NSData alloc] initWithBytesNoCopy:bytes length:self.received deallocator:^(void *p, NSUInteger n) {
                munmap(p, n);
            }];
        }
        close(self.zipFD);
        self.zipFD = -1;
    } else {
        self.body = self.buffer;
    }
    dispatch_semaphore_signal(self.done);
}
@end

static BOOL is_held(void);

static NSLock *bg_session_lock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSMutableSet<NSURLSession *> *bg_sessions;
static BOOL bg_cancelled;

static NSData *sp_addons_fetch_impl(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes,
                                    NSURLSessionConfiguration *config, NSString *githubToken,
                                    BOOL cancelOnPlay, NSString **problem) {
    if (!sp_addons_url_ok(url, problem)) return nil;
    NSURLSessionConfiguration *cfg = config ? [config copy] : NSURLSessionConfiguration.ephemeralSessionConfiguration;
    cfg.URLCache = nil;
    cfg.URLCredentialStorage = nil;
    cfg.HTTPCookieStorage = nil;
    cfg.HTTPShouldSetCookies = NO;
    cfg.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
    cfg.TLSMinimumSupportedProtocolVersion = tls_protocol_version_TLSv12;
    cfg.waitsForConnectivity = NO;
    if (!config) {
        cfg.timeoutIntervalForRequest = 30;
        cfg.timeoutIntervalForResource = 300;
    }
    NSString *host = normalized_public_host([NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:YES]);
    // GitHub's answers are a few KB: one that trickles in would hold up every addon operation queued behind it.
    if (kind == SPAddonsExpectedKindJSONAsset || (kind == SPAddonsExpectedKindJSON && [host isEqualToString:@"api.github.com"]))
        cfg.timeoutIntervalForResource = MIN(cfg.timeoutIntervalForResource, github_answer_seconds);
    NSString *cleanToken = githubToken.length ? validated_github_token(githubToken, NULL) : nil;
    SPAddonsFetchDelegate *delegate = [SPAddonsFetchDelegate new];
    delegate.zipFD = -1;
    delegate.originalURL = url;
    delegate.kind = kind;
    delegate.maxBytes = maxBytes;
    delegate.githubToken = cleanToken;
    delegate.done = dispatch_semaphore_create(0);

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    if ([host isEqualToString:@"api.github.com"]) {
        apply_github_api_headers(request, kind, cleanToken);
    }

    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg delegate:delegate delegateQueue:nil];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request];
    if (cancelOnPlay) {
        [bg_session_lock() lock];
        if (bg_cancelled) {
            [bg_session_lock() unlock];
            [session invalidateAndCancel];
            *problem = @"cancelled: a game started";
            return nil;
        }
        if (!bg_sessions) bg_sessions = [NSMutableSet set];
        [bg_sessions addObject:session];
        [bg_session_lock() unlock];
    }
    [task resume];
    dispatch_semaphore_wait(delegate.done, DISPATCH_TIME_FOREVER);
    if (cancelOnPlay) {
        [bg_session_lock() lock];
        [bg_sessions removeObject:session];
        [bg_session_lock() unlock];
    }
    [session invalidateAndCancel];

    if (delegate.problem || !delegate.body) {
        *problem = delegate.problem ?: @"no response";
        return nil;
    }
    return delegate.body;
}

NSData *sp_addons_fetch_with_token(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes,
                                   NSURLSessionConfiguration *config, NSString *githubToken, NSString **problem) {
    return sp_addons_fetch_impl(url, kind, maxBytes, config, githubToken, NO, problem);
}

NSData *sp_addons_fetch(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes,
                        NSURLSessionConfiguration *config, NSString **problem) {
    return sp_addons_fetch_with_token(url, kind, maxBytes, config, load_github_token(), problem);
}

typedef NSData *_Nullable (^SPAddonsFetch)(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes,
                                           NSString *_Nullable *_Nonnull problem);

static SPAddonsFetch wrap_fetch(SPFetch fetch) {
    return ^NSData *(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes, NSString **problem) {
        (void)kind;
        if (!sp_addons_url_ok(url, problem)) return nil;
        NSData *d = fetch(url, NSMakeRange(0, 0), problem);
        if (d && d.length > maxBytes) {
            *problem = @"the download exceeds the size limit";
            return nil;
        }
        return d;
    };
}

static SPAddonsFetch live_fetch(void) {
    return ^NSData *(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes, NSString **problem) {
        // Settings downloads also stop if a game starts before they finish.
        return sp_addons_fetch_impl(url, kind, maxBytes, nil, load_github_token(), YES, problem);
    };
}

// Background auto-update fetcher: refuses cellular/hotspot and Low Data Mode transfers so
// automatic checks never saturate a 1-bar cellular connection, and cancels immediately when a
// game starts (sp_addons_hold).
static SPAddonsFetch background_fetch(void) {
    NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    cfg.allowsExpensiveNetworkAccess = NO;
    cfg.allowsConstrainedNetworkAccess = NO;
    cfg.timeoutIntervalForRequest = 15;
    cfg.timeoutIntervalForResource = 90;
    return ^NSData *(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes, NSString **problem) {
        return sp_addons_fetch_impl(url, kind, maxBytes, cfg, load_github_token(), YES, problem);
    };
}

// ---- the zip reader: the central directory, local headers & non-overlapping spans, then stored or raw deflate

@interface SPZipEntry : NSObject
@property NSString *name;
@property uint32_t crc, csize, usize, local;
@property uint16_t method, flags;
@property uint64_t dataOffset, recordEnd;
@end
@implementation SPZipEntry
@end

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t le32(const uint8_t *p) { return le16(p) | (uint32_t)le16(p + 2) << 16; }

// Whether a zip extra field blob contains a Zip64 Extended Information extra field (header ID 0x0001).
static BOOL has_zip64_extra(const uint8_t *extra, NSUInteger len) {
    NSUInteger q = 0;
    while (q + 4 <= len) {
        uint16_t hid = le16(extra + q);
        uint16_t dsz = le16(extra + q + 2);
        if (hid == 0x0001) return YES;
        if (q + 4 + dsz > len) break;
        q += 4 + dsz;
    }
    return NO;
}

// Why `name` can't be unpacked as it stands, or nil (build.py's read_zip refuses the same, plus control chars,
// empty interior components, and excessive nesting depth).
static NSString *unsafe_name(NSString *name) {
    if (!name.length || [name hasPrefix:@"/"] || [name containsString:@"\\"] || [name containsString:@":"] ||
        has_control_chars(name))
        return @"an unsafe path";
    NSString *trimmed = [name hasSuffix:@"/"] ? [name substringToIndex:name.length - 1] : name;
    if (!trimmed.length) return @"an unsafe path";
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByString:@"/"];
    if (parts.count > max_path_depth) return @"a path nested too deeply";
    for (NSString *part in parts)
        if (!part.length || [part isEqual:@"."] || [part isEqual:@".."]) return @"an unsafe path";
    return nil;
}

// Every entry, in the central directory's order; nil and *problem if any record, header, or layout can't be trusted.
static NSArray<SPZipEntry *> *zip_entries(NSData *zip, NSString **problem) {
    if (!zip || zip.length < 22) { *problem = @"it isn't a zip"; return nil; }
    if (zip.length > SPAddonsMaxZipBytes) { *problem = @"the zip is bigger than 100 MB"; return nil; }
    const uint8_t *b = zip.bytes;
    NSUInteger n = zip.length;
    NSInteger eocd = -1;
    for (NSInteger i = (NSInteger)n - 22; i >= 0 && i >= (NSInteger)n - 22 - 0xFFFF; i--) {
        if (le32(b + i) == 0x06054b50 && (NSUInteger)i + 22 + le16(b + i + 20) == n) {
            eocd = i;
            break;
        }
    }
    if (eocd < 0) { *problem = @"it isn't a zip"; return nil; }
    if (eocd >= 20 && le32(b + eocd - 20) == 0x07064b50) { *problem = @"it's a zip64, which isn't read here"; return nil; }
    uint16_t disk_count = le16(b + eocd + 8), count = le16(b + eocd + 10);
    uint32_t cd_size = le32(b + eocd + 12), cd_off = le32(b + eocd + 16);
    if (le16(b + eocd + 4) || le16(b + eocd + 6) || disk_count != count) { *problem = @"it's a zip split across files"; return nil; }
    if (count == 0xFFFF || cd_size == 0xFFFFFFFF || cd_off == 0xFFFFFFFF) { *problem = @"it's a zip64, which isn't read here"; return nil; }
    if (count > SPAddonsMaxZipEntries) { *problem = @"the zip has too many files"; return nil; }
    if ((uint64_t)cd_off + cd_size > (uint64_t)eocd) { *problem = @"the zip is damaged"; return nil; }

    NSMutableArray<SPZipEntry *> *entries = [NSMutableArray arrayWithCapacity:count];
    NSMutableSet<NSString *> *seenFiles = [NSMutableSet setWithCapacity:count];
    NSMutableSet<NSString *> *seenDirs = [NSMutableSet set];
    NSMutableSet<NSString *> *impliedDirs = [NSMutableSet set];
    uint64_t unpacked = 0;
    NSUInteger p = cd_off, end = cd_off + cd_size;
    for (uint16_t i = 0; i < count; i++) {
        if (p + 46 > end || le32(b + p) != 0x02014b50) { *problem = @"the zip is damaged"; return nil; }
        uint16_t made = le16(b + p + 4), flags = le16(b + p + 8), method = le16(b + p + 10);
        uint16_t name_len = le16(b + p + 28), extra_len = le16(b + p + 30), comment_len = le16(b + p + 32);
        uint32_t external = le32(b + p + 38);
        if (p + 46 + name_len + extra_len + comment_len > end) { *problem = @"the zip is damaged"; return nil; }
        if (!name_len || name_len > max_path_bytes) { *problem = @"the zip has an unsafe path"; return nil; }
        const uint8_t *cdNamePtr = b + p + 46;
        if (memchr(cdNamePtr, 0, name_len) != NULL) { *problem = @"the zip has an unsafe path"; return nil; }
        SPZipEntry *e = [SPZipEntry new];
        e.crc = le32(b + p + 16);
        e.csize = le32(b + p + 20);
        e.usize = le32(b + p + 24);
        e.local = le32(b + p + 42);
        e.method = method;
        e.flags = flags;
        e.name = [[NSString alloc] initWithBytes:cdNamePtr length:name_len encoding:NSUTF8StringEncoding];
        const uint8_t *extraPtr = cdNamePtr + name_len;
        p += 46 + name_len + extra_len + comment_len;
        if (!e.name) { *problem = @"a name in the zip isn't UTF-8"; return nil; }

        NSString *why = unsafe_name(e.name);
        uint32_t ftype = (external >> 16) & S_IFMT;
        uint8_t hostOS = (uint8_t)(made >> 8);
        if (!why && ftype == S_IFLNK) why = @"a symlink";
        if (!why && (hostOS == 3 || hostOS == 19) && ftype != 0 && ftype != S_IFREG && ftype != S_IFDIR)
            why = @"a special file";
        if (!why && (flags & ((1u << 0) | (1u << 5) | (1u << 6)))) why = @"an encrypted or unsupported entry";
        if (!why && (e.csize == 0xFFFFFFFF || e.usize == 0xFFFFFFFF || e.local == 0xFFFFFFFF ||
                     has_zip64_extra(extraPtr, extra_len)))
            why = @"a zip64 entry";
        if (!why && method != 0 && method != 8) why = [NSString stringWithFormat:@"compression method %u", method];
        BOOL isDir = [e.name hasSuffix:@"/"];
        if (!why && isDir && e.usize != 0) why = @"a directory with file data";
        if (!why && e.usize > SPAddonsMaxEntryBytes) why = @"a file bigger than 64 MB";
        if (why) { *problem = [NSString stringWithFormat:@"the zip has %@ (%@)", why, e.name]; return nil; }

        // Validate every entry's local file header, bounds strictly before cd_off, flags, and optional data
        // descriptor before trusting or extracting anything.
        uint64_t lat = e.local;
        if (lat + 30 > (uint64_t)cd_off || le32(b + lat) != 0x04034b50) {
            *problem = [@"the zip is damaged at " stringByAppendingString:e.name];
            return nil;
        }
        uint16_t lflags = le16(b + lat + 6), lmethod = le16(b + lat + 8);
        uint32_t lcrc = le32(b + lat + 14), lcsize = le32(b + lat + 18), lusize = le32(b + lat + 22);
        uint16_t lname_len = le16(b + lat + 26), lextra_len = le16(b + lat + 28);
        if (lat + 30 + lname_len + lextra_len > (uint64_t)cd_off) {
            *problem = [@"the zip is cut short at " stringByAppendingString:e.name];
            return nil;
        }
        if (lflags != e.flags || lmethod != e.method || lname_len != name_len ||
            memcmp(b + lat + 30, cdNamePtr, name_len) != 0 ||
            has_zip64_extra(b + lat + 30 + lname_len, lextra_len)) {
            *problem = [@"the zip header doesn't match at " stringByAppendingString:e.name];
            return nil;
        }
        uint64_t dataStart = lat + 30 + lname_len + lextra_len;
        uint64_t dataEnd = dataStart + (uint64_t)e.csize;
        if (dataEnd > (uint64_t)cd_off) {
            *problem = [@"the zip is cut short at " stringByAppendingString:e.name];
            return nil;
        }
        uint64_t recordEnd = dataEnd;
        if (!(lflags & 8)) {
            if (lcrc != e.crc || lcsize != e.csize || lusize != e.usize) {
                *problem = [@"the zip header doesn't match at " stringByAppendingString:e.name];
                return nil;
            }
        } else {
            BOOL localOK = (lcrc == 0 && lcsize == 0 && lusize == 0) ||
                           (lcrc == e.crc && lcsize == e.csize && lusize == e.usize);
            if (!localOK) {
                *problem = [@"the zip header doesn't match at " stringByAppendingString:e.name];
                return nil;
            }
            if (dataEnd + 16 <= (uint64_t)cd_off && le32(b + dataEnd) == 0x08074b50 &&
                le32(b + dataEnd + 4) == e.crc && le32(b + dataEnd + 8) == e.csize && le32(b + dataEnd + 12) == e.usize) {
                recordEnd = dataEnd + 16;
            } else if (dataEnd + 12 <= (uint64_t)cd_off &&
                       le32(b + dataEnd) == e.crc && le32(b + dataEnd + 4) == e.csize && le32(b + dataEnd + 8) == e.usize) {
                recordEnd = dataEnd + 12;
            } else {
                *problem = [@"the zip data descriptor doesn't match at " stringByAppendingString:e.name];
                return nil;
            }
        }
        e.dataOffset = dataStart;
        e.recordEnd = recordEnd;

        // Detect APFS-equivalent duplicates (case-folded and canonically decomposed) and file/directory collisions.
        NSString *norm = apfs_key(isDir ? [e.name substringToIndex:e.name.length - 1] : e.name);
        NSArray<NSString *> *parts = [norm componentsSeparatedByString:@"/"];
        NSMutableString *ancestor = [NSMutableString string];
        for (NSUInteger k = 0; k + 1 < parts.count; k++) {
            if (k) [ancestor appendString:@"/"];
            [ancestor appendString:parts[k]];
            if ([seenFiles containsObject:ancestor]) {
                *problem = [NSString stringWithFormat:@"the zip has conflicting paths (%@)", e.name];
                return nil;
            }
            [impliedDirs addObject:[ancestor copy]];
        }
        if (isDir) {
            if ([seenFiles containsObject:norm]) {
                *problem = [NSString stringWithFormat:@"the zip has conflicting paths (%@)", e.name];
                return nil;
            }
            [seenDirs addObject:norm];
        } else {
            if ([seenFiles containsObject:norm]) {
                *problem = [NSString stringWithFormat:@"the zip has duplicate paths (%@)", e.name];
                return nil;
            }
            if ([seenDirs containsObject:norm] || [impliedDirs containsObject:norm]) {
                *problem = [NSString stringWithFormat:@"the zip has conflicting paths (%@)", e.name];
                return nil;
            }
            [seenFiles addObject:norm];
        }

        if ((unpacked += e.usize) > SPAddonsMaxUnpackedBytes) {
            *problem = @"the zip unpacks to more than 256 MB";
            return nil;
        }
        [entries addObject:e];
    }
    if (p != end) { *problem = @"the zip is damaged"; return nil; }

    // Reject overlapping local entry records (prevents shared-header non-recursive zip bombs).
    if (entries.count > 1) {
        NSArray<SPZipEntry *> *byOffset = [entries sortedArrayUsingComparator:^NSComparisonResult(SPZipEntry *a, SPZipEntry *b) {
            if (a.local != b.local) return a.local < b.local ? NSOrderedAscending : NSOrderedDescending;
            return a.recordEnd < b.recordEnd ? NSOrderedAscending : (a.recordEnd > b.recordEnd ? NSOrderedDescending : NSOrderedSame);
        }];
        for (NSUInteger i = 1; i < byOffset.count; i++) {
            if (byOffset[i - 1].recordEnd > byOffset[i].local) {
                *problem = @"the zip has overlapping entries";
                return nil;
            }
        }
    }
    return entries;
}

// An entry's bytes, with streaming inflate byte budget, complete compressed-span consumption, and CRC checked;
// nil and *problem if anything doesn't match.
static NSData *zip_data(NSData *zip, SPZipEntry *e, uint64_t remainingBudget, NSString **problem) {
    const uint8_t *b = zip.bytes;
    uint64_t at = e.dataOffset;
    if (at + e.csize > zip.length) {
        *problem = [@"the zip is cut short at " stringByAppendingString:e.name];
        return nil;
    }
    if (e.usize > SPAddonsMaxEntryBytes || (uint64_t)e.usize > remainingBudget) {
        *problem = @"the zip unpacks to more than 256 MB";
        return nil;
    }

    NSData *out = nil;
    if (e.method == 0) {
        if (e.csize == e.usize) out = [zip subdataWithRange:NSMakeRange((NSUInteger)at, e.csize)];
    } else {
        // Stream inflate in 16 KB chunks so a crafted stream or forged usize can't spike memory or exceed the
        // declared/remaining unpacked budget; also require complete consumption of the declared compressed span.
        NSMutableData *buf = [NSMutableData dataWithCapacity:MIN(e.usize, (uint32_t)(64u << 10))];
        z_stream z = {0};
        if (inflateInit2(&z, -MAX_WBITS) == Z_OK) {
            z.next_in = (Bytef *)b + at;
            z.avail_in = e.csize;
            uint8_t chunk[16384];
            int r = Z_OK;
            BOOL ok = YES;
            while (r == Z_OK) {
                z.next_out = chunk;
                z.avail_out = sizeof chunk;
                r = inflate(&z, Z_NO_FLUSH);
                NSUInteger produced = sizeof chunk - z.avail_out;
                if (produced > 0) {
                    if (produced > e.usize - buf.length || (uint64_t)buf.length + produced > remainingBudget) {
                        ok = NO;
                        break;
                    }
                    [buf appendBytes:chunk length:produced];
                }
                if (r == Z_BUF_ERROR || (r == Z_OK && produced == 0 && z.avail_in == 0)) {
                    ok = NO;
                    break;
                }
            }
            if (ok && r == Z_STREAM_END && z.avail_in == 0 && buf.length == e.usize) out = buf;
            inflateEnd(&z);
        }
    }
    uint32_t gotCRC = (out && out.length) ? (uint32_t)crc32(0, out.bytes, (uInt)out.length) : 0;
    if (out && gotCRC != e.crc) out = nil;
    if (!out) *problem = [@"the zip is damaged at " stringByAppendingString:e.name];
    return out;
}

// Writes `data` to a brand-new regular file at `dest`, refusing symlinks and pre-existing files.
static BOOL write_file_strict(NSString *dest, NSData *data) {
    int fd = open(dest.fileSystemRepresentation, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW, 0644);
    if (fd < 0) return NO;
    const uint8_t *p = data.bytes;
    NSUInteger left = data.length;
    BOOL ok = YES;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        if (n == 0) {
            ok = NO;
            break;
        }
        p += (NSUInteger)n;
        left -= (NSUInteger)n;
    }
    if (close(fd) != 0) ok = NO;
    if (!ok) unlink(dest.fileSystemRepresentation);
    return ok;
}

// Reads a regular file with O_NOFOLLOW up to `maxBytes`; nil on error or if not a regular file.
static NSData *read_regular_file_capped(NSString *path, NSUInteger maxBytes) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return nil;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || (uint64_t)st.st_size > (uint64_t)maxBytes) {
        close(fd);
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)st.st_size];
    uint8_t buf[32768];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return nil;
        }
        if (n == 0) break;
        if ((NSUInteger)n > maxBytes || out.length > maxBytes - (NSUInteger)n) {
            close(fd);
            return nil;
        }
        [out appendBytes:buf length:(NSUInteger)n];
    }
    close(fd);
    return out;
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
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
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
        if (!folder_name_ok(top) || ours(top)) {
            *problem = [NSString stringWithFormat:@"the zip has a folder WoW can't load (%@)", top];
            return nil;
        }
        NSString *key = apfs_key(top);
        if ([seenKeys containsObject:key]) {
            *problem = [NSString stringWithFormat:@"the zip has conflicting addon folders (%@)", top];
            return nil;
        }
        [seenKeys addObject:key];
        [folders addObject:@{@"name": top, @"path": prefix}];
    }
    if (!folders.count) { *problem = @"the zip has no addon folder (one with a TOC named after it)"; return nil; }
    NSMutableSet<NSNumber *> *interfaces = [NSMutableSet set];
    NSMutableSet<NSString *> *deps = [NSMutableSet set], *inside = [NSMutableSet set];
    for (NSDictionary *f in folders) [inside addObject:apfs_key(f[@"name"])];
    for (SPZipEntry *e in tocs) {
        if (![inside containsObject:apfs_key([e.name componentsSeparatedByString:@"/"][0])]) continue;
        NSData *data = zip_data(zip, e, SPAddonsMaxUnpackedBytes, problem);
        if (!data) return nil;
        NSDictionary *fields = toc_fields(data);
        [interfaces addObjectsFromArray:numbers(fields[@"interface"])];
        for (NSString *d in toc_requires(fields))
            if (![inside containsObject:apfs_key(d)]) [deps addObject:d];
    }
    if (interfaces_out) *interfaces_out = [interfaces.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if (requires_out) *requires_out = case_sorted(deps);
    return folders;
}

BOOL sp_zip_unpack(NSData *zip, NSArray<NSDictionary *> *folders, NSString *into, NSString **problem) {
    if (![folders isKindOfClass:NSArray.class] || !folders.count) {
        *problem = @"it has no folders to install";
        return NO;
    }
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
    for (NSDictionary *f in folders) {
        if (![f isKindOfClass:NSDictionary.class]) { *problem = @"its folders can't be read"; return NO; }
        NSString *name = f[@"name"], *path = f[@"path"];
        if (!folder_name_ok(name) || ours(name)) {
            *problem = [NSString stringWithFormat:@"it names a folder that can't be installed (%@)", name];
            return NO;
        }
        NSString *key = apfs_key(name);
        if ([seenNames containsObject:key]) {
            *problem = [NSString stringWithFormat:@"it lists a duplicate folder (%@)", name];
            return NO;
        }
        [seenNames addObject:key];
        if (![path isKindOfClass:NSString.class] || ![path hasSuffix:@"/"] || unsafe_name(path)) {
            *problem = [NSString stringWithFormat:@"it names an unsafe path for %@", name];
            return NO;
        }
    }
    NSArray<SPZipEntry *> *entries = zip_entries(zip, problem);
    if (!entries) return NO;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *createdDirs = [NSMutableArray array];
    void (^cleanup)(void) = ^{
        for (NSString *d in createdDirs) [fm removeItemAtPath:d error:nil];
    };

    uint64_t unpackedTotal = 0;
    NSUInteger fileCount = 0;
    for (NSDictionary *f in folders) {
        NSString *path = f[@"path"], *dir = [into stringByAppendingPathComponent:f[@"name"]];
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
            cleanup();
            *problem = [@"couldn't make a folder for " stringByAppendingString:f[@"name"]];
            return NO;
        }
        [createdDirs addObject:dir];
        NSString *dirPrefix = [[dir stringByStandardizingPath] stringByAppendingString:@"/"];
        NSUInteger files = 0;
        // A pool per entry: each one's bytes go once they're written, or a big addon's whole unpacked size
        // stays in memory until the caller's pool drains. What went wrong is made in that pool too, and
        // *problem doesn't retain it, so it leaves the pool in a strong variable.
        NSString *why = nil;
        for (SPZipEntry *e in entries) {
            if (is_held()) { why = @"a game started"; break; }
            @autoreleasepool {
                if (![e.name hasPrefix:path] || e.name.length == path.length) continue;
                NSString *rel = [e.name substringFromIndex:path.length];
                NSString *dest = [dir stringByAppendingPathComponent:rel];
                if (![[dest stringByStandardizingPath] hasPrefix:dirPrefix]) {
                    why = [NSString stringWithFormat:@"the zip has an unsafe path (%@)", e.name];
                    break;
                }
                if ([e.name hasSuffix:@"/"]) {
                    if (![fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil]) {
                        why = [@"couldn't make a folder for " stringByAppendingString:e.name];
                        break;
                    }
                    continue;
                }
                if (fileCount >= SPAddonsMaxZipEntries) {
                    why = @"the zip has too many files";
                    break;
                }
                NSString *bad = nil;
                NSData *data = zip_data(zip, e, SPAddonsMaxUnpackedBytes - unpackedTotal, &bad);
                if (!data) { why = bad; break; }

                unpackedTotal += data.length;
                fileCount++;
                if (![fm createDirectoryAtPath:dest.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil]) {
                    why = [@"couldn't make a folder for " stringByAppendingString:e.name];
                    break;
                }
                if (!write_file_strict(dest, data)) {
                    why = [@"couldn't write " stringByAppendingString:e.name];
                    break;
                }
                files++;
            }
        }
        if (why) { cleanup(); *problem = why; return NO; }
        if (!files) {
            cleanup();
            *problem = [NSString stringWithFormat:@"it has nothing for %@", f[@"name"]];
            return NO;
        }
    }
    return YES;
}

// ---- the catalog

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

// A catalog addon ID: non-empty string (<= 128 chars), no whitespace, control characters, or ':' (reserving
// the "github:", "hand:", and "folder:" ID namespaces from untrusted catalog JSON).
static BOOL catalog_id_ok(id raw) {
    if (![raw isKindOfClass:NSString.class]) return NO;
    NSString *s = (NSString *)raw;
    if (!s.length || s.length > 128 || has_control_chars(s)) return NO;
    if ([s containsString:@":"] ||
        [s rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound)
        return NO;
    return YES;
}

NSArray<NSDictionary *> *sp_addons_offered(NSDictionary *catalog, NSString *flavor) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seenIDs = [NSMutableSet set];
    NSArray *addons = [catalog isKindOfClass:NSDictionary.class] && [catalog[@"addons"] isKindOfClass:NSArray.class] ? catalog[@"addons"] : nil;
    for (NSDictionary *a in addons) {
        if (![a isKindOfClass:NSDictionary.class] || !catalog_id_ok(a[@"id"]) ||
            ![a[@"files"] isKindOfClass:NSArray.class])
            continue;
        if ([seenIDs containsObject:a[@"id"]]) continue;
        for (NSDictionary *f in a[@"files"])
            if ([f isKindOfClass:NSDictionary.class] && [f[@"flavors"] isKindOfClass:NSArray.class] && [f[@"flavors"] containsObject:flavor]) {
                // Allowlist only catalog schema fields so untrusted catalog JSON cannot inject internal
                // preview/authorization keys (_intent, _overwrites_hand, file.staged, etc.).
                NSMutableDictionary *cleanFile = [NSMutableDictionary dictionary];
                for (NSString *k in @[@"name", @"url", @"size", @"sha256", @"flavors", @"interfaces", @"folders", @"requires"])
                    if (f[k]) cleanFile[k] = f[k];
                NSMutableDictionary *e = [NSMutableDictionary dictionary];
                e[@"id"] = a[@"id"];
                e[@"name"] = [a[@"name"] isKindOfClass:NSString.class] && [a[@"name"] length] ? a[@"name"] : a[@"id"];
                e[@"source"] = @"catalog";
                e[@"file"] = cleanFile;
                for (NSString *k in @[@"notes", @"version", @"home"])
                    if ([a[k] isKindOfClass:NSString.class]) e[k] = a[k];
                if ([a[@"recipe"] isKindOfClass:NSDictionary.class]) {
                    NSMutableDictionary *cleanRecipe = [NSMutableDictionary dictionary];
                    for (NSString *k in @[@"type", @"repo"])
                        if ([a[@"recipe"][k] isKindOfClass:NSString.class]) cleanRecipe[k] = a[@"recipe"][k];
                    if (cleanRecipe.count) e[@"recipe"] = cleanRecipe;
                    NSString *repo = cleanRecipe[@"repo"];
                    if (repo.length) e[@"repo"] = repo;
                }
                [seenIDs addObject:a[@"id"]];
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
    NSArray *addons = [catalog isKindOfClass:NSDictionary.class] && [catalog[@"addons"] isKindOfClass:NSArray.class] ? catalog[@"addons"] : nil;
    for (NSDictionary *a in addons) {
        NSString *r = [a isKindOfClass:NSDictionary.class] && [a[@"recipe"] isKindOfClass:NSDictionary.class] ? a[@"recipe"][@"repo"] : nil;
        if ([r isKindOfClass:NSString.class] && [r caseInsensitiveCompare:repo] == NSOrderedSame) return a;
    }
    return nil;
}

// Whether any of `interfaces` is in the catalog's range for `flavor` ("flavors": {flavor: [low, high]}). YES
// when the catalog doesn't say.
static BOOL interfaces_fit(NSArray<NSNumber *> *interfaces, NSDictionary *catalog, NSString *flavor) {
    NSArray *range = [catalog isKindOfClass:NSDictionary.class] && [catalog[@"flavors"] isKindOfClass:NSDictionary.class]
                         ? catalog[@"flavors"][flavor] : nil;
    if (![range isKindOfClass:NSArray.class] || range.count != 2) return YES;
    NSNumber *lo = whole_number(range[0]), *hi = whole_number(range[1]);
    if (!lo || !hi) return YES;
    for (NSNumber *i in interfaces)
        if (i.integerValue >= lo.integerValue && i.integerValue <= hi.integerValue) return YES;
    return NO;
}

// ---- the record

// Reads the addon record JSON. `*okOut` (when non-NULL) is YES for valid JSON or ENOENT (no record yet), and
// NO on read errors or malformed JSON so recovery fails closed instead of misreading corruption as empty.
static NSMutableArray<NSMutableDictionary *> *record_read_ex(NSString *path, NSString *_Nullable *_Nullable lastTxOut,
                                                             BOOL *_Nullable okOut) {
    if (lastTxOut) *lastTxOut = @"";
    if (okOut) *okOut = YES;
    NSError *readErr = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readErr];
    if (!data) {
        BOOL missing = [readErr.domain isEqualToString:NSCocoaErrorDomain] && readErr.code == NSFileReadNoSuchFileError;
        if (!missing && [readErr.userInfo[NSUnderlyingErrorKey] isKindOfClass:NSError.class]) {
            NSError *u = readErr.userInfo[NSUnderlyingErrorKey];
            missing = [u.domain isEqualToString:NSPOSIXErrorDomain] && u.code == ENOENT;
        }
        if (!missing && okOut) *okOut = NO;
        return [NSMutableArray array];
    }
    id d = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    if (![d isKindOfClass:NSDictionary.class] || ![d[@"addons"] isKindOfClass:NSArray.class]) {
        if (okOut) *okOut = NO;
        return [NSMutableArray array];
    }
    NSMutableArray *out = [NSMutableArray array];
    if (lastTxOut && [d[@"last_tx"] isKindOfClass:NSString.class]) *lastTxOut = d[@"last_tx"];
    for (id a in d[@"addons"])
        if ([a isKindOfClass:NSMutableDictionary.class] && [a[@"id"] isKindOfClass:NSString.class] &&
            [a[@"folders"] isKindOfClass:NSArray.class])
            [out addObject:a];
    return out;
}

static NSMutableArray<NSMutableDictionary *> *record_read(NSString *path) {
    return record_read_ex(path, nil, nil);
}

static BOOL record_write_tx(NSString *path, NSArray *addons, NSString *_Nullable lastTx) {
    NSMutableDictionary *doc = [@{@"addons": addons} mutableCopy];
    if ([lastTx isKindOfClass:NSString.class] && lastTx.length) doc[@"last_tx"] = lastTx;
    NSData *data = [NSJSONSerialization dataWithJSONObject:doc
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    if (!data) return NO;
    if (![NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES
                                                  attributes:nil error:nil])
        return NO;
    return [data writeToFile:path atomically:YES];
}

static NSMutableDictionary *record_find(NSArray<NSMutableDictionary *> *addons, NSString *ident) {
    for (NSMutableDictionary *a in addons)
        if ([a[@"id"] isEqual:ident]) return a;
    return nil;
}

// Returns the pinned lowercase SHA-256 recorded for `tag` on a GitHub addon (checking historical `pins` map
// first, then falling back to `version`/`sha256` for records written before `pins` existed).
static NSString *pinned_sha_for_tag(NSDictionary *rec, NSString *tag) {
    if (![rec isKindOfClass:NSDictionary.class] || ![tag isKindOfClass:NSString.class] || !tag.length) return nil;
    NSDictionary *pins = [rec[@"pins"] isKindOfClass:NSDictionary.class] ? rec[@"pins"] : nil;
    if (is_sha256(pins[tag])) return [(NSString *)pins[tag] lowercaseString];
    if ([rec[@"version"] isKindOfClass:NSString.class] && [rec[@"version"] isEqual:tag] && is_sha256(rec[@"sha256"]))
        return [(NSString *)rec[@"sha256"] lowercaseString];
    return nil;
}

// ---- swap lock (shared by installs, removals, staging recovery, auto-update toggle, and GitHub checks)

static NSLock *swap_lock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
static BOOL held;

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

static NSArray<NSDictionary *> *sorted_addon_rows(NSMutableArray *rows) {
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return rows;
}

NSArray<NSDictionary *> *sp_addons_list(NSString *game, NSString *record, NSDictionary *catalog, NSString *flavor,
                                      SPAddonListScope scope) {
    NSString *dir = addons_dir(game);
    NSArray<NSString *> *present = folders_in(dir);
    NSSet<NSString *> *presentSet = [NSSet setWithArray:present];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *presentByKey = [NSMutableDictionary dictionary];
    for (NSString *p in present) {
        NSString *k = apfs_key(p);
        NSMutableArray<NSString *> *list = presentByKey[k];
        if (!list) { list = [NSMutableArray array]; presentByKey[k] = list; }
        [list addObject:p];
    }
    NSString *(^matchPresent)(NSString *, NSSet<NSString *> *) = ^NSString *(NSString *want, NSSet<NSString *> *pool) {
        if ([pool containsObject:want]) return want;
        for (NSString *cand in presentByKey[apfs_key(want)])
            if ([pool containsObject:cand]) return cand;
        return nil;
    };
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
    // Match exact spelling first, then APFS-equivalent spelling (e.g., after a case-only swap on macOS APFS).
    for (NSDictionary *a in record_read(record)) {
        NSMutableArray *mine = [NSMutableArray array];
        for (id f in a[@"folders"]) {
            if (![f isKindOfClass:NSString.class]) continue;
            NSString *matched = matchPresent(f, presentSet);
            if (matched && ![mine containsObject:matched]) [mine addObject:matched];
        }
        if (!mine.count) continue;
        [left minusSet:[NSSet setWithArray:mine]];
        NSMutableDictionary *row = [@{@"id": a[@"id"], @"name": a[@"name"] ?: a[@"id"], @"version": a[@"version"] ?: @"",
                                      @"source": a[@"source"] ?: @"catalog", @"folders": mine,
                                      @"needs": needs(a[@"requires"])} mutableCopy];
        for (NSString *k in @[@"repo", @"updated", @"previous", @"file", @"tag", @"digest_source"])
            if ([a[k] isKindOfClass:NSString.class] && [a[k] length]) row[k] = a[k];
        if (is_sha256(a[@"sha256"])) row[@"sha256"] = [a[@"sha256"] lowercaseString];
        NSNumber *repoID = positive_id(a[@"repo_id"]);
        if (repoID) row[@"repo_id"] = repoID;
        if ([a[@"private"] isKindOfClass:NSNumber.class] && [a[@"private"] boolValue]) row[@"private"] = @YES;
        if ([a[@"source"] isEqual:@"github"]) {
            BOOL mismatch = [a[@"digest_mismatch"] isKindOfClass:NSNumber.class] && [a[@"digest_mismatch"] boolValue];
            if ([a[@"latest"] isKindOfClass:NSString.class] && [a[@"latest"] length]) {
                row[@"latest"] = a[@"latest"];
                if (!mismatch && ![a[@"latest"] isEqual:a[@"version"]]) row[@"update"] = @YES;
            }
            if ([a[@"latest_file"] isKindOfClass:NSString.class] && [a[@"latest_file"] length])
                row[@"latest_file"] = a[@"latest_file"];
            if (is_sha256(a[@"latest_sha256"])) row[@"latest_sha256"] = [a[@"latest_sha256"] lowercaseString];
            if (mismatch) row[@"digest_mismatch"] = @YES;
        } else {
            NSDictionary *e = offered[a[@"id"]];
            if (e) {
                row[@"latest"] = e[@"version"] ?: @"";
                if (!row[@"repo"] && [e[@"repo"] isKindOfClass:NSString.class]) row[@"repo"] = e[@"repo"];
                NSDictionary *ef = [e[@"file"] isKindOfClass:NSDictionary.class] ? e[@"file"] : nil;
                if ([ef[@"name"] isKindOfClass:NSString.class] && [ef[@"name"] length]) row[@"latest_file"] = ef[@"name"];
                if (is_sha256(ef[@"sha256"])) {
                    NSString *catSha = [ef[@"sha256"] lowercaseString];
                    row[@"latest_sha256"] = catSha;
                    NSString *haveSha = is_sha256(a[@"sha256"]) ? [a[@"sha256"] lowercaseString] : nil;
                    if (![catSha isEqual:haveSha]) row[@"update"] = @YES;
                }
            }
        }
        [rows addObject:row];
    }
    // Automatic updates stop at the record. Keep the full folder inventory above for missing
    // dependencies and case-only renames, but no hand-added folder needs its contents read.
    if (scope == SPAddonListScopeAutomaticUpdates) return sorted_addon_rows(rows);

    // Folders added by hand that a catalog addon installs: updatable from it.
    for (NSDictionary *e in offered.allValues) {
        NSDictionary *ef = [e[@"file"] isKindOfClass:NSDictionary.class] ? e[@"file"] : nil;
        NSArray *efolders = [ef[@"folders"] isKindOfClass:NSArray.class] ? ef[@"folders"] : nil;
        NSMutableArray *mine = [NSMutableArray array];
        for (NSDictionary *f in efolders) {
            if (![f isKindOfClass:NSDictionary.class] || ![f[@"name"] isKindOfClass:NSString.class]) continue;
            NSString *matched = matchPresent(f[@"name"], left);
            if (matched && ![mine containsObject:matched]) [mine addObject:matched];
        }
        if (!mine.count) continue;
        [left minusSet:[NSSet setWithArray:mine]];
        NSString *version = toc_version(folder_toc(dir, mine[0], flavor)) ?: @"";
        NSMutableDictionary *row = [@{@"id": [@"hand:" stringByAppendingString:e[@"id"]], @"name": e[@"name"], @"version": version,
                                      @"source": @"hand", @"catalog": e[@"id"], @"folders": mine, @"latest": e[@"version"] ?: @"",
                                      @"update": @(![version isEqual:e[@"version"]]), @"needs": needs(ef[@"requires"])} mutableCopy];
        if ([e[@"repo"] isKindOfClass:NSString.class] && [e[@"repo"] length]) row[@"repo"] = e[@"repo"];
        if ([ef[@"name"] isKindOfClass:NSString.class] && [ef[@"name"] length]) row[@"latest_file"] = ef[@"name"];
        if (is_sha256(ef[@"sha256"])) row[@"latest_sha256"] = [ef[@"sha256"] lowercaseString];
        [rows addObject:row];
    }
    // Even Update All has no source for the remaining folders. Only the Installed screen
    // needs to group them by prefix and read each group's TOC for its title and version.
    if (scope == SPAddonListScopeManualUpdates) return sorted_addon_rows(rows);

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
    return sorted_addon_rows(rows);
}

// ---- GitHub

// "owner/name" from a link or owner/repo string, or nil. Enforces GitHub's owner charset ([A-Za-z0-9-], no
// dots or path traversal) and rejects non-GitHub URLs when a URL scheme is present.
static NSString *github_repo(NSString *link) {
    if (![link isKindOfClass:NSString.class]) return nil;
    NSString *s = [link stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return nil;
    if ([s containsString:@"://"]) {
        NSURLComponents *c = [NSURLComponents componentsWithString:s];
        NSString *scheme = c.scheme.lowercaseString;
        NSString *host = c.host.lowercaseString;
        if (!c || (![scheme isEqualToString:@"https"] && ![scheme isEqualToString:@"http"]) ||
            (![host isEqualToString:@"github.com"] && ![host isEqualToString:@"www.github.com"]))
            return nil;
        s = c.path ?: @"";
        while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    } else {
        NSString *low = s.lowercaseString;
        if ([low hasPrefix:@"www.github.com/"]) s = [s substringFromIndex:15];
        else if ([low hasPrefix:@"github.com/"]) s = [s substringFromIndex:11];
    }
    NSArray<NSString *> *parts = [s componentsSeparatedByString:@"/"];
    if (parts.count < 2) return nil;
    NSString *owner = parts[0], *name = parts[1];
    if ([name.lowercaseString hasSuffix:@".git"]) name = [name substringToIndex:name.length - 4];
    static NSCharacterSet *badOwner, *badName;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        badOwner = [[NSCharacterSet characterSetWithCharactersInString:
                     @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"] invertedSet];
        badName = [[NSCharacterSet characterSetWithCharactersInString:
                    @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."] invertedSet];
    });
    if (!owner.length || owner.length > 39 || [owner hasPrefix:@"-"] || [owner hasSuffix:@"-"] ||
        [owner rangeOfCharacterFromSet:badOwner].location != NSNotFound)
        return nil;
    if (!name.length || name.length > 100 || [name hasPrefix:@"."] || [name isEqualToString:@".."] ||
        [name rangeOfCharacterFromSet:badName].location != NSNotFound)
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
        if (![next.scheme isEqual:@"https"] || ![next.host isEqual:@"github.com"] || next.port || next.user || next.password || path.count < 4 ||
            ![path[3] isEqual:@"releases"])
            break;  // off GitHub, or a sign-in page
        BOOL same = [url.path.lowercaseString hasPrefix:[NSString stringWithFormat:@"/%@/%@/", path[1], path[2]].lowercaseString];
        if (path.count == 4 && same) { *problem = SPCDNNotFound; return nil; }  // the list: there's no latest release
        if (path.count == 5 && [path[4] isEqual:@"latest"]) { url = next.URL; continue; }
        if (path.count < 6 || ![path[4] isEqual:@"tag"] || !same) break;  // another repository's says nothing of this one's
        // A tag may have slashes of its own.
        NSString *tag = [[path subarrayWithRange:NSMakeRange(5, path.count - 5)] componentsJoinedByString:@"/"].stringByRemovingPercentEncoding;
        if (tag.length) return tag;
        break;
    }
    *problem = @"an unexpected redirect";
    return nil;
}

// Validates a GitHub Release asset download URL: public HTTPS on a trusted GitHub release/asset host,
// or (for private repositories) a GitHub Releases asset API endpoint (/repos/.../releases/assets/<id> or
// /repositories/<id>/releases/assets/<id>).
static NSURL *github_asset_url(id raw, BOOL allowAPI, NSString **problem) {
    if (![raw isKindOfClass:NSString.class] || ![(NSString *)raw length]) {
        *problem = @"a missing download URL";
        return nil;
    }
    NSURL *url = [NSURL URLWithString:(NSString *)raw];
    if (!sp_addons_url_ok(url, problem)) return nil;
    if (allowAPI && is_github_api_asset_url(url)) return url;
    NSString *host = normalized_public_host([NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:YES]);
    if (!host || !is_github_download_host(host)) {
        *problem = @"a download URL outside GitHub";
        return nil;
    }
    return url;
}

// Chooses the asset's download URL: private repositories must download via GitHub's API asset URL with
// `Accept: application/octet-stream` and `Authorization: Bearer` (browser_download_url returns 404).
static NSURL *github_asset_download_url(NSDictionary *asset, BOOL isPrivate, NSString **problem) {
    if (isPrivate && [asset[@"url"] isKindOfClass:NSString.class] && [(NSString *)asset[@"url"] length]) {
        return github_asset_url(asset[@"url"], YES, problem);
    }
    return github_asset_url(asset[@"browser_download_url"], NO, problem);
}

static id fetch_json(SPAddonsFetch fetch, NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes,
                     NSNumber *expectedSize, NSString *expectedSha, NSString **problem) {
    NSString *why = nil;
    NSData *d = fetch(url, kind, maxBytes, &why);
    if (!d) { *problem = why; return nil; }
    if (expectedSize && d.length != expectedSize.unsignedLongLongValue) {
        *problem = @"size mismatch";
        return nil;
    }
    if (expectedSha && ![expectedSha isEqualToString:sha256(d)]) {
        *problem = @"SHA-256 mismatch";
        return nil;
    }
    id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (!j) *problem = @"not JSON";
    return j;
}

// The BigWigs packager's flavor names, as Slashplayed's games.
static NSString *packager_flavor(id name) {
    if (![name isKindOfClass:NSString.class]) return nil;
    return @{@"mainline": @"retail", @"classic": @"classic_era", @"bcc": @"anniversary", @"mists": @"classic",
             @"forever": @"forever"}[name];
}

// Words a zip's name may carry for a game, when a release has a zip per game but no release.json (TipTac).
static NSArray<NSString *> *name_hints(NSString *flavor) {
    return @{@"retail": @[@"mainline", @"retail"], @"classic_era": @[@"vanilla", @"classic-era", @"era"],
             @"anniversary": @[@"tbc", @"bcc", @"anniversary"], @"classic": @[@"mists", @"mop"],
             @"forever": @[@"forever"]}[flavor] ?: @[];
}

// Resolves a GitHub repository's latest release. When `pinnedRepoID` is given (an already-installed addon),
// queries `/repositories/<id>/releases/latest` directly so future checks stay bound to that immutable
// repository even if an organization or username is later renamed or reclaimed. Otherwise resolves the repo's
// immutable ID via `/repos/<owner>/<repo>` first, then fetches `/repositories/<id>/releases/latest`. When
// `existingID` is given (updating a recorded GitHub addon, including a legacy record without repo_id whose
// repo was renamed), preserves `existingID` as `id` while updating `repo` to the canonical repository name.
static NSDictionary *addons_github_ex(NSString *link, NSNumber *pinnedRepoID, NSString *existingID,
                                      BOOL existingPrivate, NSString *flavor, NSDictionary *catalog,
                                      SPAddonsFetch fetch, NSString **problem) {
    NSString *repo = github_repo(link);
    if (!repo) { *problem = @"That isn’t a GitHub repository. Enter it as owner/repo, or paste its link."; return nil; }
    if (!pinnedRepoID && !existingID) {
        NSDictionary *known = catalog_repo(catalog, repo);
        if (known) {
            for (NSDictionary *e in sp_addons_offered(catalog, flavor))
                if ([e[@"id"] isEqual:known[@"id"]]) return e;
            *problem = [NSString stringWithFormat:@"%@ is in Slashplayed’s catalog, but has no file for this game.", known[@"name"] ?: repo];
            return nil;
        }
    }
    NSString *why = nil;
    NSNumber *repoID = positive_id(pinnedRepoID);
    NSString *canonicalRepo = repo;
    BOOL isPrivate = existingPrivate;
    if (!repoID) {
        NSURL *repoURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.github.com/repos/%@", repo]];
        NSDictionary *meta = fetch_json(fetch, repoURL, SPAddonsExpectedKindJSON, max_json_bytes, nil, nil, &why);
        if (sp_github_refused(why)) { *problem = why; return nil; }
        if (![meta isKindOfClass:NSDictionary.class]) {
            if ([why isEqual:SPCDNNotFound]) {
                *problem = sp_addons_has_github_token()
                    ? [NSString stringWithFormat:@"%@ wasn’t found on GitHub. Check the repository name and that your GitHub token has Contents read access.", repo]
                    : [NSString stringWithFormat:@"%@ wasn’t found on GitHub. If it’s a private repository, add a GitHub token in Addons settings.", repo];
            } else if (([why isEqual:@"HTTP 401"] || [why isEqual:@"HTTP 403"]) && sp_addons_has_github_token()) {
                *problem = [NSString stringWithFormat:@"GitHub rejected your token for %@ (%@). Check that it hasn’t expired and has Contents read access.", repo, why];
            } else {
                *problem = [NSString stringWithFormat:@"GitHub didn’t answer for %@ (%@).", repo, why ?: @"no repository"];
            }
            return nil;
        }
        repoID = positive_id(meta[@"id"]);
        if (!repoID) {
            *problem = [NSString stringWithFormat:@"GitHub returned no valid repository ID for %@.", repo];
            return nil;
        }
        isPrivate = [meta[@"private"] isKindOfClass:NSNumber.class] && [meta[@"private"] boolValue];
        NSString *fullName = github_repo(meta[@"full_name"]);
        if (fullName) canonicalRepo = fullName;
    }

    NSURL *apiURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.github.com/repositories/%@/releases/latest", repoID]];
    NSDictionary *release = fetch_json(fetch, apiURL, SPAddonsExpectedKindJSON, max_json_bytes, nil, nil, &why);
    if (sp_github_refused(why)) { *problem = why; return nil; }
    if (![release isKindOfClass:NSDictionary.class] || ![release[@"assets"] isKindOfClass:NSArray.class]) {
        if ([why isEqual:SPCDNNotFound]) {
            *problem = (isPrivate && !sp_addons_has_github_token())
                ? [NSString stringWithFormat:@"%@ couldn’t be reached on GitHub. Add a GitHub token in Addons settings for private repositories.", canonicalRepo]
                : [NSString stringWithFormat:@"%@ has no release on GitHub.", canonicalRepo];
        } else if (([why isEqual:@"HTTP 401"] || [why isEqual:@"HTTP 403"]) && sp_addons_has_github_token()) {
            *problem = [NSString stringWithFormat:@"GitHub rejected your token for %@ (%@). Check that it hasn’t expired and has Contents read access.", canonicalRepo, why];
        } else {
            *problem = [NSString stringWithFormat:@"GitHub didn’t answer for %@ (%@).", canonicalRepo, why ?: @"no release"];
        }
        return nil;
    }
    NSString *rawTag = [release[@"tag_name"] isKindOfClass:NSString.class]
                           ? [release[@"tag_name"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                           : nil;
    if (!rawTag.length || rawTag.length > 128 || has_control_chars(rawTag)) {
        *problem = [NSString stringWithFormat:@"%@’s latest release has no valid tag.", canonicalRepo];
        return nil;
    }
    NSMutableDictionary<NSString *, NSDictionary *> *assets = [NSMutableDictionary dictionary];
    for (NSDictionary *a in release[@"assets"])
        if ([a isKindOfClass:NSDictionary.class] && [a[@"name"] isKindOfClass:NSString.class]) assets[a[@"name"]] = a;
    NSDictionary *chosen = nil;
    if (assets[@"release.json"]) {
        NSDictionary *rj = assets[@"release.json"];
        NSURL *rjURL = github_asset_download_url(rj, isPrivate, &why);
        if (!rjURL) {
            *problem = [NSString stringWithFormat:@"%@’s release.json has %@.", canonicalRepo, why];
            return nil;
        }
        NSNumber *rjSize = nil;
        if (rj[@"size"] && rj[@"size"] != NSNull.null) {
            rjSize = whole_number(rj[@"size"]);
            if (!rjSize || rjSize.unsignedLongLongValue > max_release_json_bytes) {
                *problem = [NSString stringWithFormat:@"%@’s release.json has an invalid size.", canonicalRepo];
                return nil;
            }
        }
        BOOL rjDigestPresent = NO;
        NSString *rjSha = parse_github_digest(rj[@"digest"], &rjDigestPresent, &why);
        if (rjDigestPresent && !rjSha) {
            *problem = [NSString stringWithFormat:@"%@’s release.json lists %@.", canonicalRepo, why];
            return nil;
        }
        NSDictionary *manifest = fetch_json(fetch, rjURL, SPAddonsExpectedKindJSONAsset, max_release_json_bytes, rjSize, rjSha, &why);
        if (![manifest isKindOfClass:NSDictionary.class] || ![manifest[@"releases"] isKindOfClass:NSArray.class]) {
            *problem = [NSString stringWithFormat:@"%@’s release.json couldn’t be verified (%@).", canonicalRepo, why ?: @"unreadable"];
            return nil;
        }
        for (NSDictionary *r in manifest[@"releases"]) {
            if (![r isKindOfClass:NSDictionary.class]) continue;
            BOOL nolib = NO;
            if (!parse_json_bool(r[@"nolib"], &nolib)) {
                *problem = [NSString stringWithFormat:@"%@’s release.json has an invalid nolib field.", canonicalRepo];
                return nil;
            }
            if (nolib) continue;
            NSString *fn = [r[@"filename"] isKindOfClass:NSString.class] ? r[@"filename"] : nil;
            if (!fn.length || ![fn.lowercaseString hasSuffix:@".zip"] || !assets[fn]) continue;
            NSArray *meta = [r[@"metadata"] isKindOfClass:NSArray.class] ? r[@"metadata"] : nil;
            for (NSDictionary *m in meta)
                if ([m isKindOfClass:NSDictionary.class] && [packager_flavor(m[@"flavor"]) isEqual:flavor])
                    chosen = chosen ?: assets[fn];
        }
        if (!chosen) {
            *problem = [NSString stringWithFormat:@"%@’s latest release (%@) has no file for this game.", canonicalRepo, rawTag];
            return nil;
        }
    } else {
        NSMutableArray<NSDictionary *> *zips = [NSMutableArray array], *hinted = [NSMutableArray array],
                                       *primary = [NSMutableArray array];
        for (NSDictionary *a in assets.allValues) {
            NSString *n = [a[@"name"] lowercaseString];
            if (![n hasSuffix:@".zip"] || [n containsString:@"nolib"]) continue;
            [zips addObject:a];
            if (![n hasSuffix:@"-upgrade.zip"] && ![n hasSuffix:@"_upgrade.zip"]) [primary addObject:a];
            for (NSString *h in name_hints(flavor))
                if ([n containsString:h]) { [hinted addObject:a]; break; }
        }
        chosen = zips.count == 1 ? zips[0] : hinted.count == 1 ? hinted[0] : primary.count == 1 ? primary[0] : nil;
        if (!chosen) {
            *problem = zips.count ? [NSString stringWithFormat:@"%@’s latest release has %lu zips, and none says it’s for this game.",
                                                               canonicalRepo, (unsigned long)zips.count]
                                  : [NSString stringWithFormat:@"%@’s latest release has no zip to install.", canonicalRepo];
            return nil;
        }
    }
    NSURL *assetURL = github_asset_download_url(chosen, isPrivate, &why);
    if (!assetURL) {
        *problem = [NSString stringWithFormat:@"%@’s release asset has %@.", canonicalRepo, why];
        return nil;
    }
    NSMutableDictionary *file = [@{@"name": chosen[@"name"], @"url": assetURL.absoluteString} mutableCopy];
    if (chosen[@"size"] && chosen[@"size"] != NSNull.null) {
        NSNumber *sz = whole_number(chosen[@"size"]);
        if (!sz || sz.unsignedLongLongValue == 0 || sz.unsignedLongLongValue > SPAddonsMaxZipBytes) {
            *problem = [NSString stringWithFormat:@"%@’s release asset has an invalid size.", canonicalRepo];
            return nil;
        }
        file[@"size"] = sz;
    }
    BOOL digestPresent = NO;
    NSString *assetSha = parse_github_digest(chosen[@"digest"], &digestPresent, &why);
    if (digestPresent && !assetSha) {
        *problem = [NSString stringWithFormat:@"%@’s release lists %@.", canonicalRepo, why];
        return nil;
    }
    if (assetSha) file[@"sha256"] = assetSha;
    NSString *displayRepo = pinnedRepoID ? repo : canonicalRepo;
    NSString *entryID = existingID.length ? existingID : [@"github:" stringByAppendingString:displayRepo.lowercaseString];
    NSMutableDictionary *entry = [@{@"id": entryID, @"name": [displayRepo componentsSeparatedByString:@"/"][1],
                                    @"version": rawTag, @"tag": rawTag, @"source": @"github", @"repo": displayRepo, @"repo_id": repoID,
                                    @"home": [@"https://github.com/" stringByAppendingString:displayRepo], @"file": file} mutableCopy];
    if (isPrivate) entry[@"private"] = @YES;
    return entry;
}

NSDictionary *sp_addons_github(NSString *link, NSString *flavor, NSDictionary *catalog, SPFetch fetch, NSString **problem) {
    return addons_github_ex(link, nil, nil, NO, flavor, catalog, wrap_fetch(fetch), problem);
}

// Cache release metadata for this check and its updates, never zip bytes or private assets.
static SPAddonsFetch remember_json(SPAddonsFetch fetch) {
    SPFetch remembered = sp_github_remember(^NSData *(NSURL *url, NSRange range, NSString **why) {
        return fetch(url, SPAddonsExpectedKindJSON, max_json_bytes, why);
    });
    return ^NSData *(NSURL *url, SPAddonsExpectedKind kind, NSUInteger limit, NSString **why) {
        if (kind == SPAddonsExpectedKindJSON && limit == max_json_bytes && [url.host isEqual:@"api.github.com"])
            return remembered(url, NSMakeRange(0, 0), why);
        return fetch(url, kind, limit, why);
    };
}

// An install or removal while the network was busy wins. Merge only this release's metadata into
// the current record, and only for links that still have the same immutable repository ID.
static void merge_releases(NSString *record, NSDictionary *snapshotRepoIDs, NSDictionary *results) {
    if (results.count) {
        [swap_lock() lock];
        if (held) { [swap_lock() unlock]; return; }
        NSString *lastTx = nil;
        NSMutableArray<NSMutableDictionary *> *addons = record_read_ex(record, &lastTx, nil);
        BOOL changed = NO;
        for (NSMutableDictionary *a in addons) {
            NSDictionary *e = results[a[@"id"]];
            if (!e || ![a[@"source"] isEqual:@"github"]) continue;
            NSNumber *curRepoID = positive_id(a[@"repo_id"]);
            id snapRepoObj = snapshotRepoIDs[a[@"id"]];
            NSNumber *snapRepoID = [snapRepoObj isKindOfClass:NSNumber.class] ? snapRepoObj : nil;
            if ((snapRepoID != nil) != (curRepoID != nil) || (snapRepoID && ![snapRepoID isEqualToNumber:curRepoID]))
                continue;
            NSDictionary *ef = [e[@"file"] isKindOfClass:NSDictionary.class] ? e[@"file"] : nil;
            NSString *latestVer = e[@"version"];
            NSString *latestFile = [ef[@"name"] isKindOfClass:NSString.class] ? ef[@"name"] : nil;
            NSString *latestSha = is_sha256(ef[@"sha256"]) ? [ef[@"sha256"] lowercaseString] : nil;
            NSString *pinnedSha = pinned_sha_for_tag(a, latestVer);
            BOOL prevMismatch = [a[@"digest_mismatch"] isKindOfClass:NSNumber.class] && [a[@"digest_mismatch"] boolValue];
            BOOL preserveMismatch = prevMismatch && [a[@"latest"] isEqual:latestVer] && !latestSha;
            BOOL tampered = (pinnedSha && latestSha && ![latestSha isEqual:pinnedSha]) || preserveMismatch;
            if (![a[@"latest"] isEqual:latestVer]) { a[@"latest"] = latestVer; changed = YES; }
            if (!ef) continue;  // a redirect confirms only the tag
            if (latestFile) {
                if (![a[@"latest_file"] isEqual:latestFile]) { a[@"latest_file"] = latestFile; changed = YES; }
            } else if (a[@"latest_file"]) {
                [a removeObjectForKey:@"latest_file"];
                changed = YES;
            }
            if (latestSha) {
                if (![a[@"latest_sha256"] isEqual:latestSha]) { a[@"latest_sha256"] = latestSha; changed = YES; }
            } else if (a[@"latest_sha256"]) {
                [a removeObjectForKey:@"latest_sha256"];
                changed = YES;
            }
            if (tampered) {
                if (!prevMismatch) { a[@"digest_mismatch"] = @YES; changed = YES; }
            } else if (a[@"digest_mismatch"]) {
                [a removeObjectForKey:@"digest_mismatch"];
                changed = YES;
            }
        }
        if (changed) record_write_tx(record, addons, lastTx);
        [swap_lock() unlock];
    }
}

static BOOL github_flag(id value) {
    return [value isKindOfClass:NSNumber.class] && [value boolValue];
}

// Whether `why` (addons_github_ex's) is an answer: the latest release has nothing for this game, so there's no
// update. Any other means it isn't known whether there is one.
static BOOL nothing_for_game(NSString *why) {
    return [why hasSuffix:@" has no file for this game."] || [why hasSuffix:@" has no zip to install."] ||
           [why hasSuffix:@" zips, and none says it’s for this game."];
}

static NSString *check_records(NSDictionary<NSString *, NSString *> *records, SPRedirect redirect,
                               SPAddonsFetch fetch, NSString **unsure) {
    NSMutableDictionary<NSString *, NSMutableArray<NSArray *> *> *links = [NSMutableDictionary dictionary];
    NSMutableDictionary *ids = [NSMutableDictionary dictionary], *results = [NSMutableDictionary dictionary];
    [swap_lock() lock];
    for (NSString *flavor in records) {
        ids[flavor] = [NSMutableDictionary dictionary];
        results[flavor] = [NSMutableDictionary dictionary];
        for (NSDictionary *a in record_read(records[flavor])) {
            if (![a[@"source"] isEqual:@"github"] || ![a[@"id"] isKindOfClass:NSString.class]) continue;
            NSString *repo = github_repo(a[@"repo"]);
            if (!repo) continue;
            NSNumber *repoID = positive_id(a[@"repo_id"]);
            ids[flavor][a[@"id"]] = repoID ?: NSNull.null;
            NSString *key = repoID.stringValue ?: repo.lowercaseString;
            if (!links[key]) links[key] = [NSMutableArray array];
            [links[key] addObject:@[flavor, a, repo]];
        }
    }
    [swap_lock() unlock];

    NSMutableArray *lines = [NSMutableArray array];
    __block NSString *no = nil;
    NSMutableSet<NSString *> *unsaids = [NSMutableSet set];  // the addons nothing sure was learned of
    dispatch_queue_t queue = dispatch_queue_create("slashplayed.addons.github", DISPATCH_QUEUE_CONCURRENT);
    dispatch_semaphore_t room = dispatch_semaphore_create(6);
    dispatch_group_t group = dispatch_group_create();
    for (NSString *key in [links.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        dispatch_semaphore_wait(room, DISPATCH_TIME_FOREVER);
        if (is_held()) { dispatch_semaphore_signal(room); break; }
        dispatch_group_async(group, queue, ^{
            @autoreleasepool {
                // A tag alone cannot detect an asset replaced under the same name. Always fetch
                // the release for a pinned digest. Never send private repository names to the web probe.
                BOOL probe = redirect != nil;
                for (NSArray *link in links[key]) {
                    NSDictionary *a = link[1];
                    if (github_flag(a[@"private"]) || github_flag(a[@"digest_mismatch"]) ||
                        is_sha256(a[@"sha256"]) || is_sha256(a[@"latest_sha256"]) || a[@"pins"])
                        probe = NO;
                }
                NSString *unsaid = nil;
                NSString *tag = probe ? sp_github_latest_tag(links[key][0][2], redirect, &unsaid) : nil;
                for (NSArray *link in links[key]) {
                    if (is_held()) break;
                    NSString *flavor = link[0], *repo = link[2], *why = nil;
                    NSDictionary *a = link[1], *e = nil;
                    if (tag && [tag isEqual:a[@"latest"] ?: a[@"version"]]) {
                        e = @{@"version": tag};
                    } else if ([unsaid hasPrefix:NSURLErrorDomain]) {
                        why = [NSString stringWithFormat:@"GitHub didn’t answer (%@)", unsaid];
                    } else {
                        e = addons_github_ex(repo, positive_id(a[@"repo_id"]), a[@"id"], github_flag(a[@"private"]),
                                             flavor, nil, fetch, &why);
                    }
                    NSString *version = e[@"version"];
                    NSString *remoteSha = e[@"file"][@"sha256"];
                    NSString *pin = version ? pinned_sha_for_tag(a, version) : nil;
                    BOOL mismatch = (pin && is_sha256(remoteSha) && ![pin isEqual:remoteSha.lowercaseString]) ||
                        (github_flag(a[@"digest_mismatch"]) && [a[@"latest"] isEqual:version] && !is_sha256(remoteSha));
                    NSString *line = version ? [NSString stringWithFormat:@"%@ %@%@", repo, version, mismatch ? @" (SHA-256 changed!)" : @""]
                                             : [NSString stringWithFormat:@"%@: %@", repo, why];
                    @synchronized (lines) {
                        if (sp_github_refused(why)) no = why;
                        if (!e && !nothing_for_game(why)) [unsaids addObject:[a[@"name"] isKindOfClass:NSString.class] ? a[@"name"] : repo];
                        if (e) results[flavor][a[@"id"]] = e;
                        [lines addObject:redirect ? [NSString stringWithFormat:@"%@ %@", flavor, line] : line];
                    }
                }
            }
            dispatch_semaphore_signal(room);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    for (NSString *flavor in records) merge_releases(records[flavor], ids[flavor], results[flavor]);
    if (unsure) *unsure = no ?: !unsaids.count ? nil : [NSString stringWithFormat:@"Couldn’t check GitHub for updates to %@.",
                                                        [case_sorted(unsaids) componentsJoinedByString:@", "]];
    return lines.count ? [[lines sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "] : @"no GitHub links";
}

NSString *sp_addons_check_github_records(NSDictionary<NSString *, NSString *> *records, SPRedirect redirect,
                                         SPFetch fetch, NSString **unsure) {
    return check_records(records, redirect, wrap_fetch(fetch), unsure);
}

NSString *sp_addons_check_github(NSString *record, NSString *flavor, SPFetch fetch) {
    return check_records(@{flavor: record}, nil, wrap_fetch(fetch), NULL);
}

static NSString *safe_staged_path(NSString *staging, id stagedName) {
    if (![staging isKindOfClass:NSString.class] || !staging.length) return nil;
    if (![stagedName isKindOfClass:NSString.class]) return nil;
    NSString *name = (NSString *)stagedName;
    if (![name hasPrefix:@"preview-"] || ![name hasSuffix:@".zip"] || name.length > 128 ||
        [name containsString:@"/"] || [name containsString:@"\\"] || [name containsString:@".."] ||
        has_control_chars(name))
        return nil;
    return [staging stringByAppendingPathComponent:name];
}

void sp_addons_discard_preview_staged(NSArray<NSDictionary *> *entries, NSString *staging) {
    for (id item in entries) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"source"] isEqual:@"github"]) continue;
        NSDictionary *file = [item[@"file"] isKindOfClass:NSDictionary.class] ? item[@"file"] : nil;
        NSString *p = safe_staged_path(staging, file[@"staged"]);
        if (p) unlink(p.fileSystemRepresentation);
    }
}

// ---- installs and removals

void sp_addons_unhold(void) {
    [bg_session_lock() lock];
    bg_cancelled = NO;
    [bg_session_lock() unlock];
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

// Folders another recorded addon (not `ident`) has, as APFS-equivalent keys.
static NSSet<NSString *> *others_folder_keys(NSArray<NSDictionary *> *addons, NSString *ident) {
    NSMutableSet *out = [NSMutableSet set];
    for (NSDictionary *a in addons)
        if (![a[@"id"] isEqual:ident] && [a[@"folders"] isKindOfClass:NSArray.class])
            for (id f in a[@"folders"])
                if ([f isKindOfClass:NSString.class]) [out addObject:apfs_key(f)];
    return out;
}

// Non-hidden entries currently present in `dir` (directories, files, or symlinks), grouped by APFS-equivalent key.
static NSDictionary<NSString *, NSArray<NSString *> *> *existing_disk_by_key(NSString *dir) {
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *out = [NSMutableDictionary dictionary];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *k = apfs_key(name);
        NSMutableArray<NSString *> *list = out[k];
        if (!list) { list = [NSMutableArray array]; out[k] = list; }
        [list addObject:name];
    }
    return out;
}

// Non-hidden entries currently present in `dir` (directories, files, or symlinks), as APFS-equivalent keys.
static NSSet<NSString *> *existing_disk_keys(NSString *dir) {
    return [NSSet setWithArray:existing_disk_by_key(dir).allKeys];
}

// Validates cross-source boundary, preview intent, repo_id pin, legacy auto-update policy, and tag pin
// against `was` (caller holds swap_lock() or runs pre-flight). Returns nil when OK, else a rejection message.
static NSString *check_record_constraints(NSDictionary *entry, NSDictionary *was, NSString *dir,
                                          NSString *name, BOOL isGitHub, NSNumber *entryRepoID,
                                          NSString *newVersion, NSString *digestOrExpected, BOOL isAuto) {
    if (was) {
        NSString *wasSource = [was[@"source"] isKindOfClass:NSString.class] ? was[@"source"] : @"catalog";
        NSString *expectedSource = isGitHub ? @"github" : @"catalog";
        if (![wasSource isEqualToString:expectedSource]) {
            return [NSString stringWithFormat:@"%@ is already installed from %@, so it wasn’t replaced.",
                                              name, [wasSource isEqualToString:@"github"] ? @"GitHub" : @"the catalog"];
        }
    }
    NSString *intent = [entry[@"_intent"] isKindOfClass:NSString.class] ? entry[@"_intent"] : nil;
    if ([intent isEqualToString:@"update"]) {
        if (!was) return [NSString stringWithFormat:@"%@ was removed before the update finished.", name];
        NSString *fromVer = [entry[@"_from_version"] isKindOfClass:NSString.class] ? entry[@"_from_version"] : nil;
        NSString *wasVer = [was[@"version"] isKindOfClass:NSString.class] ? was[@"version"] : @"";
        if (fromVer && ![wasVer isEqualToString:fromVer])
            return [NSString stringWithFormat:@"%@ changed before the update finished.", name];
        NSString *fromSha = is_sha256(entry[@"_from_sha256"]) ? [entry[@"_from_sha256"] lowercaseString] : nil;
        NSString *wasSha = is_sha256(was[@"sha256"]) ? [was[@"sha256"] lowercaseString] : nil;
        if (fromSha && ![wasSha isEqualToString:fromSha])
            return [NSString stringWithFormat:@"%@ changed before the update finished.", name];
    } else if ([intent isEqualToString:@"hand-update"]) {
        if (was) return [NSString stringWithFormat:@"%@ changed before the update finished.", name];
        NSArray *handFolders = [entry[@"_hand_folders"] isKindOfClass:NSArray.class] ? entry[@"_hand_folders"] : nil;
        NSSet *disk = existing_disk_keys(dir);
        BOOL anyPresent = NO;
        for (id f in handFolders)
            if ([f isKindOfClass:NSString.class] && [disk containsObject:apfs_key(f)]) { anyPresent = YES; break; }
        if (!anyPresent) return [NSString stringWithFormat:@"%@ was removed before the update finished.", name];
    }
    if (isGitHub && was && [was[@"source"] isEqual:@"github"]) {
        NSNumber *wasRepoID = positive_id(was[@"repo_id"]);
        if (wasRepoID) {
            if (!entryRepoID || ![wasRepoID isEqualToNumber:entryRepoID]) {
                return [NSString stringWithFormat:@"%@’s GitHub repository ID doesn’t match the one originally installed, so it wasn’t replaced.", name];
            }
        } else if (isAuto) {
            return [NSString stringWithFormat:@"%@ hasn’t pinned its GitHub repository ID yet; update it once in Settings.", name];
        }
        NSString *pinnedSha = pinned_sha_for_tag(was, newVersion);
        if (pinnedSha && digestOrExpected && ![pinnedSha isEqualToString:digestOrExpected]) {
            return [NSString stringWithFormat:@"%@ %@’s file doesn’t match the SHA-256 recorded when that release was installed, so it wasn’t replaced.",
                                              name, newVersion];
        }
    }
    return nil;
}

typedef struct {
    uint64_t dev;
    uint64_t ino;
} SPFileID;

static BOOL lstat_id(NSString *path, SPFileID *out) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    if (out) {
        out->dev = (uint64_t)(uint32_t)st.st_dev;
        out->ino = (uint64_t)st.st_ino;
    }
    return YES;
}

static NSString *file_id_key(SPFileID fid) {
    return [NSString stringWithFormat:@"%llu:%llu", fid.dev, fid.ino];
}

static BOOL safe_staging_child(id raw) {
    if (![raw isKindOfClass:NSString.class]) return NO;
    NSString *s = (NSString *)raw;
    return s.length > 0 && s.length <= 128 && ![s isEqualToString:@"."] && ![s isEqualToString:@".."] &&
           ![s containsString:@"/"] && ![s containsString:@"\\"] && !has_control_chars(s);
}

// Derives the container root from `staging` (`<root>/Library/spaddons-staging` -> `<root>`), so journals store
// container-relative paths that remain valid even if iOS relocates the app container UUID across updates.
static NSString *container_root_for_staging(NSString *staging) {
    NSString *std = staging.stringByStandardizingPath;
    NSString *parent = std.stringByDeletingLastPathComponent;
    NSString *grandparent = parent.stringByDeletingLastPathComponent;
    return (grandparent.length && ![grandparent isEqualToString:parent]) ? grandparent : parent;
}

static NSString *relative_under_root(NSString *path, NSString *root) {
    NSString *stdPath = path.stringByStandardizingPath;
    NSString *stdRoot = root.stringByStandardizingPath;
    NSString *prefix = [stdRoot hasSuffix:@"/"] ? stdRoot : [stdRoot stringByAppendingString:@"/"];
    if ([stdPath hasPrefix:prefix] && stdPath.length > prefix.length)
        return [stdPath substringFromIndex:prefix.length];
    return stdPath;
}

static NSString *resolve_journal_path(id raw, NSString *root) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *s = (NSString *)raw;
    if (!s.length || has_control_chars(s)) return nil;
    if ([s hasPrefix:@"/"]) return s.stringByStandardizingPath;
    if (unsafe_name(s)) return nil;
    NSString *stdRoot = root.stringByStandardizingPath;
    NSString *joined = [stdRoot stringByAppendingPathComponent:s].stringByStandardizingPath;
    NSString *prefix = [stdRoot hasSuffix:@"/"] ? stdRoot : [stdRoot stringByAppendingString:@"/"];
    return [joined hasPrefix:prefix] ? joined : nil;
}

static NSString *journal_path_for(NSString *staging, NSString *txid) {
    return [staging stringByAppendingPathComponent:[NSString stringWithFormat:@"journal-%@.json", txid]];
}

// Writes the complete write-ahead transaction plan atomically before any AddOns/ filesystem change begins,
// storing container-relative paths so recovery survives iOS container UUID moves across app updates.
static BOOL write_plan_journal(NSString *staging, NSString *journalPath, NSString *txid, NSString *prevRecordTx,
                               NSString *opKind, NSString *dir, NSString *record, NSString *ident,
                               NSArray<NSDictionary *> *ops) {
    if (!staging.length || !journalPath.length || !txid.length || !opKind.length || !dir.length || !record.length || !ident.length)
        return NO;
    NSString *root = container_root_for_staging(staging);
    NSDictionary *doc = @{
        @"version": @2,
        @"tx": txid,
        @"prev_record_tx": prevRecordTx ?: @"",
        @"op": txid,
        @"op_kind": opKind,
        @"dir_rel": relative_under_root(dir, root),
        @"record_rel": relative_under_root(record, root),
        @"id": ident,
        @"ops": ops ?: @[],
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:doc options:NSJSONWritingSortedKeys error:nil];
    if (!data) return NO;
    return [data writeToFile:journalPath atomically:YES];
}

// Idempotently rolls back a write-ahead transaction plan in reverse order using persistent APFS inode numbers
// (`st_ino`, verified on the same mounted volume as `dir` and `op` so rollback survives `dev_t` changes across
// reboots). Safe across arbitrary crash points during forward execution OR mid-rollback:
// - If a step never executed or was already rolled back, its inode state matches pre-tx -> no-op.
// - If a step executed, its inode state matches post-tx -> executes the exact inverse rename/swap.
// - If neither matches (external interference or missing backup), leaves it alone and returns NO so backups
//   and the journal are preserved.
static BOOL rollback_plan(NSString *dir, NSString *op, NSArray<NSDictionary *> *ops) {
    NSString *opNew = [op stringByAppendingPathComponent:@"new"];
    NSString *opRetired = [op stringByAppendingPathComponent:@"retired"];
    SPFileID dirID, opID;
    if (!lstat_id(dir, &dirID) || !lstat_id(op, &opID) || dirID.dev != opID.dev) return NO;
    uint64_t volDev = dirID.dev;
    BOOL allOK = YES;

    for (NSInteger i = (NSInteger)ops.count - 1; i >= 0; i--) {
        id rawStep = ops[(NSUInteger)i];
        if (![rawStep isKindOfClass:NSDictionary.class]) { allOK = NO; continue; }
        NSDictionary *step = (NSDictionary *)rawStep;
        NSString *kind = [step[@"kind"] isKindOfClass:NSString.class] ? step[@"kind"] : nil;
        NSString *name = [step[@"name"] isKindOfClass:NSString.class] ? step[@"name"] : nil;
        if (!kind.length || !folder_name_ok(name) || ours(name)) { allOK = NO; continue; }

        if ([kind isEqualToString:@"retire"]) {
            NSNumber *oIno = whole_number(step[@"old_ino"]);
            if (!oIno) { allOK = NO; continue; }
            uint64_t oldIno = oIno.unsignedLongLongValue;
            NSString *dest = [dir stringByAppendingPathComponent:name];
            NSString *backup = [opRetired stringByAppendingPathComponent:name];
            SPFileID curDest, curBackup;
            BOOL hasDest = lstat_id(dest, &curDest);
            BOOL hasBackup = lstat_id(backup, &curBackup);
            if (hasDest && curDest.dev == volDev && curDest.ino == oldIno && !hasBackup) {
                continue;  // never retired or already restored
            } else if (hasBackup && curBackup.dev == volDev && curBackup.ino == oldIno && !hasDest) {
                if (rename(backup.fileSystemRepresentation, dest.fileSystemRepresentation) != 0) allOK = NO;
            } else {
                allOK = NO;
            }
        } else if ([kind isEqualToString:@"swap"]) {
            NSNumber *nIno = whole_number(step[@"new_ino"]), *oIno = whole_number(step[@"old_ino"]);
            if (!nIno || !oIno) { allOK = NO; continue; }
            uint64_t newIno = nIno.unsignedLongLongValue, oldIno = oIno.unsignedLongLongValue;
            NSString *dest = [dir stringByAppendingPathComponent:name];
            NSString *fresh = [opNew stringByAppendingPathComponent:name];
            SPFileID curDest, curFresh;
            BOOL hasDest = lstat_id(dest, &curDest);
            BOOL hasFresh = lstat_id(fresh, &curFresh);
            if (hasDest && hasFresh && curDest.dev == volDev && curFresh.dev == volDev &&
                curDest.ino == oldIno && curFresh.ino == newIno) {
                continue;  // never swapped or already restored
            } else if (hasDest && hasFresh && curDest.dev == volDev && curFresh.dev == volDev &&
                       curDest.ino == newIno && curFresh.ino == oldIno) {
                if (renamex_np(fresh.fileSystemRepresentation, dest.fileSystemRepresentation, RENAME_SWAP) != 0) allOK = NO;
            } else {
                allOK = NO;
            }
        } else if ([kind isEqualToString:@"move"]) {
            NSNumber *nIno = whole_number(step[@"new_ino"]);
            if (!nIno) { allOK = NO; continue; }
            uint64_t newIno = nIno.unsignedLongLongValue;
            NSString *dest = [dir stringByAppendingPathComponent:name];
            NSString *fresh = [opNew stringByAppendingPathComponent:name];
            SPFileID curDest, curFresh;
            BOOL hasDest = lstat_id(dest, &curDest);
            BOOL hasFresh = lstat_id(fresh, &curFresh);
            if (hasFresh && curFresh.dev == volDev && curFresh.ino == newIno && !hasDest) {
                continue;  // never moved or already restored
            } else if (hasDest && curDest.dev == volDev && curDest.ino == newIno && !hasFresh) {
                [NSFileManager.defaultManager createDirectoryAtPath:opNew withIntermediateDirectories:YES attributes:nil error:nil];
                if (rename(dest.fileSystemRepresentation, fresh.fileSystemRepresentation) != 0) allOK = NO;
            } else {
                allOK = NO;
            }
        } else {
            allOK = NO;
        }
    }
    return allOK;
}

typedef NS_ENUM(NSInteger, SPAddonsRecoverResult) {
    SPAddonsRecoverOK = 0,
    SPAddonsRecoverDeferred = 1,
    SPAddonsRecoverFailed = 2,
};

// Caller holds swap_lock() and has verified `!held`. Reconciles every `journal-*.json` in `staging`.
// When `cleanLeftovers` is YES (startup / pre-launch recovery), also removes unprotected leftover files and
// orphan directories. When `targetBlockedOut` is non-NULL, sets it to YES if any unresolved or unreadable
// journal still affects `targetDir` or `targetRecord`.
static BOOL recover_staging_locked(NSString *staging, NSString *_Nullable targetDir, NSString *_Nullable targetRecord,
                                   BOOL *_Nullable targetBlockedOut, BOOL cleanLeftovers) {
    if (targetBlockedOut) *targetBlockedOut = NO;
    if (![staging isKindOfClass:NSString.class] || !staging.length) return YES;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:staging error:nil];
    if (!items.count) return YES;

    NSString *root = container_root_for_staging(staging);
    NSString *stdTargetDir = targetDir.stringByStandardizingPath;
    NSString *stdTargetRecord = targetRecord.stringByStandardizingPath;
    NSMutableSet<NSString *> *protectedNames = [NSMutableSet set];
    BOOL allOK = YES;
    BOOL unreadableJournal = NO;

    for (NSString *item in items) {
        if (![item hasPrefix:@"journal-"] || ![item hasSuffix:@".json"]) continue;
        NSString *jPath = [staging stringByAppendingPathComponent:item];
        NSData *data = read_regular_file_capped(jPath, max_json_bytes);
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![parsed isKindOfClass:NSDictionary.class]) {
            allOK = NO;
            unreadableJournal = YES;
            [protectedNames addObject:item];
            if (targetBlockedOut) *targetBlockedOut = YES;
            continue;
        }
        NSDictionary *j = (NSDictionary *)parsed;
        NSString *opName = j[@"op"];
        NSString *opKind = [j[@"op_kind"] isKindOfClass:NSString.class] ? j[@"op_kind"] : nil;
        NSString *dir = resolve_journal_path(j[@"dir_rel"] ?: j[@"dir"], root);
        NSString *recPath = resolve_journal_path(j[@"record_rel"] ?: j[@"record"], root);
        NSString *ident = [j[@"id"] isKindOfClass:NSString.class] ? j[@"id"] : nil;
        NSString *txid = [j[@"tx"] isKindOfClass:NSString.class] ? j[@"tx"] : nil;
        NSString *prevRecordTx = [j[@"prev_record_tx"] isKindOfClass:NSString.class] ? j[@"prev_record_tx"] : nil;
        NSArray *ops = [j[@"ops"] isKindOfClass:NSArray.class] ? j[@"ops"] : nil;
        BOOL kindOK = [opKind isEqualToString:@"install"] || [opKind isEqualToString:@"remove"];
        if (![j[@"version"] isEqual:@2] || !kindOK || !safe_staging_child(opName) ||
            !dir.length || !recPath.length || !ident.length || !txid.length || prevRecordTx == nil || !ops) {
            allOK = NO;
            unreadableJournal = YES;
            [protectedNames addObject:item];
            if (safe_staging_child(opName)) [protectedNames addObject:opName];
            if (targetBlockedOut) *targetBlockedOut = YES;
            continue;
        }
        BOOL affectsTarget = [dir isEqualToString:stdTargetDir] || [recPath isEqualToString:stdTargetRecord];
        NSString *op = [staging stringByAppendingPathComponent:opName];
        BOOL recOK = YES;
        NSString *curRecordTx = nil;
        NSArray<NSMutableDictionary *> *recAddons = record_read_ex(recPath, &curRecordTx, &recOK);
        if (!recOK) {
            // Record exists on disk but is unreadable or corrupt: fail closed and preserve backups + journal.
            allOK = NO;
            [protectedNames addObject:item];
            [protectedNames addObject:opName];
            if (targetBlockedOut && affectsTarget) *targetBlockedOut = YES;
            continue;
        }
        NSDictionary *rec = record_find(recAddons, ident);
        BOOL isInstall = [opKind isEqualToString:@"install"];
        BOOL committed = [curRecordTx isEqualToString:txid] ||
                         (isInstall && [rec[@"tx"] isKindOfClass:NSString.class] && [rec[@"tx"] isEqualToString:txid]);
        if (committed) {
            // record_write_tx already committed this transaction; roll forward by cleaning up backups and journal.
            [fm removeItemAtPath:jPath error:nil];
            [fm removeItemAtPath:op error:nil];
            continue;
        }
        BOOL sameBase = [curRecordTx isEqualToString:prevRecordTx];
        if (!sameBase) {
            // Another transaction already committed after this journal was created: never replay stale backups
            // over newer state; keep them protected and report failure so the condition is visible.
            allOK = NO;
            [protectedNames addObject:item];
            [protectedNames addObject:opName];
            if (targetBlockedOut && affectsTarget) *targetBlockedOut = YES;
            continue;
        }
        if (rollback_plan(dir, op, ops)) {
            [fm removeItemAtPath:jPath error:nil];
            [fm removeItemAtPath:op error:nil];
        } else {
            allOK = NO;
            [protectedNames addObject:item];
            [protectedNames addObject:opName];
            if (targetBlockedOut && affectsTarget) *targetBlockedOut = YES;
        }
    }

    if (cleanLeftovers) {
        for (NSString *item in [fm contentsOfDirectoryAtPath:staging error:nil]) {
            if ([protectedNames containsObject:item]) continue;
            if ([item hasPrefix:@"journal-"] && !allOK) continue;
            NSString *full = [staging stringByAppendingPathComponent:item];
            BOOL isDir = NO;
            if (unreadableJournal && [fm fileExistsAtPath:full isDirectory:&isDir] && isDir) continue;
            [fm removeItemAtPath:full error:nil];
        }
    }
    return allOK;
}

static SPAddonsRecoverResult recover_staging_status(NSString *staging) {
    if (![staging isKindOfClass:NSString.class] || !staging.length) return SPAddonsRecoverOK;
    [swap_lock() lock];
    if (held) {
        [swap_lock() unlock];
        return SPAddonsRecoverDeferred;
    }
    BOOL ok = recover_staging_locked(staging, nil, nil, nil, YES);
    [swap_lock() unlock];
    return ok ? SPAddonsRecoverOK : SPAddonsRecoverFailed;
}

BOOL sp_addons_recover_staging(NSString *staging) {
    return recover_staging_status(staging) == SPAddonsRecoverOK;
}

BOOL sp_addons_staging_blocked(NSString *game, NSString *record, NSString *staging) {
    if (![staging isKindOfClass:NSString.class] || !staging.length) return NO;
    [swap_lock() lock];
    if (held) {
        [swap_lock() unlock];
        return NO;
    }
    BOOL blocked = NO;
    recover_staging_locked(staging, addons_dir(game), record, &blocked, NO);
    [swap_lock() unlock];
    return blocked;
}

void sp_addons_discard_stuck_staging(NSString *game, NSString *record, NSString *staging) {
    if (![staging isKindOfClass:NSString.class] || !staging.length) return;
    [swap_lock() lock];
    if (held) {
        [swap_lock() unlock];
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = container_root_for_staging(staging);
    NSString *stdDir = addons_dir(game).stringByStandardizingPath;
    NSString *stdRecord = record.stringByStandardizingPath;
    BOOL hadUnreadable = NO;
    for (NSString *item in [fm contentsOfDirectoryAtPath:staging error:nil]) {
        if (![item hasPrefix:@"journal-"] || ![item hasSuffix:@".json"]) continue;
        NSString *jPath = [staging stringByAppendingPathComponent:item];
        NSData *data = read_regular_file_capped(jPath, max_json_bytes);
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![parsed isKindOfClass:NSDictionary.class]) {
            hadUnreadable = YES;
            [fm removeItemAtPath:jPath error:nil];
            continue;
        }
        NSDictionary *j = (NSDictionary *)parsed;
        NSString *opName = j[@"op"];
        NSString *dir = resolve_journal_path(j[@"dir_rel"] ?: j[@"dir"], root);
        NSString *recPath = resolve_journal_path(j[@"record_rel"] ?: j[@"record"], root);
        BOOL unreadable = !dir.length || !recPath.length || !safe_staging_child(opName);
        if (unreadable || [dir isEqualToString:stdDir] || [recPath isEqualToString:stdRecord]) {
            if (unreadable) hadUnreadable = YES;
            [fm removeItemAtPath:jPath error:nil];
            if (safe_staging_child(opName))
                [fm removeItemAtPath:[staging stringByAppendingPathComponent:opName] error:nil];
        }
    }
    if (hadUnreadable) {
        // Re-run leftover cleanup only if no other game's journal remains in staging.
        BOOL anyJournalLeft = NO;
        for (NSString *item in [fm contentsOfDirectoryAtPath:staging error:nil])
            if ([item hasPrefix:@"journal-"] && [item hasSuffix:@".json"]) { anyJournalLeft = YES; break; }
        if (!anyJournalLeft) recover_staging_locked(staging, nil, nil, nil, YES);
    }
    [swap_lock() unlock];
}

static NSString *addons_install(NSDictionary *entry, NSString *flavor, NSDictionary *catalog, NSString *game, NSString *record,
                                NSString *staging, SPAddonsFetch fetch, BOOL (^allowCommit)(void), NSString **problem) {
    if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"id"] isKindOfClass:NSString.class] || ![entry[@"id"] length]) {
        *problem = @"That addon entry can’t be read.";
        return nil;
    }
    NSString *name = [entry[@"name"] isKindOfClass:NSString.class] && [entry[@"name"] length] ? entry[@"name"] : entry[@"id"];
    BOOL isGitHub = [entry[@"source"] isEqual:@"github"];
    NSDictionary *file = [entry[@"file"] isKindOfClass:NSDictionary.class] ? entry[@"file"] : nil;
    NSString *stagedPath = (isGitHub && allowCommit == nil) ? safe_staged_path(staging, file[@"staged"]) : nil;
    void (^cleanupStaged)(void) = ^{
        if (stagedPath) unlink(stagedPath.fileSystemRepresentation);
    };
    if (!isGitHub && !catalog_id_ok(entry[@"id"])) {
        cleanupStaged();
        *problem = [NSString stringWithFormat:@"%@ has an invalid catalog ID, so it wasn’t installed.", name];
        return nil;
    }
    if (isGitHub && ![(NSString *)entry[@"id"] hasPrefix:@"github:"]) {
        cleanupStaged();
        *problem = [NSString stringWithFormat:@"%@ has an invalid GitHub ID, so it wasn’t installed.", name];
        return nil;
    }
    NSString *why = nil;
    NSURL *url = [file[@"url"] isKindOfClass:NSString.class] ? [NSURL URLWithString:file[@"url"]] : nil;
    if (!url || !sp_addons_url_ok(url, &why)) {
        cleanupStaged();
        *problem = [NSString stringWithFormat:@"%@ has no file to download.", name];
        return nil;
    }
    if (isGitHub) {
        BOOL isPrivate = [entry[@"private"] isKindOfClass:NSNumber.class] && [entry[@"private"] boolValue];
        if (!github_asset_url(url.absoluteString, isPrivate, &why)) {
            cleanupStaged();
            *problem = [NSString stringWithFormat:@"%@’s download URL isn’t on GitHub, so it wasn’t installed.", name];
            return nil;
        }
    }
    NSNumber *size = nil;
    if (file[@"size"] && file[@"size"] != NSNull.null) {
        size = whole_number(file[@"size"]);
        if (!size || size.unsignedLongLongValue == 0) {
            cleanupStaged();
            *problem = [NSString stringWithFormat:@"%@’s file size can’t be read, so it wasn’t installed.", name];
            return nil;
        }
        if (size.unsignedLongLongValue > SPAddonsMaxZipBytes) {
            cleanupStaged();
            *problem = [NSString stringWithFormat:@"%@’s file is too big to be an addon.", name];
            return nil;
        }
    }
    // Catalog entries must carry a valid 64-hex SHA-256; GitHub releases verify their API or preview-pinned
    // digest when provided and fail closed if the digest field is malformed.
    NSString *expectedSha = nil;
    id rawSha = file[@"sha256"];
    if (!isGitHub) {
        if (!is_sha256(rawSha)) {
            cleanupStaged();
            *problem = [NSString stringWithFormat:@"%@’s catalog entry has no valid SHA-256 digest, so it wasn’t installed.", name];
            return nil;
        }
        expectedSha = [(NSString *)rawSha lowercaseString];
    } else if (rawSha && rawSha != NSNull.null) {
        if (!is_sha256(rawSha)) {
            cleanupStaged();
            *problem = [NSString stringWithFormat:@"%@’s release lists an invalid SHA-256 digest, so it wasn’t installed.", name];
            return nil;
        }
        expectedSha = [(NSString *)rawSha lowercaseString];
    }

    NSNumber *entryRepoID = positive_id(entry[@"repo_id"]);
    NSString *newVersion = [entry[@"version"] isKindOfClass:NSString.class] ? entry[@"version"] : @"";
    NSString *dir = addons_dir(game);

    // Background automatic updates for GitHub addons require a published GitHub Release API SHA-256 digest;
    // digestless releases must be previewed and confirmed in Settings.
    if (isGitHub && allowCommit != nil && (!expectedSha || [entry[@"digest_source"] isEqual:@"downloaded"])) {
        cleanupStaged();
        *problem = [NSString stringWithFormat:@"%@ %@ has no published SHA-256 on GitHub; update it in Settings.",
                                              name, newVersion.length ? newVersion : @"release"];
        return nil;
    }

    // Pre-download check under swap_lock(): first reconcile any pending journal (and block if recovery is
    // unresolved), then reject known-tampered tags, repo_id mismatches, cross-source takeovers, or stale updates
    // before downloading or exposing the zip parser to untrusted bytes.
    [swap_lock() lock];
    if (held) {
        [swap_lock() unlock];
        cleanupStaged();
        *problem = [NSString stringWithFormat:@"%@ wasn’t installed: a game started.", name];
        return nil;
    }
    BOOL preBlocked = NO;
    recover_staging_locked(staging, dir, record, &preBlocked, NO);
    if (preBlocked) {
        [swap_lock() unlock];
        cleanupStaged();
        *problem = @"A previous addon change couldn’t finish rolling back, so Slashplayed paused addon changes to protect your backups.";
        return nil;
    }
    NSDictionary *preWas = record_find(record_read(record), entry[@"id"]);
    NSString *preFail = check_record_constraints(entry, preWas, dir, name, isGitHub, entryRepoID, newVersion, expectedSha,
                                                 allowCommit != nil);
    NSString *prePinnedSha = isGitHub ? pinned_sha_for_tag(preWas, newVersion) : nil;
    [swap_lock() unlock];
    if (preFail) {
        cleanupStaged();
        *problem = preFail;
        return nil;
    }

    NSData *zip = nil;
    if (stagedPath && expectedSha) zip = read_regular_file_capped(stagedPath, SPAddonsMaxZipBytes);
    if (!zip) zip = fetch(url, SPAddonsExpectedKindZip, SPAddonsMaxZipBytes, &why);
    cleanupStaged();
    if (is_held()) {
        *problem = [NSString stringWithFormat:@"%@ wasn’t installed: a game started.", name];
        return nil;
    }
    if (!zip) { *problem = [NSString stringWithFormat:@"%@ couldn’t be downloaded (%@).", name, why]; return nil; }
    NSString *digest = sha256(zip);
    if ((size && zip.length != size.unsignedLongLongValue) || zip.length > SPAddonsMaxZipBytes ||
        (expectedSha && ![expectedSha isEqual:digest])) {
        *problem = [NSString stringWithFormat:@"%@’s download isn’t the file the %@ lists, so it wasn’t installed.", name,
                                              isGitHub ? @"release" : @"catalog"];
        return nil;
    }
    // Check tag pin immediately after hashing (catches digestless downloads before touching the zip parser).
    if (isGitHub && prePinnedSha && ![prePinnedSha isEqualToString:digest]) {
        *problem = [NSString stringWithFormat:@"%@ %@’s file doesn’t match the SHA-256 recorded when that release was installed, so it wasn’t replaced.",
                                              name, newVersion];
        return nil;
    }

    NSArray *folders = file[@"folders"], *requires = file[@"requires"];
    if (![folders isKindOfClass:NSArray.class]) {
        NSArray<NSNumber *> *interfaces = nil;
        folders = sp_zip_addon_folders(zip, &interfaces, &requires, &why);
        if (!folders) { *problem = [NSString stringWithFormat:@"%@ can’t be installed: %@.", name, why]; return nil; }
        if (!interfaces_fit(interfaces, catalog, flavor)) {
            *problem = [NSString stringWithFormat:@"%@ %@ isn’t for this game’s version (its TOCs name %@).", name, newVersion,
                                                  [interfaces componentsJoinedByString:@", "]];
            return nil;
        }
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *txid = NSUUID.UUID.UUIDString;
    NSString *op = [staging stringByAppendingPathComponent:txid];
    NSString *opNew = [op stringByAppendingPathComponent:@"new"];
    NSString *opRetired = [op stringByAppendingPathComponent:@"retired"];
    NSString *(^fail)(NSString *) = ^NSString *(NSString *text) {
        [fm removeItemAtPath:op error:nil];
        return text;
    };
    if (is_held()) {
        *problem = fail([NSString stringWithFormat:@"%@ wasn’t installed: a game started.", name]);
        return nil;
    }
    if (!sp_zip_unpack(zip, folders, opNew, &why)) {
        *problem = fail([NSString stringWithFormat:@"%@ can’t be installed: %@.", name, why]);
        return nil;
    }

    [swap_lock() lock];
    if (held || (allowCommit && !allowCommit())) {
        BOOL gameStarted = held;
        [swap_lock() unlock];
        *problem = fail(gameStarted
            ? [NSString stringWithFormat:@"%@ wasn’t installed: a game started.", name]
            : [NSString stringWithFormat:@"%@ wasn’t installed: automatic updates were turned off.", name]);
        return nil;
    }
    BOOL commitBlocked = NO;
    recover_staging_locked(staging, dir, record, &commitBlocked, NO);
    if (commitBlocked) {
        [swap_lock() unlock];
        *problem = fail(@"A previous addon change couldn’t finish rolling back, so Slashplayed paused addon changes to protect your backups.");
        return nil;
    }
    NSString *prevRecordTx = nil;
    NSMutableArray<NSMutableDictionary *> *addons = record_read_ex(record, &prevRecordTx, nil);
    NSMutableDictionary *was = record_find(addons, entry[@"id"]);
    NSString *commitFail = check_record_constraints(entry, was, dir, name, isGitHub, entryRepoID, newVersion, digest,
                                                    allowCommit != nil);
    if (commitFail) {
        [swap_lock() unlock];
        *problem = fail(commitFail);
        return nil;
    }

    // Ownership & collision check under swap_lock() (APFS-equivalent): never overwrite another recorded addon's
    // folders, and never overwrite an unowned hand-added folder unless that exact folder was approved during an
    // interactive preview (`_overwrites_hand`). Background automatic updates (`allowCommit != nil`) never take
    // over unowned hand-added folders.
    NSSet<NSString *> *otherKeys = others_folder_keys(addons, entry[@"id"]);
    NSMutableSet<NSString *> *myOldKeys = [NSMutableSet set];
    for (id old in [was[@"folders"] isKindOfClass:NSArray.class] ? was[@"folders"] : @[])
        if ([old isKindOfClass:NSString.class]) [myOldKeys addObject:apfs_key(old)];
    NSDictionary<NSString *, NSArray<NSString *> *> *diskByKey = existing_disk_by_key(dir);
    NSSet<NSString *> *diskKeys = [NSSet setWithArray:diskByKey.allKeys];
    NSMutableSet<NSString *> *approvedHandKeys = [NSMutableSet set];
    if (allowCommit == nil && [entry[@"_overwrites_hand"] isKindOfClass:NSArray.class]) {
        for (id f in entry[@"_overwrites_hand"])
            if ([f isKindOfClass:NSString.class] && [f length]) [approvedHandKeys addObject:apfs_key(f)];
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSDictionary *f in folders) {
        NSString *folder = f[@"name"];
        NSString *key = apfs_key(folder);
        if ([otherKeys containsObject:key]) {
            [swap_lock() unlock];
            *problem = fail([NSString stringWithFormat:@"%@ can’t be installed because another addon already owns %@.", name, folder]);
            return nil;
        }
        if (![myOldKeys containsObject:key] && [diskKeys containsObject:key] && ![approvedHandKeys containsObject:key]) {
            [swap_lock() unlock];
            *problem = fail([NSString stringWithFormat:@"%@ can’t be installed because %@ already exists in AddOns.", name, folder]);
            return nil;
        }
        [names addObject:folder];
    }

    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
        [swap_lock() unlock];
        *problem = fail([NSString stringWithFormat:@"%@ couldn’t be installed: AddOns folder couldn’t be created.", name]);
        return nil;
    }

    // Plan every swap, move, and retirement with its persistent APFS inode identity BEFORE modifying AddOns/.
    // Comparing retired entries by exact name and swapped inode identity (rather than folded name) ensures a
    // case-only folder rename (e.g. Foo -> foo) retires the old folder cleanly on case-sensitive iOS APFS while
    // swapping in-place on case-insensitive macOS APFS (where RENAME_SWAP keeps the existing directory entry
    // spelling and sp_addons_list matches by APFS-equivalent key).
    NSMutableArray<NSDictionary *> *plan = [NSMutableArray array];
    NSMutableSet<NSString *> *swappedOldIDs = [NSMutableSet set];
    NSSet<NSString *> *exactNames = [NSSet setWithArray:names];
    for (NSString *folder in names) {
        NSString *fresh = [opNew stringByAppendingPathComponent:folder];
        NSString *dest = [dir stringByAppendingPathComponent:folder];
        SPFileID freshID, destID;
        if (!lstat_id(fresh, &freshID)) {
            [swap_lock() unlock];
            *problem = fail([NSString stringWithFormat:@"%@ couldn’t be installed: staged folder %@ disappeared.", name, folder]);
            return nil;
        }
        if (lstat_id(dest, &destID)) {
            [plan addObject:@{
                @"kind": @"swap", @"name": folder,
                @"new_ino": @(freshID.ino), @"old_ino": @(destID.ino),
            }];
            [swappedOldIDs addObject:file_id_key(destID)];
        } else if (errno == ENOENT) {
            [plan addObject:@{
                @"kind": @"move", @"name": folder,
                @"new_ino": @(freshID.ino),
            }];
        } else {
            int err = errno;
            [swap_lock() unlock];
            *problem = fail([NSString stringWithFormat:@"%@ couldn’t be installed: %@ couldn’t be inspected (%s).",
                                                       name, folder, strerror(err)]);
            return nil;
        }
    }

    NSMutableSet<NSString *> *plannedRetireIDs = [NSMutableSet set];
    void (^maybePlanRetire)(NSString *) = ^(NSString *oldName) {
        if (![oldName isKindOfClass:NSString.class] || !folder_name_ok(oldName) || ours(oldName)) return;
        if ([exactNames containsObject:oldName] || [otherKeys containsObject:apfs_key(oldName)]) return;
        SPFileID oldID;
        if (!lstat_id([dir stringByAppendingPathComponent:oldName], &oldID)) return;
        NSString *idKey = file_id_key(oldID);
        if ([swappedOldIDs containsObject:idKey] || [plannedRetireIDs containsObject:idKey]) return;
        [plannedRetireIDs addObject:idKey];
        [plan addObject:@{
            @"kind": @"retire", @"name": oldName,
            @"old_ino": @(oldID.ino),
        }];
    };
    for (id old in [was[@"folders"] isKindOfClass:NSArray.class] ? was[@"folders"] : @[]) maybePlanRetire(old);
    for (NSString *folder in names) {
        // Only retire a case-variant disk folder outside `was[@"folders"]` when that hand-added folder was
        // explicitly approved during preview (so an unapproved hand-added case variant on iOS is never deleted).
        NSString *fk = apfs_key(folder);
        if ([approvedHandKeys containsObject:fk]) {
            for (NSString *diskName in diskByKey[fk]) maybePlanRetire(diskName);
        }
    }

    // Write the complete write-ahead plan journal atomically BEFORE touching a single folder in AddOns/.
    NSString *journalPath = journal_path_for(staging, txid);
    if (![fm createDirectoryAtPath:opRetired withIntermediateDirectories:YES attributes:nil error:nil] ||
        !write_plan_journal(staging, journalPath, txid, prevRecordTx, @"install", dir, record, entry[@"id"], plan)) {
        [fm removeItemAtPath:journalPath error:nil];
        [swap_lock() unlock];
        *problem = fail([NSString stringWithFormat:@"%@ couldn’t be installed: staging journal couldn’t be written.", name]);
        return nil;
    }

    NSMutableArray<NSString *> *dropped = [NSMutableArray array];
    for (NSDictionary *step in plan) {
        NSString *kind = step[@"kind"], *folder = step[@"name"];
        int rc = 0;
        if ([kind isEqualToString:@"swap"]) {
            NSString *fresh = [opNew stringByAppendingPathComponent:folder];
            NSString *dest = [dir stringByAppendingPathComponent:folder];
            rc = renamex_np(fresh.fileSystemRepresentation, dest.fileSystemRepresentation, RENAME_SWAP);
        } else if ([kind isEqualToString:@"move"]) {
            NSString *fresh = [opNew stringByAppendingPathComponent:folder];
            NSString *dest = [dir stringByAppendingPathComponent:folder];
            rc = rename(fresh.fileSystemRepresentation, dest.fileSystemRepresentation);
        } else if ([kind isEqualToString:@"retire"]) {
            NSString *from = [dir stringByAppendingPathComponent:folder];
            NSString *backup = [opRetired stringByAppendingPathComponent:folder];
            rc = rename(from.fileSystemRepresentation, backup.fileSystemRepresentation);
            if (rc == 0) [dropped addObject:folder];
        }
        if (rc != 0) {
            int err = errno;
            BOOL rolledBack = rollback_plan(dir, op, plan);
            if (rolledBack) [fm removeItemAtPath:journalPath error:nil];
            [swap_lock() unlock];
            if (rolledBack) {
                *problem = fail([kind isEqualToString:@"retire"]
                    ? [NSString stringWithFormat:@"%@ couldn’t retire old folder %@ (%s).", name, folder, strerror(err)]
                    : [NSString stringWithFormat:@"%@ couldn’t be installed: %@ couldn’t be moved into place (%s).",
                                                 name, folder, strerror(err)]);
            } else {
                *problem = [NSString stringWithFormat:@"%@ couldn’t be installed (%s), and earlier folders couldn’t all be restored; backups were kept in staging.",
                                                      name, strerror(err)];
            }
            return nil;
        }
    }

    NSString *previous = [was[@"version"] isKindOfClass:NSString.class] ? was[@"version"] : nil;
    NSString *assetName = [file[@"name"] isKindOfClass:NSString.class] && [file[@"name"] length] ? file[@"name"] : url.lastPathComponent;
    NSString *digestSource = !isGitHub ? @"catalog"
                                       : ([entry[@"digest_source"] isEqual:@"downloaded"] || !expectedSha) ? @"downloaded"
                                                                                                           : @"github-release";
    NSMutableDictionary *now = [@{@"id": entry[@"id"], @"name": name, @"version": newVersion,
                                  @"source": isGitHub ? @"github" : @"catalog", @"file": assetName ?: @"",
                                  @"sha256": digest, @"digest_source": digestSource, @"tx": txid,
                                  @"folders": names, @"requires": [requires isKindOfClass:NSArray.class] ? requires : @[]} mutableCopy];
    NSString *repo = [entry[@"repo"] isKindOfClass:NSString.class] && [entry[@"repo"] length]
                         ? entry[@"repo"]
                         : ([entry[@"recipe"] isKindOfClass:NSDictionary.class] && [entry[@"recipe"][@"repo"] isKindOfClass:NSString.class]
                                ? entry[@"recipe"][@"repo"] : nil);
    if (repo.length) now[@"repo"] = repo;
    if (isGitHub) {
        NSNumber *finalRepoID = entryRepoID ?: positive_id(was[@"repo_id"]);
        if (finalRepoID) now[@"repo_id"] = finalRepoID;
        if (([entry[@"private"] isKindOfClass:NSNumber.class] && [entry[@"private"] boolValue]) ||
            ([was[@"private"] isKindOfClass:NSNumber.class] && [was[@"private"] boolValue])) {
            now[@"private"] = @YES;
        }
        NSString *tag = [entry[@"tag"] isKindOfClass:NSString.class] && [entry[@"tag"] length]
                            ? entry[@"tag"]
                            : (newVersion.length ? newVersion : nil);
        if (tag.length) now[@"tag"] = tag;
        // Preserve historical tag -> SHA-256 pins so a rolled-back mutated tag can't bypass verification.
        NSMutableDictionary<NSString *, NSString *> *pins = [NSMutableDictionary dictionary];
        NSDictionary *oldPins = [was[@"pins"] isKindOfClass:NSDictionary.class] ? was[@"pins"] : nil;
        for (id k in oldPins)
            if ([k isKindOfClass:NSString.class] && [k length] && is_sha256(oldPins[k]))
                pins[k] = [(NSString *)oldPins[k] lowercaseString];
        if (previous.length && is_sha256(was[@"sha256"]) && !pins[previous])
            pins[previous] = [(NSString *)was[@"sha256"] lowercaseString];
        if (newVersion.length) pins[newVersion] = digest;
        while (pins.count > max_tag_pins) {
            NSString *dropKey = nil;
            for (NSString *k in [pins.allKeys sortedArrayUsingSelector:@selector(compare:)])
                if (![k isEqualToString:newVersion] && (!previous.length || ![k isEqualToString:previous])) {
                    dropKey = k;
                    break;
                }
            if (!dropKey) break;
            [pins removeObjectForKey:dropKey];
        }
        if (pins.count) now[@"pins"] = pins;
    }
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
    BOOL wrote = record_write_tx(record, addons, txid);
    if (!wrote) {
        BOOL rolledBack = rollback_plan(dir, op, plan);
        if (rolledBack) [fm removeItemAtPath:journalPath error:nil];
        [swap_lock() unlock];
        if (rolledBack) {
            *problem = fail([NSString stringWithFormat:@"%@ couldn’t be recorded, so the install was rolled back.", name]);
        } else {
            *problem = [NSString stringWithFormat:@"%@ couldn’t be recorded and earlier folders couldn’t all be restored; backups were kept in staging.", name];
        }
        return nil;
    }
    [fm removeItemAtPath:journalPath error:nil];
    [swap_lock() unlock];
    [fm removeItemAtPath:op error:nil];

    NSString *line = was ? [NSString stringWithFormat:@"updated %@ %@ to %@", entry[@"id"], previous ?: @"?", now[@"version"]]
                         : [NSString stringWithFormat:@"installed %@ %@", entry[@"id"], now[@"version"]];
    line = [line stringByAppendingFormat:@" (%@, %lu bytes)", [names componentsJoinedByString:@" "], (unsigned long)zip.length];
    if (dropped.count) line = [line stringByAppendingFormat:@"; deleted %@", [dropped componentsJoinedByString:@" "]];
    return line;
}

NSString *sp_addons_install(NSDictionary *entry, NSString *flavor, NSDictionary *catalog, NSString *game, NSString *record,
                            NSString *staging, SPFetch fetch, NSString **problem) {
    return addons_install(entry, flavor, catalog, game, record, staging, wrap_fetch(fetch), nil, problem);
}

NSString *sp_addons_install_checked(NSDictionary *entry, NSString *flavor, NSDictionary *catalog, NSString *game,
                                    NSString *record, NSString *staging, SPFetch fetch,
                                    BOOL (^allowCommit)(void), NSString **problem) {
    return addons_install(entry, flavor, catalog, game, record, staging, wrap_fetch(fetch), allowCommit, problem);
}

NSString *sp_addons_remove(NSString *ident, NSString *game, NSString *record, NSString *staging, NSString **problem) {
    [swap_lock() lock];
    if (held) {
        [swap_lock() unlock];
        *problem = @"A game started.";
        return nil;
    }
    NSString *dir = addons_dir(game);
    BOOL blocked = NO;
    recover_staging_locked(staging, dir, record, &blocked, NO);
    if (blocked) {
        [swap_lock() unlock];
        *problem = @"A previous addon change couldn’t finish rolling back, so Slashplayed paused addon changes to protect your backups.";
        return nil;
    }
    NSString *prevRecordTx = nil;
    NSMutableArray<NSMutableDictionary *> *addons = record_read_ex(record, &prevRecordTx, nil);
    NSMutableDictionary *was = record_find(addons, ident);
    if (!was) {
        [swap_lock() unlock];
        *problem = @"Slashplayed didn’t install that addon.";
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *txid = NSUUID.UUID.UUIDString;
    NSString *op = [staging stringByAppendingPathComponent:txid];
    NSString *opRetired = [op stringByAppendingPathComponent:@"retired"];
    NSString *journalPath = journal_path_for(staging, txid);
    NSSet *keepKeys = others_folder_keys(addons, ident);
    NSMutableArray<NSDictionary *> *plan = [NSMutableArray array];
    NSMutableSet<NSString *> *seenIDs = [NSMutableSet set];
    for (id f in [was[@"folders"] isKindOfClass:NSArray.class] ? was[@"folders"] : @[]) {
        if (![f isKindOfClass:NSString.class] || [keepKeys containsObject:apfs_key(f)] || ours(f) || !folder_name_ok(f))
            continue;
        SPFileID fid;
        if (!lstat_id([dir stringByAppendingPathComponent:f], &fid)) continue;
        NSString *idKey = file_id_key(fid);
        if ([seenIDs containsObject:idKey]) continue;
        [seenIDs addObject:idKey];
        [plan addObject:@{
            @"kind": @"retire", @"name": f,
            @"old_ino": @(fid.ino),
        }];
    }
    NSMutableArray<NSString *> *gone = [NSMutableArray array];
    if (plan.count) {
        if (![fm createDirectoryAtPath:opRetired withIntermediateDirectories:YES attributes:nil error:nil] ||
            !write_plan_journal(staging, journalPath, txid, prevRecordTx, @"remove", dir, record, ident, plan)) {
            [fm removeItemAtPath:journalPath error:nil];
            [swap_lock() unlock];
            [fm removeItemAtPath:op error:nil];
            *problem = @"Slashplayed couldn’t prepare staging to remove that addon.";
            return nil;
        }
        for (NSDictionary *step in plan) {
            NSString *f = step[@"name"];
            NSString *from = [dir stringByAppendingPathComponent:f];
            NSString *backup = [opRetired stringByAppendingPathComponent:f];
            if (rename(from.fileSystemRepresentation, backup.fileSystemRepresentation) == 0) {
                [gone addObject:f];
            } else {
                int err = errno;
                BOOL ok = rollback_plan(dir, op, plan);
                if (ok) [fm removeItemAtPath:journalPath error:nil];
                [swap_lock() unlock];
                if (ok) [fm removeItemAtPath:op error:nil];
                *problem = ok ? [NSString stringWithFormat:@"Slashplayed couldn’t remove %@ (%s).", f, strerror(err)]
                              : [NSString stringWithFormat:@"Slashplayed couldn’t remove %@ (%s), and earlier folders couldn’t all be restored; backups were kept in staging.",
                                                           f, strerror(err)];
                return nil;
            }
        }
    }
    [addons removeObject:was];
    BOOL wrote = record_write_tx(record, addons, txid);
    if (!wrote) {
        BOOL ok = plan.count ? rollback_plan(dir, op, plan) : YES;
        if (plan.count && ok) [fm removeItemAtPath:journalPath error:nil];
        [swap_lock() unlock];
        if (plan.count && ok) [fm removeItemAtPath:op error:nil];
        *problem = ok ? @"Slashplayed couldn’t update its record of this game’s addons, so the removal was rolled back."
                      : @"Slashplayed couldn’t update its record of this game’s addons, and backups were kept in staging.";
        return nil;
    }
    if (plan.count) [fm removeItemAtPath:journalPath error:nil];
    [swap_lock() unlock];
    if (plan.count) [fm removeItemAtPath:op error:nil];
    return [NSString stringWithFormat:@"removed %@ (%@)", ident, gone.count ? [gone componentsJoinedByString:@" "] : @"no folders left"];
}

// ---- preview resolution (shared by tests and the device queue)

// Stages a digestless GitHub release during preview so user approval always sees and binds to an exact SHA-256.
static NSDictionary *prepare_preview_entry(NSDictionary *entry, NSString *flavor, NSDictionary *catalog, NSString *game,
                                           NSString *record, NSString *staging, SPAddonsFetch fetch, NSString **problem) {
    NSString *name = [entry[@"name"] isKindOfClass:NSString.class] && [entry[@"name"] length] ? entry[@"name"] : entry[@"id"];
    BOOL isGitHub = [entry[@"source"] isEqual:@"github"];
    NSDictionary *file = [entry[@"file"] isKindOfClass:NSDictionary.class] ? entry[@"file"] : nil;
    if (!isGitHub) {
        if (!catalog_id_ok(entry[@"id"])) {
            *problem = [NSString stringWithFormat:@"%@ has an invalid catalog ID, so it can’t be installed.", name];
            return nil;
        }
        if (!is_sha256(file[@"sha256"])) {
            *problem = [NSString stringWithFormat:@"%@’s catalog entry has no valid SHA-256 digest, so it can’t be installed.", name];
            return nil;
        }
        NSString *newVersion = [entry[@"version"] isKindOfClass:NSString.class] ? entry[@"version"] : @"";
        NSString *expectedSha = [(NSString *)file[@"sha256"] lowercaseString];
        // Validate update intent and detect ownership collisions or hand-added folder takeovers before confirming.
        [swap_lock() lock];
        NSArray<NSMutableDictionary *> *addons = record_read(record);
        NSDictionary *was = record_find(addons, entry[@"id"]);
        NSString *constraintErr = check_record_constraints(entry, was, addons_dir(game), name, NO, nil, newVersion,
                                                           expectedSha, NO);
        NSSet<NSString *> *otherKeys = others_folder_keys(addons, entry[@"id"]);
        NSMutableSet<NSString *> *myOldKeys = [NSMutableSet set];
        for (id old in [was[@"folders"] isKindOfClass:NSArray.class] ? was[@"folders"] : @[])
            if ([old isKindOfClass:NSString.class]) [myOldKeys addObject:apfs_key(old)];
        NSSet<NSString *> *diskKeys = existing_disk_keys(addons_dir(game));
        [swap_lock() unlock];
        if (constraintErr) {
            *problem = constraintErr;
            return nil;
        }
        NSMutableArray<NSString *> *overwritesHand = [NSMutableArray array];
        for (id f in [file[@"folders"] isKindOfClass:NSArray.class] ? file[@"folders"] : @[]) {
            NSString *fn = [f isKindOfClass:NSDictionary.class] && [f[@"name"] isKindOfClass:NSString.class] ? f[@"name"] : nil;
            if (!fn.length) continue;
            NSString *k = apfs_key(fn);
            if ([otherKeys containsObject:k]) {
                *problem = [NSString stringWithFormat:@"%@ can’t be installed because another addon already owns %@.", name, fn];
                return nil;
            }
            if (![myOldKeys containsObject:k] && [diskKeys containsObject:k]) [overwritesHand addObject:fn];
        }
        NSMutableDictionary *out = [entry mutableCopy];
        if (overwritesHand.count) out[@"_overwrites_hand"] = overwritesHand;
        return out;
    }
    NSNumber *entryRepoID = positive_id(entry[@"repo_id"]);
    NSString *newVersion = [entry[@"version"] isKindOfClass:NSString.class] ? entry[@"version"] : @"";
    NSString *expectedSha = is_sha256(file[@"sha256"]) ? [file[@"sha256"] lowercaseString] : nil;

    [swap_lock() lock];
    NSArray<NSMutableDictionary *> *ghAddons = record_read(record);
    NSDictionary *was = record_find(ghAddons, entry[@"id"]);
    NSString *constraintErr = check_record_constraints(entry, was, addons_dir(game), name, YES, entryRepoID, newVersion,
                                                       expectedSha, NO);
    NSString *pinnedSha = pinned_sha_for_tag(was, newVersion);
    BOOL bindingRepoID = was && [was[@"source"] isEqual:@"github"] && !positive_id(was[@"repo_id"]);
    NSSet<NSString *> *ghOtherKeys = others_folder_keys(ghAddons, entry[@"id"]);
    NSMutableSet<NSString *> *ghMyOldKeys = [NSMutableSet set];
    for (id old in [was[@"folders"] isKindOfClass:NSArray.class] ? was[@"folders"] : @[])
        if ([old isKindOfClass:NSString.class]) [ghMyOldKeys addObject:apfs_key(old)];
    NSDictionary<NSString *, NSArray<NSString *> *> *ghDiskByKey = existing_disk_by_key(addons_dir(game));
    NSSet<NSString *> *ghDiskKeys = [NSSet setWithArray:ghDiskByKey.allKeys];
    [swap_lock() unlock];
    if (constraintErr) {
        *problem = constraintErr;
        return nil;
    }
    NSMutableDictionary *out = [entry mutableCopy];
    if (bindingRepoID) out[@"_binding_repo_id"] = @YES;
    if (expectedSha) {
        // When adopting an existing hand-added folder whose name matches the repository (e.g., MorbidUI),
        // surface it in the interactive confirmation preview so the user explicitly approves replacing it.
        if (!was && name.length) {
            NSString *k = apfs_key(name);
            if (![ghOtherKeys containsObject:k] && ![ghMyOldKeys containsObject:k] && [ghDiskKeys containsObject:k]) {
                NSArray<NSString *> *matched = ghDiskByKey[k];
                if (matched.count) out[@"_overwrites_hand"] = matched;
            }
        }
        return out;
    }

    // Digestless GitHub release: download, validate size/TOC/Interface/pin/ownership, hash, and stage before confirming.
    NSString *why = nil;
    BOOL isPrivate = [entry[@"private"] isKindOfClass:NSNumber.class] && [entry[@"private"] boolValue];
    NSURL *url = github_asset_url(file[@"url"], isPrivate, &why);
    if (!url) {
        *problem = [NSString stringWithFormat:@"%@’s release asset has %@.", name, why];
        return nil;
    }
    NSNumber *size = nil;
    if (file[@"size"] && file[@"size"] != NSNull.null) {
        size = whole_number(file[@"size"]);
        if (!size || size.unsignedLongLongValue == 0 || size.unsignedLongLongValue > SPAddonsMaxZipBytes) {
            *problem = [NSString stringWithFormat:@"%@’s release asset has an invalid size.", name];
            return nil;
        }
    }
    NSData *zip = fetch(url, SPAddonsExpectedKindZip, SPAddonsMaxZipBytes, &why);
    if (!zip) {
        *problem = [NSString stringWithFormat:@"%@ couldn’t be downloaded (%@).", name, why];
        return nil;
    }
    if ((size && zip.length != size.unsignedLongLongValue) || zip.length > SPAddonsMaxZipBytes) {
        *problem = [NSString stringWithFormat:@"%@’s download isn’t the file the release lists, so it wasn’t installed.", name];
        return nil;
    }
    NSString *digest = sha256(zip);
    if (pinnedSha && ![pinnedSha isEqualToString:digest]) {
        *problem = [NSString stringWithFormat:@"%@ %@’s file doesn’t match the SHA-256 recorded when that release was installed, so it wasn’t replaced.",
                                              name, newVersion];
        return nil;
    }
    NSArray<NSNumber *> *interfaces = nil;
    NSArray<NSDictionary *> *zipFolders = sp_zip_addon_folders(zip, &interfaces, nil, &why);
    if (!zipFolders) {
        *problem = [NSString stringWithFormat:@"%@ can’t be installed: %@.", name, why];
        return nil;
    }
    if (!interfaces_fit(interfaces, catalog, flavor)) {
        *problem = [NSString stringWithFormat:@"%@ %@ isn’t for this game’s version (its TOCs name %@).", name, newVersion,
                                              [interfaces componentsJoinedByString:@", "]];
        return nil;
    }
    NSMutableArray<NSString *> *overwritesHand = [NSMutableArray array];
    for (NSDictionary *f in zipFolders) {
        NSString *fn = f[@"name"];
        NSString *k = apfs_key(fn);
        if ([ghOtherKeys containsObject:k]) {
            *problem = [NSString stringWithFormat:@"%@ can’t be installed because another addon already owns %@.", name, fn];
            return nil;
        }
        if (![ghMyOldKeys containsObject:k] && [ghDiskKeys containsObject:k]) {
            if (!was) {
                [overwritesHand addObject:fn];
            } else {
                *problem = [NSString stringWithFormat:@"%@ can’t be installed because %@ already exists in AddOns.", name, fn];
                return nil;
            }
        }
    }
    if (overwritesHand.count) out[@"_overwrites_hand"] = overwritesHand;
    if (![NSFileManager.defaultManager createDirectoryAtPath:staging withIntermediateDirectories:YES attributes:nil error:nil]) {
        *problem = [NSString stringWithFormat:@"%@ couldn’t be staged for verification.", name];
        return nil;
    }
    NSString *stagedName = [NSString stringWithFormat:@"preview-%@.zip", NSUUID.UUID.UUIDString];
    NSString *stagedPath = [staging stringByAppendingPathComponent:stagedName];
    if (!write_file_strict(stagedPath, zip)) {
        *problem = [NSString stringWithFormat:@"%@ couldn’t be staged for verification.", name];
        return nil;
    }
    NSMutableDictionary *newFile = [file mutableCopy];
    newFile[@"sha256"] = digest;
    newFile[@"size"] = @(zip.length);
    newFile[@"staged"] = stagedName;
    out[@"file"] = newFile;
    out[@"digest_source"] = @"downloaded";
    return out;
}

// Each row that has an update, as what to install: the catalog's entry, or the GitHub link's latest release.
static NSArray<NSDictionary *> *updates_for(NSString *flavor, NSDictionary *catalog, NSString *game, NSString *record,
                                            SPAddonsFetch fetch, NSArray<NSString *> *only, BOOL recorded,
                                            NSMutableArray<NSString *> *problems) {
    NSMutableArray *out = [NSMutableArray array];
    NSArray *offered = sp_addons_offered(catalog, flavor);
    SPAddonListScope scope = recorded ? SPAddonListScopeAutomaticUpdates : SPAddonListScopeManualUpdates;
    for (NSDictionary *row in sp_addons_list(game, record, catalog, flavor, scope)) {
        if (![row[@"update"] boolValue] || (only && ![only containsObject:row[@"id"]])) continue;
        if (recorded && row[@"catalog"]) continue;  // hand-added folders update only on a tap
        if (recorded && [row[@"source"] isEqual:@"github"] && !positive_id(row[@"repo_id"])) {
            [problems addObject:[NSString stringWithFormat:@"%@ hasn’t pinned its GitHub repository ID yet; update it once in Settings.",
                                                           row[@"name"] ?: row[@"id"]]];
            continue;
        }
        NSString *why = nil;
        NSDictionary *e = nil;
        if ([row[@"source"] isEqual:@"github"]) {
            // Pass nil for catalog (matching addons_check_github), preserve existing record ID across renames,
            // preserve private-repo flag, and use pinned repo_id when present.
            BOOL isPriv = [row[@"private"] isKindOfClass:NSNumber.class] && [row[@"private"] boolValue];
            e = addons_github_ex(row[@"repo"], positive_id(row[@"repo_id"]), row[@"id"], isPriv, flavor, nil, fetch, &why);
            if (recorded && e) {
                NSDictionary *ef = [e[@"file"] isKindOfClass:NSDictionary.class] ? e[@"file"] : nil;
                if (!is_sha256(ef[@"sha256"])) {
                    [problems addObject:[NSString stringWithFormat:@"%@ %@ has no published SHA-256 on GitHub; update it in Settings.",
                                                                   row[@"name"] ?: row[@"id"], e[@"version"] ?: @"release"]];
                    continue;
                }
            }
        } else {
            for (NSDictionary *o in offered)
                if ([o[@"id"] isEqual:row[@"catalog"] ?: row[@"id"]]) e = o;
        }
        if (e) {
            NSMutableDictionary *m = [e mutableCopy];
            if (row[@"catalog"]) {
                m[@"_intent"] = @"hand-update";
                m[@"_hand_folders"] = row[@"folders"] ?: @[];
            } else {
                m[@"_intent"] = @"update";
                m[@"_from_version"] = row[@"version"] ?: @"";
                if (is_sha256(row[@"sha256"])) m[@"_from_sha256"] = [row[@"sha256"] lowercaseString];
            }
            [out addObject:m];
        } else {
            [problems addObject:why ?: [NSString stringWithFormat:@"%@ isn’t in the catalog any more.", row[@"name"]]];
        }
    }
    return out;
}

static NSArray<NSDictionary *> *resolve_preview_internal(NSString *action, NSString *argument, NSString *flavor,
                                                         NSDictionary *catalog, NSString *game, NSString *record,
                                                         NSString *staging, SPAddonsFetch fetch, BOOL stageDigestless,
                                                         NSMutableArray<NSString *> *problems) {
    NSMutableArray<NSDictionary *> *raw = [NSMutableArray array];
    if ([action isEqual:@"link"]) {
        NSString *why = nil;
        NSDictionary *e = addons_github_ex(argument, nil, nil, NO, flavor, catalog, fetch, &why);
        if (e) {
            NSMutableDictionary *m = [e mutableCopy];
            m[@"_intent"] = @"install";
            [raw addObject:m];
        } else if (why) {
            [problems addObject:why];
        }
    } else if ([action isEqual:@"install"]) {
        for (NSDictionary *o in sp_addons_offered(catalog, flavor))
            if ([o[@"id"] isEqual:argument]) {
                NSMutableDictionary *m = [o mutableCopy];
                m[@"_intent"] = @"install";
                [raw addObject:m];
                break;
            }
        if (!raw.count) [problems addObject:@"That addon isn’t in the catalog for this game."];
    } else if ([action isEqual:@"install-batch"]) {
        NSArray *offered = sp_addons_offered(catalog, flavor);
        NSMutableDictionary<NSString *, NSDictionary *> *byID = [NSMutableDictionary dictionary];
        for (NSDictionary *o in offered) byID[o[@"id"]] = o;
        NSMutableOrderedSet<NSString *> *ids = [NSMutableOrderedSet orderedSet];
        for (NSString *part in [argument componentsSeparatedByString:@"\n"]) {
            NSString *trimmed = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length) [ids addObject:trimmed];
        }
        if (!ids.count) {
            [problems addObject:@"That addon isn’t in the catalog for this game."];
            return @[];
        }
        BOOL batchFailed = NO;
        NSMutableSet<NSString *> *claimedKeys = [NSMutableSet set];
        for (NSString *ident in ids) {
            NSDictionary *o = byID[ident];
            if (!o) {
                [problems addObject:[NSString stringWithFormat:@"%@ isn’t in the catalog for this game.", ident]];
                batchFailed = YES;
                continue;
            }
            NSDictionary *ef = [o[@"file"] isKindOfClass:NSDictionary.class] ? o[@"file"] : nil;
            BOOL collision = NO;
            for (id f in [ef[@"folders"] isKindOfClass:NSArray.class] ? ef[@"folders"] : @[]) {
                NSString *fn = [f isKindOfClass:NSDictionary.class] && [f[@"name"] isKindOfClass:NSString.class] ? f[@"name"] : nil;
                if (!fn.length) continue;
                NSString *k = apfs_key(fn);
                if ([claimedKeys containsObject:k]) {
                    [problems addObject:[NSString stringWithFormat:@"%@ conflicts with another selected addon on folder %@.",
                                                                   o[@"name"] ?: ident, fn]];
                    collision = YES;
                    break;
                }
                [claimedKeys addObject:k];
            }
            if (collision) { batchFailed = YES; continue; }
            NSMutableDictionary *m = [o mutableCopy];
            m[@"_intent"] = @"install";
            [raw addObject:m];
        }
        if (batchFailed) return @[];
    } else if ([action isEqual:@"update"] || [action isEqual:@"update-all"]) {
        [raw addObjectsFromArray:updates_for(flavor, catalog, game, record, fetch,
                                             [action isEqual:@"update"] ? @[argument] : nil, NO, problems)];
    }
    if (!stageDigestless) return raw;
    NSMutableArray<NSDictionary *> *prepared = [NSMutableArray array];
    for (NSDictionary *e in raw) {
        NSString *why = nil;
        NSDictionary *p = prepare_preview_entry(e, flavor, catalog, game, record, staging, fetch, &why);
        if (p) [prepared addObject:p];
        else if (why) [problems addObject:why];
    }
    if ([action isEqual:@"install-batch"] && prepared.count != raw.count) {
        sp_addons_discard_preview_staged(prepared, staging);
        return @[];
    }
    return prepared;
}

NSArray<NSDictionary *> *sp_addons_resolve_preview(NSString *action, NSString *argument, NSString *flavor,
                                                   NSDictionary *catalog, NSString *game, NSString *record,
                                                   NSString *staging, SPFetch fetch, NSString **problem) {
    NSMutableArray<NSString *> *problems = [NSMutableArray array];
    NSArray<NSDictionary *> *entries = resolve_preview_internal(action, argument, flavor, catalog, game, record,
                                                                staging, wrap_fetch(fetch), YES, problems);
    *problem = problems.count ? [problems componentsJoinedByString:@"\n\n"] : nil;
    if (!entries.count && !*problem) *problem = @"Every addon is up to date.";
    return entries.count ? entries : nil;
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

@interface SPStay : NSObject <NSURLSessionTaskDelegate>
@end
@implementation SPStay
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

// A HEAD request that never follows redirects. Stop waiting when Play starts.
static NSHTTPURLResponse *github_ask(NSURLSession *session, NSURLRequest *request, NSString **problem) {
    __block NSURLResponse *response = nil;
    __block NSError *error = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        response = r; error = e;
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 20)))
        if (is_held()) [task cancel];
    if (error || ![response isKindOfClass:NSHTTPURLResponse.class]) {
        *problem = [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
        return nil;
    }
    return (NSHTTPURLResponse *)response;
}

static NSURLSessionConfiguration *github_config(void) {
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 15;  // without data
    config.timeoutIntervalForResource = github_answer_seconds;  // in all
    config.waitsForConnectivity = NO;
    return config;
}

// Where github.com sends a request, not followed.
static SPRedirect github_redirect(BOOL background) {
    static NSURLSession *foreground, *limited;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = github_config();
        foreground = [NSURLSession sessionWithConfiguration:cfg delegate:[SPStay new] delegateQueue:nil];
        cfg.allowsExpensiveNetworkAccess = NO;
        cfg.allowsConstrainedNetworkAccess = NO;
        limited = [NSURLSession sessionWithConfiguration:cfg delegate:[SPStay new] delegateQueue:nil];
    });
    NSURLSession *session = background ? limited : foreground;
    return ^NSString *(NSURL *url, NSString **problem) {
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"HEAD";
        NSString *why = nil;
        NSHTTPURLResponse *r = github_ask(session, request, &why);
        NSString *to = r.statusCode >= 300 && r.statusCode < 400 ? [r valueForHTTPHeaderField:@"Location"] : nil;
        if (!to) *problem = r ? [NSString stringWithFormat:@"HTTP %ld", (long)r.statusCode] : why;
        return to;
    };
}

NSDictionary *sp_addons_cached_catalog(void) {
    NSString *problem = nil;
    return sp_addons_catalog([NSData dataWithContentsOfFile:catalog_path()], &problem);
}

// The catalog, fetched and kept in Library/ for the next screen. nil and *problem when it couldn't be.
static NSDictionary *refresh_catalog(SPAddonsFetch fetch, NSString **problem) {
    NSString *why = nil;
    NSData *data = fetch([NSURL URLWithString:catalog_url], SPAddonsExpectedKindJSON, max_json_bytes, &why);
    if (!data) { *problem = [NSString stringWithFormat:@"The addon catalog couldn’t be downloaded (%@).", why]; return nil; }
    NSDictionary *catalog = sp_addons_catalog(data, problem);
    if (catalog) [data writeToFile:catalog_path() atomically:YES];
    return catalog;
}

NSArray<NSDictionary *> *sp_addons_rows(NSString *flavor) {
    return sp_addons_list(game_path(flavor), record_path(flavor), sp_addons_cached_catalog(), flavor, SPAddonListScopeInstalled);
}

NSArray<NSDictionary *> *sp_addons_browse(NSString *flavor) {
    return sp_addons_offered(sp_addons_cached_catalog(), flavor);
}

NSString *sp_addons_folder(NSString *flavor) { return addons_dir(game_path(flavor)); }

BOOL sp_addons_has_stuck_recovery(NSString *flavor) {
    return sp_addons_staging_blocked(game_path(flavor), record_path(flavor), staging_path());
}

void sp_addons_clear_stuck_recovery(NSString *flavor, void (^done)(void)) {
    dispatch_async(addons_queue(), ^{
        sp_addons_discard_stuck_staging(game_path(flavor), record_path(flavor), staging_path());
        say([NSString stringWithFormat:@"%@: discarded stuck staging backups", flavor]);
        dispatch_async(dispatch_get_main_queue(), ^{ done(); });
    });
}

// "Update addons automatically": off by default (sp_addons_auto_default), for every game, so unsigned
// remote Lua updates only run when the player opts in.
static NSString *const auto_key = @"sp_addons_auto";
static const BOOL sp_addons_auto_default = NO;
BOOL sp_addons_auto(void) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:auto_key];
    return v ? [v boolValue] : sp_addons_auto_default;
}
void sp_addons_set_auto(BOOL on) {
    [swap_lock() lock];
    [NSUserDefaults.standardUserDefaults setBool:on forKey:auto_key];
    [swap_lock() unlock];
    say([@"update automatically: " stringByAppendingString:on ? @"on" : @"off"]);
}

void sp_addons_refresh(NSString *flavor, void (^done)(NSString *problem, NSString *unsure)) {
    dispatch_async(addons_queue(), ^{
        SPAddonsFetch fetch = live_fetch();
        NSString *problem = nil, *unsure = nil;
        refresh_catalog(fetch, &problem);
        say([NSString stringWithFormat:@"%@ github: %@", flavor, check_records(@{flavor: record_path(flavor)}, github_redirect(NO), remember_json(fetch), &unsure)]);
        dispatch_async(dispatch_get_main_queue(), ^{ done(problem, unsure); });
    });
}

void sp_addons_preview(NSString *flavor, NSString *action, NSString *argument,
                       void (^done)(NSArray<NSDictionary *> *entries, NSString *problem)) {
    dispatch_async(addons_queue(), ^{
        SPAddonsFetch fetch = live_fetch();
        NSDictionary *catalog = sp_addons_cached_catalog();
        NSMutableArray<NSString *> *problems = [NSMutableArray array];
        NSArray<NSDictionary *> *entries = resolve_preview_internal(action, argument, flavor, catalog, game_path(flavor),
                                                                    record_path(flavor), staging_path(), fetch, YES, problems);
        NSString *problem = problems.count ? [problems componentsJoinedByString:@"\n\n"] : nil;
        if (!entries.count && !problem) problem = @"Every addon is up to date.";
        if (!entries.count && [action isEqual:@"link"] && problem)
            say([NSString stringWithFormat:@"%@: link: %@", flavor, problem]);
        dispatch_async(dispatch_get_main_queue(), ^{ done(entries.count ? entries : nil, problem); });
    });
}

void sp_addons_discard_preview(NSArray<NSDictionary *> *entries) {
    NSArray<NSDictionary *> *pinned = [entries copy];
    dispatch_async(addons_queue(), ^{
        sp_addons_discard_preview_staged(pinned, staging_path());
    });
}

void sp_addons_install_entries(NSString *flavor, NSArray<NSDictionary *> *entries, void (^done)(NSString *problem)) {
    NSArray<NSDictionary *> *pinned = [entries copy];
    dispatch_async(addons_queue(), ^{
        SPAddonsFetch fetch = live_fetch();
        NSDictionary *catalog = sp_addons_cached_catalog();
        NSMutableArray<NSString *> *problems = [NSMutableArray array];
        for (NSDictionary *e in pinned) {
            @autoreleasepool {
                NSString *why = nil;
                NSString *line = addons_install(e, flavor, catalog, game_path(flavor), record_path(flavor), staging_path(), fetch, nil, &why);
                say([NSString stringWithFormat:@"%@: %@", flavor, line ?: why]);
                if (!line && why) [problems addObject:why];
            }
        }
        NSString *problem = problems.count ? [problems componentsJoinedByString:@"\n\n"] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ done(problem); });
    });
}

void sp_addons_run(NSString *flavor, NSString *action, NSString *argument, void (^done)(NSString *problem)) {
    dispatch_async(addons_queue(), ^{
        SPAddonsFetch fetch = live_fetch();
        NSString *problem = nil;
        NSDictionary *catalog = sp_addons_cached_catalog();
        NSMutableArray<NSString *> *problems = [NSMutableArray array];
        NSArray<NSDictionary *> *install = @[];
        if ([action isEqual:@"remove"]) {
            NSString *line = sp_addons_remove(argument, game_path(flavor), record_path(flavor), staging_path(), &problem);
            say([NSString stringWithFormat:@"%@: %@", flavor, line ?: problem]);
        } else {
            install = resolve_preview_internal(action, argument, flavor, catalog, game_path(flavor), record_path(flavor),
                                               staging_path(), fetch, NO, problems);
        }
        for (NSDictionary *e in install) {
            @autoreleasepool {
                NSString *why = nil;
                NSString *line = addons_install(e, flavor, catalog, game_path(flavor), record_path(flavor), staging_path(), fetch, nil, &why);
                say([NSString stringWithFormat:@"%@: %@", flavor, line ?: why]);
                if (!line && why) [problems addObject:why];
            }
        }
        if (problems.count) problem = [problems componentsJoinedByString:@"\n\n"];
        dispatch_async(dispatch_get_main_queue(), ^{ done(problem); });
    });
}

// The start screen's check, at most every 3 hours: when "Update addons automatically" is on and at least
// one game has addons Slashplayed installed, refreshes the catalog and GitHub links and updates those
// addons. In the background; never makes network requests when automatic updates are off or no managed
// addons are installed (Settings > Addons still refreshes on demand). The 3 hours start before the updates, so
// one that takes the app down with it isn't tried again at every start; a game picked meanwhile, or automatic
// updates turned off, takes them back, and the next check does what's left.
void sp_addons_background(NSArray<NSString *> *flavors) {
    BOOL automatic = sp_addons_auto();
    NSMutableArray *games = [NSMutableArray array];
    for (NSString *f in flavors)
        if (record_read(record_path(f)).count) [games addObject:f];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDate *last = [defaults objectForKey:@"sp_addons_checked"];
    NSTimeInterval age = [last isKindOfClass:NSDate.class] ? -last.timeIntervalSinceNow : -1;
    BOOL shouldCheck = automatic && games.count && !(age >= 0 && age < 3 * 3600);
    dispatch_async(addons_queue(), ^{
        SPAddonsRecoverResult rec = recover_staging_status(staging_path());
        if (rec == SPAddonsRecoverDeferred) {
            say(@"staging recovery deferred: a game started");
            return;
        }
        if (rec == SPAddonsRecoverFailed) {
            say(@"staging recovery left backups behind; automatic updates paused until recovery succeeds");
            return;
        }
        if (!shouldCheck || !sp_addons_auto()) return;
        SPAddonsFetch fetch = remember_json(background_fetch());
        NSString *problem = nil;
        NSDictionary *catalog = refresh_catalog(fetch, &problem);
        if (!catalog) { say([@"check: " stringByAppendingString:problem]); return; }
        say([NSString stringWithFormat:@"check: catalog of %@, %lu addons; %lu games with addons Slashplayed installed",
                                       catalog[@"generated"], (unsigned long)[catalog[@"addons"] count], (unsigned long)games.count]);
        [defaults setObject:NSDate.date forKey:@"sp_addons_checked"];
        BOOL (^stopped)(void) = ^BOOL {
            if (!is_held() && sp_addons_auto()) return NO;
            [defaults removeObjectForKey:@"sp_addons_checked"];
            say(is_held() ? @"check: stopped, a game started" : @"check: stopped, automatic updates were turned off");
            return YES;
        };
        if (stopped()) return;
        NSMutableDictionary<NSString *, NSString *> *records = [NSMutableDictionary dictionary];
        for (NSString *flavor in games) records[flavor] = record_path(flavor);
        say([@"github: " stringByAppendingString:check_records(records, github_redirect(YES), fetch, NULL)]);
        for (NSString *flavor in games) {
            if (stopped()) return;
            NSMutableArray *problems = [NSMutableArray array];
            NSArray *pending = updates_for(flavor, catalog, game_path(flavor), record_path(flavor), fetch, nil, YES, problems);
            for (NSString *p in problems) say([NSString stringWithFormat:@"%@: %@", flavor, p]);
            say([NSString stringWithFormat:@"%@: %lu with updates", flavor, (unsigned long)pending.count]);
            for (NSDictionary *e in pending) {
                if (stopped()) return;
                @autoreleasepool {
                    NSString *why = nil;
                    NSString *line = addons_install(e, flavor, catalog, game_path(flavor), record_path(flavor), staging_path(), fetch,
                                                    ^BOOL { return sp_addons_auto(); }, &why);
                    say([NSString stringWithFormat:@"%@: %@", flavor, line ?: why]);
                }
            }
        }
        stopped();
    });
}

void sp_addons_hold(void) {
    // All in-flight requests from the addons queue stop when the game starts.
    [bg_session_lock() lock];
    bg_cancelled = YES;
    NSSet *active = [bg_sessions copy];
    [bg_sessions removeAllObjects];
    [bg_session_lock() unlock];
    for (NSURLSession *session in active) [session invalidateAndCancel];

    [swap_lock() lock];
    if (!held) {
        if (!recover_staging_locked(staging_path(), nil, nil, nil, YES))
            say(@"staging recovery left backups behind before game launch");
        held = YES;
    }
    [swap_lock() unlock];
}
