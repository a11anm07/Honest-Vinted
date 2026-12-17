// RewriterTests.m — host-side (macOS) tests for HVRewriter.
// Fixtures follow the JSON shapes of the Swift models in Vinted 26.48.0.

#import <Foundation/Foundation.h>
#import "../src/HVRewriter.h"
#import "../src/HVQRCache.h"
#import "../src/HVBlocker.h"

static int gFailures = 0;
static int gChecks = 0;

#define CHECK(cond, ...) do { gChecks++; if (!(cond)) { gFailures++; \
    fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static id Parse(NSString *json) {
    NSError *e = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                             options:NSJSONReadingMutableContainers error:&e];
    if (!obj) { fprintf(stderr, "bad fixture JSON: %s\n", e.description.UTF8String); exit(2); }
    return obj;
}

static id RoundTrip(NSString *json, BOOL *changed) {
    NSData *in = [json dataUsingEncoding:NSUTF8StringEncoding];
    NSData *out = [[HVRewriter shared] rewriteJSONData:in];
    if (changed) *changed = out != nil;
    return [NSJSONSerialization JSONObjectWithData:out ?: in options:0 error:nil];
}

static NSString *Money(NSString *amount) {
    return [NSString stringWithFormat:@"{\"amount\":\"%@\",\"currency_code\":\"GBP\"}", amount];
}

static NSString *Fee(NSString *final) {
    return [NSString stringWithFormat:
        @"{\"final_price\":%@,\"original_price\":%@,\"additional_info\":{\"is_free\":false},"
         "\"pricing_rule\":{\"id\":\"r\"}}", Money(final), Money(final)];
}

/// A catalogue / homepage listing with full pricing.
static NSString *Listing(NSString *itemId, NSString *price, NSString *bp, NSString *shipDefault,
                         NSString *optionsJSON, NSString *extraPricing) {
    NSString *shipping = [NSString stringWithFormat:
        @"{\"final_price\":%@,\"original_price\":%@,\"discount\":%@,"
         "\"additional_info\":{\"is_free\":false,\"multiple_shipping_options_available\":true},"
         "\"pricing_rule\":{\"id\":\"s\"},\"exchange_markup_rate\":\"0\",\"exchange_rate_with_markup\":\"1\","
         "\"seller_final_price\":%@,\"seller_original_price\":%@,\"options\":%@}",
        Money(shipDefault), Money(shipDefault), Money(@"0.50"), Money(shipDefault), Money(shipDefault), optionsJSON];
    return [NSString stringWithFormat:
        @"{\"id\":%@,\"title\":\"Nike hoodie\",\"price\":%@,\"service_fee\":%@,\"total_item_price\":%@,"
         "\"discount\":%@,\"content_source\":\"search\",\"url\":\"u\",\"promoted\":false,"
         "\"item_box\":{\"first_line\":\"Nike\",\"second_line\":\"M\",\"accessibility_label\":\"x\",\"item_id\":%@},"
         "\"pricing\":{\"buyer_protection\":%@,\"shipping\":%@,\"total_price\":%@,\"order_price\":%@,"
         "\"seller_order_price\":%@,\"original_asking_price\":%@,\"seller_original_asking_price\":%@,"
         "\"missing_data\":false,\"exchange_markup_rate\":\"0\",\"exchange_rate_with_markup\":\"1\"%@}}",
        itemId, Money(price), Money(bp), Money(@"999"), Money(@"1.00"), itemId,
        Fee(bp), shipping, Money(@"999"), Money(price), Money(price), Money(price), Money(price),
        extraPricing ?: @""];
}

static NSString *Amount(NSDictionary *money) { return money[@"amount"]; }

static void TestCatalogue(void) {
    [HVRewriter shared].mode = HVRewriteModeFull;
    [[HVRewriter shared] clearShippingCache];
    NSString *options = [NSString stringWithFormat:@"{\"home\":%@,\"point\":%@}", Fee(@"3.99"), Fee(@"2.29")];
    NSString *json = [NSString stringWithFormat:
        @"{\"items\":[%@],\"pagination\":{\"current_page\":1,\"total_pages\":9},\"search_tracking_params\":{}}",
        Listing(@"101", @"5.00", @"0.95", @"2.89", options, nil)];
    BOOL changed = NO;
    NSDictionary *root = RoundTrip(json, &changed);
    NSDictionary *item = root[@"items"][0];
    CHECK(changed, "catalogue response should be rewritten");
    // 5.00 + 0.95 + min(2.89, 3.99, 2.29) = 8.24
    CHECK([Amount(item[@"price"]) isEqualToString:@"8.24"], "price = %s", Amount(item[@"price"]).UTF8String);
    CHECK([Amount(item[@"total_item_price"]) isEqualToString:@"8.24"], "total_item_price = %s",
          Amount(item[@"total_item_price"]).UTF8String);
    CHECK([Amount(item[@"service_fee"]) isEqualToString:@"0.00"], "service_fee zeroed");
    CHECK(item[@"discount"] == [NSNull null], "discount nulled, key kept");
    NSDictionary *pricing = item[@"pricing"];
    CHECK([Amount(pricing[@"order_price"]) isEqualToString:@"8.24"], "pricing.order_price");
    CHECK([Amount(pricing[@"total_price"]) isEqualToString:@"8.24"], "pricing.total_price");
    CHECK([Amount(pricing[@"original_asking_price"]) isEqualToString:@"8.24"], "pricing.original_asking_price");
    CHECK([Amount(pricing[@"buyer_protection"][@"final_price"]) isEqualToString:@"0.00"], "bp zeroed");
    CHECK([Amount(pricing[@"shipping"][@"final_price"]) isEqualToString:@"0.00"], "shipping zeroed");
    CHECK([Amount(pricing[@"shipping"][@"options"][@"point"][@"final_price"]) isEqualToString:@"0.00"], "option zeroed");
    CHECK(pricing[@"shipping"][@"discount"] == [NSNull null], "shipping discount nulled");
    CHECK(item[@"hv_total_applied"] == nil, "no marker key added");
    CHECK([Amount(pricing[@"seller_order_price"]) isEqualToString:@"5.00"], "seller fields untouched");
    CHECK([item[@"item_box"][@"first_line"] isEqualToString:@"Nike"], "item box untouched");
    CHECK([root[@"pagination"][@"total_pages"] intValue] == 9, "non-item data preserved");
}

static void TestOfferPriceUsedWhenLower(void) {
    [[HVRewriter shared] clearShippingCache];
    NSString *extra = [NSString stringWithFormat:@",\"offer_price\":%@", Money(@"4.00")];
    NSString *json = [NSString stringWithFormat:@"{\"items\":[%@]}",
                      Listing(@"102", @"5.00", @"0.90", @"2.00", @"{}", extra)];
    NSDictionary *item = RoundTrip(json, NULL)[@"items"][0];
    // 4.00 + 0.90 + 2.00
    CHECK([Amount(item[@"price"]) isEqualToString:@"6.9"], "offer price total = %s", Amount(item[@"price"]).UTF8String);
    CHECK(item[@"pricing"][@"offer_price"] == [NSNull null], "offer_price nulled");
}

