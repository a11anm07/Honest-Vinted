// HVDiagnostics.m

#import "HVDiagnostics.h"
#import <UIKit/UIKit.h>

#ifndef HV_BUILD
#define HV_BUILD "dev"
#endif

static NSLock *gLock;
static NSMutableDictionary<NSString *, NSNumber *> *gCounters;
static NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *gBuckets;
static NSMutableOrderedSet<NSString *> *gHosts;
static NSMutableArray<NSString *> *gAccepted;
static NSMutableArray<NSString *> *gRejected;
static NSMutableArray<NSString *> *gHandled;
static NSMutableDictionary<NSString *, NSString *> *gSamples;
static NSDate *gStart;

static void HVDiagSetup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLock = [NSLock new];
        gCounters = [NSMutableDictionary new];
        gBuckets = [NSMutableDictionary new];
        gHosts = [NSMutableOrderedSet new];
        gAccepted = [NSMutableArray new];
        gRejected = [NSMutableArray new];
        gHandled = [NSMutableArray new];
        gSamples = [NSMutableDictionary new];
        gStart = [NSDate date];
    });
}

static void HVPush(NSMutableArray *ring, NSString *line, NSUInteger cap) {
    if (ring.count && [ring.lastObject isEqualToString:line]) return;
    [ring addObject:line];
    while (ring.count > cap) [ring removeObjectAtIndex:0];
}

void HVDiagIncrement(NSString *key) {
    HVDiagSetup();
    [gLock lock];
    gCounters[key] = @(gCounters[key].unsignedIntegerValue + 1);
    [gLock unlock];
}

void HVDiagCount(NSString *key, NSString *value) {
    HVDiagSetup();
    [gLock lock];
    NSMutableDictionary *b = gBuckets[key];
    if (!b) gBuckets[key] = b = [NSMutableDictionary new];
    b[value ?: @"?"] = @([b[value ?: @"?"] unsignedIntegerValue] + 1);
    [gLock unlock];
}

NSString *HVDiagSafePath(NSURL *url) {
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSMutableArray *names = [NSMutableArray new];
    for (NSURLQueryItem *q in c.queryItems) [names addObject:q.name];
    NSString *path = c.percentEncodedPath.length ? c.percentEncodedPath : @"/";
    return names.count ? [NSString stringWithFormat:@"%@?%@", path, [names componentsJoinedByString:@"&"]] : path;
}

void HVDiagSawRequest(NSURLRequest *request, BOOL accepted, NSString *reason) {
    HVDiagSetup();
    NSString *host = request.URL.host.lowercaseString ?: @"?";
    NSString *line = [NSString stringWithFormat:@"%@ %@%@%@", request.HTTPMethod ?: @"GET", host,
                      HVDiagSafePath(request.URL), reason.length ? [@"  [" stringByAppendingFormat:@"%@]", reason] : @""];
    [gLock lock];
    if (gHosts.count < 60) [gHosts addObject:host];
    gCounters[@"requestsSeen"] = @(gCounters[@"requestsSeen"].unsignedIntegerValue + 1);
    if (accepted) HVPush(gAccepted, line, 40);
    else if ([host containsString:@"vinted"]) HVPush(gRejected, line, 40);
    [gLock unlock];
}

void HVDiagLogHandled(NSString *line) {
    HVDiagSetup();
    [gLock lock];
    HVPush(gHandled, line, 40);
    [gLock unlock];
}

void HVDiagSetSample(NSString *key, NSString *value) {
    HVDiagSetup();
    if (!value) return;
    if (value.length > 6000) value = [[value substringToIndex:6000] stringByAppendingString:@"…"];
    [gLock lock];
    if (!gSamples[key] && gSamples.count < 24) gSamples[key] = value;
    [gLock unlock];
}

static NSInteger HVCurrentMode(void);
static NSString *HVModeName(NSInteger m);

static NSString *const kHVPersistKey = @"HonestVintedDebugLog";

static NSInteger HVLaunchNumber(void) {
    static NSInteger n;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
        n = [u integerForKey:@"HonestVintedLaunchCount"] + 1;
        [u setInteger:n forKey:@"HonestVintedLaunchCount"];
    });
    return n;
}

