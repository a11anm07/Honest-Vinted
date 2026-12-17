// HVQRCache.m

#import "HVQRCache.h"
#import <CommonCrypto/CommonDigest.h>
#import <ctype.h>
#import <string.h>
#import <strings.h>

static const NSTimeInterval kHVQRDefaultMaxAge = 7 * 24 * 3600;
static const NSTimeInterval kHVQRDefaultImageGraceAge = 120.0;
static const NSUInteger kHVQRMaxAPIEntries = 100;
static const NSUInteger kHVQRMaxImageEntries = 200;
static const NSUInteger kHVQRMaxMemoryBodies = 48;
static const NSUInteger kHVQRMaxImageBytes = 10 * 1024 * 1024;
static const NSUInteger kHVQRMaxAPIBytes = 10 * 1024 * 1024;

#pragma mark - Helpers

static BOOL HVQRIsVintedAPIHost(NSString * _Nullable host) {
    NSString *h = host.lowercaseString;
    if (!h.length || ![h containsString:@"vinted"]) return NO;
    if ([h hasSuffix:@"vinted.net"]) return NO;
    if ([h containsString:@"assets"] || [h containsString:@"static"] || [h containsString:@"images"]) return NO;
    return YES;
}

static NSArray<NSString *> *HVQRPathSegments(NSURL * _Nullable url) {
    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    for (NSString *c in url.pathComponents) {
        if (c.length && ![c isEqualToString:@"/"]) [parts addObject:c];
    }
    return parts;
}

static BOOL HVQRIsHTTPURLString(NSString * _Nullable s) {
    if (![s isKindOfClass:[NSString class]] || !s.length) return NO;
    NSURL *u = [NSURL URLWithString:s];
    NSString *scheme = u.scheme.lowercaseString;
    return [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
}

static NSString * _Nullable HVQRStringField(NSDictionary *dict, NSString *snake, NSString *camel) {
    id v1 = dict[snake];
    if ([v1 isKindOfClass:[NSString class]] && [(NSString *)v1 length] > 0) return v1;
    id v2 = dict[camel];
    if ([v2 isKindOfClass:[NSString class]] && [(NSString *)v2 length] > 0) return v2;
    return nil;
}

static NSDate * _Nullable HVQRParseISO8601Date(NSString * _Nullable str) {
    if (![str isKindOfClass:[NSString class]] || !str.length) return nil;
    NSISO8601DateFormatter *fmt = [NSISO8601DateFormatter new];
    fmt.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    NSDate *d = [fmt dateFromString:str];
    if (!d) {
        fmt.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        d = [fmt dateFromString:str];
    }
    return d;
}

static NSString *HVQRSHA256(NSString *input) {
    NSData *utf8 = [input dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(utf8.bytes, (CC_LONG)utf8.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSUInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString *HVQRFileNameForKey(NSString *prefix, NSString *key) {
    return [HVQRSHA256([prefix stringByAppendingString:key]) stringByAppendingString:@".bin"];
}

/// Checks image magic bytes when Content-Type isn't explicitly `image/*`.
static NSString * _Nullable HVQRInferImageContentType(NSData *data) {
    NSUInteger len = data.length;
    if (len < 16) return nil;
    const uint8_t *b = (const uint8_t *)data.bytes;
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) return @"image/png";
    if (b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return @"image/jpeg";
    if (memcmp(b, "GIF8", 4) == 0) return @"image/gif";
    if (memcmp(b, "RIFF", 4) == 0 && memcmp(b + 8, "WEBP", 4) == 0) return @"image/webp";
    if (b[0] == 'B' && b[1] == 'M') return @"image/bmp";

    NSUInteger i = 0;
    while (i < len && i < 64 && isspace(b[i])) i++;
    if (len - i >= 5 && (strncasecmp((const char *)(b + i), "<svg", 4) == 0 ||
                         strncasecmp((const char *)(b + i), "<?xml", 5) == 0)) {
        return @"image/svg+xml";
    }
    return nil;
}

#pragma mark - Models

@implementation HVQRCachedResponse

- (instancetype)initWithData:(NSData *)data
                  statusCode:(NSInteger)statusCode
                 contentType:(NSString *)contentType
                    cachedAt:(NSDate *)cachedAt
                   expiresAt:(NSDate *)expiresAt
                    imageURL:(nullable NSString *)imageURL
                     iconURL:(nullable NSString *)iconURL {
    if ((self = [super init])) {
        _data = data;
        _statusCode = statusCode;
        _contentType = [contentType copy];
        _cachedAt = cachedAt;
        _expiresAt = expiresAt;
        _imageURL = [imageURL copy];
        _iconURL = [iconURL copy];
    }
    return self;
}

@end

@interface HVQRCacheEntry : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, assign) BOOL isImage;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, assign) NSInteger statusCode;
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic, strong) NSDate *cachedAt;
@property (nonatomic, strong) NSDate *expiresAt;
@property (nonatomic, copy, nullable) NSString *imageURL;
@property (nonatomic, copy, nullable) NSString *iconURL;
@end

@implementation HVQRCacheEntry
@end

@interface HVQRPersistSnapshot : NSObject
@property (nonatomic, strong) NSURL *storageDir;
@property (nonatomic, strong) NSDictionary *indexDict;
@property (nonatomic, copy) NSArray<NSString *> *filesToDelete;
@property (nonatomic, copy, nullable) NSString *writeFileName;
@property (nonatomic, strong, nullable) NSData *writeData;
@end

@implementation HVQRPersistSnapshot
@end

#pragma mark - HVQRCache

@implementation HVQRCache {
    NSLock *_lock;
    NSLock *_loadLock;
    dispatch_queue_t _ioQueue;
    NSURL *_storageDir;
    BOOL _loaded;
    NSMutableDictionary<NSString *, HVQRCacheEntry *> *_apiEntries;
    NSMutableDictionary<NSString *, HVQRCacheEntry *> *_imageEntries;
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *_trackedImageToAPIKeys;
    NSMutableDictionary<NSString *, NSData *> *_memoryBodies;
    NSMutableOrderedSet<NSString *> *_memoryOrder;
}

+ (instancetype)shared {
    static HVQRCache *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [HVQRCache new]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        _loadLock = [NSLock new];
        _ioQueue = dispatch_queue_create("honestvinted.qrcache.io", DISPATCH_QUEUE_SERIAL);
        _cacheMaxAge = kHVQRDefaultMaxAge;
        _imageGraceAge = kHVQRDefaultImageGraceAge;
        _apiEntries = [NSMutableDictionary new];
        _imageEntries = [NSMutableDictionary new];
        _trackedImageToAPIKeys = [NSMutableDictionary new];
        _memoryBodies = [NSMutableDictionary new];
        _memoryOrder = [NSMutableOrderedSet new];
    }
    return self;
}

