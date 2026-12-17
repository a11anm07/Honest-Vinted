// Tweak.m
//
// Installs an NSURLProtocol in every URLSession the app creates. Matching GET
// requests to Vinted API hosts are re-issued on a private session; JSON responses
// are passed through HVRewriter before being handed back to the app.
//
// Only the ObjC runtime is used (no Substrate / ElleKit dependency), so the
// dylib works with any injector: Sideloadly, Feather, eSign, TrollFools, or
// a jailbreak tweak loader.
//
// Turn it off without removing it:
//   defaults write lt.manodrabuziai.fr HonestVintedDisabled -bool YES
// (or set that NSUserDefaults key from any in-app settings tool).

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <os/log.h>
#import "HVRewriter.h"
#import "HVDiagnostics.h"
#import "HVBlocker.h"
#import "HVQRCache.h"

static NSString *const kHVHandledKey = @"HonestVintedHandled";
static __thread BOOL gHVBuildingInnerConfig = NO; // per-thread: only our own inner session skips injection

static os_log_t HVLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.honestvinted", "tweak"); });
    return log;
}

static BOOL HVDisabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"HonestVintedDisabled"];
}

static NSString *HVBlockedCategory(NSURL *url) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    return HVBlockCategory(url, [u boolForKey:@"HonestVintedAllowAds"], [u boolForKey:@"HonestVintedAllowTrackers"]);
}

static BOOL HVShowPromoted(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"HonestVintedShowPromoted"];
}

static BOOL HVQRCacheEnabled(void) {
    return ![[NSUserDefaults standardUserDefaults] boolForKey:@"HonestVintedNoQRCache"];
}

static NSURL *HVQRCacheDirectoryURL(void) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"HonestVinted-qr-cache" isDirectory:YES];
}

static dispatch_queue_t HVQRCacheDispatchQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("honestvinted.qrcache.lookup", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

/// Forgets every cached pickup / drop-off QR code (memory and disk). Used by the menu.
void HVClearQRCache(void) {
    [[HVQRCache shared] clearCache];
}

/// Feeds where promoted cards are dropped. Never favourites or a member's wardrobe.
static BOOL HVPathDropsPromoted(NSString *path) {
    path = path.lowercaseString;
    if ([path containsString:@"favourite"] || [path containsString:@"wardrobe"] || [path containsString:@"/users/"]) return NO;
    return [path containsString:@"homepage"] || [path containsString:@"catalog"] || [path containsString:@"search"] ||
           [path containsString:@"feed"];
}

/// The app's translations download (localisation-assets.vinted.com/bundles/ios/<lang>.json).
static BOOL HVIsTranslationsRequest(NSURL *url) {
    return [url.host.lowercaseString hasPrefix:@"localisation-assets.vinted."] &&
           [url.path.lowercaseString hasSuffix:@".json"];
}

static BOOL HVIsVintedAPIHost(NSString *host) {
    host = host.lowercaseString;
    if (![host containsString:@"vinted"]) return NO;
    // Image / static CDNs (images1.vinted.net, marketplace-web-assets.vinted.com …)
    if ([host hasSuffix:@"vinted.net"]) return NO;
    if ([host containsString:@"assets"] || [host containsString:@"static"] || [host containsString:@"images"]) return NO;
    return YES;
}

static BOOL HVPathLooksRelevant(NSString *path) {
    path = path.lowercaseString;
    static NSArray<NSString *> *skip;
    static NSArray<NSString *> *want;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        skip = @[@".jpg", @".jpeg", @".png", @".webp", @".gif", @".mp4", @"/photos", @"/upload",
                 @"/conversations", @"/msg_threads", @"/transactions", @"/checkout", @"/purchases",
                 @"/payments", @"/wallet", @"/oauth", @"/token", @"/escrow", @"/svc-navigation"];
        want = @[@"catalog", @"homepage", @"feed", @"items", @"wardrobe", @"favourite",
                 @"promoted_closets", @"closet", @"search", @"vertical", @"block", @"recommend"];
    });
    for (NSString *s in skip) if ([path containsString:s]) return NO;
    for (NSString *s in want) if ([path containsString:s]) return YES;
    return NO;
}

/// HTTPAdditionalHeaders of the session that owns `task` (e.g. auth / UA headers
/// configured on the app's URLSessionConfiguration). Best effort, private KVC.
static NSDictionary *HVAdditionalHeadersForTask(NSURLSessionTask *task) {
    if (!task) return nil;
    @try {
        id session = [task valueForKey:@"session"];
        if ([session isKindOfClass:[NSURLSession class]]) {
            return ((NSURLSession *)session).configuration.HTTPAdditionalHeaders;
        }
    } @catch (__unused NSException *e) {
    }
    return nil;
}

#pragma mark - Protocol

@interface HVLookupBatch : NSObject
@property (atomic, assign) BOOL cancelled;
@end
@implementation HVLookupBatch
@end

@interface HVQueuedLookup : NSObject
@property (nonatomic, copy) NSString *itemId;
@property (nonatomic, strong) NSDictionary *item;
@property (atomic, strong) NSURLRequest *original;
@property (nonatomic, strong) NSMutableArray<HVLookupBatch *> *batches;
@property (nonatomic, strong) NSMutableArray<dispatch_block_t> *waiters;
@end
@implementation HVQueuedLookup
@end

@interface HVURLProtocol : NSURLProtocol
@property (atomic, strong) NSURLSessionDataTask *innerTask;
@property (atomic, strong) HVLookupBatch *lookupBatch;
@property (nonatomic, strong) NSThread *clientThread;
@property (nonatomic, copy) NSArray<NSString *> *clientModes;
@property (atomic, assign) BOOL stopped;
@end

@implementation HVURLProtocol

