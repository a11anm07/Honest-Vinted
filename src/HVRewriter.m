// HVRewriter.m
//
// Response shapes this targets (from the Swift models in Vinted 26.48.0):
//
//   Catalogue / search  (SvcCatalogueApiItemsResponse.items[])
//   Homepage feed       (SvcHomepageApiHomepageVerticalResponse.blocks[].entity(.items[]),
//                        SvcHomepageApiHomepageBlockResponse.items[])
//   Each listing:
//   {
//     "id": ..., "price": {"amount": "5.0", "currency_code": "GBP"},
//     "discount": {...}?, "service_fee": {...}?, "total_item_price": {...}?,
//     "content_source": "...", "item_box": {...},
//     "pricing": {
//       "order_price":       {"amount", "currency_code"},
//       "offer_price":       {...}?,
//       "original_asking_price": {...},
//       "total_price":       {...},
//       "buyer_protection":  {"final_price": {...}, "original_price": {...}, "discount": {...}?, ...}?,
//       "shipping":          {"final_price": {...}, "original_price": {...},
//                             "options": {"<key>": {"final_price": {...}, ...}}, ...}?,
//       "missing_data": false, ...
//     }
//   }
//
// Other listing grids (favourites, wardrobes, "more from this member", promoted
// closets) share the card fields but carry no postage data. For those the price
// is rewritten only if postage for that item id was already seen in a feed or
// search response.

#import "HVRewriter.h"
#import <objc/runtime.h>

// Rewritten listings are marked with an associated object, not a JSON key, so the
// JSON the app decodes keeps exactly the keys the server sent.
static char kHVMarker;
static BOOL HVIsMarked(id d) { return objc_getAssociatedObject(d, &kHVMarker) != nil; }
static void HVMark(id d) { objc_setAssociatedObject(d, &kHVMarker, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
static const NSUInteger kHVMaxDepth = 64;
static const NSUInteger kHVMaxCacheEntries = 20000;

#pragma mark - Small helpers

static NSDictionary *HVPosixLocale(void) {
    static NSDictionary *locale;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ locale = @{NSLocaleDecimalSeparator: @"."}; });
    return locale;
}

static BOOL HVIsDict(id v) { return [v isKindOfClass:[NSDictionary class]]; }

/// "total_item_price" -> "totalItemPrice". Some services (homepage) may send
/// camelCase keys, so every snake_case key is also looked up in camelCase.
static NSString *HVCamel(NSString *snake) {
    static NSMutableDictionary<NSString *, NSString *> *cache;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary new]; lock = [NSLock new]; });
    [lock lock];
    NSString *hit = cache[snake];
    [lock unlock];
    if (hit) return hit;
    NSArray<NSString *> *parts = [snake componentsSeparatedByString:@"_"];
    NSMutableString *out = [parts.firstObject mutableCopy] ?: [NSMutableString new];
    for (NSUInteger i = 1; i < parts.count; i++) {
        NSString *w = parts[i];
        if (w.length) [out appendFormat:@"%@%@", [w substringToIndex:1].uppercaseString, [w substringFromIndex:1]];
    }
    [lock lock];
    cache[snake] = out;
    [lock unlock];
    return out;
}

/// d[snake] ?: d[camel], nil when `d` is not a dictionary.
static id HVGet(id d, NSString *snake) {
    if (!HVIsDict(d)) return nil;
    id v = ((NSDictionary *)d)[snake];
    if (v) return v;
    NSString *camel = HVCamel(snake);
    return camel == snake || [camel isEqualToString:snake] ? nil : ((NSDictionary *)d)[camel];
}

/// Sets a key (either spelling) to null when present. Keys are never deleted:
/// the app's decoders may require them.
static void HVRemove(NSMutableDictionary *d, NSString *snake) {
    if (![d isKindOfClass:[NSMutableDictionary class]]) return;
    for (NSString *k in @[snake, HVCamel(snake)]) {
        if (d[k] != nil && d[k] != [NSNull null]) d[k] = [NSNull null];
    }
}

