#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^TCLogBlock)(NSString *line);

/// TweakCore's only kernel primitive: Terminus KRW.
/// No ucred, SPTM, launchd or root-daemon mutation is implemented anywhere
/// in TweakCore. All process targeting is restricted to mobile processes.
@interface TCKernel : NSObject
@property (atomic, readonly, getter=isReady) BOOL ready;
@property (atomic, readonly) uint64_t kernelSlide;
@property (atomic, readonly) uint64_t kernelBase;
@property (atomic, readonly, copy) NSString *profileIdentifier;
@property (atomic, copy, nullable) TCLogBlock logger;
@property (nonatomic, readonly, copy) NSString *markerPath;

+ (instancetype)shared;

- (BOOL)start:(NSError **)error;
- (void)stop;
- (BOOL)readAddress:(uint64_t)address buffer:(void *)buffer size:(size_t)size;
/// Age of the long-lived bulk read session in seconds (0 when none is open).
@property (nonatomic, readonly) NSTimeInterval bulkSessionAgeSeconds;
/// How many times the bulk read session has been renewed after a failure.
@property (nonatomic, readonly) NSUInteger bulkSessionRefreshCount;
/// Error text from the most recent failed kernel read (empty after a success).
@property (nonatomic, copy, readonly) NSString *lastReadError;
/// Probe reads around the kernel image and allproc; each line reports
/// ok/value/err so DIAG shows whether failures are session-wide or address
/// specific. Reading is read-only.
- (NSArray<NSString *> *)diagnoseKernelReadsIncludingAllproc:(uint64_t)allproc;
- (BOOL)read64:(uint64_t)address value:(uint64_t *)value;
- (uint64_t)read64OrZero:(uint64_t)address;
- (uint32_t)read32OrZero:(uint64_t)address;
- (BOOL)write64:(uint64_t)address value:(uint64_t)value observed:(BOOL)observed;
- (BOOL)writeBuffer:(uint64_t)address input:(const void *)input size:(size_t)size;
- (BOOL)zero64:(uint64_t)address;
- (BOOL)kmax64:(uint64_t)address value:(uint64_t)value;
- (void)clearStaleMarkerIfNeeded;
@end

NS_ASSUME_NONNULL_END