+ (NSURLSession *)innerSession {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.URLCache = nil;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        gHVBuildingInnerConfig = YES; // our sessionWithConfiguration: hook leaves this one alone
        session = [NSURLSession sessionWithConfiguration:cfg];
        gHVBuildingInnerConfig = NO;
    });
    return session;
}

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if ([NSURLProtocol propertyForKey:kHVHandledKey inRequest:request]) return NO;
    NSURL *url = request.URL;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"https"] && ![scheme isEqualToString:@"http"]) return NO;
    NSString *blocked = HVBlockedCategory(url);
    if (blocked) {
        HVDiagCount([NSString stringWithFormat:@"blocked %@s", blocked], url.host ?: @"?");
        return YES;   // startLoading fails it at once
    }
    NSString *method = request.HTTPMethod ?: @"GET";
    if (HVQRCacheEnabled()) {
        if (![method isEqualToString:@"GET"]) {
            [[HVQRCache shared] invalidateForMutationRequest:request];
        } else if ([HVQRCache apiCacheKeyForURL:url] != nil) {
            HVDiagSawRequest(request, YES, @"qr-api");
            return YES;
        } else if ([[HVQRCache shared] isTrackedImageURL:url]) {
            HVDiagSawRequest(request, YES, @"qr-image");
            return YES;
        }
    }
    if (HVIsTranslationsRequest(url) && [method isEqualToString:@"GET"]) {
        HVDiagSawRequest(request, YES, @"");
        return YES;
    }
    NSString *reason = nil;
    if (!HVIsVintedAPIHost(url.host ?: @"")) reason = @"host";
    else if (![method isEqualToString:@"GET"]) reason = @"method";
    else if (!HVPathLooksRelevant(url.path ?: @"")) reason = @"path";
    else if (HVDisabled() && HVShowPromoted()) reason = @"disabled";
    HVDiagSawRequest(request, reason == nil, reason);
    return reason == nil;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

#pragma mark Postage lookup for listings the feed sent without it
//
// Primary: the call the app itself makes on the item page (seen on device):
//   GET https://api.edge.vinted.com/pricing/public/api/v1/items/{id}/services
// Backup:  POST /pricing/public/api/v1/order/services
//          {"item_ids":[id],"services":["all"],"order_value":{amount,currency_code}}
//          (order_value is required: "at least one of order value or seller order value must be provided").

static NSString *gHVPricingHost = @"api.edge.vinted.com";
static NSDate *gHVFallbackBlockedUntil;
static NSUInteger gHVRateLimitStreak;
static NSUInteger gHVBlockStreak;
static NSUInteger gHVFallbackConsecutiveFailures;
static NSUInteger gHVSuccessesSinceThrottle;
static NSString *gHVBlockedAuthHeader;
static NSUInteger gHVItemServicesFailures;
static NSUInteger gHVItemServicesSuccesses;
static NSMutableDictionary<NSString *, NSDate *> *gHVNoPostageUntil;
static NSMutableDictionary<NSString *, HVQueuedLookup *> *gHVInFlightWaiters;
static NSLock *gHVFallbackLock;
static NSUInteger gHVInFlight;
static BOOL gHVDrainScheduled;
static NSMutableArray<HVQueuedLookup *> *gHVQueue;
static const NSUInteger kHVDefaultMaxInFlight = 4;
static const NSUInteger kHVThrottledMaxInFlight = 2;
static const NSTimeInterval kHVBaseSpacing = 0.06;
static const NSTimeInterval kHVMaxSpacing = 0.45;
static NSUInteger gHVMaxInFlight = 4;
static NSTimeInterval gHVMinSpacing = 0.06;
static NSDate *gHVLastLaunch;
static const NSUInteger kHVMaxLookupsPerResponse = 150;
static const double kHVLookupBudget = 6.0;   // seconds a response waits for postage

+ (NSURLSession *)fallbackSession {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.URLCache = nil;
        cfg.timeoutIntervalForRequest = 4;
        gHVBuildingInnerConfig = YES;
        session = [NSURLSession sessionWithConfiguration:cfg];
        gHVBuildingInnerConfig = NO;
    });
    return session;
}

static NSURL *HVShippingCacheURL(void) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"HonestVinted-postage.plist"];
}

/// Writes the postage cache at most every 10 s.
static void HVSaveShippingCacheSoon(void) {
    static dispatch_queue_t queue;
    static BOOL pending;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("honestvinted.cache", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(queue, ^{
        if (pending) return;
        pending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), queue, ^{
            pending = NO;
            [[HVRewriter shared] saveShippingCacheToURL:HVShippingCacheURL()];
        });
    });
}

static void HVFallbackSetup(void);

/// Forgets every looked-up postage price (memory and disk). Used by the menu.
void HVClearPostageCache(void) {
    HVFallbackSetup();
    [[HVRewriter shared] clearShippingCache];
    [gHVFallbackLock lock];
    [gHVNoPostageUntil removeAllObjects];
    gHVFallbackBlockedUntil = nil;
    gHVRateLimitStreak = 0;
    gHVBlockStreak = 0;
    gHVFallbackConsecutiveFailures = 0;
    gHVSuccessesSinceThrottle = 0;
    gHVMaxInFlight = kHVDefaultMaxInFlight;
    gHVMinSpacing = kHVBaseSpacing;
    gHVBlockedAuthHeader = nil;
    gHVItemServicesFailures = 0;
    gHVItemServicesSuccesses = 0;
    [gHVFallbackLock unlock];
    [[NSFileManager defaultManager] removeItemAtURL:HVShippingCacheURL() error:nil];
}

static void HVFallbackSetup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gHVNoPostageUntil = [NSMutableDictionary new];
        gHVInFlightWaiters = [NSMutableDictionary new];
        gHVFallbackLock = [NSLock new];
        gHVQueue = [NSMutableArray new];
    });
}

static BOOL HVFallbackAllowedForRequest(NSURLRequest *request) {
    HVFallbackSetup();
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"HonestVintedNoLookup"]) return NO;
    NSString *auth = [request valueForHTTPHeaderField:@"Authorization"];
    [gHVFallbackLock lock];
    if (gHVBlockedAuthHeader.length && auth.length && ![auth isEqualToString:gHVBlockedAuthHeader]) {
        gHVFallbackBlockedUntil = nil;
        gHVBlockStreak = 0;
        gHVBlockedAuthHeader = nil;
    }
    BOOL ok = !(gHVFallbackBlockedUntil && gHVFallbackBlockedUntil.timeIntervalSinceNow > 0);
    [gHVFallbackLock unlock];
    return ok;
}