static NSDecimalNumber *HVDecimal(id v) {
    NSDecimalNumber *d = nil;
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (s.length == 0) return nil;
        d = [NSDecimalNumber decimalNumberWithString:s locale:HVPosixLocale()];
    } else if ([v isKindOfClass:[NSNumber class]]) {
        d = [NSDecimalNumber decimalNumberWithDecimal:[(NSNumber *)v decimalValue]];
    }
    if (!d || [d isEqualToNumber:[NSDecimalNumber notANumber]]) return nil;
    return d;
}

static NSString *HVString(id v) {
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return nil;
}

/// Amount of a {"amount","currency_code"} object, only if it is in `currency`
/// (a nil currency on either side is treated as a match).
static NSDecimalNumber *HVMoney(id money, NSString *currency) {
    if (!HVIsDict(money)) return nil;
    NSString *code = HVString(HVGet(money, @"currency_code"));
    if (currency.length && code.length && ![code isEqualToString:currency]) return nil;
    return HVDecimal(money[@"amount"]);
}

static NSDecimalNumber *HVMin(NSDecimalNumber *a, NSDecimalNumber *b) {
    if (!a) return b;
    if (!b) return a;
    return [a compare:b] == NSOrderedDescending ? b : a;
}

static NSString *HVFormat(NSDecimalNumber *n) {
    static NSDecimalNumberHandler *handler;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handler = [NSDecimalNumberHandler decimalNumberHandlerWithRoundingMode:NSRoundPlain
                                                                         scale:2
                                                              raiseOnExactness:NO
                                                               raiseOnOverflow:NO
                                                              raiseOnUnderflow:NO
                                                           raiseOnDivideByZero:NO];
    });
    NSDecimalNumber *r = [n decimalNumberByRoundingAccordingToBehavior:handler];
    return [r descriptionWithLocale:HVPosixLocale()];
}

/// Sets money[@"amount"] when `money` is a mutable dictionary. Returns YES if written.
static BOOL HVSetAmount(id money, NSString *amount) {
    if ([money isKindOfClass:[NSMutableDictionary class]] && ((NSDictionary *)money)[@"amount"] != nil) {
        ((NSMutableDictionary *)money)[@"amount"] = amount;
        return YES;
    }
    return NO;
}

/// Zeroes a fee object (StandardFee / ShippingFeeV3 / ShippingOptionV3) so that
/// anything summing components in the app does not count it twice.
static void HVZeroFee(id fee) {
    if (![fee isKindOfClass:[NSMutableDictionary class]]) return;
    NSMutableDictionary *f = fee;
    HVSetAmount(HVGet(f, @"final_price"), @"0.00");
    HVSetAmount(HVGet(f, @"original_price"), @"0.00");
    HVRemove(f, @"discount");
    HVRemove(f, @"discount_percentage");
    HVRemove(f, @"lowest_price_30_days");
    id options = f[@"options"];
    if (HVIsDict(options)) {
        for (id opt in [(NSDictionary *)options allValues]) HVZeroFee(opt);
    } else if ([options isKindOfClass:[NSArray class]]) {
        for (id opt in (NSArray *)options) HVZeroFee(opt);
    }
}

/// Cheapest postage in a ShippingFeeV3 object: min(final_price, options[*].final_price).
static NSDecimalNumber *HVCheapestShipping(id shipping, NSString *currency) {
    if (!HVIsDict(shipping)) return nil;
    NSDecimalNumber *best = HVMoney(HVGet(shipping, @"final_price"), currency);
    id options = shipping[@"options"];
    NSArray *values = nil;
    if (HVIsDict(options)) values = [(NSDictionary *)options allValues];
    else if ([options isKindOfClass:[NSArray class]]) values = options;
    for (id opt in values) {
        if (HVIsDict(opt)) best = HVMin(best, HVMoney(HVGet(opt, @"final_price"), currency));
    }
    return best;
}