+ (nullable NSString *)apiCacheKeyForURL:(nullable NSURL *)url {
    if (!url || !HVQRIsVintedAPIHost(url.host)) return nil;
    NSArray<NSString *> *parts = HVQRPathSegments(url);
    if (parts.count < 4) return nil;
    NSUInteger n = parts.count;
    if (![parts[n - 4].lowercaseString isEqualToString:@"transactions"]) return nil;
    NSString *txId = parts[n - 3];
    if (!txId.length) return nil;
    if (![parts[n - 2].lowercaseString isEqualToString:@"shipment"]) return nil;
    NSString *leaf = parts[n - 1].lowercaseString;
    if ([leaf isEqualToString:@"digital_label"] ||
        [leaf isEqualToString:@"parcel_collection_code"] ||
        [leaf isEqualToString:@"pdf_label"] ||
        [leaf isEqualToString:@"parcel_collection_code_pdf"]) {
        return [NSString stringWithFormat:@"%@:%@", leaf, txId];
    }
    return nil;
}

- (void)setStorageDirectoryURL:(nullable NSURL *)dirURL {
    [_lock lock];
    BOOL same = (_storageDir == nil && dirURL == nil) || (_storageDir && dirURL && [_storageDir isEqual:dirURL]);
    if (!same) {
        _storageDir = [dirURL copy];
        [_apiEntries removeAllObjects];
        [_imageEntries removeAllObjects];
        [_trackedImageToAPIKeys removeAllObjects];
        [_memoryBodies removeAllObjects];
        [_memoryOrder removeAllObjects];
        _loaded = (dirURL == nil);
    }
    [_lock unlock];
}

- (void)preload {
    [self ensureLoaded];
}

#pragma mark - Locking & persistence helpers

- (void)cacheMemoryBodyLocked:(nullable NSData *)data forFileName:(NSString *)fileName {
    if (!data || !fileName.length) return;
    [_memoryOrder removeObject:fileName];
    [_memoryOrder addObject:fileName];
    _memoryBodies[fileName] = data;
    while (_memoryBodies.count > kHVQRMaxMemoryBodies && _memoryOrder.count) {
        NSString *oldest = _memoryOrder.firstObject;
        [_memoryOrder removeObjectAtIndex:0];
        [_memoryBodies removeObjectForKey:oldest];
    }
}

- (void)dropMemoryBodyLockedForFileName:(NSString *)fileName {
    if (!fileName.length) return;
    [_memoryBodies removeObjectForKey:fileName];
    [_memoryOrder removeObject:fileName];
}

- (void)attachImageRefLocked:(nullable NSString *)imgURL forAPIKey:(NSString *)apiKey {
    if (!HVQRIsHTTPURLString(imgURL) || !apiKey.length) return;
    NSMutableSet<NSString *> *refs = _trackedImageToAPIKeys[imgURL];
    if (!refs) {
        refs = [NSMutableSet new];
        _trackedImageToAPIKeys[imgURL] = refs;
    }
    [refs addObject:apiKey];
}

- (void)attachAPIEntryLocked:(HVQRCacheEntry *)entry {
    [self attachImageRefLocked:entry.imageURL forAPIKey:entry.key];
    [self attachImageRefLocked:entry.iconURL forAPIKey:entry.key];
}