static void TestOfferUsesServerTotal(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    // Asking 5.00 (fee 0.90 on that), accepted offer 4.00, server total 4.80 = offer + its own fee.
    NSString *extra = [NSString stringWithFormat:@",\"offer_price\":%@", Money(@"4.00")];
    NSString *listing = [Listing(@"103", @"5.00", @"0.90", @"2.00", @"{}", extra)
        stringByReplacingOccurrencesOfString:@"\"total_price\":{\"amount\":\"999\""
                                  withString:@"\"total_price\":{\"amount\":\"4.80\""];
    NSDictionary *item = RoundTrip([NSString stringWithFormat:@"{\"items\":[%@]}", listing], NULL)[@"items"][0];
    // 4.80 + 2.00, not 4.00 + 0.90 + 2.00
    CHECK([Amount(item[@"total_item_price"]) isEqualToString:@"6.8"], "offer total from server = %s",
          Amount(item[@"total_item_price"]).UTF8String);
}

static void TestFullModeKeepsOfferWithKeepItemPrice(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    rw.mode = HVRewriteModeFull;
    rw.keepItemPrice = YES;
    NSString *extra = [NSString stringWithFormat:@",\"offer_price\":%@", Money(@"4.00")];
    NSDictionary *item = RoundTrip([NSString stringWithFormat:@"{\"items\":[%@]}",
                                    Listing(@"104", @"5.00", @"0.90", @"2.00", @"{}", extra)], NULL)[@"items"][0];
    CHECK([Amount(item[@"pricing"][@"offer_price"]) isEqualToString:@"4.00"], "grey line keeps the accepted offer");
    CHECK([Amount(item[@"price"]) isEqualToString:@"5.00"], "price kept");
    rw.keepItemPrice = NO;
}

static void TestHomepageVertical(void) {
    [[HVRewriter shared] clearShippingCache];
    NSString *a = Listing(@"\"201\"", @"12.00", @"1.30", @"3.19", @"{}", nil);
    NSString *b = Listing(@"\"202\"", @"1.00", @"0.75", @"2.39", @"{\"point\":{\"final_price\":{\"amount\":\"1.99\",\"currency_code\":\"GBP\"}}}", nil);
    NSString *json = [NSString stringWithFormat:
        @"{\"blocks\":[{\"type\":\"header\",\"entity\":{\"title\":\"Hi\"}},"
         "{\"type\":\"item\",\"entity\":%@},"
         "{\"type\":\"item_box\",\"entity\":{\"id\":\"x\",\"name\":\"n\",\"title\":\"t\",\"items\":[%@]}}],"
         "\"load_more_button\":false,\"pagination\":{},\"code\":0}", a, b];
    BOOL changed = NO;
    NSDictionary *root = RoundTrip(json, &changed);
    CHECK(changed, "homepage rewritten");
    NSDictionary *ia = root[@"blocks"][1][@"entity"];
    NSDictionary *ib = root[@"blocks"][2][@"entity"][@"items"][0];
    CHECK([Amount(ia[@"price"]) isEqualToString:@"16.49"], "homepage item a = %s", Amount(ia[@"price"]).UTF8String);
    CHECK([Amount(ib[@"price"]) isEqualToString:@"3.74"], "homepage item b = %s", Amount(ib[@"price"]).UTF8String);
    CHECK([root[@"blocks"][0][@"entity"][@"title"] isEqualToString:@"Hi"], "header untouched");
}

static void TestCacheForListsWithoutShipping(void) {
    [[HVRewriter shared] clearShippingCache];
    // Seen in the feed first ...
    RoundTrip([NSString stringWithFormat:@"{\"items\":[%@]}",
               Listing(@"301", @"10.00", @"1.20", @"2.50", @"{}", nil)], NULL);
    // ... then in favourites (no pricing block, only legacy fields).
    NSString *fav = [NSString stringWithFormat:
        @"{\"items\":[{\"id\":301,\"title\":\"t\",\"price\":%@,\"service_fee\":%@,\"total_item_price\":%@,"
         "\"item_box\":{\"first_line\":\"a\"}},"
         "{\"id\":302,\"title\":\"never seen\",\"price\":%@,\"service_fee\":%@,\"total_item_price\":%@,"
         "\"item_box\":{\"first_line\":\"b\"}}]}",
        Money(@"10.00"), Money(@"1.20"), Money(@"11.20"), Money(@"7.00"), Money(@"1.05"), Money(@"8.05")];
    NSDictionary *root = RoundTrip(fav, NULL);
    NSDictionary *seen = root[@"items"][0];
    NSDictionary *unseen = root[@"items"][1];
    CHECK([Amount(seen[@"price"]) isEqualToString:@"13.7"], "cached postage applied = %s", Amount(seen[@"price"]).UTF8String);
    CHECK([Amount(unseen[@"price"]) isEqualToString:@"7.00"], "unknown postage leaves card alone");
    CHECK([Amount(unseen[@"total_item_price"]) isEqualToString:@"8.05"], "unknown postage leaves total alone");
}

static void TestItemDetailsUntouched(void) {
    [[HVRewriter shared] clearShippingCache];
    RoundTrip([NSString stringWithFormat:@"{\"items\":[%@]}",
               Listing(@"401", @"10.00", @"1.20", @"2.50", @"{}", nil)], NULL);
    // Item details DTO: no item_box / content_source -> must never change, even if cached.
    NSString *details = [NSString stringWithFormat:
        @"{\"item\":{\"id\":\"401\",\"title\":\"t\",\"description\":\"d\",\"price\":%@,\"service_fee\":%@,"
         "\"total_item_price\":%@,\"can_buy\":true}}", Money(@"10.00"), Money(@"1.20"), Money(@"11.20")];
    BOOL changed = YES;
    RoundTrip(details, &changed);
    CHECK(!changed, "item details must not be rewritten");
}

static void TestMissingDataAndCurrency(void) {
    [[HVRewriter shared] clearShippingCache];
    NSString *missing = [Listing(@"501", @"5.00", @"0.95", @"2.89", @"{}", nil)
        stringByReplacingOccurrencesOfString:@"\"missing_data\":false" withString:@"\"missing_data\":true"];
    BOOL changed = YES;
    RoundTrip([NSString stringWithFormat:@"{\"items\":[%@]}", missing], &changed);
    CHECK(!changed, "missing_data pricing is not trusted");

    NSString *eur = [Listing(@"502", @"5.00", @"0.95", @"2.89", @"{}", nil)
        stringByReplacingOccurrencesOfString:@"\"amount\":\"2.89\",\"currency_code\":\"GBP\""
                                  withString:@"\"amount\":\"2.89\",\"currency_code\":\"EUR\""];
    changed = YES;
    RoundTrip([NSString stringWithFormat:@"{\"items\":[%@]}", eur], &changed);
    CHECK(!changed, "postage in a different currency is not added");
}

