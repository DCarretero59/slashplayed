// The CDN indexes a build needs, fetched before the client starts. From an empty store the client fetches about
// 1,500 of them (158 MB) before it asks for any content, and took 30 s to have them all in place on an iPhone. They're small
// (0.1 MB), so how many are asked for at once decides the pace: on a Mac, all of them took 26 to 38 s one at a
// time, and 2.4 s sixteen at a time, on one HTTP/2 connection (docs/research.md, "Fetching the CDN indexes").
// So the launcher fetches them while the person signs in and the helper attaches, and waits a few seconds at most
// for the rest.
//
// An index is named by its content (sp_index_whole), so a wrong or cut short one is never put in the store: each is
// checked in memory, written to a folder of ours, flushed, and renamed into Data/indices/, never over a file
// that's there. All of it ends before any of the client's code runs, so no file of the client's is touched while it
// has it open. Whatever goes wrong (no network, cellular, a full disk, a server without the file), it gives up with
// a line in the log and the client fetches what's missing, as it did before this.
#import "spindexes.h"
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

// Requests at a time. HTTP/2 puts them all on one connection; a server with only HTTP/1.1 gets max_connections.
static const NSUInteger at_once = 16, max_connections = 6;
// Indexes given up on before the whole fetch is: about one round of requests, so offline ends it at once.
static const NSUInteger max_failed = 16;
// The most of an answer taken. The biggest index is 0.9 MB.
static const int64_t max_index = 32 << 20;

static double uptime(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // MD5 is what the CDN's names are
static BOOL md5_starts(const uint8_t *p, NSUInteger n, const uint8_t *want, NSUInteger length) {
    uint8_t out[CC_MD5_DIGEST_LENGTH];
    CC_MD5(p, (CC_LONG)n, out);
    return !memcmp(out, want, length);
}
#pragma clang diagnostic pop

static void key_bytes(NSString *key, uint8_t out[CC_MD5_DIGEST_LENGTH]) {
    for (NSUInteger i = 0; i < CC_MD5_DIGEST_LENGTH; i++)
        out[i] = (uint8_t)strtoul([key substringWithRange:NSMakeRange(i * 2, 2)].UTF8String, NULL, 16);
}

BOOL sp_index_whole(NSData *d, NSString *key) {
    static const NSUInteger footer = 28;
    if (d.length <= footer || d.length > (NSUInteger)max_index || !sp_cdn_is_key(key)) return NO;
    uint8_t name[CC_MD5_DIGEST_LENGTH];
    key_bytes(key, name);
    // Blocks, then the table of contents (each block's last key, then each block's hash), then the footer: the
    // table's hash, a version, two zeros, the block size in KB, the sizes of an offset, a size, and a key, the
    // length of these hashes, the number of entries, and the footer's own hash.
    const uint8_t *p = d.bytes;
    NSUInteger f = d.length - footer, block = p[f + 11] * 1024u, keyLen = p[f + 14], hashLen = p[f + 15];
    if (!md5_starts(p + f, footer, name, sizeof name)) return NO;
    if (!block || hashLen != 8 || f % (block + keyLen + hashLen)) return NO;
    NSUInteger n = f / (block + keyLen + hashLen);
    const uint8_t *toc = p + n * block, *hashes = toc + n * keyLen;
    if (!md5_starts(toc, f - n * block, p + f, hashLen)) return NO;
    for (NSUInteger i = 0; i < n; i++)
        if (!md5_starts(p + i * block, block, hashes + i * hashLen, hashLen)) return NO;
    return YES;
}

NSArray<NSString *> *sp_index_paths(NSString *config) {
    NSMutableOrderedSet<NSString *> *out = [NSMutableOrderedSet orderedSet];
    NSArray<NSString *> *lines = [config componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSArray<NSString *> *kind in @[@[@"archives", @"data"], @[@"file-index", @"data"], @[@"patch-archives", @"patch"],
                                        @[@"patch-file-index", @"patch"]]) {
        NSString *start = [kind[0] stringByAppendingString:@" = "];
        for (NSString *line in lines) {
            if (![line hasPrefix:start]) continue;
            for (NSString *key in [[line substringFromIndex:start.length] componentsSeparatedByString:@" "])
                if (sp_cdn_is_key(key)) [out addObject:[sp_cdn_path(kind[1], key) stringByAppendingString:@".index"]];
        }
    }
    return out.array;
}

NSURLSessionConfiguration *sp_index_session_config(void) {
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.allowsExpensiveNetworkAccess = NO;     // cellular, or a hotspot
    c.allowsConstrainedNetworkAccess = NO;   // Low Data Mode
    c.waitsForConnectivity = NO;
    c.timeoutIntervalForRequest = 10;        // without data
    c.timeoutIntervalForResource = 60;
    c.HTTPMaximumConnectionsPerHost = (NSInteger)max_connections;
    c.URLCache = nil;
    return c;
}

SPFetch sp_index_session(void (^__strong *cancel)(void)) {
    NSURLSession *session = [NSURLSession sessionWithConfiguration:sp_index_session_config()];
    NSObject *lock = [NSObject new];
    __block BOOL over = NO;
    *cancel = ^{
        @synchronized (lock) {
            over = YES;
            [session invalidateAndCancel];
        }
    };
    return ^NSData *(NSURL *url, NSRange range, NSString **problem) {
        (void)range;  // an index is always asked for whole
        __block NSData *body = nil;
        __block NSString *why = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        NSURLSessionDataTask *task = nil;
        @synchronized (lock) {  // a session that's been invalidated throws when it's asked for a task
            if (!over)
                task = [session dataTaskWithURL:url completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                    NSInteger status = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
                    if (e) why = [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code];
                    else if (status == 404) why = SPCDNNotFound;
                    else if (status != 200) why = [NSString stringWithFormat:@"HTTP %ld", (long)status];
                    else body = d;
                    dispatch_semaphore_signal(done);
                }];
            [task resume];
        }
        if (!task) {
            *problem = @"stopped";
            return nil;
        }
        while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10)))
            if (task.countOfBytesReceived > max_index) [task cancel];
        if (!body) *problem = why ?: @"no answer";
        return body;
    };
}