static BOOL HVHasAmount(id money) {
    return HVIsDict(money) && ((NSDictionary *)money)[@"amount"] != nil;
}

static BOOL HVLooksLikeListing(NSDictionary *d) {
    // Some feeds (homepage) may send only the `pricing` object and no `price`.
    id pricing = d[@"pricing"];
    BOOL hasMoney = HVHasAmount(d[@"price"]) ||
                    (HVIsDict(pricing) && (HVHasAmount(HVGet(((NSDictionary *)pricing), @"order_price")) ||
                                           HVHasAmount(HVGet(((NSDictionary *)pricing), @"total_price"))));
    if (!hasMoney) return NO;
    id desc = d[@"description"];
    if (desc != nil && desc != [NSNull null]) return NO;   // item details page, never a card
    // Listing cards always carry one of these; item details / checkout do not.
    return HVGet(d, @"item_box") != nil || HVGet(d, @"content_source") != nil;
}

/// Currency of a listing: price, else pricing.order_price / total_price.
static NSString *HVListingCurrency(NSDictionary *d) {
    NSString *c = HVString(HVGet(d[@"price"], @"currency_code"));
    id pricing = d[@"pricing"];
    if (!c.length && HVIsDict(pricing)) {
        for (NSString *k in @[@"order_price", @"total_price"]) {
            NSString *code = HVString(HVGet(HVGet(pricing, k), @"currency_code"));
            if (code.length) { c = code; break; }
        }
    }
    return c;
}

#pragma mark - HVRewriter

@implementation HVRewriter {
    NSMutableDictionary<NSString *, NSArray *> *_shippingCache; // id -> @[amount, currency]
    NSLock *_lock;
    NSMutableDictionary<NSString *, NSNumber *> *_stats;
    NSMutableDictionary<NSString *, NSString *> *_samples; // key signature -> JSON
    NSMutableSet<NSString *> *_shownTotals; // HVFormat of every total written into a card
    BOOL _cacheDirty;
}

- (void)bump:(NSString *)key {
    [_lock lock];
    _stats[key] = @(_stats[key].unsignedIntegerValue + 1);
    [_lock unlock];
}

- (NSDictionary<NSString *, id> *)statsSnapshot {
    [_lock lock];
    NSMutableDictionary *out = [_stats mutableCopy];
    out[@"shippingCacheSize"] = @(_shippingCache.count);
    if (_samples.count) out[@"sampleListing"] = [[_samples allValues] componentsJoinedByString:@"\n\n"];
    [_lock unlock];
    return out;
}