static void TestIdempotentAndNonJSON(void) {
    [[HVRewriter shared] clearShippingCache];
    NSMutableDictionary *root = Parse([NSString stringWithFormat:@"{\"items\":[%@]}",
                                       Listing(@"601", @"5.00", @"1.00", @"2.00", @"{}", nil)]);
    CHECK([[HVRewriter shared] rewriteJSONObject:root] == 1, "first pass rewrites");
    CHECK([[HVRewriter shared] rewriteJSONObject:root] == 0, "second pass is a no-op");
    CHECK([Amount(root[@"items"][0][@"price"]) isEqualToString:@"8"], "total stays 8");

    CHECK([[HVRewriter shared] rewriteJSONData:[@"<html>" dataUsingEncoding:NSUTF8StringEncoding]] == nil, "html ignored");
    CHECK([[HVRewriter shared] rewriteJSONData:[@"{\"ok\":true}" dataUsingEncoding:NSUTF8StringEncoding]] == nil,
          "unrelated JSON returns nil");
}

static void TestLookupFallback(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    // Homepage item without a pricing block (the case seen on device).
    NSString *json = [NSString stringWithFormat:
        @"{\"items\":[{\"id\":701,\"title\":\"Hollister\",\"price\":%@,\"service_fee\":%@,\"total_item_price\":%@,"
         "\"content_source\":\"homepage\",\"item_box\":{\"first_line\":\"Hollister\"}},"
         "%@]}",
        Money(@"5.00"), Money(@"0.95"), Money(@"5.95"), Listing(@"702", @"3.00", @"0.85", @"2.00", @"{}", nil)];
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    NSArray *missing = [rw listingsMissingShippingIn:root];
    CHECK(missing.count == 1 && [missing[0][@"id"] isEqualToString:@"701"], "only 701 lacks postage (%lu)",
          (unsigned long)missing.count);
    CHECK([missing[0][@"rawId"] isEqual:@701], "raw id kept");

    // Pricing-service response: a bare ItemPricing, home 2.99 / pick-up point 1.75.
    NSString *pricing = [NSString stringWithFormat:
        @"{\"buyer_protection\":%@,\"shipping\":{\"final_price\":%@,\"original_price\":%@,"
         "\"options\":{\"home\":%@,\"pickup\":%@}},\"order_price\":%@,\"total_price\":%@,\"missing_data\":false}",
        Fee(@"0.95"), Money(@"2.99"), Money(@"2.99"), Fee(@"2.99"), Fee(@"1.75"), Money(@"5.00"), Money(@"5.95")];
    CHECK([rw rememberPricingResponse:Parse(pricing) forItem:@"701"], "pricing response accepted");
    CHECK([rw listingsMissingShippingIn:root].count == 0, "nothing missing after lookup");
    CHECK([rw rewriteJSONObject:root] == 2, "both rewritten");
    // 5.95 incl. + 1.75 cheapest = 7.70, matching Vinted's checkout total.
    CHECK([Amount(root[@"items"][0][@"price"]) isEqualToString:@"7.7"], "looked-up total = %s",
          Amount(root[@"items"][0][@"price"]).UTF8String);

    // Wrapped response shape is found too.
    NSString *wrapped = [NSString stringWithFormat:@"{\"pricing\":%@}", pricing];
    CHECK([rw rememberPricingResponse:Parse(wrapped) forItem:@"703"], "wrapped pricing response accepted");
    CHECK(![rw rememberPricingResponse:Parse(@"{\"code\":0}") forItem:@"704"], "junk rejected");
    CHECK([[rw statsSnapshot][@"listingsRewritten"] unsignedIntegerValue] > 0, "stats counted");
}

static void TestCamelCaseHomepage(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    // Same card as above, but with camelCase keys (in case the homepage service sends them).
    NSString *money = @"{\"amount\":\"%@\",\"currencyCode\":\"GBP\"}";
    NSString *m500 = [NSString stringWithFormat:money, @"5.00"], *m095 = [NSString stringWithFormat:money, @"0.95"];
    NSString *m595 = [NSString stringWithFormat:money, @"5.95"], *m175 = [NSString stringWithFormat:money, @"1.75"];
    NSString *m299 = [NSString stringWithFormat:money, @"2.99"];
    NSString *json = [NSString stringWithFormat:
        @"{\"blocks\":[{\"type\":\"item\",\"entity\":{\"id\":\"801\",\"title\":\"Hollister\",\"price\":%@,"
         "\"serviceFee\":%@,\"totalItemPrice\":%@,\"contentSource\":\"homepage\",\"itemBox\":{\"firstLine\":\"Hollister\"},"
         "\"pricing\":{\"buyerProtection\":{\"finalPrice\":%@,\"originalPrice\":%@},"
         "\"shipping\":{\"finalPrice\":%@,\"originalPrice\":%@,\"options\":{\"pickup\":{\"finalPrice\":%@,\"originalPrice\":%@}},"
         "\"discountPercentage\":\"10\"}}}}]}",
        m500, m095, m595, m095, m095, m299, m299, m175, m175];
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw listingsMissingShippingIn:root].count == 0, "camelCase postage is found");
    CHECK([rw rewriteJSONObject:root] == 1, "camelCase card rewritten");
    NSDictionary *e = root[@"blocks"][0][@"entity"];
    CHECK([Amount(e[@"price"]) isEqualToString:@"7.7"], "camelCase total = %s", Amount(e[@"price"]).UTF8String);
    CHECK([Amount(e[@"totalItemPrice"]) isEqualToString:@"7.7"], "camelCase totalItemPrice");
    CHECK([Amount(e[@"serviceFee"]) isEqualToString:@"0.00"], "camelCase serviceFee zeroed");
    CHECK([Amount(e[@"pricing"][@"shipping"][@"finalPrice"]) isEqualToString:@"0.00"], "camelCase shipping zeroed");
    CHECK([Amount(e[@"pricing"][@"shipping"][@"options"][@"pickup"][@"finalPrice"]) isEqualToString:@"0.00"],
          "camelCase option zeroed");
    CHECK(e[@"pricing"][@"shipping"][@"discountPercentage"] == [NSNull null], "camelCase discountPercentage nulled");
    CHECK(e[@"total_item_price"] == nil && e[@"service_fee"] == nil, "no snake_case keys added");
}