- (void)detachImageRefLocked:(nullable NSString *)imgURL
                   forAPIKey:(NSString *)apiKey
               filesToDelete:(NSMutableArray<NSString *> *)filesToDelete {
    if (!imgURL.length || !apiKey.length) return;
    NSMutableSet<NSString *> *refs = _trackedImageToAPIKeys[imgURL];
    if (!refs) return;
    [refs removeObject:apiKey];
    if (refs.count == 0) {
        [_trackedImageToAPIKeys removeObjectForKey:imgURL];
        HVQRCacheEntry *imgEntry = _imageEntries[imgURL];
        if (imgEntry) {
            [filesToDelete addObject:imgEntry.fileName];
            [self dropMemoryBodyLockedForFileName:imgEntry.fileName];
            [_imageEntries removeObjectForKey:imgURL];
        }
    }
}

- (void)removeAPIEntryLockedForKey:(NSString *)key filesToDelete:(NSMutableArray<NSString *> *)filesToDelete {
    HVQRCacheEntry *entry = _apiEntries[key];
    if (!entry) return;
    [filesToDelete addObject:entry.fileName];
    [self dropMemoryBodyLockedForFileName:entry.fileName];
    [_apiEntries removeObjectForKey:key];
    [self detachImageRefLocked:entry.imageURL forAPIKey:key filesToDelete:filesToDelete];
    if (entry.iconURL && ![entry.iconURL isEqualToString:entry.imageURL ?: @""]) {
        [self detachImageRefLocked:entry.iconURL forAPIKey:key filesToDelete:filesToDelete];
    }
}

- (void)removeImageEntryLockedForKey:(NSString *)urlKey filesToDelete:(NSMutableArray<NSString *> *)filesToDelete {
    HVQRCacheEntry *entry = _imageEntries[urlKey];
    if (!entry) return;
    [filesToDelete addObject:entry.fileName];
    [self dropMemoryBodyLockedForFileName:entry.fileName];
    [_imageEntries removeObjectForKey:urlKey];
}

- (void)evictOldestAPIEntriesLockedKeeping:(NSUInteger)maxCount filesToDelete:(NSMutableArray<NSString *> *)filesToDelete {
    if (_apiEntries.count <= maxCount) return;
    NSArray<HVQRCacheEntry *> *sorted = [_apiEntries.allValues sortedArrayUsingComparator:^NSComparisonResult(HVQRCacheEntry *a, HVQRCacheEntry *b) {
        return [a.cachedAt compare:b.cachedAt];
    }];
    NSUInteger toRemove = _apiEntries.count - maxCount;
    for (NSUInteger i = 0; i < toRemove && i < sorted.count; i++) {
        [self removeAPIEntryLockedForKey:sorted[i].key filesToDelete:filesToDelete];
    }
}

- (void)evictOldestImageEntriesLockedKeeping:(NSUInteger)maxCount filesToDelete:(NSMutableArray<NSString *> *)filesToDelete {
    if (_imageEntries.count <= maxCount) return;
    NSArray<HVQRCacheEntry *> *sorted = [_imageEntries.allValues sortedArrayUsingComparator:^NSComparisonResult(HVQRCacheEntry *a, HVQRCacheEntry *b) {
        return [a.cachedAt compare:b.cachedAt];
    }];
    NSUInteger toRemove = _imageEntries.count - maxCount;
    for (NSUInteger i = 0; i < toRemove && i < sorted.count; i++) {
        [self removeImageEntryLockedForKey:sorted[i].key filesToDelete:filesToDelete];
    }
}

- (NSDictionary *)encodeEntryLocked:(HVQRCacheEntry *)e {
    NSMutableDictionary *d = [@{
        @"fileName": e.fileName,
        @"statusCode": @(e.statusCode),
        @"contentType": e.contentType,
        @"cachedAt": e.cachedAt,
        @"expiresAt": e.expiresAt,
    } mutableCopy];
    if (e.imageURL.length) d[@"imageURL"] = e.imageURL;
    if (e.iconURL.length) d[@"iconURL"] = e.iconURL;
    return d;
}

- (nullable HVQRCacheEntry *)decodeEntry:(NSDictionary *)d key:(NSString *)key isImage:(BOOL)isImage {
    if (![d isKindOfClass:[NSDictionary class]] || !key.length) return nil;
    NSString *fileName = d[@"fileName"];
    NSNumber *status = d[@"statusCode"];
    NSString *contentType = d[@"contentType"];
    NSDate *cachedAt = d[@"cachedAt"];
    NSDate *expiresAt = d[@"expiresAt"];
    if (![fileName isKindOfClass:[NSString class]] || !fileName.length ||
        ![status isKindOfClass:[NSNumber class]] ||
        ![contentType isKindOfClass:[NSString class]] || !contentType.length ||
        ![cachedAt isKindOfClass:[NSDate class]] ||
        ![expiresAt isKindOfClass:[NSDate class]]) {
        return nil;
    }
    HVQRCacheEntry *e = [HVQRCacheEntry new];
    e.key = key;
    e.isImage = isImage;
    e.fileName = fileName;
    e.statusCode = status.integerValue;
    e.contentType = contentType;
    e.cachedAt = cachedAt;
    e.expiresAt = expiresAt;
    NSString *imageURL = d[@"imageURL"];
    NSString *iconURL = d[@"iconURL"];
    if ([imageURL isKindOfClass:[NSString class]] && imageURL.length) e.imageURL = imageURL;
    if ([iconURL isKindOfClass:[NSString class]] && iconURL.length) e.iconURL = iconURL;
    return e;
}