- (void)captureSample:(NSDictionary *)listing {
    NSString *sig = [[[listing allKeys] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","];
    [_lock lock];
    BOOL skip = _samples[sig] != nil || _samples.count >= 4;
    [_lock unlock];
    if (skip) return;
    NSString *s = [HVRewriter skeletonOfJSON:listing maxLength:3000];
    [_lock lock];
    if (!_samples[sig] && _samples.count < 4) _samples[sig] = s;
    [_lock unlock];
}

static void HVSkeleton(id node, NSUInteger depth, NSMutableString *out, NSUInteger max) {
    if (out.length > max) return;
    if (depth > 10) { [out appendString:@"…"]; return; }
    if ([node isKindOfClass:[NSDictionary class]]) {
        [out appendString:@"{"];
        BOOL first = YES;
        for (NSString *k in [[(NSDictionary *)node allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            if (out.length > max) break;
            [out appendFormat:@"%@\"%@\":", first ? @"" : @",", k];
            first = NO;
            HVSkeleton(((NSDictionary *)node)[k], depth + 1, out, max);
        }
        [out appendString:@"}"];
    } else if ([node isKindOfClass:[NSArray class]]) {
        NSArray *a = node;
        [out appendFormat:@"[%lu×", (unsigned long)a.count];
        if (a.count) HVSkeleton(a[0], depth + 1, out, max);
        [out appendString:@"]"];
    } else if ([node isKindOfClass:[NSString class]]) {
        NSString *v = node;
        if (v.length > 40) v = [[v substringToIndex:40] stringByAppendingString:@"…"];
        [out appendFormat:@"\"%@\"", v];
    } else if (node == [NSNull null]) {
        [out appendString:@"null"];
    } else {
        [out appendFormat:@"%@", node];
    }
}

+ (NSString *)skeletonOfJSON:(id)json maxLength:(NSUInteger)maxLength {
    NSMutableString *out = [NSMutableString new];
    HVSkeleton(json, 0, out, maxLength);
    if (out.length > maxLength) {
        [out deleteCharactersInRange:NSMakeRange(maxLength, out.length - maxLength)];
        [out appendString:@"…"];
    }
    return out;
}

+ (instancetype)shared {
    static HVRewriter *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [HVRewriter new]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _shippingCache = [NSMutableDictionary new];
        _lock = [NSLock new];
        _stats = [NSMutableDictionary new];
        _samples = [NSMutableDictionary new];
        _shownTotals = [NSMutableSet new];
        _cacheMaxAge = 6 * 3600;
        _keepItemPrice = YES;
    }
    return self;
}

- (void)clearShippingCache {
    [_lock lock];
    [_shippingCache removeAllObjects];
    [_lock unlock];
}

- (void)rememberShipping:(NSDecimalNumber *)amount currency:(NSString *)currency forItem:(NSString *)itemId {
    if (!itemId.length || !amount) return;
    [_lock lock];
    if (_shippingCache.count >= kHVMaxCacheEntries) [_shippingCache removeAllObjects];
    _shippingCache[itemId] = @[amount, currency ?: @"", [NSDate date]];
    _cacheDirty = YES;
    [_lock unlock];
}

- (NSDecimalNumber *)cachedShippingForItem:(NSString *)itemId currency:(NSString *)currency {
    if (!itemId.length) return nil;
    [_lock lock];
    NSArray *entry = _shippingCache[itemId];
    [_lock unlock];
    if (!entry) return nil;
    NSDate *when = entry.count > 2 ? entry[2] : nil;
    if (when && -when.timeIntervalSinceNow > self.cacheMaxAge) return nil;   // postage offers change
    NSString *cachedCurrency = entry[1];
    if (currency.length && cachedCurrency.length && ![cachedCurrency isEqualToString:currency]) return nil;
    return entry[0];
}

- (void)loadShippingCacheFromURL:(NSURL *)url {
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfURL:url];
    if (![saved isKindOfClass:[NSDictionary class]]) return;
    NSMutableDictionary *loaded = [NSMutableDictionary new];
    [saved enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if (![key isKindOfClass:[NSString class]] || ![value isKindOfClass:[NSArray class]] || [value count] < 3) return;
        NSArray *v = value;
        NSDecimalNumber *amount = HVDecimal(v[0]);
        if (!amount || ![v[1] isKindOfClass:[NSString class]] || ![v[2] isKindOfClass:[NSDate class]]) return;
        if (-[(NSDate *)v[2] timeIntervalSinceNow] > self.cacheMaxAge) return;
        loaded[key] = @[amount, v[1], v[2]];
    }];
    [_lock lock];
    for (NSString *k in loaded) if (!_shippingCache[k]) _shippingCache[k] = loaded[k];
    [_lock unlock];
}

- (void)saveShippingCacheToURL:(NSURL *)url {
    [_lock lock];
    if (!_cacheDirty) { [_lock unlock]; return; }
    _cacheDirty = NO;
    NSMutableDictionary *out = [NSMutableDictionary new];
    [_shippingCache enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSArray *v, BOOL *stop) {
        NSDate *when = v.count > 2 ? v[2] : [NSDate date];
        if (-when.timeIntervalSinceNow > self.cacheMaxAge) return;
        out[key] = @[HVFormat(v[0]), v[1], when];
    }];
    [_lock unlock];
    [out writeToURL:url atomically:YES];
}

