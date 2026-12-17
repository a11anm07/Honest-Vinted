// HVQRCache.h — pure-Foundation cache for Vinted pickup/drop-off QR codes
// (digital_label, parcel_collection_code, pdf_label, parcel_collection_code_pdf)
// and their downloaded QR / carrier images.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface HVQRCachedResponse : NSObject

@property (nonatomic, strong, readonly) NSData *data;
@property (nonatomic, assign, readonly) NSInteger statusCode;
@property (nonatomic, copy, readonly) NSString *contentType;
@property (nonatomic, strong, readonly) NSDate *cachedAt;
@property (nonatomic, strong, readonly) NSDate *expiresAt;
@property (nonatomic, copy, readonly, nullable) NSString *imageURL;
@property (nonatomic, copy, readonly, nullable) NSString *iconURL;

@end

@interface HVQRCache : NSObject

+ (instancetype)shared;

/// Default 7 days (7 * 24 * 3600).
@property (atomic, assign) NSTimeInterval cacheMaxAge;

/// How long an API entry with an HTTP(S) image_url is still served if the
/// image itself has not been cached yet (default 120 s).
@property (atomic, assign) NSTimeInterval imageGraceAge;

/// Returns `"<leaf>:<txId>"` for Vinted pickup/drop-off QR & PDF endpoints, else nil.
+ (nullable NSString *)apiCacheKeyForURL:(nullable NSURL *)url;

/// Sets the on-disk directory without performing I/O; resets loaded state if changed.
- (void)setStorageDirectoryURL:(nullable NSURL *)dirURL;

/// Triggers lazy loading of index.plist and pruning of expired/orphan entries.
- (void)preload;

/// O(1) lock-protected check for whether `url` is tracked by a cached QR payload.
- (BOOL)isTrackedImageURL:(nullable NSURL *)url;

/// Lookup helpers. Returning nil triggers a normal network fetch.
- (nullable HVQRCachedResponse *)cachedAPIResponseForURL:(nullable NSURL *)url;
- (nullable HVQRCachedResponse *)cachedImageResponseForURL:(nullable NSURL *)url;

/// Validates and stores a 2xx response. Returns YES if cached.
- (BOOL)storeAPIResponseData:(NSData *)data
                  statusCode:(NSInteger)statusCode
                 contentType:(nullable NSString *)contentType
                      forURL:(nullable NSURL *)url;
- (BOOL)storeImageData:(NSData *)data
            statusCode:(NSInteger)statusCode
           contentType:(nullable NSString *)contentType
                forURL:(nullable NSURL *)url;

/// Evicts parent API entries when a tracked image URL returns 4xx (e.g. expired signature).
- (void)handleImageFetchFailureForURL:(nullable NSURL *)url statusCode:(NSInteger)statusCode;

/// Invalidates affected cached entries when the app performs non-GET mutations.
- (void)invalidateForMutationRequest:(nullable NSURLRequest *)request;

/// Removes all cached QR payloads and images from memory and disk.
- (void)clearCache;

/// Waits for pending disk writes/deletes to finish (useful for deterministic tests).
- (void)flush;

/// Diagnostics counters for the HV overlay and report.
- (NSDictionary<NSString *, id> *)statsSnapshot;

@end

NS_ASSUME_NONNULL_END