@implementation SPIndexFetch {
    NSString *_data, *_scratch, *_cdnConfig;
    NSArray<NSURL *> *_servers;
    SPFetch _fetch;
    void (^_cancel)(void);
    void (^_log)(NSString *);
    // All below under @synchronized (self).
    NSArray<NSString *> *_paths;  // the missing ones, in the order they're asked for
    NSUInteger _next, _failed, _workers, _missing, _placed;
    unsigned long long _bytes;
    NSString *_why;  // the first problem
    BOOL _stopped, _finished;
    double _began, _ended, _latest;  // when it started, ended, and last put an index in place
}

- (instancetype)initWithData:(NSString *)data scratch:(NSString *)scratch servers:(NSArray<NSURL *> *)servers
                   cdnConfig:(NSString *)cdnConfig fetch:(SPFetch)fetch cancel:(void (^)(void))cancel
                         log:(void (^)(NSString *))log {
    if (!(self = [super init])) return nil;
    _data = [data copy];
    _scratch = [scratch copy];
    _servers = [servers copy];
    _cdnConfig = [cdnConfig copy];
    _fetch = [fetch copy];
    _cancel = [cancel copy];
    _log = [log copy];
    _reserve = 2000000000;
    _retryAfter = 1;
    _freeBytes = ^uint64_t {
        struct statfs s;
        return statfs(data.fileSystemRepresentation, &s) ? 0 : (uint64_t)s.f_bavail * s.f_bsize;
    };
    return self;
}

- (BOOL)finished { @synchronized (self) { return _finished; } }
- (NSUInteger)missing { @synchronized (self) { return _missing; } }
- (NSUInteger)placed { @synchronized (self) { return _placed; } }
- (BOOL)stopped { @synchronized (self) { return _stopped; } }

- (void)say:(NSString *)line {
    if (_log) _log([@"indexes: " stringByAppendingString:line]);
}

// No more is asked for or put in place. The first reason is the one the log gives.
- (void)giveUp:(NSString *)why {
    @synchronized (self) {
        if (_stopped || _finished) return;
        _stopped = YES;
        if (!_why) _why = why;
    }
}

- (void)start {
    _began = _latest = uptime();
    NSThread *t = [[NSThread alloc] initWithBlock:^{ @autoreleasepool { [self run]; } }];
    t.qualityOfService = NSQualityOfServiceUserInitiated;
    t.name = @"sp.indexes";
    [t start];
}