void HVDiagPersistLine(NSString *line) {
#if HV_BADGE
    static NSLock *lock;
    static NSString *last;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    static NSDateFormatter *fmt;
    static dispatch_once_t fOnce;
    dispatch_once(&fOnce, ^{ fmt = [NSDateFormatter new]; fmt.dateFormat = @"HH:mm:ss"; });
    [lock lock];
    if (![line isEqualToString:last]) {   // collapse repeats of the same call
        last = line;
        NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
        NSMutableArray *log = [[u arrayForKey:kHVPersistKey] mutableCopy] ?: [NSMutableArray new];
        [log addObject:[NSString stringWithFormat:@"L%ld %@ %@", (long)HVLaunchNumber(), [fmt stringFromDate:[NSDate date]], line]];
        if (log.count > 250) [log removeObjectsInRange:NSMakeRange(0, log.count - 250)];
        [u setObject:log forKey:kHVPersistKey];
    }
    [lock unlock];
#endif
}

NSString *HVDiagReport(NSDictionary *rewriterStats) {
    HVDiagSetup();
    NSMutableString *r = [NSMutableString new];
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    [r appendFormat:@"Honest Vinted diagnostics (build %s, mode %@)\n", HV_BUILD, HVModeName(HVCurrentMode())];
    [r appendFormat:@"app %@ (%@) · iOS %@ · up %.0fs\n\n", info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"],
                    UIDevice.currentDevice.systemVersion, -gStart.timeIntervalSinceNow];
    [gLock lock];
    [r appendString:@"== counters\n"];
    for (NSString *k in [gCounters.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [r appendFormat:@"%@: %@\n", k, gCounters[k]];
    for (NSString *k in [gBuckets.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [r appendFormat:@"%@: %@\n", k, [gBuckets[k] description]];
    [r appendString:@"\n== rewriter\n"];
    for (NSString *k in [rewriterStats.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if ([k isEqualToString:@"sampleListing"]) continue;
        [r appendFormat:@"%@: %@\n", k, rewriterStats[k]];
    }
    NSArray *persisted = [NSUserDefaults.standardUserDefaults arrayForKey:kHVPersistKey];
    [r appendFormat:@"\n== keychain log (this launch is L%ld; kept across launches)\n%@\n", (long)HVLaunchNumber(),
                    [persisted componentsJoinedByString:@"\n"] ?: @"-"];
    [r appendFormat:@"\n== hosts seen\n%@\n", [gHosts.array componentsJoinedByString:@"\n"]];
    [r appendFormat:@"\n== handled responses (newest last)\n%@\n", [gHandled componentsJoinedByString:@"\n"]];
    [r appendFormat:@"\n== accepted requests\n%@\n", [gAccepted componentsJoinedByString:@"\n"]];
    [r appendFormat:@"\n== vinted requests not intercepted\n%@\n", [gRejected componentsJoinedByString:@"\n"]];
    for (NSString *k in [gSamples.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [r appendFormat:@"\n== sample %@\n%@\n", k, gSamples[k]];
    [gLock unlock];
    if (rewriterStats[@"sampleListing"]) [r appendFormat:@"\n== sample listing (before rewrite)\n%@\n", rewriterStats[@"sampleListing"]];
    return r;
}

/// 0 minimal, 1 price only, 2 full (HonestVintedMode), 3 off (HonestVintedDisabled).
static NSInteger HVCurrentMode(void) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    if ([u boolForKey:@"HonestVintedDisabled"]) return 3;
    NSInteger m = [u integerForKey:@"HonestVintedMode"];
    return (m >= 0 && m <= 2) ? m : 0;
}

static NSString *HVModeName(NSInteger m) {
    switch (m) {
        case 1: return @"B · price only";
        case 2: return @"C · full";
        case 3: return @"off";
        default: return @"A · minimal";
    }
}

static void HVSetMode(NSInteger m) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    [u setBool:(m == 3) forKey:@"HonestVintedDisabled"];
    if (m != 3) [u setInteger:m forKey:@"HonestVintedMode"];
}

static NSString *HVBucketText(NSDictionary *b) {
    NSMutableString *t = [NSMutableString new];
    for (NSString *k in [b.allKeys sortedArrayUsingSelector:@selector(compare:)]) [t appendFormat:@"%@×%@ ", k, b[k]];
    return t.length ? t : @"none";
}

/// Short human summary of the counters that matter most (shown in the alert).
static NSString *HVDiagSummary(NSDictionary *st) {
    [gLock lock];
    NSDictionary *c = [gCounters copy];
    NSString *itemHTTP = HVBucketText(gBuckets[@"itemServicesHTTP"]);
    NSString *orderHTTP = HVBucketText(gBuckets[@"orderServicesHTTP"]);
    NSMutableDictionary *errs = [NSMutableDictionary new];
    [errs addEntriesFromDictionary:gBuckets[@"itemServicesErrors"] ?: @{}];
    [errs addEntriesFromDictionary:gBuckets[@"orderServicesErrors"] ?: @{}];
    NSUInteger handledCount = gHandled.count;
    NSString *lastHandled = gHandled.lastObject;
    [gLock unlock];
    return [NSString stringWithFormat:
        @"build %s · mode %@\n"
         "intercepted %@ · json %@ · handled %lu\n"
         "listings %@ · with pricing %@\n"
         "postage in feed %@ · from lookup/cache %@\n"
         "skipped %@ · rewritten %@\n"
         "item lookups %@ (postage %@ / none %@) HTTP %@\n"
         "order lookups %@ (postage %@ / none %@) HTTP %@\n"
         "app pricing calls: postage %@ / none %@\n"
         "qr cache: api %@/%@ · img %@/%@ · saved %@/%@\n"
         "lookup errors: %@\n"
         "last: %@",
        HV_BUILD, HVModeName(HVCurrentMode()),
        c[@"requestsIntercepted"] ?: @0, c[@"jsonResponses"] ?: @0, (unsigned long)handledCount,
        st[@"listingsSeen"] ?: @0, st[@"listingsWithPricing"] ?: @0,
        st[@"listingsWithShippingInResponse"] ?: @0, st[@"listingsShippingFromCache"] ?: @0,
        st[@"listingsSkippedNoShipping"] ?: @0, st[@"listingsRewritten"] ?: @0,
        c[@"itemServicesRequests"] ?: @0, c[@"itemServicesWithPostage"] ?: @0, c[@"itemServicesWithoutPostage"] ?: @0, itemHTTP,
        c[@"orderServicesRequests"] ?: @0, c[@"orderServicesWithPostage"] ?: @0, c[@"orderServicesWithoutPostage"] ?: @0, orderHTTP,
        c[@"appPricingCallsWithPostage"] ?: @0, c[@"appPricingCallsWithoutPostage"] ?: @0,
        c[@"qrApiHits"] ?: @0, c[@"qrApiMisses"] ?: @0,
        c[@"qrImageHits"] ?: @0, c[@"qrImageMisses"] ?: @0,
        st[@"qrCacheAPIEntries"] ?: @0, st[@"qrCacheImageEntries"] ?: @0,
        HVBucketText(errs), lastHandled ?: @"-"];
}

static NSDictionary *_Nullable (^gStatsProvider)(void);

static void HVDiagSaveReport(void) {
    NSString *report = HVDiagReport(gStatsProvider ? gStatsProvider() : nil);
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    [report writeToURL:[docs URLByAppendingPathComponent:@"HonestVinted-report.txt"] atomically:YES
              encoding:NSUTF8StringEncoding error:nil];
}

#pragma mark - Overlay

/// Windows that never take key status (since iOS 15 a tapped window becomes key,
/// which broke presenting from the app's key window).
@interface HVPassiveWindow : UIWindow
@end
@implementation HVPassiveWindow
- (BOOL)canBecomeKeyWindow { return NO; }
@end

static UIWindow *gBadgeWindow;

@interface HVBadgeController : UIViewController
@property (nonatomic, strong) UIButton *button;
@property (nonatomic, strong) NSTimer *timer;
@end

static UIWindow *gAlertWindow;

static void HVPresentInOwnWindow(UIAlertController *alert) {
    UIWindowScene *scene = gBadgeWindow.windowScene;
    if (!scene) return;
    UIWindow *w = [[HVPassiveWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    w.windowLevel = UIWindowLevelAlert + 2;
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    w.rootViewController = root;
    w.hidden = NO;
    gAlertWindow = w;
    dispatch_async(dispatch_get_main_queue(), ^{
        [root presentViewController:alert animated:YES completion:nil];
    });
}

static void HVDismissAlertWindow(void) {
    gAlertWindow.hidden = YES;
    gAlertWindow = nil;
}

@implementation HVBadgeController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = self.view.bounds;
    b.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    b.layer.cornerRadius = 14;
    b.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [b addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    [b addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressed:)]];
    [self.view addSubview:b];
    self.button = b;
    [self refresh];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.5 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
}

- (void)refresh {
    static NSUInteger ticks = 0;
    if (++ticks % 7 == 0) HVDiagSaveReport();   // keep Documents/HonestVinted-report.txt current
    NSDictionary *s = gStatsProvider ? gStatsProvider() : nil;
    NSUInteger seen = [s[@"listingsSeen"] unsignedIntegerValue];
    NSUInteger done = [s[@"listingsRewritten"] unsignedIntegerValue];
    [self.button setTitle:[NSString stringWithFormat:@"HV %lu/%lu", (unsigned long)done, (unsigned long)seen]
                 forState:UIControlStateNormal];
    UIColor *c = done ? [UIColor colorWithRed:0.15 green:0.6 blue:0.35 alpha:0.9]
               : seen ? [UIColor colorWithRed:0.85 green:0.45 blue:0.1 alpha:0.9]
                      : [UIColor colorWithWhite:0.3 alpha:0.85];
    self.button.backgroundColor = c;
}

- (void)copyReport {
    NSString *report = HVDiagReport(gStatsProvider ? gStatsProvider() : nil);
    UIPasteboard.generalPasteboard.string = report;
    HVDiagSaveReport();
}

- (void)longPressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    [self copyReport];
    [self.button setTitle:@"Copied ✓" forState:UIControlStateNormal];
    [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
}

- (void)tapped {
    if (gAlertWindow) return;
    NSString *msg = HVDiagSummary(gStatsProvider ? gStatsProvider() : nil);
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Honest Vinted" message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:@"Copy full report" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [weakSelf copyReport];
        HVDismissAlertWindow();
    }]];
    NSInteger next = (HVCurrentMode() + 1) % 4;
    NSString *switchTitle = [NSString stringWithFormat:@"Switch to mode %@", HVModeName(next)];
    [a addAction:[UIAlertAction actionWithTitle:switchTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        HVSetMode(next);
        HVDismissAlertWindow();
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Hide badge" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        HVDiagSetBadgeVisible(NO);   // saved, so the menu switch and the next launch agree
        HVDismissAlertWindow();
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) {
        HVDismissAlertWindow();
    }]];
    HVPresentInOwnWindow(a);
}

@end

static void HVShowBadge(void) {
    if (gBadgeWindow) return;
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        if (!scene || s.activationState == UISceneActivationStateForegroundActive) scene = (UIWindowScene *)s;
    }
    if (!scene) return;
    CGRect bounds = scene.coordinateSpace.bounds;
    UIWindow *w = [[HVPassiveWindow alloc] initWithWindowScene:scene];
    w.frame = CGRectMake(CGRectGetWidth(bounds) - 104, CGRectGetHeight(bounds) - 150, 96, 28);
    w.windowLevel = UIWindowLevelAlert + 1;
    w.rootViewController = [HVBadgeController new];
    w.hidden = NO;
    gBadgeWindow = w;
}

