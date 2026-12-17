// HVMenu.m
//
// "Honest Vinted" settings screen, opened by holding the Home tab.
//
// Vinted's design system (BloomKit) is Swift-only, and creating its views from
// Objective-C would mean calling Swift initialisers that may not exist there, which
// crashes. So the screen is plain UIKit dressed in Vinted's own parts:
//   * V-Inter, the typeface BloomKit ships (registered from BloomKit.framework if needed)
//   * Vinted's teal, read live from the app's tab bar
//   * an inset-grouped list with switches, which follows the app's Liquid Glass look
//     on iOS 26 like the rest of Vinted's UIKit screens.

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#import "HVDiagnostics.h"

void HVClearPostageCache(void);
void HVClearQRCache(void);

#pragma mark - Style

static UIColor *gHVAccent;

static UIColor *HVAccent(void) {
    return gHVAccent ?: [UIColor colorWithRed:0 green:0x77 / 255.0 blue:0x82 / 255.0 alpha:1]; // Vinted teal
}

static UIFont *HVFont(NSString *weight, CGFloat size, UIFontTextStyle style) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([UIFont fontWithName:@"V-Inter-Regular-375" size:12]) return;   // BloomKit already registered them
        NSString *dir = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"BloomKit.framework"];
        for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
            if (![f.pathExtension isEqualToString:@"ttf"]) continue;
            CTFontManagerRegisterFontsForURL((__bridge CFURLRef)[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:f]],
                                             kCTFontManagerScopeProcess, NULL);
        }
    });
    NSString *name = [@"V-Inter-" stringByAppendingString:weight];
    UIFont *font = [UIFont fontWithName:name size:size];
    if (!font) {
        UIFontWeight w = [weight hasPrefix:@"Semibold"] ? UIFontWeightSemibold
                       : [weight hasPrefix:@"Medium"] ? UIFontWeightMedium : UIFontWeightRegular;
        font = [UIFont systemFontOfSize:size weight:w];
    }
    return [[UIFontMetrics metricsForTextStyle:style] scaledFontForFont:font];
}

#pragma mark - Model

typedef NS_ENUM(NSInteger, HVRowKind) { HVRowToggle, HVRowAction };

@interface HVRow : NSObject
@property (nonatomic) HVRowKind kind;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *key;          // NSUserDefaults key (toggles)
@property (nonatomic) BOOL inverted;                // switch on == key NO
@property (nonatomic) BOOL defaultOn;               // value when the key was never set (non-inverted keys)
@property (nonatomic) BOOL needsRestart;
@property (nonatomic, copy) BOOL (^getter)(void);   // custom state (overrides key)
@property (nonatomic, copy) void (^setter)(BOOL on);
@property (nonatomic, copy) void (^action)(UIViewController *from);
@property (nonatomic) BOOL destructive;
@end
@implementation HVRow
@end

static HVRow *HVToggle(NSString *title, NSString *detail, NSString *key, BOOL inverted, BOOL restart) {
    HVRow *r = [HVRow new];
    r.kind = HVRowToggle; r.title = title; r.detail = detail; r.key = key; r.inverted = inverted; r.needsRestart = restart;
    return r;
}

static HVRow *HVAction(NSString *title, NSString *detail, BOOL destructive, void (^action)(UIViewController *)) {
    HVRow *r = [HVRow new];
    r.kind = HVRowAction; r.title = title; r.detail = detail; r.destructive = destructive; r.action = action;
    return r;
}

static BOOL HVRowIsOn(HVRow *r) {
    if (r.getter) return r.getter();
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    if (r.inverted) return ![u boolForKey:r.key];
    return [u objectForKey:r.key] ? [u boolForKey:r.key] : r.defaultOn;
}

static void HVRowSet(HVRow *r, BOOL on) {
    if (r.setter) { r.setter(on); return; }
    [NSUserDefaults.standardUserDefaults setBool:(r.inverted ? !on : on) forKey:r.key];
}

@interface HVSection : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *footer;
@property (nonatomic, copy) NSArray<HVRow *> *rows;
@end
@implementation HVSection
@end

static HVSection *HVMakeSection(NSString *title, NSString *footer, NSArray<HVRow *> *rows) {
    HVSection *s = [HVSection new];
    s.title = title; s.footer = footer; s.rows = rows;
    return s;
}

static void HVToast(UIViewController *vc, NSString *message) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:nil message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [vc presentViewController:a animated:YES completion:^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [a dismissViewControllerAnimated:YES completion:nil];
        });
    }];
}