static void HVLookupItem(NSDictionary *item, NSURLRequest *original, void (^done)(void));
static void HVDrainQueue(void);

static BOOL HVHasActiveBatch(HVQueuedLookup *q) {
    for (HVLookupBatch *b in q.batches) {
        if (!b.cancelled) return YES;
    }
    return NO;
}

static void HVCompleteQueuedLookup(HVQueuedLookup *q) {
    NSArray<dispatch_block_t> *waiters = nil;
    [gHVFallbackLock lock];
    if (gHVInFlightWaiters[q.itemId] == q) [gHVInFlightWaiters removeObjectForKey:q.itemId];
    waiters = [q.waiters copy];
    [q.waiters removeAllObjects];
    [gHVFallbackLock unlock];
    for (dispatch_block_t w in waiters) w();
}

/// Drains queued lookups up to gHVMaxInFlight, spaced by gHVMinSpacing.
/// Drops entries whose waiting batches all timed out or were cancelled, or while backed off.
static void HVDrainQueue(void) {
    HVFallbackSetup();
    NSMutableArray<HVQueuedLookup *> *toRun = [NSMutableArray new];
    NSMutableArray<HVQueuedLookup *> *toDrop = [NSMutableArray new];
    NSTimeInterval delay = 0;

    [gHVFallbackLock lock];
    BOOL allowed = ![[NSUserDefaults standardUserDefaults] boolForKey:@"HonestVintedNoLookup"] &&
                   !(gHVFallbackBlockedUntil && gHVFallbackBlockedUntil.timeIntervalSinceNow > 0);
    while (gHVQueue.count) {
        HVQueuedLookup *head = gHVQueue.firstObject;
        if (!allowed || !HVHasActiveBatch(head)) {
            [gHVQueue removeObjectAtIndex:0];
            [toDrop addObject:head];
            continue;
        }
        if (gHVInFlight >= gHVMaxInFlight) break;
        NSTimeInterval sinceLast = gHVLastLaunch ? -gHVLastLaunch.timeIntervalSinceNow : gHVMinSpacing;
        if (sinceLast < gHVMinSpacing) {
            delay = gHVMinSpacing - sinceLast;
            break;
        }
        [gHVQueue removeObjectAtIndex:0];
        gHVInFlight++;
        gHVLastLaunch = [NSDate date];
        [toRun addObject:head];
        if (gHVQueue.count && gHVInFlight < gHVMaxInFlight && gHVMinSpacing > 0) {
            delay = gHVMinSpacing;
            break;
        }
    }
    BOOL scheduleTimer = delay > 0 && !gHVDrainScheduled && gHVQueue.count > 0;
    if (scheduleTimer) gHVDrainScheduled = YES;
    [gHVFallbackLock unlock];

    for (HVQueuedLookup *q in toDrop) HVCompleteQueuedLookup(q);
    if (scheduleTimer) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [gHVFallbackLock lock];
            gHVDrainScheduled = NO;
            [gHVFallbackLock unlock];
            HVDrainQueue();
        });
    }
    for (HVQueuedLookup *q in toRun) {
        HVLookupItem(q.item, q.original, ^{
            HVCompleteQueuedLookup(q);
            [gHVFallbackLock lock];
            if (gHVInFlight) gHVInFlight--;
            [gHVFallbackLock unlock];
            HVDrainQueue();
        });
    }
}

static NSMutableURLRequest *HVPricingBaseRequest(NSURLRequest *original, NSString *path) {
    NSURLComponents *c = [NSURLComponents new];
    c.scheme = @"https";
    [gHVFallbackLock lock];
    c.host = gHVPricingHost;
    [gHVFallbackLock unlock];
    c.path = path;
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:c.URL];
    NSSet *drop = [NSSet setWithArray:@[@"content-length", @"content-type", @"if-none-match", @"if-modified-since",
                                        @"range", @"accept-encoding", @"accept", @"host"]];
    [original.allHTTPHeaderFields enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        if (![drop containsObject:k.lowercaseString]) [r setValue:v forHTTPHeaderField:k];
    }];
    [r setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [NSURLProtocol setProperty:@YES forKey:kHVHandledKey inRequest:r];
    return r;
}

static NSURLRequest *HVItemServicesRequest(NSURLRequest *original, NSString *itemId) {
    NSMutableURLRequest *r = HVPricingBaseRequest(original,
        [NSString stringWithFormat:@"/pricing/public/api/v1/items/%@/services", itemId]);
    r.HTTPMethod = @"GET";
    return r;
}

static NSURLRequest *HVOrderServicesRequest(NSURLRequest *original, NSDictionary *item) {
    NSMutableURLRequest *r = HVPricingBaseRequest(original, @"/pricing/public/api/v1/order/services");
    NSURLComponents *c = [NSURLComponents componentsWithURL:r.URL resolvingAgainstBaseURL:NO];
    c.queryItems = @[[NSURLQueryItem queryItemWithName:@"calculate-30days-lowest-price" value:@"false"]];
    r.URL = c.URL;
    r.HTTPMethod = @"POST";
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    id itemId = item[@"rawId"];
    if ([itemId isKindOfClass:[NSString class]]) {
        NSScanner *sc = [NSScanner scannerWithString:itemId];
        long long n = 0;
        if ([sc scanLongLong:&n] && sc.isAtEnd) itemId = @(n);
    }
    NSMutableDictionary *body = [@{@"item_ids": @[itemId], @"services": @[@"all"]} mutableCopy];
    if (item[@"orderValue"]) body[@"order_value"] = item[@"orderValue"];
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    return r;
}

