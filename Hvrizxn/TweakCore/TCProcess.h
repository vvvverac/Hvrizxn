#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TCProcessInfo : NSObject
@property (nonatomic) pid_t pid;
@property (nonatomic) uint64_t procAddress;
@property (nonatomic) uint64_t taskAddress;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uid_t uid;
@end

/// Read-only process lookup over Terminus KRW. No credential, SPTM or
/// launchd field is ever written. Only mobile-user processes are returned.
@interface TCProcess : NSObject
@property (nonatomic, readonly) uint64_t allprocAddress;
+ (instancetype)shared;
- (nullable TCProcessInfo *)processForPID:(pid_t)pid;
- (nullable TCProcessInfo *)processNamed:(NSString *)name;
- (NSArray<TCProcessInfo *> *)mobileProcesses;
- (BOOL)isAllowedTarget:(TCProcessInfo *)process;
/// Text trace of the raw allproc walk (head address, raw/canonical pointer,
/// first entries with pid/name/uid/allowed, stop reason) for the DIAG report.
- (NSArray<NSString *> *)diagnoseAllprocWalk;
@end

NS_ASSUME_NONNULL_END