static NSArray<HVSection *> *HVBuildSections(void) {
    HVRow *mode = HVToggle(@"Price-only mode",
        @"Changes just the price on each card and leaves Vinted's pricing details alone. Try this if prices ever "
         "disappear from cards after a Vinted update.", @"HonestVintedMode", NO, NO);
    mode.getter = ^BOOL { return [NSUserDefaults.standardUserDefaults integerForKey:@"HonestVintedMode"] == 1; };
    mode.setter = ^(BOOL on) { [NSUserDefaults.standardUserDefaults setInteger:(on ? 1 : 0) forKey:@"HonestVintedMode"]; };

    HVRow *badge = HVToggle(@"Diagnostics badge",
        @"Shows a small \"HV\" counter above the tab bar. Tap it for a summary, hold it to copy the full report.",
        nil, NO, NO);
    badge.getter = ^BOOL { return HVDiagBadgeVisible(); };
    badge.setter = ^(BOOL on) { HVDiagSetBadgeVisible(on); };

    return @[
        HVMakeSection(@"Prices", @"Pull down on the feed to refresh it after changing these.", @[
            HVToggle(@"True checkout price",
                @"Every listing shows what you'd pay right now: item price, buyer protection and the cheapest postage.",
                @"HonestVintedDisabled", YES, NO),
            HVToggle(@"Keep original price in grey",
                @"The grey line keeps the seller's price and the blue \"incl.\" line shows the full checkout total. "
                 "Turn off to show the total on both lines.",
                @"HonestVintedTotalEverywhere", YES, NO),
            HVToggle(@"Say \"total\" instead of \"incl.\"",
                @"Changes the label after the blue price from \"incl.\" to \"total\" on cards whose price includes postage.",
                @"HonestVintedKeepInclLabel", YES, NO),
            HVToggle(@"Look up missing postage",
                @"The feed often leaves postage out. This asks Vinted for it, the same way the app does when you open an "
                 "item. Without it, only listings whose postage is already known are updated.",
                @"HonestVintedNoLookup", YES, NO),
            mode,
        ]),
        HVMakeSection(@"Feed", nil, @[
            HVToggle(@"Hide promoted listings",
                @"Removes promoted items from the home feed and search, and empties the promoted wardrobes row. "
                 "Favourites and members' wardrobes are never touched.",
                @"HonestVintedShowPromoted", YES, NO),
        ]),
        HVMakeSection(@"Shipping", nil, @[
            HVToggle(@"Cache QR codes",
                @"Saves pickup and drop-off QR codes on your device so reopening them loads straight away, even with poor signal.",
                @"HonestVintedNoQRCache", YES, NO),
        ]),
        HVMakeSection(@"Privacy", @"Vinted's own servers and its fraud-protection checks are never blocked.", @[
            HVToggle(@"Block ads",
                @"Stops ad networks (AppLovin and its partners, Google ads, Rokt) from loading.",
                @"HonestVintedAllowAds", YES, NO),
            HVToggle(@"Block trackers",
                @"Stops analytics and tracking SDKs: mParticle, Braze, FullStory, Adjust, Firebase Analytics, "
                 "Crashlytics and Facebook app events. Facebook login still works.",
                @"HonestVintedAllowTrackers", YES, NO),
        ]),
        HVMakeSection(@"Appearance", nil, @[
            HVToggle(@"Liquid Glass design",
                @"Turns on Vinted's new iOS 26 design, even if your account hasn't got it yet.",
                @"HonestVintedNoLiquidGlass", YES, YES),
        ]),
        HVMakeSection(@"Sideloading fixes", nil, @[
            HVToggle(@"Stay signed in",
                @"Lets the re-signed app save your login to the keychain. Turning this off will sign you out on the "
                 "next launch.",
                @"HonestVintedNoKeychainFix", YES, YES),
        ]),
        HVMakeSection(@"Diagnostics", [NSString stringWithFormat:@"Honest Vinted build %s", HV_BUILD], @[
            badge,
            HVAction(@"Copy diagnostics report",
                @"Puts a plain-text report on the clipboard. It never includes your account details, tokens or messages.",
                NO, ^(UIViewController *from) {
                    UIPasteboard.generalPasteboard.string = HVDiagCurrentReport();
                    HVToast(from, @"Report copied");
                }),
            HVAction(@"Clear postage cache",
                @"Forgets looked-up postage prices so they're fetched again.",
                YES, ^(UIViewController *from) {
                    HVClearPostageCache();
                    HVToast(from, @"Postage cache cleared");
                }),
            HVAction(@"Clear QR code cache",
                @"Forgets saved pickup and drop-off QR codes so they're fetched again.",
                YES, ^(UIViewController *from) {
                    HVClearQRCache();
                    HVToast(from, @"QR code cache cleared");
                }),
        ]),
    ];
}

#pragma mark - Cell