typedef NS_ENUM(NSInteger, HVLookupResult) {
    HVLookupFound,         // 2xx with postage
    HVLookupNoPostage,     // 2xx without postage: the service works, the item has none
    HVLookupFailed,        // other non-2xx HTTP status
    HVLookupRateLimited,   // 429 Too Many Requests
    HVLookupAuthFailed,    // 401 Unauthorized
    HVLookupForbidden,     // 403 Forbidden
    HVLookupNetworkError,  // no answer (offline, timeout ...): says nothing about the endpoint
    HVLookupNotAttempted,  // no request could be made (no order value for the POST)
};

static NSTimeInterval HVRetryAfterSeconds(NSHTTPURLResponse *http) {
    NSString *raw = [http valueForHTTPHeaderField:@"Retry-After"];
    if (!raw.length) return 0;
    NSScanner *sc = [NSScanner scannerWithString:raw];
    double secs = 0;
    if ([sc scanDouble:&secs] && sc.isAtEnd && secs > 0) return MIN(60.0, MAX(2.0, secs));
    return 0;
}

/// One HTTP lookup; reports the outcome through `done`.
static void HVLookupOnce(NSURLRequest *request, NSString *label, NSString *itemId,
                         void (^done)(HVLookupResult, NSTimeInterval)) {
    HVDiagIncrement([label stringByAppendingString:@"Requests"]);
    [[[HVURLProtocol fallbackSession] dataTaskWithRequest:request
                                        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSInteger status = http ? http.statusCode : 0;
        if (error) {
            HVDiagCount([label stringByAppendingString:@"Errors"], error.localizedDescription ?: @"error");
            done(HVLookupNetworkError, 0);
            return;
        }
        HVDiagCount([label stringByAppendingString:@"HTTP"], [NSString stringWithFormat:@"%ld", (long)status]);
        NSString *text = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (status == 429) {
            HVDiagSetSample([NSString stringWithFormat:@"%@ response (429)", label], text ?: @"");
            done(HVLookupRateLimited, HVRetryAfterSeconds(http));
            return;
        }
        if (status == 401 || status == 403) {
            HVDiagSetSample([NSString stringWithFormat:@"%@ response (%ld)", label, (long)status], text ?: @"");
            done(status == 401 ? HVLookupAuthFailed : HVLookupForbidden, 0);
            return;
        }
        if (status < 200 || status >= 300) {
            HVDiagSetSample([NSString stringWithFormat:@"%@ response (%ld)", label, (long)status], text ?: @"");
            done(HVLookupFailed, 0);
            return;
        }
        id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        HVDiagSetSample([label stringByAppendingString:@" response (2xx)"],
                        json ? [HVRewriter skeletonOfJSON:json maxLength:4000] : (text ?: @""));
        BOOL found = json && [[HVRewriter shared] rememberPricingResponse:json forItem:itemId];
        HVDiagIncrement([label stringByAppendingString:(found ? @"WithPostage" : @"WithoutPostage")]);
        done(found ? HVLookupFound : HVLookupNoPostage, 0);
    }] resume];
}

/// Item-page call first; the order/services POST when that one is not usable.
static void HVLookupItem(NSDictionary *item, NSURLRequest *original, void (^done)(void)) {
    NSString *itemId = item[@"id"];
    void (^record)(HVLookupResult, NSTimeInterval) = ^(HVLookupResult r, NSTimeInterval retryAfter) {
        BOOL countedRateLimit = NO;
        [gHVFallbackLock lock];
        BOOL alreadyBlocked = gHVFallbackBlockedUntil && gHVFallbackBlockedUntil.timeIntervalSinceNow > 0;
        if (r == HVLookupFound || r == HVLookupNoPostage) {
            if (r == HVLookupNoPostage) gHVNoPostageUntil[itemId] = [NSDate date];
            gHVFallbackConsecutiveFailures = 0;
            gHVRateLimitStreak = 0;
            gHVBlockStreak = 0;
            gHVBlockedAuthHeader = nil;
            gHVSuccessesSinceThrottle++;
            if (gHVSuccessesSinceThrottle >= 20) {
                gHVSuccessesSinceThrottle = 0;
                if (gHVMaxInFlight < kHVDefaultMaxInFlight) gHVMaxInFlight++;
                if (gHVMinSpacing > kHVBaseSpacing) gHVMinSpacing = MAX(kHVBaseSpacing, gHVMinSpacing * 0.7);
            }
        } else if (r == HVLookupRateLimited) {
            // Rate limits are short sliding windows: back off briefly and slow down instead of locking out.
            if (!alreadyBlocked) {
                gHVRateLimitStreak++;
                NSUInteger shift = MIN(gHVRateLimitStreak - 1, (NSUInteger)4);
                NSTimeInterval backoff = MIN(60.0, 5.0 * (double)(1U << shift));
                if (retryAfter > backoff) backoff = retryAfter;
                gHVFallbackBlockedUntil = [NSDate dateWithTimeIntervalSinceNow:backoff];
                gHVMaxInFlight = kHVThrottledMaxInFlight;
                gHVMinSpacing = MIN(kHVMaxSpacing, gHVMinSpacing < 0.15 ? 0.18 : gHVMinSpacing * 1.5);
                gHVSuccessesSinceThrottle = 0;
                countedRateLimit = YES;
            } else if (retryAfter > 0) {
                NSDate *until = [NSDate dateWithTimeIntervalSinceNow:retryAfter];
                if ([until compare:gHVFallbackBlockedUntil] == NSOrderedDescending) gHVFallbackBlockedUntil = until;
            }
        } else if (r == HVLookupAuthFailed) {
            if (!alreadyBlocked) {
                gHVBlockStreak++;
                NSUInteger shift = MIN(gHVBlockStreak - 1, (NSUInteger)3);
                NSTimeInterval backoff = MIN(60.0, 10.0 * (double)(1U << shift));
                gHVFallbackBlockedUntil = [NSDate dateWithTimeIntervalSinceNow:backoff];
                gHVBlockedAuthHeader = [original valueForHTTPHeaderField:@"Authorization"];
            }
        } else if (r == HVLookupForbidden) {
            if (!alreadyBlocked) {
                gHVBlockStreak++;
                NSUInteger shift = MIN(gHVBlockStreak - 1, (NSUInteger)4);
                NSTimeInterval backoff = MIN(300.0, 15.0 * (double)(1U << shift));
                gHVFallbackBlockedUntil = [NSDate dateWithTimeIntervalSinceNow:backoff];
            }
        } else if (r == HVLookupFailed) {
            gHVFallbackConsecutiveFailures++;
            if (gHVFallbackConsecutiveFailures >= 6) {
                gHVFallbackConsecutiveFailures = 0;
                if (!alreadyBlocked) {
                    gHVBlockStreak++;
                    NSUInteger shift = MIN(gHVBlockStreak - 1, (NSUInteger)3);
                    NSTimeInterval backoff = MIN(300.0, 30.0 * (double)(1U << shift));
                    gHVFallbackBlockedUntil = [NSDate dateWithTimeIntervalSinceNow:backoff];
                }
            }
        }
        [gHVFallbackLock unlock];
        if (countedRateLimit) HVDiagIncrement(@"lookupRateLimitBackoffs");
        done();
    };
    // `unavailable`: what to report when the POST cannot be made for this item.
    void (^orderServices)(HVLookupResult) = ^(HVLookupResult unavailable) {
        if (!item[@"orderValue"]) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ record(unavailable, 0); });
            return;
        }
        HVLookupOnce(HVOrderServicesRequest(original, item), @"orderServices", itemId, record);
    };
    [gHVFallbackLock lock];
    BOOL itemServicesBroken = gHVItemServicesSuccesses == 0 && gHVItemServicesFailures >= 5;
    [gHVFallbackLock unlock];
    if (itemServicesBroken) { orderServices(HVLookupNotAttempted); return; }

    HVLookupOnce(HVItemServicesRequest(original, itemId), @"itemServices", itemId,
                 ^(HVLookupResult r, NSTimeInterval retryAfter) {
        [gHVFallbackLock lock];
        if (r == HVLookupFound || r == HVLookupNoPostage) gHVItemServicesSuccesses++;
        else if (r == HVLookupFailed) gHVItemServicesFailures++;   // an HTTP error answer, not a lost connection
        [gHVFallbackLock unlock];
        if (r == HVLookupFailed) orderServices(HVLookupFailed);
        else record(r, retryAfter);
    });
}

