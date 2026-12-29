// The CDN indexes a build needs, fetched before the client starts (spindexes.m). The client fetches the ones
// its store lacks itself, so everything here may fail, or stop halfway: the client then goes on as it always did.
// Foundation only, tested on the Mac in the companion's IndexFetchTests.
#import <Foundation/Foundation.h>
#import "spcdn.h"

NS_ASSUME_NONNULL_BEGIN

// Whether `d` is all of the index `key` names and nothing else: the key is the MD5 of its footer, which has the
// hash of its table of contents, which has each block's.
BOOL sp_index_whole(NSData *d, NSString *key);

// What a CDN config's text names, as the CDN has them (data/ab/cd/<key>.index, patch/ab/cd/<key>.index), the
// archives' first. Not the two groups' indexes: those aren't on the CDN, the client makes them from these.
NSArray<NSString *> *sp_index_paths(NSString *config);

// The device's request, which refuses cellular, a hotspot, and Low Data Mode. *cancel ends those under way
// and refuses any after.
SPFetch sp_index_session(void (^_Nullable __strong *_Nonnull cancel)(void));
NSURLSessionConfiguration *sp_index_session_config(void);  // its settings, for the tests

@interface SPIndexFetch : NSObject
// `data`: the game's Data/. `scratch`: a folder of this fetch's own on the same volume, for files not checked yet.
// `servers` and `cdnConfig`: the build's row's. `cancel`: ends `fetch`'s requests (sp_index_session's).
- (instancetype)initWithData:(NSString *)data scratch:(NSString *)scratch servers:(NSArray<NSURL *> *)servers
                   cdnConfig:(NSString *)cdnConfig fetch:(SPFetch)fetch cancel:(void (^_Nullable)(void))cancel
                         log:(void (^_Nullable)(NSString *line))log;
@property (nonatomic) uint64_t reserve;                    // the space always left on the disk (2 GB)
@property (nonatomic, copy) uint64_t (^freeBytes)(void);   // the disk's, outright (statfs)
@property (nonatomic) double retryAfter;                   // seconds before an index's second try (1)
@property (readonly) BOOL finished;                        // nothing more is coming, whatever came of it
@property (readonly) NSUInteger missing, placed;           // indexes the store lacked, and those put there

// On threads of its own: returns at once. Once per object.
- (void)start;
// Waits, calling `pump`, until it's finished, `limit` seconds, or `stall` seconds with nothing new; then stops
// it. Nothing is written once this returns, so the client can start.
- (void)finishWithin:(double)limit stall:(double)stall pump:(void (^)(double seconds))pump;
@end

NS_ASSUME_NONNULL_END