@interface HVMenuCell : UITableViewCell
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, strong) HVRow *row;
@property (nonatomic, copy) void (^onToggle)(HVRow *row, BOOL on);
@end

@implementation HVMenuCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        _titleLabel = [UILabel new];
        _titleLabel.font = HVFont(@"Medium-500", 16, UIFontTextStyleBody);
        _titleLabel.adjustsFontForContentSizeCategory = YES;
        _titleLabel.numberOfLines = 0;
        _detailLabel = [UILabel new];
        _detailLabel.font = HVFont(@"Regular-375", 14, UIFontTextStyleFootnote);
        _detailLabel.adjustsFontForContentSizeCategory = YES;
        _detailLabel.textColor = UIColor.secondaryLabelColor;
        _detailLabel.numberOfLines = 0;
        _toggle = [UISwitch new];
        [_toggle addTarget:self action:@selector(changed) forControlEvents:UIControlEventValueChanged];

        UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _detailLabel]];
        text.axis = UILayoutConstraintAxisVertical;
        text.spacing = 4;
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[text, _toggle]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 16;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [_toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [self.contentView addSubview:row];
        UILayoutGuide *m = self.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [row.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [row.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:14],
            [row.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-14],
        ]];
    }
    return self;
}

- (void)configure:(HVRow *)row {
    self.row = row;
    self.titleLabel.text = row.title;
    self.detailLabel.text = row.needsRestart ? [row.detail stringByAppendingString:@" Applies after restarting Vinted."]
                                             : row.detail;
    BOOL isToggle = row.kind == HVRowToggle;
    self.toggle.hidden = !isToggle;
    self.toggle.onTintColor = HVAccent();
    if (isToggle) self.toggle.on = HVRowIsOn(row);
    self.titleLabel.textColor = isToggle ? UIColor.labelColor : (row.destructive ? UIColor.systemRedColor : HVAccent());
    self.selectionStyle = isToggle ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
    self.accessibilityTraits = isToggle ? UIAccessibilityTraitNone : UIAccessibilityTraitButton;
}

- (void)changed {
    if (self.onToggle) self.onToggle(self.row, self.toggle.on);
}

@end

#pragma mark - Screen

@interface HVMenuController : UITableViewController
@property (nonatomic, copy) NSArray<HVSection *> *sections;
@end

@implementation HVMenuController

- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _sections = HVBuildSections();
        self.title = @"Honest Vinted";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                          target:self action:@selector(close)];
    done.tintColor = HVAccent();
    self.navigationItem.rightBarButtonItem = done;
    [self.tableView registerClass:[HVMenuCell class] forCellReuseIdentifier:@"row"];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 80;
}

- (void)close {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.sections[(NSUInteger)section].rows.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.sections[(NSUInteger)section].title;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return self.sections[(NSUInteger)section].footer;
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    if (![view isKindOfClass:[UITableViewHeaderFooterView class]]) return;
    UIListContentConfiguration *c = [UIListContentConfiguration groupedHeaderConfiguration];
    c.text = self.sections[(NSUInteger)section].title;
    c.textProperties.font = HVFont(@"Semibold-580", 14, UIFontTextStyleSubheadline);
    c.textProperties.color = UIColor.secondaryLabelColor;
    ((UITableViewHeaderFooterView *)view).contentConfiguration = c;
}

- (void)tableView:(UITableView *)tableView willDisplayFooterView:(UIView *)view forSection:(NSInteger)section {
    if (![view isKindOfClass:[UITableViewHeaderFooterView class]] || !self.sections[(NSUInteger)section].footer) return;
    UIListContentConfiguration *c = [UIListContentConfiguration groupedFooterConfiguration];
    c.text = self.sections[(NSUInteger)section].footer;
    c.textProperties.font = HVFont(@"Regular-375", 13, UIFontTextStyleFootnote);
    c.textProperties.color = UIColor.secondaryLabelColor;
    ((UITableViewHeaderFooterView *)view).contentConfiguration = c;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    HVMenuCell *cell = [tableView dequeueReusableCellWithIdentifier:@"row" forIndexPath:indexPath];
    [cell configure:self.sections[(NSUInteger)indexPath.section].rows[(NSUInteger)indexPath.row]];
    cell.onToggle = ^(HVRow *row, BOOL on) {
        HVRowSet(row, on);
        [[UISelectionFeedbackGenerator new] selectionChanged];
    };
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    HVRow *row = self.sections[(NSUInteger)indexPath.section].rows[(NSUInteger)indexPath.row];
    if (row.kind == HVRowAction && row.action) row.action(self);
}

@end

#pragma mark - Opening it: hold the Home tab

static UIViewController *HVTopController(UIViewController *vc) {
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
    return vc;
}