- (nullable id)mutableJSONFromData:(NSData *)data {
    if (data.length < 2) return nil;
    const char first = ((const char *)data.bytes)[0];
    if (first != '{' && first != '[' && first != ' ' && first != '\n' && first != '\r' && first != '\t') return nil;
    NSError *error = nil;
    id root = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:&error];
    return error ? nil : root;
}

- (nullable NSData *)rewriteJSONData:(NSData *)data {
    id root = [self mutableJSONFromData:data];
    if (!root) return nil;
    if ([self rewriteJSONObject:root] == 0) return nil;
    NSError *error = nil;

    NSData *out = [NSJSONSerialization dataWithJSONObject:root options:0 error:&error];
    return error ? nil : out;
}

- (void)collectMissing:(id)node depth:(NSUInteger)depth into:(NSMutableArray *)out seen:(NSMutableSet *)seen {
    if (depth > kHVMaxDepth) return;
    if ([node isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = node;
        if (HVLooksLikeListing(d) && !HVIsMarked(d)) {
            NSString *itemId = HVString(d[@"id"]);
            NSString *currency = HVListingCurrency(d);
            id pricing = d[@"pricing"];
            BOOL usable = HVIsDict(pricing) && ![HVGet(((NSDictionary *)pricing), @"missing_data") boolValue];
            BOOL hasShipping = usable && HVCheapestShipping(((NSDictionary *)pricing)[@"shipping"], currency) != nil;
            if (itemId.length && !hasShipping && ![self cachedShippingForItem:itemId currency:currency] &&
                ![seen containsObject:itemId]) {
                [seen addObject:itemId];
                NSMutableDictionary *entry = [@{@"id": itemId, @"rawId": d[@"id"]} mutableCopy];
                id orderValue = HVIsDict(pricing) ? HVGet(((NSDictionary *)pricing), @"order_price") : nil;
                if (!HVHasAmount(orderValue)) orderValue = d[@"price"];
                if (HVHasAmount(orderValue)) {
                    entry[@"orderValue"] = @{@"amount": HVString(((NSDictionary *)orderValue)[@"amount"]) ?: @"0",
                                             @"currency_code": currency ?: @""};
                }
                [out addObject:entry];
            }
        }
        for (id v in [d allValues]) [self collectMissing:v depth:depth + 1 into:out seen:seen];
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)node) [self collectMissing:v depth:depth + 1 into:out seen:seen];
    }
}

- (NSArray<NSDictionary *> *)listingsMissingShippingIn:(id)root {
    NSMutableArray *out = [NSMutableArray new];
    [self collectMissing:root depth:0 into:out seen:[NSMutableSet new]];
    return out;
}

/// First dictionary in the tree that has a "shipping" fee object.
static NSDictionary *HVFindPricing(id node, NSUInteger depth) {
    if (depth > 8) return nil;
    if ([node isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = node;
        if (HVIsDict(d[@"shipping"]) && (HVGet(d, @"order_price") || HVGet(d, @"buyer_protection") || HVGet(d, @"total_price") ||
                                         HVGet(d[@"shipping"], @"final_price"))) {
            return d;
        }
        for (id v in [d allValues]) {
            NSDictionary *found = HVFindPricing(v, depth + 1);
            if (found) return found;
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)node) {
            NSDictionary *found = HVFindPricing(v, depth + 1);
            if (found) return found;
        }
    }
    return nil;
}