- (nullable HVQRPersistSnapshot *)snapshotLockedWithWriteFile:(nullable NSString *)writeFile
                                                    writeData:(nullable NSData *)writeData
                                                filesToDelete:(nullable NSArray<NSString *> *)filesToDelete {
    if (!_storageDir) return nil;
    NSMutableDictionary *apiDict = [NSMutableDictionary dictionaryWithCapacity:_apiEntries.count];
    [_apiEntries enumerateKeysAndObjectsUsingBlock:^(NSString *k, HVQRCacheEntry *e, BOOL *stop) {
        apiDict[k] = [self encodeEntryLocked:e];
    }];
    NSMutableDictionary *imgDict = [NSMutableDictionary dictionaryWithCapacity:_imageEntries.count];
    [_imageEntries enumerateKeysAndObjectsUsingBlock:^(NSString *k, HVQRCacheEntry *e, BOOL *stop) {
        imgDict[k] = [self encodeEntryLocked:e];
    }];
    HVQRPersistSnapshot *snap = [HVQRPersistSnapshot new];
    snap.storageDir = _storageDir;
    snap.indexDict = @{@"version": @1, @"api": apiDict, @"images": imgDict};
    snap.filesToDelete = filesToDelete ?: @[];
    snap.writeFileName = writeFile;
    snap.writeData = writeData;
    return snap;
}

- (void)enqueuePersistSnapshot:(nullable HVQRPersistSnapshot *)snap {
    if (!snap) return;
    dispatch_async(_ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtURL:snap.storageDir withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *fileName in snap.filesToDelete) {
            if (snap.writeFileName && [fileName isEqualToString:snap.writeFileName]) continue;
            [fm removeItemAtURL:[snap.storageDir URLByAppendingPathComponent:fileName] error:nil];
        }
        if (snap.writeFileName.length && snap.writeData) {
            [snap.writeData writeToURL:[snap.storageDir URLByAppendingPathComponent:snap.writeFileName]
                               options:NSDataWritingAtomic
                                 error:nil];
        }
        [snap.indexDict writeToURL:[snap.storageDir URLByAppendingPathComponent:@"index.plist"] atomically:YES];
    });
}

- (void)ensureLoaded {
    [_lock lock];
    BOOL skip = _loaded || !_storageDir;
    NSURL *targetDir = _storageDir;
    [_lock unlock];
    if (skip) return;

    [_loadLock lock];
    [_lock lock];
    skip = _loaded || !_storageDir || ![_storageDir isEqual:targetDir];
    targetDir = _storageDir;
    [_lock unlock];
    if (skip || !targetDir) {
        [_loadLock unlock];
        return;
    }

    // Drain any prior clearCache/write tasks before reading disk (safe: _lock is not held).
    dispatch_sync(_ioQueue, ^{});

    NSURL *indexURL = [targetDir URLByAppendingPathComponent:@"index.plist"];
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfURL:indexURL];
    NSArray<NSURL *> *dirFiles = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:targetDir
                                                             includingPropertiesForKeys:nil
                                                                                options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                  error:nil];
    NSDate *now = [NSDate date];
    NSMutableDictionary<NSString *, HVQRCacheEntry *> *loadedAPI = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, HVQRCacheEntry *> *loadedImages = [NSMutableDictionary new];
    NSMutableSet<NSString *> *referencedFiles = [NSMutableSet new];
    __block BOOL needsRewrite = NO;

    if ([saved isKindOfClass:[NSDictionary class]]) {
        NSDictionary *apiRaw = [saved[@"api"] isKindOfClass:[NSDictionary class]] ? saved[@"api"] : @{};
        [apiRaw enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if (![k isKindOfClass:[NSString class]]) return;
            HVQRCacheEntry *e = [self decodeEntry:v key:k isImage:NO];
            if (!e || [e.expiresAt compare:now] != NSOrderedDescending) {
                needsRewrite = YES;
                return;
            }
            loadedAPI[k] = e;
            [referencedFiles addObject:e.fileName];
        }];

        NSDictionary *imgRaw = [saved[@"images"] isKindOfClass:[NSDictionary class]] ? saved[@"images"] : @{};
        [imgRaw enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if (![k isKindOfClass:[NSString class]]) return;
            HVQRCacheEntry *e = [self decodeEntry:v key:k isImage:YES];
            if (!e || [e.expiresAt compare:now] != NSOrderedDescending) {
                needsRewrite = YES;
                return;
            }
            loadedImages[k] = e;
            [referencedFiles addObject:e.fileName];
        }];
    }

    NSMutableArray<NSString *> *orphanFiles = [NSMutableArray new];
    for (NSURL *fileURL in dirFiles) {
        NSString *name = fileURL.lastPathComponent;
        if ([name isEqualToString:@"index.plist"]) continue;
        if ([name.pathExtension isEqualToString:@"bin"] && ![referencedFiles containsObject:name]) {
            [orphanFiles addObject:name];
        }
    }

    HVQRPersistSnapshot *snap = nil;
    [_lock lock];
    if (!_loaded && [_storageDir isEqual:targetDir]) {
        NSMutableArray<NSString *> *evictedFiles = [NSMutableArray new];
        [_apiEntries addEntriesFromDictionary:loadedAPI];
        [_imageEntries addEntriesFromDictionary:loadedImages];
        for (HVQRCacheEntry *e in _apiEntries.allValues) {
            [self attachAPIEntryLocked:e];
        }
        [self evictOldestAPIEntriesLockedKeeping:kHVQRMaxAPIEntries filesToDelete:evictedFiles];
        [self evictOldestImageEntriesLockedKeeping:kHVQRMaxImageEntries filesToDelete:evictedFiles];
        _loaded = YES;
        if (needsRewrite || orphanFiles.count || evictedFiles.count) {
            [orphanFiles addObjectsFromArray:evictedFiles];
            snap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:orphanFiles];
        }
    }
    [_lock unlock];

    [self enqueuePersistSnapshot:snap];
    [_loadLock unlock];
}