static void HVPresentMenu(UIView *from) {
    UIViewController *top = HVTopController(from.window.rootViewController);
    if (!top) return;
    if ([top isKindOfClass:[UINavigationController class]] &&
        [((UINavigationController *)top).viewControllers.firstObject isKindOfClass:[HVMenuController class]]) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[HVMenuController new]];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    nav.navigationBar.prefersLargeTitles = YES;
    nav.navigationBar.tintColor = HVAccent();
    nav.navigationBar.largeTitleTextAttributes = @{NSFontAttributeName: HVFont(@"Semibold-580", 32, UIFontTextStyleLargeTitle)};
    nav.navigationBar.titleTextAttributes = @{NSFontAttributeName: HVFont(@"Semibold-580", 17, UIFontTextStyleHeadline)};
    [[UIImpactFeedbackGenerator new] impactOccurred];
    [top presentViewController:nav animated:YES completion:nil];
}

/// Tab buttons, left to right. Class names differ between iOS versions
/// (UITabBarButton, _UITabButton …), so match loosely.
static void HVCollectTabButtons(UIView *view, NSMutableArray<UIView *> *out, NSUInteger depth) {
    if (depth > 6) return;
    for (UIView *v in view.subviews) {
        NSString *name = NSStringFromClass(v.class);
        if ([v isKindOfClass:[UIControl class]] && ([name containsString:@"TabBarButton"] || [name containsString:@"TabButton"])) {
            [out addObject:v];
        } else {
            HVCollectTabButtons(v, out, depth + 1);
        }
    }
}

static BOOL HVPointIsOnHomeTab(UITabBar *bar, CGPoint p) {
    NSMutableArray<UIView *> *buttons = [NSMutableArray new];
    HVCollectTabButtons(bar, buttons, 0);
    BOOL rtl = bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    if (buttons.count) {
        UIView *home = nil;
        for (UIView *b in buttons) {
            CGRect r = [b convertRect:b.bounds toView:bar];
            if (CGRectIsEmpty(r) || b.hidden) continue;
            CGRect best = home ? [home convertRect:home.bounds toView:bar] : CGRectNull;
            if (!home || (rtl ? CGRectGetMaxX(r) > CGRectGetMaxX(best) : CGRectGetMinX(r) < CGRectGetMinX(best))) home = b;
        }
        if (home) return CGRectContainsPoint(CGRectInset([home convertRect:home.bounds toView:bar], -8, -8), p);
    }
    NSUInteger count = MAX((NSUInteger)1, bar.items.count);
    CGFloat w = bar.bounds.size.width / count;
    return rtl ? p.x > bar.bounds.size.width - w : p.x < w;
}

@interface HVTabBarHold : NSObject <UIGestureRecognizerDelegate>
@end

@implementation HVTabBarHold

+ (instancetype)shared {
    static HVTabBarHold *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [HVTabBarHold new]; });
    return s;
}

- (void)held:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UITabBar *bar = (UITabBar *)g.view;
    if (!HVPointIsOnHomeTab(bar, [g locationInView:bar])) return;
    HVPresentMenu(bar);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;   // never get in the way of the tab bar's own touches
}

@end

static char kHVHoldInstalled;

static void HVFindTabBars(UIView *view, NSMutableArray<UITabBar *> *out, NSUInteger depth) {
    if (depth > 12) return;
    if ([view isKindOfClass:[UITabBar class]]) { [out addObject:(UITabBar *)view]; return; }
    for (UIView *v in view.subviews) HVFindTabBars(v, out, depth + 1);
}

/// Adds the hold gesture to every tab bar on screen that doesn't have it yet.
static BOOL HVInstallOnVisibleTabBars(void) {
    BOOL any = NO;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            NSMutableArray<UITabBar *> *bars = [NSMutableArray new];
            HVFindTabBars(w, bars, 0);
            for (UITabBar *bar in bars) {
                any = YES;
                if (objc_getAssociatedObject(bar, &kHVHoldInstalled)) continue;
                UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc]
                    initWithTarget:[HVTabBarHold shared] action:@selector(held:)];
                g.minimumPressDuration = 0.6;
                g.cancelsTouchesInView = NO;
                g.delegate = [HVTabBarHold shared];
                [bar addGestureRecognizer:g];
                objc_setAssociatedObject(bar, &kHVHoldInstalled, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                UIColor *tint = bar.tintColor;
                if (tint && ![tint isEqual:UIColor.systemBlueColor]) gHVAccent = tint;
            }
        }
    }
    return any;
}

void HVInstallMenu(void) {
    // The tab bar appears after launch (and can be rebuilt on sign-in/out), so look for
    // it a few times after each activation.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        for (int i = 1; i <= 10; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                HVInstallOnVisibleTabBars();
            });
        }
    }];
}