- (void)run {
    // One fetch at a time: a second copy of the app leaves it to the first. The lock goes with its process, so a
    // killed one never keeps it.
    [NSFileManager.defaultManager createDirectoryAtPath:_scratch withIntermediateDirectories:YES attributes:nil error:nil];
    int lock = open([_scratch stringByAppendingPathComponent:@"lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0644);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB)) {
        [self giveUp:lock < 0 ? [NSString stringWithFormat:@"no lock (errno %d)", errno] : @"another fetch is running"];
    } else {
        // What a killed one left. Only this fetch's own names, under its lock.
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:_scratch error:nil])
            if ([name hasSuffix:@".part"]) unlink([_scratch stringByAppendingPathComponent:name].fileSystemRepresentation);
        if ([self plan]) [self work];
    }
    if (lock >= 0) close(lock);
    if (_cancel) _cancel();  // the session is done with
    NSString *line;
    @synchronized (self) {
        _finished = YES;
        _ended = uptime();
        _paths = nil;
        line = !_missing && !_why ? nil
             : [NSString stringWithFormat:@"%lu of %lu missing put in place (%.1f MB) in %.1f s%@", (unsigned long)_placed,
                                          (unsigned long)_missing, _bytes / 1e6, _ended - _began,
                                          !_why ? @"" : [NSString stringWithFormat:@"%@: %@", _stopped ? @"; the game fetches the rest" : @"; not all", _why]];
    }
    if (line) [self say:line];
}

// The CDN config's text: the game data's own (an Update or an install put it there), else fetched. A fetched one
// stays out of the game data, since this write isn't one the stop holds back; the client fetches its own.
- (NSString *)config {
    if (!sp_cdn_is_key(_cdnConfig)) {
        [self giveUp:@"the build's row has no CDN config"];
        return nil;
    }
    NSString *path = sp_cdn_path(@"config", _cdnConfig), *problem = nil;
    uint8_t name[CC_MD5_DIGEST_LENGTH];
    key_bytes(_cdnConfig, name);
    NSData *d = [NSData dataWithContentsOfFile:[_data stringByAppendingPathComponent:path]];
    if (!d || !md5_starts(d.bytes, d.length, name, sizeof name)) {
        unsigned long long fetched = 0;
        if (!sp_cdn_store_config(_servers, _cdnConfig, _fetch, _scratch, &fetched, &problem)) {
            [self giveUp:problem];
            return nil;
        }
        d = [NSData dataWithContentsOfFile:[_scratch stringByAppendingPathComponent:path]];
        [NSFileManager.defaultManager removeItemAtPath:[_scratch stringByAppendingPathComponent:@"config"] error:nil];
    }
    NSString *text = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    if (!text) [self giveUp:@"the CDN config can't be read"];
    return text;
}

// The indexes the config names and the store lacks. NO when there's nothing to fetch.
- (BOOL)plan {
    NSString *config = [self config];
    if (!config) return NO;
    NSString *indices = [_data stringByAppendingPathComponent:@"indices"];
    NSError *e = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:indices withIntermediateDirectories:YES attributes:nil error:&e]) {
        [self giveUp:[NSString stringWithFormat:@"no Data/indices (%@ %ld)", e.domain, (long)e.code]];
        return NO;
    }
    // One listing, not 1,500 looks. A file that's there is the client's or the Mac's, whatever is in it: left alone.
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:indices error:&e];
    if (!names) {
        [self giveUp:[NSString stringWithFormat:@"Data/indices can't be read (%@ %ld)", e.domain, (long)e.code]];
        return NO;
    }
    NSSet<NSString *> *there = [NSSet setWithArray:names];
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    for (NSString *path in sp_index_paths(config))
        if (![there containsObject:path.lastPathComponent]) [missing addObject:path];
    @synchronized (self) {
        _paths = missing;
        _missing = missing.count;
    }
    if (missing.count) [self say:[NSString stringWithFormat:@"%lu missing, fetching them", (unsigned long)missing.count]];
    return missing.count > 0;
}

- (void)work {
    dispatch_group_t all = dispatch_group_create();
    for (NSUInteger i = 0; i < MIN(at_once, self.missing); i++) {
        dispatch_group_enter(all);
        NSThread *t = [[NSThread alloc] initWithBlock:^{
            for (NSString *path; (path = [self take]);) @autoreleasepool { [self get:path]; }
            dispatch_group_leave(all);
        }];
        t.qualityOfService = NSQualityOfServiceUserInitiated;
        t.name = @"sp.indexes";
        [t start];
    }
    dispatch_group_wait(all, DISPATCH_TIME_FOREVER);  // the session's timeouts, or the stop, end it
}