- (BOOL)rememberPricingResponse:(id)json forItem:(NSString *)itemId {
    NSDictionary *pricing = HVFindPricing(json, 0);
    if (!pricing || [HVGet(pricing, @"missing_data") boolValue]) return NO;
    NSDictionary *shipping = pricing[@"shipping"];
    NSString *currency = HVString(HVGet(HVGet(shipping, @"final_price"), @"currency_code"));
    NSDecimalNumber *cheapest = HVCheapestShipping(shipping, currency);
    if (!cheapest) return NO;
    [self rememberShipping:cheapest currency:currency forItem:itemId];
    return YES;
}

static BOOL HVIsPromotedCard(id node) {
    if (!HVIsDict(node) || !HVLooksLikeListing(node)) return NO;
    id p = ((NSDictionary *)node)[@"promoted"];
    return [p respondsToSelector:@selector(boolValue)] && [p boolValue];
}

static NSUInteger HVDropPromoted(id node, NSUInteger depth) {
    if (depth > kHVMaxDepth) return 0;
    NSUInteger removed = 0;
    if ([node isKindOfClass:[NSMutableArray class]]) {
        NSMutableArray *a = node;
        for (NSInteger i = (NSInteger)a.count - 1; i >= 0; i--) {
            id el = a[(NSUInteger)i];
            if (HVIsPromotedCard(el) || (HVIsDict(el) && HVIsPromotedCard(((NSDictionary *)el)[@"entity"]))) {
                [a removeObjectAtIndex:(NSUInteger)i];
                removed++;
            }
        }
    }
    if ([node isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)node) removed += HVDropPromoted(v, depth + 1);
    } else if (HVIsDict(node)) {
        for (id v in [(NSDictionary *)node allValues]) removed += HVDropPromoted(v, depth + 1);
    }
    return removed;
}

- (NSUInteger)dropPromotedListingsIn:(id)root {
    return HVDropPromoted(root, 0);
}

- (NSUInteger)emptyTopLevelArraysIn:(id)root {
    if (![root isKindOfClass:[NSMutableDictionary class]]) return 0;
    NSUInteger removed = 0;
    for (id v in [(NSDictionary *)root allValues]) {
        if ([v isKindOfClass:[NSMutableArray class]] && [(NSArray *)v count] && HVIsDict([(NSArray *)v firstObject])) {
            removed += [(NSArray *)v count];
            [(NSMutableArray *)v removeAllObjects];
        }
    }
    return removed;
}

+ (NSRange)inclRangeInPriceText:(NSString *)text {
    if (text.length < 6 || text.length > 40 || [text rangeOfString:@"incl"].location == NSNotFound) {
        return NSMakeRange(NSNotFound, 0);
    }
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // price part: digits / separators / currency symbols, optionally a 1–3 letter
        // currency code; then "incl" or "incl."; then only spaces or U+FFFC.
        re = [NSRegularExpression regularExpressionWithPattern:
              @"^\\s*(?:[A-Z]{1,3}\\s?)?[^\\p{L}]*\\d[^\\p{L}]*?\\s?(incl\\.?)[\\s\\x{FFFC}]*$"
                                                       options:0 error:nil];
    });
    NSTextCheckingResult *m = [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    return m ? [m rangeAtIndex:1] : NSMakeRange(NSNotFound, 0);
}

- (NSUInteger)rewriteJSONObject:(id)object {
    return [self walk:object depth:0];
}

- (NSUInteger)walk:(id)node depth:(NSUInteger)depth {
    if (depth > kHVMaxDepth) return 0;
    NSUInteger count = 0;
    if ([node isKindOfClass:[NSMutableDictionary class]]) {
        NSMutableDictionary *d = node;
        if (HVLooksLikeListing(d) && [self rewriteListing:d]) count++;
        for (id value in [d allValues]) {
            if ([value isKindOfClass:[NSDictionary class]] || [value isKindOfClass:[NSArray class]]) {
                count += [self walk:value depth:depth + 1];
            }
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray *)node) {
            if ([value isKindOfClass:[NSDictionary class]] || [value isKindOfClass:[NSArray class]]) {
                count += [self walk:value depth:depth + 1];
            }
        }
    }
    return count;
}