/// Looks up postage for `items` (at most kHVMaxLookupsPerResponse), then calls `done`
/// exactly once (after all lookups or after kHVLookupBudget, whichever is first).
/// Unstarted items for a timed-out or cancelled batch are dropped so newer pages aren't starved.
static void HVFetchShipping(NSArray<NSDictionary *> *items, NSURLRequest *original, HVLookupBatch *batch, void (^done)(void)) {
    HVFallbackSetup();
    NSTimeInterval maxAge = [HVRewriter shared].cacheMaxAge;
    NSDate *now = [NSDate date];
    NSString *auth = [original valueForHTTPHeaderField:@"Authorization"];
    dispatch_group_t group = dispatch_group_create();
    NSUInteger waited = 0;
    NSUInteger queued = 0;

    [gHVFallbackLock lock];
    if (gHVBlockedAuthHeader.length && auth.length && ![auth isEqualToString:gHVBlockedAuthHeader]) {
        gHVFallbackBlockedUntil = nil;
        gHVBlockStreak = 0;
        gHVBlockedAuthHeader = nil;
    }
    BOOL blocked = [[NSUserDefaults standardUserDefaults] boolForKey:@"HonestVintedNoLookup"] ||
                   (gHVFallbackBlockedUntil && gHVFallbackBlockedUntil.timeIntervalSinceNow > 0);
    if (gHVNoPostageUntil.count > 5000) {
        for (NSString *key in [gHVNoPostageUntil allKeys]) {
            if ([now timeIntervalSinceDate:gHVNoPostageUntil[key]] >= maxAge) [gHVNoPostageUntil removeObjectForKey:key];
        }
    }
    if (!blocked) {
        for (NSDictionary *item in items) {
            NSString *itemId = item[@"id"];
            if (!itemId.length) continue;
            NSDate *noPostage = gHVNoPostageUntil[itemId];
            if (noPostage && [now timeIntervalSinceDate:noPostage] < maxAge) continue;
            HVQueuedLookup *existing = gHVInFlightWaiters[itemId];
            if (existing) {
                dispatch_group_enter(group);
                [existing.batches addObject:batch];
                [existing.waiters addObject:^{ dispatch_group_leave(group); }];
                existing.original = original;
                waited++;
                continue;
            }
            if (queued >= kHVMaxLookupsPerResponse) break;
            dispatch_group_enter(group);
            HVQueuedLookup *q = [HVQueuedLookup new];
            q.itemId = itemId;
            q.item = item;
            q.original = original;
            q.batches = [NSMutableArray arrayWithObject:batch];
            q.waiters = [NSMutableArray arrayWithObject:^{ dispatch_group_leave(group); }];
            gHVInFlightWaiters[itemId] = q;
            [gHVQueue addObject:q];
            queued++;
            waited++;
        }
    }
    [gHVFallbackLock unlock];

    if (!waited) {
        if (blocked) HVDiagIncrement(@"lookupBlockedSkips");
        done();
        return;
    }

    NSLock *onceLock = [NSLock new];
    __block BOOL finished = NO;
    void (^finishOnce)(BOOL) = ^(BOOL timedOut) {
        [onceLock lock];
        BOOL first = !finished;
        finished = YES;
        [onceLock unlock];
        if (!first) return;
        if (timedOut) {
            HVDiagIncrement(@"lookupBudgetTimeouts");
            batch.cancelled = YES;
            HVDrainQueue();
        }
        done();
    };
    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ finishOnce(NO); });
    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ HVSaveShippingCacheSoon(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHVLookupBudget * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ finishOnce(YES); });
    HVDrainQueue();
}