- (NSString *)take {
    @synchronized (self) { return _stopped || _next >= _paths.count ? nil : _paths[_next++]; }
}

- (void)get:(NSString *)path {
    NSString *key = path.lastPathComponent.stringByDeletingPathExtension, *why = nil;
    // Twice over the servers: requests under way when iOS suspends the app (a person off to their password manager)
    // all die, and the network is there again when it comes back.
    for (int attempt = 0; attempt < 2; attempt++) {
        for (double until = uptime() + _retryAfter; attempt && uptime() < until && !self.stopped;) usleep(20000);
        BOOL gone = YES;  // every server says it has no such file
        for (NSURL *server in _servers) {
            if (self.stopped) return;
            NSString *problem = nil;
            NSData *d = _fetch([server URLByAppendingPathComponent:path], NSMakeRange(0, 0), &problem);
            if (d && sp_index_whole(d, key)) {
                [self place:d key:key];
                return;
            }
            if (d) problem = @"an index doesn't match its name";
            if (![problem isEqual:SPCDNNotFound]) gone = NO;
            why = problem ?: @"no answer";
        }
        if (gone) break;
    }
    @synchronized (self) {
        if (_stopped) return;
        if (!_why) _why = why ?: @"no CDN server";
        if (++_failed >= MIN(max_failed, _missing)) _stopped = YES;
    }
}

// A checked index into Data/indices/. A disk that refuses it, or has little room left, ends the fetch.
- (void)place:(NSData *)d key:(NSString *)key {
    if (_freeBytes() < _reserve + d.length) return [self giveUp:@"the disk is nearly full"];
    char part[PATH_MAX];
    if (![[_scratch stringByAppendingPathComponent:[key stringByAppendingString:@".XXXXXX.part"]] getFileSystemRepresentation:part
                                                                                                                 maxLength:sizeof part])
        return [self giveUp:@"the path is too long"];
    int fd = mkostemps(part, 5, O_CLOEXEC);
    if (fd < 0) return [self giveUp:[NSString stringWithFormat:@"couldn't write (errno %d)", errno]];
    fchmod(fd, 0644);  // as the client's own, not mkostemps's 0600
    const uint8_t *p = d.bytes;
    NSUInteger left = d.length;
    int err = 0;
    while (left && !err) {
        ssize_t n = write(fd, p, left);
        if (n > 0) p += n, left -= (NSUInteger)n;
        else if (!n || errno != EINTR) err = n ? errno : ENOSPC;
    }
    // Its bytes on disk before its name, so a power cut can't leave the name on a file with holes.
    if (!err && fcntl(fd, F_BARRIERFSYNC) && fsync(fd)) err = errno;
    if (close(fd) && !err) err = errno;
    NSString *to = [_data stringByAppendingPathComponent:[NSString stringWithFormat:@"indices/%@.index", key]];
    // Under the lock, so none is put there once the stop has returned.
    @synchronized (self) {
        if (!err && !_stopped) {
            if (!renamex_np(part, to.fileSystemRepresentation, RENAME_EXCL)) {
                _placed++;
                _bytes += d.length;
                _latest = uptime();
                return;
            }
            if (errno != EEXIST) err = errno;  // else someone put it there meanwhile, and theirs stays
        }
    }
    unlink(part);
    if (err) [self giveUp:[NSString stringWithFormat:@"couldn't write (errno %d)", err]];
}

- (void)finishWithin:(double)limit stall:(double)stall pump:(void (^)(double))pump {
    double t = uptime();
    BOOL waited = NO;
    for (;;) {
        double now = uptime(), latest;
        @synchronized (self) {
            if (_finished) break;
            latest = MAX(_latest, t);
        }
        if (now - t >= limit) {
            [self giveUp:[NSString stringWithFormat:@"stopped after a %.0f s wait", limit]];
            break;
        }
        if (now - latest >= stall) {
            [self giveUp:[NSString stringWithFormat:@"stopped with nothing new in %.0f s", stall]];
            break;
        }
        waited = YES;
        pump(0.05);
    }
    if (!self.finished) {
        // Nothing is put in place from here on (place:). The threads end once their requests do: a moment more, so
        // their memory is back before the client asks for its own.
        if (_cancel) _cancel();
        for (double until = uptime() + 1; !self.finished && uptime() < until;) pump(0.02);
    }
    if (waited) [self say:[NSString stringWithFormat:@"the start waited %.1f s for them", uptime() - t]];
}
@end