/// Returns YES if the listing was rewritten.
- (BOOL)rewriteListing:(NSMutableDictionary *)d {
    if (HVIsMarked(d)) return NO;
    [self bump:@"listingsSeen"];
    [self captureSample:d];

    NSDictionary *price = HVIsDict(d[@"price"]) ? d[@"price"] : nil;
    NSString *currency = HVListingCurrency(d);
    NSString *itemId = HVString(d[@"id"]);

    id pricingObj = d[@"pricing"];
    NSDictionary *pricing = HVIsDict(pricingObj) ? pricingObj : nil;
    BOOL pricingUsable = pricing && ![HVGet(pricing, @"missing_data") boolValue];
    if (pricing) [self bump:@"listingsWithPricing"];

    // 1. Item price + buyer protection.
    NSDecimalNumber *itemAndProtection = nil;
    if (pricingUsable) {
        NSDecimalNumber *order = HVMoney(HVGet(pricing, @"order_price"), currency);
        NSDecimalNumber *offer = HVMoney(HVGet(pricing, @"offer_price"), currency);
        NSDecimalNumber *item = HVMin(order, offer);
        id bpObj = HVGet(pricing, @"buyer_protection");
        NSDecimalNumber *bp = HVIsDict(bpObj) ? HVMoney(HVGet(((NSDictionary *)bpObj), @"final_price"), currency) : nil;
        BOOL offerWins = order && offer && [offer compare:order] == NSOrderedAscending;
        if (offerWins && bp) {
            // Buyer protection is a share of the price paid, but buyer_protection is
            // worked out on the asking price, so offer + bp is too high. Prefer a
            // server total that already reflects the offer: more than the offer, and
            // no more than offer + the asking-price fee.
            NSDecimalNumber *ceiling = [offer decimalNumberByAdding:bp];
            NSDecimalNumber *figures[] = {HVMoney(HVGet(pricing, @"total_price"), currency),
                                          HVMoney(HVGet(d, @"total_item_price"), currency)};
            for (size_t i = 0; i < sizeof figures / sizeof figures[0]; i++) {
                NSDecimalNumber *figure = figures[i];
                if (figure && [figure compare:offer] == NSOrderedDescending && [figure compare:ceiling] != NSOrderedDescending) {
                    itemAndProtection = figure;
                    [self bump:@"offerTotalsFromServer"];
                    break;
                }
            }
            if (!itemAndProtection) {
                // No such figure: offer + the asking-price fee is an upper bound.
                itemAndProtection = ceiling;
                [self bump:@"offerTotalsUpperBound"];
            }
        } else if (item && bp) {
            itemAndProtection = [item decimalNumberByAdding:bp];
        }
    }
    if (!itemAndProtection) {
        // total_item_price is the server's "incl. Buyer Protection" figure
        // (already discount-aware), which is what the card normally shows.
        itemAndProtection = HVMoney(HVGet(d, @"total_item_price"), currency);
    }
    if (!itemAndProtection) {
        NSDecimalNumber *p = HVMoney(price, currency);
        NSDecimalNumber *fee = HVMoney(HVGet(d, @"service_fee"), currency);
        if (p && fee) itemAndProtection = [p decimalNumberByAdding:fee];
    }
    if (!itemAndProtection) return NO;

    // 2. Cheapest postage.
    NSDecimalNumber *shipping = nil;
    if (pricingUsable) shipping = HVCheapestShipping(pricing[@"shipping"], currency);
    if (shipping) {
        [self bump:@"listingsWithShippingInResponse"];
        [self rememberShipping:shipping currency:currency forItem:itemId];
    } else {
        shipping = [self cachedShippingForItem:itemId currency:currency];
        if (shipping) [self bump:@"listingsShippingFromCache"];
    }
    // Without a known postage price the result would not be "what I pay",
    // so leave the card as Vinted sent it.
    if (!shipping) {
        [self bump:@"listingsSkippedNoShipping"];
        return NO;
    }

    NSDecimalNumber *total = [itemAndProtection decimalNumberByAdding:shipping];
    NSString *amount = HVFormat(total);

    // 3. Write the total into the prices the card can display.
    //    Grey line: price / pricing.order_price. Blue "incl." line: total_item_price /
    //    pricing.total_price.
    HVRewriteMode mode = self.mode;
    BOOL keep = self.keepItemPrice;
    BOOL wrote = NO;
    if (!keep && HVSetAmount(d[@"price"], amount)) wrote = YES;
    if (HVSetAmount(HVGet(d, @"total_item_price"), amount)) wrote = YES;
    NSMutableDictionary *p = [pricingObj isKindOfClass:[NSMutableDictionary class]] ? pricingObj : nil;
    if (p && (mode != HVRewriteModePriceOnly || !wrote)) {
        if (!keep) {
            if (HVSetAmount(HVGet(p, @"order_price"), amount)) wrote = YES;
            if (mode != HVRewriteModePriceOnly) {
                if (HVSetAmount(HVGet(p, @"offer_price"), amount)) wrote = YES;
                if (HVSetAmount(HVGet(p, @"original_asking_price"), amount)) wrote = YES;
            }
        }
        if (HVSetAmount(HVGet(p, @"total_price"), amount)) wrote = YES;
    }
    if (!wrote) return NO;
    if (mode == HVRewriteModeFull) {
        // Zero the separate fees so nothing can be counted twice.
        HVSetAmount(HVGet(d, @"service_fee"), @"0.00");
        HVRemove(d, @"discount");
        if (p) {
            // With keepItemPrice the grey line must still show the accepted offer.
            if (!keep) HVRemove(p, @"offer_price");
            HVZeroFee(HVGet(p, @"buyer_protection"));
            HVZeroFee(p[@"shipping"]);
        }
    }

    HVMark(d);
    [_lock lock];
    if (_shownTotals.count >= kHVMaxCacheEntries) [_shownTotals removeAllObjects];
    [_shownTotals addObject:amount];
    [_lock unlock];
    [self bump:@"listingsRewritten"];
    return YES;
}