/// The app's own item-page pricing call: cache its postage for that item and
/// clear any active backoff since the pricing service just answered 2xx.
static void HVLearnFromAppPricingCall(NSHTTPURLResponse *http, id root) {
    NSArray<NSString *> *parts = http.URL.pathComponents;   // "/", "pricing", "public", "api", "v1", "items", id, "services"
    NSUInteger i = [parts indexOfObject:@"items"];
    if (![parts containsObject:@"pricing"] || i == NSNotFound || i + 2 >= parts.count ||
        ![parts[i + 2] isEqualToString:@"services"]) return;
    HVFallbackSetup();
    [gHVFallbackLock lock];
    gHVPricingHost = http.URL.host ?: gHVPricingHost;
    gHVFallbackBlockedUntil = nil;
    gHVRateLimitStreak = 0;
    gHVBlockStreak = 0;
    gHVFallbackConsecutiveFailures = 0;
    gHVBlockedAuthHeader = nil;
    [gHVFallbackLock unlock];
    HVDiagSetSample(@"app pricing call (2xx)", [HVRewriter skeletonOfJSON:root maxLength:4000]);
    BOOL found = [[HVRewriter shared] rememberPricingResponse:root forItem:parts[i + 1]];
    HVDiagIncrement(found ? @"appPricingCallsWithPostage" : @"appPricingCallsWithoutPostage");
    if (found) HVSaveShippingCacheSoon();
}

static NSHTTPURLResponse *HVResponseWithBodyLength(NSHTTPURLResponse *http, NSUInteger length) {
    // URLSession already decoded the body; drop encoding / stale length.
    NSMutableDictionary *headers = [http.allHeaderFields mutableCopy];
    for (NSString *k in http.allHeaderFields) {
        NSString *lk = k.lowercaseString;
        if ([lk isEqualToString:@"content-encoding"] || [lk isEqualToString:@"content-length"]) {
            [headers removeObjectForKey:k];
        }
    }
    headers[@"Content-Length"] = [NSString stringWithFormat:@"%lu", (unsigned long)length];
    return [[NSHTTPURLResponse alloc] initWithURL:http.URL
                                       statusCode:http.statusCode
                                      HTTPVersion:@"HTTP/1.1"
                                     headerFields:headers] ?: http;
}