static void TestPricingOnlyListingAndOrderValue(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    // A card with only `pricing` (no top-level price) and no postage.
    NSString *json = [NSString stringWithFormat:
        @"{\"items\":[{\"id\":901,\"item_box\":{\"first_line\":\"x\"},"
         "\"pricing\":{\"order_price\":%@,\"buyer_protection\":%@,\"total_price\":%@}},"
         "{\"id\":902,\"price\":%@,\"description\":\"long text\",\"item_box\":{},\"total_item_price\":%@}]}",
        Money(@"4.00"), Fee(@"0.90"), Money(@"4.90"), Money(@"6.00"), Money(@"6.95")];
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    NSArray *missing = [rw listingsMissingShippingIn:root];
    CHECK(missing.count == 1, "pricing-only card detected, details-like dict ignored (%lu)", (unsigned long)missing.count);
    NSDictionary *ov = missing.firstObject[@"orderValue"];
    CHECK([ov[@"amount"] isEqualToString:@"4.00"] && [ov[@"currency_code"] isEqualToString:@"GBP"],
          "order value passed to the lookup");
    NSString *pricing = [NSString stringWithFormat:@"{\"shipping\":{\"final_price\":%@,\"options\":{}},\"order_price\":%@}",
                         Money(@"2.10"), Money(@"4.00")];
    CHECK([rw rememberPricingResponse:Parse(pricing) forItem:@"901"], "lookup for 901 cached");
    CHECK([rw rewriteJSONObject:root] == 1, "only the card is rewritten");
    NSDictionary *p = root[@"items"][0][@"pricing"];
    CHECK([Amount(p[@"order_price"]) isEqualToString:@"7"], "4.00 + 0.90 + 2.10 = %s", Amount(p[@"order_price"]).UTF8String);
    CHECK([Amount(root[@"items"][1][@"price"]) isEqualToString:@"6.00"], "dict with description untouched");
}

static void TestSkeleton(void) {
    NSString *s = [HVRewriter skeletonOfJSON:Parse(@"{\"b\":[1,2,3],\"a\":{\"x\":\"y\"},\"n\":null}") maxLength:200];
    CHECK([s isEqualToString:@"{\"a\":{\"x\":\"y\"},\"b\":[3×1],\"n\":null}"], "skeleton = %s", s.UTF8String);
    NSString *cut = [HVRewriter skeletonOfJSON:Parse(@"{\"aaaaaaaaaa\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}") maxLength:20];
    CHECK(cut.length <= 21, "skeleton is capped (%lu)", (unsigned long)cut.length);
}

static void TestModes(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    NSString *json = [NSString stringWithFormat:@"{\"items\":[%@]}",
                      Listing(@"1001", @"5.00", @"0.95", @"1.75", @"{}", nil)];
    rw.mode = HVRewriteModeMinimal;
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    NSArray *keysBefore = [[root[@"items"][0] allKeys] sortedArrayUsingSelector:@selector(compare:)];
    CHECK([rw rewriteJSONObject:root] == 1, "minimal rewrites");
    NSDictionary *it = root[@"items"][0];
    CHECK([[[it allKeys] sortedArrayUsingSelector:@selector(compare:)] isEqualToArray:keysBefore], "minimal keeps keys");
    CHECK([Amount(it[@"price"]) isEqualToString:@"7.7"], "minimal price = %s", Amount(it[@"price"]).UTF8String);
    CHECK([Amount(it[@"pricing"][@"order_price"]) isEqualToString:@"7.7"], "minimal order_price");
    CHECK([Amount(it[@"pricing"][@"buyer_protection"][@"final_price"]) isEqualToString:@"0.95"], "minimal keeps fees");

    rw.mode = HVRewriteModePriceOnly;
    root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw rewriteJSONObject:root] == 1, "price-only rewrites");
    it = root[@"items"][0];
    CHECK([Amount(it[@"price"]) isEqualToString:@"7.7"], "price-only price");
    CHECK([Amount(it[@"pricing"][@"order_price"]) isEqualToString:@"5.00"], "price-only leaves pricing");
    rw.mode = HVRewriteModeMinimal;
}

static void TestCachePersistence(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    NSString *pricing = [NSString stringWithFormat:@"{\"shipping\":{\"final_price\":%@,\"options\":{}},\"order_price\":%@}",
                         Money(@"1.99"), Money(@"4.00")];
    CHECK([rw rememberPricingResponse:Parse(pricing) forItem:@"1201"], "cached");
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"hv-cache-test.plist"]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    [rw saveShippingCacheToURL:url];
    [rw clearShippingCache];
    [rw loadShippingCacheFromURL:url];
    NSString *json = [NSString stringWithFormat:@"{\"items\":[{\"id\":1201,\"price\":%@,\"total_item_price\":%@,\"item_box\":{}}]}",
                      Money(@"4.00"), Money(@"4.90")];
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw rewriteJSONObject:root] == 1, "postage survives a relaunch");
    CHECK([Amount(root[@"items"][0][@"price"]) isEqualToString:@"6.89"], "4.90 + 1.99 = %s",
          Amount(root[@"items"][0][@"price"]).UTF8String);
    rw.cacheMaxAge = 0;   // everything is stale
    root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw rewriteJSONObject:root] == 0, "stale postage is not used");
    rw.cacheMaxAge = 6 * 3600;
}

static NSString *Cat(NSString *u) { return HVBlockCategory([NSURL URLWithString:u], NO, NO); }

static void TestBlocker(void) {
    CHECK([Cat(@"https://ms.applovin.com/x") isEqualToString:@"ad"], "applovin blocked");
    CHECK([Cat(@"https://apps.rokt.com/x") isEqualToString:@"ad"], "rokt blocked");
    CHECK([Cat(@"https://googleads.g.doubleclick.net/x") isEqualToString:@"ad"], "doubleclick blocked");
    CHECK([Cat(@"https://identity.us2.mparticle.com/x") isEqualToString:@"tracker"], "mparticle blocked");
    CHECK([Cat(@"https://sdk.fra-01.braze.eu/x") isEqualToString:@"tracker"], "braze blocked");
    CHECK([Cat(@"https://region1.app-analytics-services.com/x") isEqualToString:@"tracker"], "firebase analytics blocked");
    CHECK([Cat(@"https://ep2.facebook.com/x") isEqualToString:@"tracker"], "fb events host blocked");
    CHECK([Cat(@"https://graph.facebook.com/v19.0/123/activities") isEqualToString:@"tracker"], "fb app events blocked");
    CHECK(Cat(@"https://graph.facebook.com/v19.0/me") == nil, "fb login allowed");
    CHECK(Cat(@"https://api.edge.vinted.com/homepage/homepage") == nil, "vinted allowed");
    CHECK(Cat(@"https://api-sdk.datadome.co/x") == nil, "datadome allowed");
    CHECK(Cat(@"https://geo.captcha-delivery.com/x") == nil, "captcha allowed");
    CHECK(Cat(@"https://service2.us.incognia.com/x") == nil, "incognia allowed");
    CHECK(Cat(@"https://mobile-data.onetrust.io/x") == nil, "onetrust allowed");
    CHECK(Cat(@"https://4uwb.adj.st/x") == nil, "deep links allowed");
    CHECK(Cat(@"https://notapplovin.com/x") == nil, "suffix match is on a dot boundary");
    CHECK(HVBlockCategory([NSURL URLWithString:@"https://ms.applovin.com/x"], YES, NO) == nil, "ads can be allowed");
    CHECK(HVBlockCategory([NSURL URLWithString:@"https://sdk.fra-01.braze.eu/x"], NO, YES) == nil, "trackers can be allowed");
}