/// Debug build: badge unless hidden. Normal build: only when turned on in the menu.
static BOOL HVDiagWantsBadge(void) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
#if HV_BADGE
    return ![u boolForKey:@"HonestVintedHideBadge"];
#else
    return [u boolForKey:@"HonestVintedShowBadge"];
#endif
}

void HVDiagSetBadgeVisible(BOOL visible) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
#if HV_BADGE
    [u setBool:!visible forKey:@"HonestVintedHideBadge"];
#else
    [u setBool:visible forKey:@"HonestVintedShowBadge"];
#endif
    dispatch_async(dispatch_get_main_queue(), ^{
        if (visible) {
            if (gBadgeWindow) gBadgeWindow.hidden = NO;
            else HVShowBadge();
        } else {
            gBadgeWindow.hidden = YES;
        }
    });
}

BOOL HVDiagBadgeVisible(void) {
    return HVDiagWantsBadge();
}

NSString *HVDiagCurrentReport(void) {
    return HVDiagReport(gStatsProvider ? gStatsProvider() : nil);
}

void HVDiagInstallOverlay(NSDictionary *_Nullable (^statsProvider)(void)) {
    HVDiagSetup();
    gStatsProvider = [statsProvider copy];
    static BOOL shown = NO;
    [NSNotificationCenter.defaultCenter
        addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        if (shown || !HVDiagWantsBadge()) return;
        shown = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            HVShowBadge();
        });
    }];
}