- (void)finishAndDeliverResponse:(NSURLResponse *)response
                            body:(NSData *)body
                       rawLength:(NSUInteger)rawLength
                           error:(NSError *)error
                     fallbackURL:(NSURL *)fallbackURL
                            note:(NSString *)note {
    NSURLResponse *outResponse = response;
    if (!error && [response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        outResponse = HVResponseWithBodyLength(http, body.length);
        HVDiagLogHandled([NSString stringWithFormat:@"%ld %@ %@ %luB %@", (long)http.statusCode,
                          HVDiagSafePath(http.URL ?: fallbackURL),
                          [http valueForHTTPHeaderField:@"Content-Type"] ?: @"-",
                          (unsigned long)rawLength, note ?: @""]);
    } else if (error) {
        HVDiagCount(@"responseErrors", error.localizedDescription ?: @"error");
    }
    [self deliverResponse:outResponse data:body error:error];
}

- (void)startLoading {
    if (HVBlockedCategory(self.request.URL)) {
        NSError *err = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotFindHost
                                       userInfo:@{NSURLErrorFailingURLErrorKey: self.request.URL ?: [NSNull null]}];
        [self.client URLProtocol:self didFailWithError:err];
        return;
    }
    NSMutableURLRequest *req = [self.request mutableCopy];
    [NSURLProtocol setProperty:@YES forKey:kHVHandledKey inRequest:req];
    NSString *method = req.HTTPMethod ?: @"GET";
    BOOL qrAPI = HVQRCacheEnabled() && [method isEqualToString:@"GET"] && [HVQRCache apiCacheKeyForURL:req.URL] != nil;
    BOOL qrImage = !qrAPI && HVQRCacheEnabled() && [method isEqualToString:@"GET"] && [[HVQRCache shared] isTrackedImageURL:req.URL];
    BOOL translations = !qrAPI && !qrImage && HVIsTranslationsRequest(req.URL);
    if (translations || qrAPI || qrImage) {
        // Always fetch a full copy on cache miss: for translations, a 304 would keep
        // an older relabelled copy; for QR payloads/images, we need the full body to cache.
        [req setValue:nil forHTTPHeaderField:@"If-None-Match"];
        [req setValue:nil forHTTPHeaderField:@"If-Modified-Since"];
        req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    }

    NSDictionary *extra = HVAdditionalHeadersForTask(self.task);
    [extra enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]] &&
            [req valueForHTTPHeaderField:key] == nil) {
            [req setValue:value forHTTPHeaderField:key];
        }
    }];

    self.clientThread = [NSThread currentThread];
    NSMutableArray *modes = [NSMutableArray arrayWithObject:NSDefaultRunLoopMode];
    NSString *current = [[NSRunLoop currentRunLoop] currentMode];
    if (current && ![current isEqualToString:NSDefaultRunLoopMode]) [modes addObject:current];
    self.clientModes = modes;
    HVDiagIncrement(@"requestsIntercepted");

    __block HVURLProtocol *strongSelf = self; // released once the result is delivered
    NSURLRequest *sent = [req copy];

    if (qrAPI || qrImage) {
        dispatch_async(HVQRCacheDispatchQueue(), ^{
            BOOL stopped = NO;
            @synchronized(strongSelf) {
                stopped = strongSelf.stopped;
            }
            if (stopped) {
                strongSelf = nil;
                return;
            }

            HVQRCachedResponse *cached = qrAPI ? [[HVQRCache shared] cachedAPIResponseForURL:sent.URL]
                                               : [[HVQRCache shared] cachedImageResponseForURL:sent.URL];
            if (cached) {
                NSDictionary *headers = @{
                    @"Content-Type": cached.contentType,
                    @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)cached.data.length],
                };
                NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:sent.URL
                                                                      statusCode:cached.statusCode
                                                                     HTTPVersion:@"HTTP/1.1"
                                                                    headerFields:headers];
                HVDiagIncrement(qrAPI ? @"qrApiHits" : @"qrImageHits");
                HVDiagLogHandled([NSString stringWithFormat:@"%ld %@ %@ %luB qr-cache hit",
                                  (long)cached.statusCode,
                                  HVDiagSafePath(sent.URL),
                                  cached.contentType,
                                  (unsigned long)cached.data.length]);
                [strongSelf deliverResponse:resp data:cached.data error:nil];
                strongSelf = nil;
                return;
            }

            HVDiagIncrement(qrAPI ? @"qrApiMisses" : @"qrImageMisses");
            NSURLSessionDataTask *task = [[HVURLProtocol innerSession] dataTaskWithRequest:sent
                                                                         completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSString *note = @"qr-cache miss";
                if (!error && [response isKindOfClass:[NSHTTPURLResponse class]]) {
                    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
                    NSString *type = [http valueForHTTPHeaderField:@"Content-Type"];
                    BOOL stored = NO;
                    if (data && http.statusCode >= 200 && http.statusCode < 300) {
                        stored = qrAPI
                            ? [[HVQRCache shared] storeAPIResponseData:data statusCode:http.statusCode contentType:type forURL:sent.URL]
                            : [[HVQRCache shared] storeImageData:data statusCode:http.statusCode contentType:type forURL:sent.URL];
                    } else if (qrImage && http.statusCode >= 400 && http.statusCode < 500) {
                        [[HVQRCache shared] handleImageFetchFailureForURL:sent.URL statusCode:http.statusCode];
                    }
                    note = stored ? @"qr-cache stored" : @"qr-cache miss";
                }
                [strongSelf finishAndDeliverResponse:response
                                                body:data
                                           rawLength:data.length
                                               error:error
                                         fallbackURL:sent.URL
                                                note:note];
                strongSelf = nil;
            }];

            @synchronized(strongSelf) {
                if (strongSelf.stopped) {
                    [task cancel];
                    strongSelf = nil;
                    return;
                }
                strongSelf.innerTask = task;
            }
            [task resume];
        });
        return;
    }

    NSURLSessionDataTask *task = [[HVURLProtocol innerSession] dataTaskWithRequest:sent
                                                                 completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        void (^finish)(NSData *, NSString *) = ^(NSData *body, NSString *note) {
            [strongSelf finishAndDeliverResponse:response
                                            body:body
                                       rawLength:data.length
                                           error:error
                                     fallbackURL:sent.URL
                                            note:note];
            strongSelf = nil;
        };

        if (error || ![response isKindOfClass:[NSHTTPURLResponse class]]) { finish(data, nil); return; }
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        if (translations) {
            finish(data, @"translations passthrough");
            return;
        }
        NSString *type = [http valueForHTTPHeaderField:@"Content-Type"].lowercaseString ?: @"";
        if (http.statusCode < 200 || http.statusCode >= 300 || ![type containsString:@"json"] || !data.length) {
            finish(data, @"passthrough");
            return;
        }
        HVRewriter *rw = [HVRewriter shared];
        NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"HonestVintedMode"];
        rw.mode = (mode >= HVRewriteModeMinimal && mode <= HVRewriteModeFull) ? (HVRewriteMode)mode : HVRewriteModeMinimal;
        rw.keepItemPrice = ![[NSUserDefaults standardUserDefaults] boolForKey:@"HonestVintedTotalEverywhere"];
        id root = [rw mutableJSONFromData:data];
        if (!root) { finish(data, @"unparsable"); return; }
        HVDiagIncrement(@"jsonResponses");
        HVLearnFromAppPricingCall(http, root);

        // Promoted listings / wardrobes out first, so nothing is looked up for them.
        NSUInteger dropped = 0;
        if (!HVShowPromoted()) {
            NSString *path = http.URL.path ?: @"";
            if ([path.lowercaseString containsString:@"promoted_closets"]) dropped = [rw emptyTopLevelArraysIn:root];
            else if (HVPathDropsPromoted(path)) dropped = [rw dropPromotedListingsIn:root];
            if (dropped) HVDiagCount(@"promotedDropped", [NSString stringWithFormat:@"%lu", (unsigned long)dropped]);
        }
        BOOL rewriteOn = !HVDisabled();

        void (^rewriteAndFinish)(NSString *) = ^(NSString *prefix) {
            NSUInteger n = rewriteOn ? [rw rewriteJSONObject:root] : 0;
            if (n == 0 && data.length > 8000) {
                // Big response with no recognised listings: keep its structure for the report.
                NSString *key = [@"unrecognised " stringByAppendingString:http.URL.path ?: @"?"];
                HVDiagSetSample(key, [HVRewriter skeletonOfJSON:root maxLength:5000]);
            }
            NSData *out = (n || dropped) ? [NSJSONSerialization dataWithJSONObject:root options:0 error:nil] : nil;
            finish(out ?: data, [NSString stringWithFormat:@"%@rewrote %lu%@", prefix ?: @"", (unsigned long)n,
                                 dropped ? [NSString stringWithFormat:@" · dropped %lu promoted", (unsigned long)dropped] : @""]);
        };

        NSArray *missing = rewriteOn ? [rw listingsMissingShippingIn:root] : @[];
        if (missing.count && HVFallbackAllowedForRequest(sent)) {
            HVLookupBatch *batch = [HVLookupBatch new];
            strongSelf.lookupBatch = batch;
            if (strongSelf.stopped) {
                batch.cancelled = YES;
                strongSelf.lookupBatch = nil;
                strongSelf = nil;
                return;
            }
            HVFetchShipping(missing, sent, batch, ^{
                if (strongSelf.stopped) {
                    strongSelf.lookupBatch = nil;
                    strongSelf = nil;
                    return;
                }
                strongSelf.lookupBatch = nil;
                rewriteAndFinish([NSString stringWithFormat:@"lookup %lu · ", (unsigned long)missing.count]);
            });
        } else {
            if (missing.count) HVDiagIncrement(@"lookupBlockedSkips");
            rewriteAndFinish(nil);
        }
    }];
    @synchronized(self) {
        if (self.stopped) {
            [task cancel];
            strongSelf = nil;
            return;
        }
        self.innerTask = task;
    }
    [task resume];
}