static void TestPromoted(void) {
    HVRewriter *rw = [HVRewriter shared];
    NSString *json = [NSString stringWithFormat:
        @"{\"blocks\":[{\"type\":\"item\",\"entity\":{\"id\":\"1\",\"promoted\":1,\"price\":%@,\"item_box\":{}}},"
         "{\"type\":\"item\",\"entity\":{\"id\":\"2\",\"promoted\":0,\"price\":%@,\"item_box\":{}}},"
         "{\"type\":\"header\",\"entity\":{\"title\":\"Hi\",\"promoted\":true}}],"
         "\"items\":[{\"id\":3,\"promoted\":true,\"price\":%@,\"content_source\":\"search\"},"
         "{\"id\":4,\"promoted\":false,\"price\":%@,\"content_source\":\"search\"}],\"pagination\":{\"page\":1}}",
        Money(@"1"), Money(@"2"), Money(@"3"), Money(@"4")];
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw dropPromotedListingsIn:root] == 2, "two promoted cards dropped");
    CHECK([root[@"blocks"] count] == 2 && [root[@"blocks"][0][@"entity"][@"id"] isEqualToString:@"2"], "homepage block dropped");
    CHECK([root[@"blocks"][1][@"type"] isEqualToString:@"header"], "non-card blocks kept even if marked promoted");
    CHECK([root[@"items"] count] == 1 && [root[@"items"][0][@"id"] intValue] == 4, "catalogue item dropped");

    NSMutableDictionary *closets = [rw mutableJSONFromData:[@"{\"promoted_closets\":[{\"id\":1},{\"id\":2}],\"pagination\":{\"page\":1},\"tags\":[\"a\"]}" dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw emptyTopLevelArraysIn:closets] == 2, "promoted closets emptied");
    CHECK([closets[@"promoted_closets"] count] == 0 && closets[@"pagination"] && [closets[@"tags"] count] == 1,
          "keys, pagination and non-object arrays kept");
}

static void TestKeepItemPrice(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    rw.mode = HVRewriteModeMinimal;
    rw.keepItemPrice = YES;
    NSString *json = [NSString stringWithFormat:@"{\"items\":[%@]}", Listing(@"1301", @"5.00", @"0.95", @"1.75", @"{}", nil)];
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw rewriteJSONObject:root] == 1, "split rewrites");
    NSDictionary *it = root[@"items"][0];
    CHECK([Amount(it[@"price"]) isEqualToString:@"5.00"], "grey line keeps item price");
    CHECK([Amount(it[@"pricing"][@"order_price"]) isEqualToString:@"5.00"], "order_price kept");
    CHECK([Amount(it[@"total_item_price"]) isEqualToString:@"7.7"], "blue line = total (%s)", Amount(it[@"total_item_price"]).UTF8String);
    CHECK([Amount(it[@"pricing"][@"total_price"]) isEqualToString:@"7.7"], "pricing.total_price = total");
    rw.keepItemPrice = NO;
}

static BOOL Incl(NSString *s) { return [HVRewriter inclRangeInPriceText:s].location != NSNotFound; }

static void TestInclText(void) {
    NSString *t = @"£7.70 incl.";
    NSRange r = [HVRewriter inclRangeInPriceText:t];
    CHECK(r.location != NSNotFound && [[t stringByReplacingCharactersInRange:r withString:@"total"] isEqualToString:@"£7.70 total"],
          "price label relabelled");
    CHECK(Incl(@"£286.89 incl."), "bigger price");
    CHECK(Incl(@"£1,286.89 incl. \uFFFC"), "with info-icon attachment");
    CHECK(Incl(@"7,70 € incl."), "currency after amount");
    CHECK(Incl(@"GBP 7.70 incl"), "currency code, no dot");
    CHECK(!Incl(@"Prices incl. VAT"), "sentences untouched");
    CHECK(!Incl(@"incl. £0.95 fee"), "incl first untouched");
    CHECK(!Incl(@"£7.70"), "plain price untouched");
    CHECK(!Incl(@"£7.70 incl. Buyer Protection fee"), "longer text untouched");
}

static BOOL Total(NSString *s) { return [[HVRewriter shared] totalLabelRangeInPriceText:s].location != NSNotFound; }

static void TestTotalLabelOnlyForRewrittenAmounts(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    rw.mode = HVRewriteModeMinimal;
    // 1234.50 + 0.95 + 2.00 = 1237.45 and 5.00 + 0.95 + 1.75 = 7.70
    RoundTrip([NSString stringWithFormat:@"{\"items\":[%@,%@]}",
               Listing(@"1401", @"1234.50", @"0.95", @"2.00", @"{}", nil),
               Listing(@"1402", @"5.00", @"0.95", @"1.75", @"{}", nil)], NULL);
    CHECK(Total(@"£7.70 incl."), "rewritten total relabelled");
    CHECK(Total(@"7,70 € incl."), "comma decimal");
    CHECK(Total(@"£1,237.45 incl. \uFFFC"), "grouping separator");
    CHECK(Total(@"1.237,45 € incl."), "continental grouping");
    CHECK(!Total(@"£5.95 incl."), "item + buyer protection only keeps incl.");
    CHECK(!Total(@"£7.71 incl."), "other amount keeps incl.");
    CHECK(!Total(@"£7.70"), "no incl, nothing to change");
}