/// The amount in on-screen price text ("£1,234.50", "7,70 €"), or nil. A last
/// separator followed by one or two digits is the decimal point; any other
/// separators are thousands grouping.
static NSDecimalNumber *HVShownAmount(NSString *text) {
    NSMutableString *digits = [NSMutableString new];
    NSInteger decimalAt = -1;   // number of digits before the decimal point
    NSUInteger digitsSinceSep = 0;
    BOOL sawSep = NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= '0' && c <= '9') {
            [digits appendFormat:@"%C", c];
            digitsSinceSep++;
        } else if ((c == '.' || c == ',') && digits.length) {
            sawSep = YES;
            decimalAt = (NSInteger)digits.length;
            digitsSinceSep = 0;
        }
    }
    if (!digits.length) return nil;
    NSString *number = digits;
    if (sawSep && (digitsSinceSep == 1 || digitsSinceSep == 2)) {
        number = [NSString stringWithFormat:@"%@.%@", [digits substringToIndex:(NSUInteger)decimalAt],
                                            [digits substringFromIndex:(NSUInteger)decimalAt]];
    }
    return HVDecimal(number);
}

- (NSRange)totalLabelRangeInPriceText:(NSString *)text {
    NSRange r = [HVRewriter inclRangeInPriceText:text];
    if (r.location == NSNotFound) return r;
    NSDecimalNumber *shown = HVShownAmount([text substringToIndex:r.location]);
    if (!shown) return NSMakeRange(NSNotFound, 0);
    NSString *key = HVFormat(shown);
    [_lock lock];
    BOOL ours = [_shownTotals containsObject:key];
    [_lock unlock];
    return ours ? r : NSMakeRange(NSNotFound, 0);
}

@end