- (void)deliverResponse:(NSURLResponse *)response data:(NSData *)data error:(NSError *)error {
    void (^block)(void) = ^{
        if (self.stopped) return;
        id<NSURLProtocolClient> client = self.client;
        if (error) {
            [client URLProtocol:self didFailWithError:error];
            return;
        }
        if (response) {
            [client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        }
        if (data.length) [client URLProtocol:self didLoadData:data];
        [client URLProtocolDidFinishLoading:self];
    };
    NSThread *thread = self.clientThread;
    if (!thread || thread == [NSThread currentThread]) {
        block();
    } else {
        [self performSelector:@selector(hv_runBlock:)
                     onThread:thread
                   withObject:[block copy]
                waitUntilDone:NO
                        modes:self.clientModes ?: @[NSDefaultRunLoopMode]];
    }
}

- (void)hv_runBlock:(void (^)(void))block {
    block();
}

- (void)stopLoading {
    NSURLSessionDataTask *task = nil;
    @synchronized(self) {
        self.stopped = YES;
        task = self.innerTask;
        self.innerTask = nil;
    }
    HVLookupBatch *batch = self.lookupBatch;
    if (batch) {
        batch.cancelled = YES;
        self.lookupBatch = nil;
        HVDrainQueue();
    }
    [task cancel];
}

@end

#pragma mark - Hooks

void HVInstallSideloadFixes(void);
void HVInstallKeychainFix(void);
void HVInstallAppGroupFix(void);
void HVInstallMenu(void);
void HVInstallLabelFix(void);

/// Returns `cfg` (or a copy of it) with HVURLProtocol first in protocolClasses.
/// Background sessions do not support custom protocols, so they are left alone.
static NSURLSessionConfiguration *HVConfigWithProtocol(NSURLSessionConfiguration *cfg) {
    if (!cfg || gHVBuildingInnerConfig) return cfg;
    if (cfg.identifier.length) { HVDiagIncrement(@"sessionsSkippedBackground"); return cfg; }
    @try {
        NSArray *current = cfg.protocolClasses ?: @[];
        if ([current containsObject:[HVURLProtocol class]]) return cfg;
        HVDiagIncrement(@"sessionsPatched");
        NSURLSessionConfiguration *copy = [cfg copy];
        copy.protocolClasses = [@[[HVURLProtocol class]] arrayByAddingObjectsFromArray:current];
        return copy;
    } @catch (NSException *e) {
        os_log_error(HVLog(), "could not add protocol: %{public}@", e.reason);
        return cfg;
    }
}

static void HVHookSessionFactories(void) {
    Class cls = [NSURLSession class];

    SEL sel3 = @selector(sessionWithConfiguration:delegate:delegateQueue:);
    Method m3 = class_getClassMethod(cls, sel3);
    if (m3) {
        IMP orig3 = method_getImplementation(m3);
        method_setImplementation(m3, imp_implementationWithBlock(^NSURLSession *(id cls, NSURLSessionConfiguration *cfg,
                                                                                 id delegate, NSOperationQueue *queue) {
            return ((NSURLSession * (*)(id, SEL, id, id, id))orig3)(cls, sel3, HVConfigWithProtocol(cfg), delegate, queue);
        }));
    }

    SEL sel1 = @selector(sessionWithConfiguration:);
    Method m1 = class_getClassMethod(cls, sel1);
    if (m1) {
        IMP orig1 = method_getImplementation(m1);
        method_setImplementation(m1, imp_implementationWithBlock(^NSURLSession *(id cls, NSURLSessionConfiguration *cfg) {
            return ((NSURLSession * (*)(id, SEL, id))orig1)(cls, sel1, HVConfigWithProtocol(cfg));
        }));
    }
}

/// Liquid Glass: Vinted gates its iOS 26 design behind the remote flag
/// "ios_liquid_glass_design_prod". The app caches the flag in
/// NSUserDefaults.standard under that same key and, once at launch, answers
/// -[NSBundle objectForInfoDictionaryKey:@"UIDesignRequiresCompatibility"] with
/// its inverse (the Info.plist itself says YES). VintedUI's
/// DesignAppearance.isLiquidGlassApplied is derived from that answer. The app then
/// writes the account's live flag back for the next launch, so set it on every
/// launch, before the app's code runs.
static void HVForceLiquidGlass(void) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    if ([u boolForKey:@"HonestVintedNoLiquidGlass"]) return;
    [u setBool:YES forKey:@"ios_liquid_glass_design_prod"];
}

__attribute__((constructor)) static void HVInit(void) {
    @autoreleasepool {
        HVForceLiquidGlass();
        // Crash fixes first, and independent of the price feature.
        HVInstallSideloadFixes();
        @try {
            HVInstallKeychainFix();   // stay signed in after re-signing
            HVInstallAppGroupFix();
        } @catch (__unused NSException *e) {
        }

        @try {
            [[HVQRCache shared] setStorageDirectoryURL:HVQRCacheDirectoryURL()];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                [[HVRewriter shared] loadShippingCacheFromURL:HVShippingCacheURL()];
                [[HVQRCache shared] preload];
            });
            [NSURLProtocol registerClass:[HVURLProtocol class]]; // NSURLSession.sharedSession
            HVHookSessionFactories();                           // every other session
            HVDiagInstallOverlay(^NSDictionary *{
                NSMutableDictionary *stats = [[[HVRewriter shared] statsSnapshot] mutableCopy] ?: [NSMutableDictionary new];
                [stats addEntriesFromDictionary:[[HVQRCache shared] statsSnapshot]];
                return stats;
            });
            HVInstallMenu();                                    // hold the Home tab
            HVInstallLabelFix();                                // "incl." -> "total"
            os_log(HVLog(), "Honest Vinted loaded — feed prices include buyer protection + cheapest postage");
        } @catch (NSException *e) {
            os_log_error(HVLog(), "Honest Vinted failed to install: %{public}@", e.reason);
        }
    }
}