static void TestPriceOnlyOnPricingOnlyHomepageCard(void) {
    HVRewriter *rw = [HVRewriter shared];
    [rw clearShippingCache];
    // Real homepage listing shape: pricing object only, no top-level price / total_item_price.
    NSString *json = [NSString stringWithFormat:
        @"{\"items\":[{\"id\":\"1501\",\"description\":null,\"content_source\":\"query_recommended_items\","
         "\"item_box\":{\"first_line\":\"Polo\"},"
         "\"pricing\":{\"order_price\":%@,\"original_asking_price\":%@,\"buyer_protection\":%@,"
         "\"shipping\":{\"final_price\":%@,\"options\":{}},\"total_price\":%@,\"missing_data\":false}}]}",
        Money(@"7"), Money(@"7"), Fee(@"1.05"), Money(@"1.80"), Money(@"8.05")];

    rw.mode = HVRewriteModePriceOnly;
    rw.keepItemPrice = YES;
    NSMutableDictionary *root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw rewriteJSONObject:root] == 1, "price-only rewrites pricing-only homepage card");
    NSDictionary *p = root[@"items"][0][@"pricing"];
    CHECK([Amount(p[@"total_price"]) isEqualToString:@"9.85"], "price-only homepage total_price = %s",
          Amount(p[@"total_price"]).UTF8String);
    CHECK([Amount(p[@"order_price"]) isEqualToString:@"7"], "keepItemPrice keeps order_price");
    CHECK([Amount(p[@"buyer_protection"][@"final_price"]) isEqualToString:@"1.05"], "price-only keeps fees");

    rw.keepItemPrice = NO;
    root = [rw mutableJSONFromData:[json dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw rewriteJSONObject:root] == 1, "price-only total-everywhere rewrites homepage card");
    p = root[@"items"][0][@"pricing"];
    CHECK([Amount(p[@"total_price"]) isEqualToString:@"9.85"], "price-only total-everywhere total_price");
    CHECK([Amount(p[@"order_price"]) isEqualToString:@"9.85"], "price-only total-everywhere order_price");
    CHECK([Amount(p[@"original_asking_price"]) isEqualToString:@"7"], "price-only leaves original_asking_price");

    // No writable field when keepItemPrice is YES and total_price is absent: must not falsely report rewritten.
    NSString *noTotal = [NSString stringWithFormat:
        @"{\"items\":[{\"id\":\"1502\",\"item_box\":{\"first_line\":\"x\"},"
         "\"pricing\":{\"order_price\":%@,\"buyer_protection\":%@,\"shipping\":{\"final_price\":%@}}}]}",
        Money(@"5"), Fee(@"0.95"), Money(@"1.75")];
    rw.keepItemPrice = YES;
    NSUInteger before = [[rw statsSnapshot][@"listingsRewritten"] unsignedIntegerValue];
    root = [rw mutableJSONFromData:[noTotal dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([rw rewriteJSONObject:root] == 0, "unwritten card returns 0");
    CHECK([[rw statsSnapshot][@"listingsRewritten"] unsignedIntegerValue] == before, "unwritten card does not bump stats");

    rw.mode = HVRewriteModeMinimal;
    rw.keepItemPrice = NO;
}

static NSData *SamplePNGData(void) {
    static const uint8_t bytes[] = {
        0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R',
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01
    };
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

static NSString *ISO8601Offset(NSTimeInterval offset) {
    NSISO8601DateFormatter *fmt = [NSISO8601DateFormatter new];
    fmt.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    return [fmt stringFromDate:[NSDate dateWithTimeIntervalSinceNow:offset]];
}

static void TestQRCacheURLMatching(void) {
    CHECK([HVQRCache shared] == [HVQRCache shared], "HVQRCache shared is singleton");
    CHECK([[HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/12345/shipment/digital_label"]]
           isEqualToString:@"digital_label:12345"], "digital_label matched on co.uk");
    CHECK([[HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://www.vinted.fr/api/v2/transactions/tx-99/shipment/parcel_collection_code/"]]
           isEqualToString:@"parcel_collection_code:tx-99"], "parcel_collection_code matched with trailing slash");
    CHECK([[HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://api.edge.vinted.com/transactions/888/shipment/pdf_label?foo=bar"]]
           isEqualToString:@"pdf_label:888"], "pdf_label matched on edge host with query");
    CHECK([[HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/777/shipment/parcel_collection_code_pdf"]]
           isEqualToString:@"parcel_collection_code_pdf:777"], "parcel_collection_code_pdf matched");

    CHECK([HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/123/shipment/label_url"]] == nil,
          "label_url rejected");
    CHECK([HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/123/shipment/mark_as_shipped"]] == nil,
          "mark_as_shipped rejected");
    CHECK([HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/123/shipment/digital_label/extra"]] == nil,
          "extra path segment rejected");
    CHECK([HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://images1.vinted.net/transactions/123/shipment/digital_label"]] == nil,
          "images1.vinted.net rejected");
    CHECK([HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://marketplace-web-assets.vinted.com/transactions/123/shipment/digital_label"]] == nil,
          "assets host rejected");
    CHECK([HVQRCache apiCacheKeyForURL:[NSURL URLWithString:@"https://example.com/api/v2/transactions/123/shipment/digital_label"]] == nil,
          "non-vinted host rejected");
}

static void TestQRCacheDigitalLabelAndImage(void) {
    HVQRCache *cache = [HVQRCache new];
    NSURL *apiURL = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/1001/shipment/digital_label"];
    NSURL *qrImgURL = [NSURL URLWithString:@"https://images1.vinted.net/t/qr/1001.png?sig=abc"];
    NSURL *iconURL = [NSURL URLWithString:@"https://marketplace-web-assets.vinted.com/icons/evri.png"];

    NSString *futureJSON = [NSString stringWithFormat:
        @"{\"digital_label\":{\"digital_label_title\":\"Drop off\",\"image_url\":\"%@\",\"label_icon\":\"%@\","
         "\"code\":\"EV123\",\"expiration_date\":\"%@\"}}",
        qrImgURL.absoluteString, iconURL.absoluteString, ISO8601Offset(3600 * 24)];
    NSData *apiData = [futureJSON dataUsingEncoding:NSUTF8StringEncoding];

    CHECK([cache storeAPIResponseData:apiData statusCode:200 contentType:@"application/json; charset=utf-8" forURL:apiURL],
          "digital_label stored");
    CHECK([cache isTrackedImageURL:qrImgURL], "qr image_url tracked");
    CHECK([cache isTrackedImageURL:iconURL], "label_icon tracked");

    // Reject non-image payloads or non-2xx.
    NSData *htmlErr = [@"<html><body>403 Forbidden</body></html>" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(![cache storeImageData:htmlErr statusCode:200 contentType:@"text/html" forURL:qrImgURL], "html error rejected");
    CHECK(![cache storeImageData:SamplePNGData() statusCode:403 contentType:@"image/png" forURL:qrImgURL], "403 rejected");

    CHECK([cache storeImageData:SamplePNGData() statusCode:200 contentType:nil forURL:qrImgURL],
          "PNG image stored with inferred contentType");
    CHECK([cache storeImageData:SamplePNGData() statusCode:200 contentType:@"image/png" forURL:iconURL],
          "label icon stored");

    HVQRCachedResponse *apiHit = [cache cachedAPIResponseForURL:apiURL];
    CHECK(apiHit != nil && [apiHit.data isEqualToData:apiData] && apiHit.statusCode == 200, "digital_label hit");
    CHECK([apiHit.contentType isEqualToString:@"application/json; charset=utf-8"], "digital_label contentType kept");

    HVQRCachedResponse *imgHit = [cache cachedImageResponseForURL:qrImgURL];
    CHECK(imgHit != nil && [imgHit.data isEqualToData:SamplePNGData()] && imgHit.statusCode == 200, "qr image hit");
    CHECK([imgHit.contentType isEqualToString:@"image/png"], "inferred image contentType = %s", imgHit.contentType.UTF8String);

    // Already-expired expiration_date is not cached.
    NSURL *expiredURL = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/1002/shipment/digital_label"];
    NSString *expiredJSON = [NSString stringWithFormat:
        @"{\"digital_label\":{\"image_url\":\"https://images1.vinted.net/t/qr/1002.png\",\"expiration_date\":\"%@\"}}",
        ISO8601Offset(-120)];
    CHECK(![cache storeAPIResponseData:[expiredJSON dataUsingEncoding:NSUTF8StringEncoding]
                             statusCode:200 contentType:@"application/json" forURL:expiredURL],
          "already-expired digital_label not cached");
    CHECK([cache cachedAPIResponseForURL:expiredURL] == nil, "expired digital_label absent");
}

static void TestQRCacheCollectionCodeAndPDF(void) {
    HVQRCache *cache = [HVQRCache new];
    NSURL *pccURL = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/2001/shipment/parcel_collection_code"];
    NSURL *pccImgURL = [NSURL URLWithString:@"https://images1.vinted.net/pickup/2001.png?token=xyz"];
    NSURL *pccPDFURL = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/2001/shipment/parcel_collection_code_pdf"];
    NSURL *dlPDFURL = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/2001/shipment/pdf_label"];

    NSData *pccData = [[NSString stringWithFormat:
        @"{\"parcel_collection_code\":{\"image_url\":\"%@\",\"code\":\"987654\"}}", pccImgURL.absoluteString]
        dataUsingEncoding:NSUTF8StringEncoding];
    NSData *pdfData = [@"{\"file\":{\"filename\":\"code\",\"extension\":\"pdf\",\"data\":\"JVBERi0xLjQ=\"}}"
                       dataUsingEncoding:NSUTF8StringEncoding];

    CHECK([cache storeAPIResponseData:pccData statusCode:200 contentType:@"application/json" forURL:pccURL],
          "parcel_collection_code stored");
    CHECK([cache isTrackedImageURL:pccImgURL], "parcel_collection_code image tracked");
    CHECK([cache storeImageData:SamplePNGData() statusCode:200 contentType:@"image/png" forURL:pccImgURL],
          "pickup QR image stored");
    CHECK([cache storeAPIResponseData:pdfData statusCode:200 contentType:@"application/json" forURL:pccPDFURL],
          "parcel_collection_code_pdf stored");
    CHECK([cache storeAPIResponseData:pdfData statusCode:200 contentType:@"application/json" forURL:dlPDFURL],
          "pdf_label stored");

    CHECK([cache cachedAPIResponseForURL:pccURL] != nil, "parcel_collection_code hit");
    CHECK([cache cachedImageResponseForURL:pccImgURL] != nil, "pickup QR image hit");
    CHECK([cache cachedAPIResponseForURL:pccPDFURL] != nil, "parcel_collection_code_pdf hit");
    CHECK([cache cachedAPIResponseForURL:dlPDFURL] != nil, "pdf_label hit");

    // Reject malformed responses missing expected wrapper fields.
    CHECK(![cache storeAPIResponseData:[@"{\"ok\":true}" dataUsingEncoding:NSUTF8StringEncoding]
                             statusCode:200 contentType:@"application/json" forURL:pccURL],
          "missing parcel_collection_code rejected");
    CHECK(![cache storeAPIResponseData:[@"{\"digital_label\":{}}" dataUsingEncoding:NSUTF8StringEncoding]
                             statusCode:200 contentType:@"application/json"
                                 forURL:[NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/2002/shipment/digital_label"]],
          "empty digital_label rejected");
    CHECK(![cache storeAPIResponseData:[@"{\"file\":{}}" dataUsingEncoding:NSUTF8StringEncoding]
                             statusCode:200 contentType:@"application/json" forURL:dlPDFURL],
          "empty file wrapper rejected");
}

static void TestQRCacheGraceWindowAndSelfHeal(void) {
    HVQRCache *cache = [HVQRCache new];
    NSURL *pccURL = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/3001/shipment/parcel_collection_code"];
    NSURL *imgURL = [NSURL URLWithString:@"https://images1.vinted.net/pickup/3001.png?exp=1"];
    NSData *pccData = [[NSString stringWithFormat:
        @"{\"parcel_collection_code\":{\"image_url\":\"%@\"}}", imgURL.absoluteString]
        dataUsingEncoding:NSUTF8StringEncoding];

    CHECK([cache storeAPIResponseData:pccData statusCode:200 contentType:@"application/json" forURL:pccURL], "stored");
    // Image has not been cached yet: hits within grace window (120s), misses once past grace window (0s).
    CHECK([cache cachedAPIResponseForURL:pccURL] != nil, "hits within imageGraceAge before image stored");
    cache.imageGraceAge = 0;
    CHECK([cache cachedAPIResponseForURL:pccURL] == nil, "misses past imageGraceAge when HTTP image not cached");

    // Once image bytes are cached, hits even with imageGraceAge = 0.
    CHECK([cache storeImageData:SamplePNGData() statusCode:200 contentType:@"image/png" forURL:imgURL], "image stored");
    CHECK([cache cachedAPIResponseForURL:pccURL] != nil, "hits past grace once image is cached");

    // data: URI image_url is not tracked as HTTP and hits with imageGraceAge = 0.
    NSURL *dataURLAPI = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/3002/shipment/parcel_collection_code"];
    NSURL *dataImgURI = [NSURL URLWithString:@"data:image/png;base64,iVBORw0KGgo="];
    NSData *dataURIPayload = [[NSString stringWithFormat:
        @"{\"parcel_collection_code\":{\"image_url\":\"%@\"}}", dataImgURI.absoluteString]
        dataUsingEncoding:NSUTF8StringEncoding];
    CHECK([cache storeAPIResponseData:dataURIPayload statusCode:200 contentType:@"application/json" forURL:dataURLAPI],
          "data URI payload stored");
    CHECK(![cache isTrackedImageURL:dataImgURI], "data URI is not tracked as HTTP image");
    CHECK([cache cachedAPIResponseForURL:dataURLAPI] != nil, "data URI payload hits with imageGraceAge = 0");

    // 4xx on tracked image URL self-heals by evicting parent API entry (5xx does not).
    [cache handleImageFetchFailureForURL:imgURL statusCode:500];
    CHECK([cache cachedAPIResponseForURL:pccURL] != nil, "500 image error does not evict");
    [cache handleImageFetchFailureForURL:imgURL statusCode:403];
    CHECK([cache cachedAPIResponseForURL:pccURL] == nil, "403 image error evicts parent API entry");
    CHECK([cache cachedImageResponseForURL:imgURL] == nil, "403 image error evicts image entry");
}

static void TestQRCacheMutationInvalidation(void) {
    HVQRCache *cache = [HVQRCache new];
    NSURL *dl101 = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/101/shipment/digital_label"];
    NSURL *img101 = [NSURL URLWithString:@"https://images1.vinted.net/qr/101.png"];
    NSURL *dl202 = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/202/shipment/digital_label"];
    NSURL *pcc202 = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/202/shipment/parcel_collection_code"];
    NSURL *img202 = [NSURL URLWithString:@"https://images1.vinted.net/qr/202.png"];

    [cache storeAPIResponseData:[[NSString stringWithFormat:@"{\"digital_label\":{\"image_url\":\"%@\"}}", img101.absoluteString]
                                 dataUsingEncoding:NSUTF8StringEncoding]
                     statusCode:200 contentType:@"application/json" forURL:dl101];
    [cache storeImageData:SamplePNGData() statusCode:200 contentType:@"image/png" forURL:img101];

    [cache storeAPIResponseData:[[NSString stringWithFormat:@"{\"digital_label\":{\"image_url\":\"%@\"}}", img202.absoluteString]
                                 dataUsingEncoding:NSUTF8StringEncoding]
                     statusCode:200 contentType:@"application/json" forURL:dl202];
    [cache storeAPIResponseData:[@"{\"parcel_collection_code\":{\"code\":\"PC202\"}}" dataUsingEncoding:NSUTF8StringEncoding]
                     statusCode:200 contentType:@"application/json" forURL:pcc202];
    [cache storeImageData:SamplePNGData() statusCode:200 contentType:@"image/png" forURL:img202];

    // POST mark_as_shipped on tx 101 evicts tx 101 only.
    NSMutableURLRequest *ship101 = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/101/shipment/mark_as_shipped"]];
    ship101.HTTPMethod = @"POST";
    [cache invalidateForMutationRequest:ship101];
    CHECK([cache cachedAPIResponseForURL:dl101] == nil, "POST mark_as_shipped evicts tx 101");
    CHECK([cache cachedImageResponseForURL:img101] == nil, "POST mark_as_shipped evicts tx 101 image");
    CHECK([cache cachedAPIResponseForURL:dl202] != nil, "tx 202 digital_label kept");

    // GET on mark_as_shipped does not invalidate.
    NSMutableURLRequest *get202 = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/202/shipment/mark_as_shipped"]];
    get202.HTTPMethod = @"GET";
    [cache invalidateForMutationRequest:get202];
    CHECK([cache cachedAPIResponseForURL:dl202] != nil, "GET does not invalidate tx 202");

    // POST deadline_extension evicts sending labels (digital_label/pdf_label), keeps buying (parcel_collection_code).
    NSMutableURLRequest *deadline = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://www.vinted.co.uk/app/v1/shipments/55/deadline_extension"]];
    deadline.HTTPMethod = @"POST";
    [cache invalidateForMutationRequest:deadline];
    CHECK([cache cachedAPIResponseForURL:dl202] == nil, "deadline_extension evicts digital_label");
    CHECK([cache cachedAPIResponseForURL:pcc202] != nil, "deadline_extension keeps parcel_collection_code");

    // POST logout clears everything.
    NSMutableURLRequest *logout = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/logout"]];
    logout.HTTPMethod = @"POST";
    [cache invalidateForMutationRequest:logout];
    CHECK([cache cachedAPIResponseForURL:pcc202] == nil, "logout clears remaining entries");
}

static void TestQRCacheDiskPersistence(void) {
    NSURL *tmpDir = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
                     URLByAppendingPathComponent:[[NSUUID UUID] UUIDString] isDirectory:YES];
    [[NSFileManager defaultManager] removeItemAtURL:tmpDir error:nil];

    NSURL *apiURL = [NSURL URLWithString:@"https://www.vinted.co.uk/api/v2/transactions/4001/shipment/digital_label"];
    NSURL *imgURL = [NSURL URLWithString:@"https://images1.vinted.net/qr/4001.png?sig=persist"];
    NSData *apiData = [[NSString stringWithFormat:
        @"{\"digital_label\":{\"image_url\":\"%@\",\"expiration_date\":\"%@\"}}",
        imgURL.absoluteString, ISO8601Offset(3600 * 24)] dataUsingEncoding:NSUTF8StringEncoding];

    HVQRCache *c1 = [HVQRCache new];
    [c1 setStorageDirectoryURL:tmpDir];
    CHECK([c1 storeAPIResponseData:apiData statusCode:200 contentType:@"application/json" forURL:apiURL], "disk api stored");
    CHECK([c1 storeImageData:SamplePNGData() statusCode:200 contentType:@"image/png" forURL:imgURL], "disk image stored");
    [c1 flush];

    // Simulate app relaunch with a fresh instance pointing at the same directory.
    HVQRCache *c2 = [HVQRCache new];
    [c2 setStorageDirectoryURL:tmpDir];
    CHECK([c2 isTrackedImageURL:imgURL], "tracked image URL restored on relaunch");
    HVQRCachedResponse *apiHit = [c2 cachedAPIResponseForURL:apiURL];
    HVQRCachedResponse *imgHit = [c2 cachedImageResponseForURL:imgURL];
    CHECK(apiHit != nil && [apiHit.data isEqualToData:apiData], "API payload survives relaunch");
    CHECK(imgHit != nil && [imgHit.data isEqualToData:SamplePNGData()], "QR image survives relaunch");

    [c2 clearCache];
    [c2 flush];
    CHECK(![[NSFileManager defaultManager] fileExistsAtPath:tmpDir.path], "clearCache removes disk directory");
    [[NSFileManager defaultManager] removeItemAtURL:tmpDir error:nil];
}

int main(void) {
    @autoreleasepool {
        [HVRewriter shared].keepItemPrice = NO;   // most tests check the total-everywhere layout
        TestCatalogue();
        TestOfferPriceUsedWhenLower();
        TestOfferUsesServerTotal();
        TestFullModeKeepsOfferWithKeepItemPrice();
        TestHomepageVertical();
        TestCacheForListsWithoutShipping();
        TestItemDetailsUntouched();
        TestMissingDataAndCurrency();
        TestIdempotentAndNonJSON();
        TestLookupFallback();
        TestCamelCaseHomepage();
        TestPricingOnlyListingAndOrderValue();
        TestSkeleton();
        TestModes();
        TestCachePersistence();
        TestBlocker();
        TestPromoted();
        TestKeepItemPrice();
        TestInclText();
        TestTotalLabelOnlyForRewrittenAmounts();
        TestPriceOnlyOnPricingOnlyHomepageCard();
        TestQRCacheURLMatching();
        TestQRCacheDigitalLabelAndImage();
        TestQRCacheCollectionCodeAndPDF();
        TestQRCacheGraceWindowAndSelfHeal();
        TestQRCacheMutationInvalidation();
        TestQRCacheDiskPersistence();
        printf("%d checks, %d failures\n", gChecks, gFailures);
    }
    return gFailures ? 1 : 0;
}