#pragma mark - Public API

- (BOOL)isTrackedImageURL:(nullable NSURL *)url {
    NSString *urlKey = url.absoluteString;
    if (!urlKey.length) return NO;
    [self ensureLoaded];
    [_lock lock];
    BOOL tracked = (_trackedImageToAPIKeys[urlKey].count > 0) || (_imageEntries[urlKey] != nil);
    [_lock unlock];
    return tracked;
}

- (nullable HVQRCachedResponse *)cachedAPIResponseForURL:(nullable NSURL *)url {
    NSString *key = [HVQRCache apiCacheKeyForURL:url];
    if (!key) return nil;
    [self ensureLoaded];

    NSDate *now = [NSDate date];
    HVQRCacheEntry *entry = nil;
    NSData *body = nil;
    NSURL *apiFileURL = nil;
    BOOL needsHTTPImage = NO;
    BOOL hasMemImage = NO;
    BOOL exceededGrace = NO;
    NSString *imgKey = nil;
    NSString *imgFileName = nil;
    NSURL *imgFileURL = nil;
    HVQRPersistSnapshot *expiredSnap = nil;

    [_lock lock];
    entry = _apiEntries[key];
    if (!entry) {
        [_lock unlock];
        return nil;
    }
    if ([entry.expiresAt compare:now] != NSOrderedDescending) {
        NSMutableArray<NSString *> *del = [NSMutableArray new];
        [self removeAPIEntryLockedForKey:key filesToDelete:del];
        expiredSnap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:del];
        [_lock unlock];
        [self enqueuePersistSnapshot:expiredSnap];
        return nil;
    }

    needsHTTPImage = HVQRIsHTTPURLString(entry.imageURL);
    imgKey = entry.imageURL;
    NSTimeInterval grace = self.imageGraceAge;
    exceededGrace = (grace <= 0) || ([now timeIntervalSinceDate:entry.cachedAt] > grace);
    if (needsHTTPImage) {
        HVQRCacheEntry *imgEntry = _imageEntries[imgKey];
        if (imgEntry && [imgEntry.expiresAt compare:now] == NSOrderedDescending) {
            imgFileName = imgEntry.fileName;
            if (_memoryBodies[imgFileName]) {
                hasMemImage = YES;
            } else if (_storageDir) {
                imgFileURL = [_storageDir URLByAppendingPathComponent:imgFileName];
            }
        }
        if (!hasMemImage && !imgFileURL && exceededGrace) {
            [self attachAPIEntryLocked:entry];
            [_lock unlock];
            return nil;
        }
    }

    [self attachAPIEntryLocked:entry];
    body = _memoryBodies[entry.fileName];
    if (!body && _storageDir) {
        apiFileURL = [_storageDir URLByAppendingPathComponent:entry.fileName];
    }
    [_lock unlock];

    if (needsHTTPImage && !hasMemImage && imgFileURL) {
        BOOL imgFileExists = [[NSFileManager defaultManager] fileExistsAtPath:imgFileURL.path];
        if (!imgFileExists) {
            HVQRPersistSnapshot *imgSnap = nil;
            [_lock lock];
            HVQRCacheEntry *curImg = _imageEntries[imgKey];
            if (curImg && [curImg.fileName isEqualToString:imgFileName]) {
                NSMutableArray<NSString *> *del = [NSMutableArray new];
                [self removeImageEntryLockedForKey:imgKey filesToDelete:del];
                imgSnap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:del];
            }
            [_lock unlock];
            [self enqueuePersistSnapshot:imgSnap];
            if (exceededGrace) return nil;
        }
    }

    if (!body && apiFileURL) {
        body = [NSData dataWithContentsOfURL:apiFileURL];
        if (body) {
            [_lock lock];
            if (_apiEntries[key] == entry) {
                [self cacheMemoryBodyLocked:body forFileName:entry.fileName];
            }
            [_lock unlock];
        }
    }

    if (!body) {
        HVQRPersistSnapshot *missingSnap = nil;
        [_lock lock];
        if (_apiEntries[key] == entry) {
            NSMutableArray<NSString *> *del = [NSMutableArray new];
            [self removeAPIEntryLockedForKey:key filesToDelete:del];
            missingSnap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:del];
        }
        [_lock unlock];
        [self enqueuePersistSnapshot:missingSnap];
        return nil;
    }

    return [[HVQRCachedResponse alloc] initWithData:body
                                         statusCode:entry.statusCode
                                        contentType:entry.contentType
                                           cachedAt:entry.cachedAt
                                          expiresAt:entry.expiresAt
                                           imageURL:entry.imageURL
                                            iconURL:entry.iconURL];
}

- (nullable HVQRCachedResponse *)cachedImageResponseForURL:(nullable NSURL *)url {
    NSString *urlKey = url.absoluteString;
    if (!urlKey.length) return nil;
    [self ensureLoaded];

    NSDate *now = [NSDate date];
    HVQRCacheEntry *entry = nil;
    NSData *body = nil;
    NSURL *fileURL = nil;
    HVQRPersistSnapshot *expiredSnap = nil;

    [_lock lock];
    entry = _imageEntries[urlKey];
    if (!entry) {
        [_lock unlock];
        return nil;
    }
    if ([entry.expiresAt compare:now] != NSOrderedDescending) {
        NSMutableArray<NSString *> *del = [NSMutableArray new];
        [self removeImageEntryLockedForKey:urlKey filesToDelete:del];
        expiredSnap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:del];
        [_lock unlock];
        [self enqueuePersistSnapshot:expiredSnap];
        return nil;
    }
    body = _memoryBodies[entry.fileName];
    if (!body && _storageDir) {
        fileURL = [_storageDir URLByAppendingPathComponent:entry.fileName];
    }
    [_lock unlock];

    if (!body && fileURL) {
        body = [NSData dataWithContentsOfURL:fileURL];
        if (body) {
            [_lock lock];
            if (_imageEntries[urlKey] == entry) {
                [self cacheMemoryBodyLocked:body forFileName:entry.fileName];
            }
            [_lock unlock];
        }
    }

    if (!body) {
        HVQRPersistSnapshot *missingSnap = nil;
        [_lock lock];
        if (_imageEntries[urlKey] == entry) {
            NSMutableArray<NSString *> *del = [NSMutableArray new];
            [self removeImageEntryLockedForKey:urlKey filesToDelete:del];
            missingSnap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:del];
        }
        [_lock unlock];
        [self enqueuePersistSnapshot:missingSnap];
        return nil;
    }

    return [[HVQRCachedResponse alloc] initWithData:body
                                         statusCode:entry.statusCode
                                        contentType:entry.contentType
                                           cachedAt:entry.cachedAt
                                          expiresAt:entry.expiresAt
                                           imageURL:nil
                                            iconURL:nil];
}

- (BOOL)storeAPIResponseData:(NSData *)data
                  statusCode:(NSInteger)statusCode
                 contentType:(nullable NSString *)contentType
                      forURL:(nullable NSURL *)url {
    NSString *key = [HVQRCache apiCacheKeyForURL:url];
    if (!key || statusCode < 200 || statusCode >= 300) return NO;
    if (data.length < 2 || data.length > kHVQRMaxAPIBytes) return NO;

    NSError *jsonError = nil;
    id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (jsonError || ![rootObj isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *root = (NSDictionary *)rootObj;

    NSDate *now = [NSDate date];
    NSTimeInterval maxAge = self.cacheMaxAge;
    if (maxAge <= 0) return NO;
    NSDate *expiresAt = [now dateByAddingTimeInterval:maxAge];
    NSString *imageURL = nil;
    NSString *iconURL = nil;

    if ([key hasPrefix:@"digital_label:"]) {
        id dlObj = root[@"digital_label"];
        if (![dlObj isKindOfClass:[NSDictionary class]]) return NO;
        NSDictionary *dl = (NSDictionary *)dlObj;
        imageURL = HVQRStringField(dl, @"image_url", @"imageUrl");
        NSString *code = HVQRStringField(dl, @"code", @"code");
        if (!imageURL.length && !code.length) return NO;
        iconURL = HVQRStringField(dl, @"label_icon", @"labelIcon");
        NSString *expStr = HVQRStringField(dl, @"expiration_date", @"expirationDate");
        NSDate *expDate = HVQRParseISO8601Date(expStr);
        if (expDate) {
            if ([expDate compare:now] != NSOrderedDescending) return NO;
            if ([expDate compare:expiresAt] == NSOrderedAscending) expiresAt = expDate;
        }
    } else if ([key hasPrefix:@"parcel_collection_code:"]) {
        id pccObj = root[@"parcel_collection_code"];
        if (![pccObj isKindOfClass:[NSDictionary class]]) return NO;
        NSDictionary *pcc = (NSDictionary *)pccObj;
        imageURL = HVQRStringField(pcc, @"image_url", @"imageUrl");
        NSString *code = HVQRStringField(pcc, @"code", @"code");
        if (!imageURL.length && !code.length) return NO;
    } else {
        id fileObj = root[@"file"];
        if (![fileObj isKindOfClass:[NSDictionary class]]) return NO;
        NSString *fileData = HVQRStringField((NSDictionary *)fileObj, @"data", @"data");
        if (!fileData.length) return NO;
    }

    NSString *resolvedType = contentType.length ? contentType : @"application/json; charset=utf-8";
    NSString *fileName = HVQRFileNameForKey(@"api:", key);
    NSData *bodyCopy = [data copy];

    HVQRCacheEntry *entry = [HVQRCacheEntry new];
    entry.key = key;
    entry.isImage = NO;
    entry.fileName = fileName;
    entry.statusCode = statusCode;
    entry.contentType = resolvedType;
    entry.cachedAt = now;
    entry.expiresAt = expiresAt;
    entry.imageURL = imageURL;
    entry.iconURL = iconURL;

    [self ensureLoaded];
    NSMutableArray<NSString *> *filesToDelete = [NSMutableArray new];
    HVQRPersistSnapshot *snap = nil;

    [_lock lock];
    HVQRCacheEntry *old = _apiEntries[key];
    if (old) {
        // Same key shares `fileName`, so only detach URLs that changed.
        if (old.imageURL && ![old.imageURL isEqualToString:imageURL ?: @""] &&
            ![old.imageURL isEqualToString:iconURL ?: @""]) {
            [self detachImageRefLocked:old.imageURL forAPIKey:key filesToDelete:filesToDelete];
        }
        if (old.iconURL && ![old.iconURL isEqualToString:old.imageURL ?: @""] &&
            ![old.iconURL isEqualToString:imageURL ?: @""] &&
            ![old.iconURL isEqualToString:iconURL ?: @""]) {
            [self detachImageRefLocked:old.iconURL forAPIKey:key filesToDelete:filesToDelete];
        }
    } else if (_apiEntries.count >= kHVQRMaxAPIEntries) {
        [self evictOldestAPIEntriesLockedKeeping:kHVQRMaxAPIEntries - 1 filesToDelete:filesToDelete];
    }
    _apiEntries[key] = entry;
    [self attachAPIEntryLocked:entry];
    [self cacheMemoryBodyLocked:bodyCopy forFileName:fileName];
    snap = [self snapshotLockedWithWriteFile:fileName writeData:bodyCopy filesToDelete:filesToDelete];
    [_lock unlock];

    [self enqueuePersistSnapshot:snap];
    return YES;
}

- (BOOL)storeImageData:(NSData *)data
            statusCode:(NSInteger)statusCode
           contentType:(nullable NSString *)contentType
                forURL:(nullable NSURL *)url {
    NSString *urlKey = url.absoluteString;
    if (!urlKey.length || statusCode < 200 || statusCode >= 300) return NO;
    if (data.length < 16 || data.length > kHVQRMaxImageBytes) return NO;

    NSString *lowerType = contentType.lowercaseString ?: @"";
    if ([lowerType containsString:@"text/html"] ||
        [lowerType containsString:@"text/plain"] ||
        [lowerType containsString:@"application/json"]) {
        return NO;
    }

    NSString *resolvedType = nil;
    if ([lowerType hasPrefix:@"image/"]) {
        resolvedType = contentType;
    } else {
        NSString *inferred = HVQRInferImageContentType(data);
        if (!inferred) return NO;
        resolvedType = contentType.length ? contentType : inferred;
    }

    NSDate *now = [NSDate date];
    NSTimeInterval maxAge = self.cacheMaxAge;
    if (maxAge <= 0) return NO;
    NSDate *expiresAt = [now dateByAddingTimeInterval:maxAge];
    NSString *fileName = HVQRFileNameForKey(@"img:", urlKey);
    NSData *bodyCopy = [data copy];

    [self ensureLoaded];
    NSMutableArray<NSString *> *filesToDelete = [NSMutableArray new];
    HVQRPersistSnapshot *snap = nil;

    [_lock lock];
    NSSet<NSString *> *parents = _trackedImageToAPIKeys[urlKey];
    if (parents.count) {
        NSDate *latestParentExpiry = nil;
        for (NSString *apiKey in parents) {
            HVQRCacheEntry *parent = _apiEntries[apiKey];
            if (!parent || [parent.expiresAt compare:now] != NSOrderedDescending) continue;
            if (!latestParentExpiry || [parent.expiresAt compare:latestParentExpiry] == NSOrderedDescending) {
                latestParentExpiry = parent.expiresAt;
            }
        }
        if (!latestParentExpiry) {
            [_lock unlock];
            return NO;
        }
        if ([latestParentExpiry compare:expiresAt] == NSOrderedAscending) {
            expiresAt = latestParentExpiry;
        }
    }

    if (!_imageEntries[urlKey] && _imageEntries.count >= kHVQRMaxImageEntries) {
        [self evictOldestImageEntriesLockedKeeping:kHVQRMaxImageEntries - 1 filesToDelete:filesToDelete];
    }

    HVQRCacheEntry *entry = [HVQRCacheEntry new];
    entry.key = urlKey;
    entry.isImage = YES;
    entry.fileName = fileName;
    entry.statusCode = statusCode;
    entry.contentType = resolvedType;
    entry.cachedAt = now;
    entry.expiresAt = expiresAt;
    _imageEntries[urlKey] = entry;

    [self cacheMemoryBodyLocked:bodyCopy forFileName:fileName];
    snap = [self snapshotLockedWithWriteFile:fileName writeData:bodyCopy filesToDelete:filesToDelete];
    [_lock unlock];

    [self enqueuePersistSnapshot:snap];
    return YES;
}

- (void)handleImageFetchFailureForURL:(nullable NSURL *)url statusCode:(NSInteger)statusCode {
    if (statusCode < 400 || statusCode >= 500) return;
    NSString *urlKey = url.absoluteString;
    if (!urlKey.length) return;
    [self ensureLoaded];

    NSMutableArray<NSString *> *filesToDelete = [NSMutableArray new];
    HVQRPersistSnapshot *snap = nil;

    [_lock lock];
    NSArray<NSString *> *apiKeys = [_trackedImageToAPIKeys[urlKey] allObjects];
    for (NSString *apiKey in apiKeys) {
        [self removeAPIEntryLockedForKey:apiKey filesToDelete:filesToDelete];
    }
    if (_imageEntries[urlKey]) {
        [self removeImageEntryLockedForKey:urlKey filesToDelete:filesToDelete];
    }
    if (filesToDelete.count || apiKeys.count) {
        snap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:filesToDelete];
    }
    [_lock unlock];

    [self enqueuePersistSnapshot:snap];
}

- (void)invalidateForMutationRequest:(nullable NSURLRequest *)request {
    NSURL *url = request.URL;
    if (!url || !HVQRIsVintedAPIHost(url.host)) return;
    NSString *method = (request.HTTPMethod ?: @"GET").uppercaseString;
    if ([method isEqualToString:@"GET"] || [method isEqualToString:@"HEAD"] || [method isEqualToString:@"OPTIONS"]) {
        return;
    }

    NSArray<NSString *> *parts = HVQRPathSegments(url);
    NSString *lowerPath = url.path.lowercaseString ?: @"";

    if ([lowerPath containsString:@"/logout"] ||
        [lowerPath containsString:@"/oauth/revoke"] ||
        [parts.lastObject.lowercaseString isEqualToString:@"sessions"]) {
        [self clearCache];
        return;
    }

    [self ensureLoaded];

    NSString *txId = nil;
    for (NSUInteger i = 0; i + 2 < parts.count; i++) {
        if ([parts[i].lowercaseString isEqualToString:@"transactions"] &&
            [parts[i + 2].lowercaseString isEqualToString:@"shipment"] &&
            parts[i + 1].length > 0) {
            txId = parts[i + 1];
            break;
        }
    }

    NSMutableArray<NSString *> *filesToDelete = [NSMutableArray new];
    HVQRPersistSnapshot *snap = nil;

    [_lock lock];
    if (txId.length) {
        for (NSString *leaf in @[@"digital_label", @"parcel_collection_code", @"pdf_label", @"parcel_collection_code_pdf"]) {
            NSString *k = [NSString stringWithFormat:@"%@:%@", leaf, txId];
            [self removeAPIEntryLockedForKey:k filesToDelete:filesToDelete];
        }
    } else if ([lowerPath containsString:@"deadline_extension"] ||
               [lowerPath containsString:@"carrier_change_request"] ||
               [lowerPath containsString:@"shipment_cancellation"] ||
               [lowerPath containsString:@"/shipment/order"]) {
        for (NSString *k in [_apiEntries.allKeys copy]) {
            if ([k hasPrefix:@"digital_label:"] || [k hasPrefix:@"pdf_label:"]) {
                [self removeAPIEntryLockedForKey:k filesToDelete:filesToDelete];
            }
        }
    }
    if (filesToDelete.count) {
        snap = [self snapshotLockedWithWriteFile:nil writeData:nil filesToDelete:filesToDelete];
    }
    [_lock unlock];

    [self enqueuePersistSnapshot:snap];
}

- (void)clearCache {
    [_lock lock];
    [_apiEntries removeAllObjects];
    [_imageEntries removeAllObjects];
    [_trackedImageToAPIKeys removeAllObjects];
    [_memoryBodies removeAllObjects];
    [_memoryOrder removeAllObjects];
    _loaded = YES;
    NSURL *dir = _storageDir;
    [_lock unlock];

    if (dir) {
        dispatch_async(_ioQueue, ^{
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:dir
                                        includingPropertiesForKeys:nil
                                                           options:0
                                                             error:nil];
            for (NSURL *f in files) {
                [fm removeItemAtURL:f error:nil];
            }
            [fm removeItemAtURL:dir error:nil];
        });
    }
}

- (void)flush {
    dispatch_sync(_ioQueue, ^{});
}

- (NSDictionary<NSString *, id> *)statsSnapshot {
    [_lock lock];
    NSDictionary *out = @{
        @"qrCacheAPIEntries": @(_apiEntries.count),
        @"qrCacheImageEntries": @(_imageEntries.count),
        @"qrCacheMemoryBodies": @(_memoryBodies.count),
    };
    [_lock unlock];
    return out;
}

@end
