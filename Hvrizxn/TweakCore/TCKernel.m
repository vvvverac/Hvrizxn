#import "TCKernel.h"
#import "TCVirtualFS.h"
#import "../Terminus/krw/krw.h"
#import "../Terminus/krw/target_profile.h"
#import <sys/sysctl.h>
#import <sys/time.h>
#import <unistd.h>

@implementation TCKernel {
    BOOL _bulkOpen;
    NSTimeInterval _bulkSessionStartUptime;
    NSTimeInterval _lastRefreshUptime;
    NSUInteger _bulkSessionRefreshCount;
    NSString *_lastReadError;
}

+ (instancetype)shared {
    static TCKernel *kernel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ kernel = [TCKernel new]; });
    return kernel;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _markerPath = [TCVirtualFS.shared.rootPath stringByAppendingPathComponent:
        @"Runtime/bulk_session.open"];
    return self;
}

- (void)emit:(NSString *)line {
    if (!line.length) return;
    TCLogBlock logger = self.logger;
    if (logger) logger(line);
}

- (NSString *)sysctlString:(const char *)name {
    char value[128] = {0};
    size_t size = sizeof(value) - 1;
    if (sysctlbyname(name, value, &size, NULL, 0) != 0) return @"";
    return [NSString stringWithUTF8String:value] ?: @"";
}

- (NSString *)bootID {
    struct timeval boot = {0};
    size_t size = sizeof(boot);
    if (sysctlbyname("kern.boottime", &boot, &size, NULL, 0) != 0)
        return @"unknown";
    return [NSString stringWithFormat:@"bt-%lld-%06d",
        (long long)boot.tv_sec, (int)boot.tv_usec];
}

- (void)clearStaleMarkerIfNeeded {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:self.markerPath]) return;
    NSString *recorded = [NSString stringWithContentsOfFile:self.markerPath
        encoding:NSUTF8StringEncoding error:nil];
    recorded = [recorded stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if (![recorded isEqualToString:self.bootID]) {
        [fm removeItemAtPath:self.markerPath error:nil];
        return;
    }
    // TweakCore keeps its own single KRW owner alive; a leftover marker after
    // a TweakCore crash is cleared so the watcher can reinitialize without a
    // device reboot.
    [self emit:@"[TweakCore] Clearing leftover bulk-session marker for this boot"];
    [fm removeItemAtPath:self.markerPath error:nil];
}

- (BOOL)start:(NSError **)error {
    if (self.ready) return YES;
    [TCVirtualFS.shared prepareDirectories:nil];
    NSString *machine = [self sysctlString:"hw.machine"];
    NSString *build = [self sysctlString:"kern.osversion"];
    const KRWTargetProfile *profile = KRWTargetProfileFind(machine, build);
    if (!profile) {
        if (error) *error = [NSError errorWithDomain:@"TweakCore"
            code:1 userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"Unsupported Terminus target %@/%@",
                    machine, build]}];
        return NO;
    }
    _profileIdentifier = [NSString stringWithUTF8String:profile->identifier];
    [self clearStaleMarkerIfNeeded];

    __weak typeof(self) weakSelf = self;
    krw_log_block_t logger = ^(NSString *line) {
        [weakSelf emit:line];
    };
    int status = krw_init(logger);
    if (status == KRWStatusSlideStaged) {
        [self emit:@"[TweakCore] KASLR slide staged; completing initialization"];
        status = krw_init(logger);
    }
    if (status != KRWStatusOK) {
        if (error) *error = [NSError errorWithDomain:@"TweakCore"
            code:2 userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"Terminus krw_init failed: %@",
                    krw_last_error() ?: @"unknown"]}];
        return NO;
    }
    KRWInfo info = krw_info();
    _kernelSlide = info.kernelSlide;
    _kernelBase = info.kernelBase;

    // Write the lease marker only around our own bulk session. The watcher
    // keeps this session alive for the lifetime of the daemon.
    NSString *boot = [self bootID];
    [boot writeToFile:self.markerPath atomically:YES
             encoding:NSUTF8StringEncoding error:nil];
    if (info.bulkReadWindowSize != 0) {
        int begin = krw_kread_bulk_session_begin();
        if (begin == KRWStatusOK) {
            _bulkOpen = YES;
            _bulkSessionStartUptime = NSProcessInfo.processInfo.systemUptime;
        } else {
            [self emit:[NSString stringWithFormat:
                @"[TweakCore] bulk session begin failed: %@", krw_last_error()]];
        }
    }
    _bulkSessionRefreshCount = 0;
    _lastReadError = @"";
    _ready = YES;
    [self emit:[NSString stringWithFormat:
        @"[TweakCore] Terminus ready profile=%@ slide=0x%llx base=0x%llx",
        self.profileIdentifier, _kernelSlide, _kernelBase]];
    return YES;
}

- (void)stop {
    if (_bulkOpen) {
        krw_kread_bulk_session_end();
        _bulkOpen = NO;
    }
    krw_deinit();
    [NSFileManager.defaultManager removeItemAtPath:self.markerPath error:nil];
    _ready = NO;
    _bulkSessionStartUptime = 0;
    _lastReadError = @"";
}

- (NSTimeInterval)bulkSessionAgeSeconds {
    if (!_bulkOpen || _bulkSessionStartUptime <= 0) return 0;
    NSTimeInterval age = NSProcessInfo.processInfo.systemUptime -
        _bulkSessionStartUptime;
    return age > 0 ? age : 0;
}

- (NSUInteger)bulkSessionRefreshCount { return _bulkSessionRefreshCount; }
- (NSString *)lastReadError { return _lastReadError ?: @""; }

// The acknowledged bulk read session has a hard lifetime bound (30 minutes)
// and a per-session window budget. The watcher keeps one session open for as
// long as it runs, so a read issued long after EXPLOIT fails even though the
// same read worked during init. Closing and reopening the session starts a
// fresh clock and window budget without touching KRW initialization.
- (BOOL)refreshBulkSessionWithReason:(NSString *)reason {
    if (!_bulkOpen) return NO;
    NSTimeInterval age = self.bulkSessionAgeSeconds;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    // A renewal just happened and reads still fail: the address itself is
    // the problem, so do not pay for another teardown/setup on every read.
    if (_bulkSessionRefreshCount > 0 && now - _lastRefreshUptime < 10.0)
        return NO;
    _lastRefreshUptime = now;
    int endStatus = krw_kread_bulk_session_end();
    NSString *endError = endStatus == KRWStatusOK ? @"" :
        (krw_last_error() ?: @"unknown");
    int beginStatus = krw_kread_bulk_session_begin();
    if (beginStatus != KRWStatusOK) {
        NSString *beginError = krw_last_error() ?: @"unknown";
        _lastReadError = beginError;
        [self emit:[NSString stringWithFormat:
            @"[TweakCore] bulk session refresh FAILED reason=%@ age=%.0fs end=%d%@ begin=%d %@",
            reason, age, endStatus,
            endError.length ? [@" " stringByAppendingString:endError] : @"",
            beginStatus, beginError]];
        return NO;
    }
    _bulkSessionStartUptime = now;
    _bulkSessionRefreshCount += 1;
    [self emit:[NSString stringWithFormat:
        @"[TweakCore] bulk session refreshed reason=%@ age=%.0fs refreshes=%lu end=%d",
        reason, age, (unsigned long)_bulkSessionRefreshCount, endStatus]];
    return YES;
}

- (BOOL)readAddress:(uint64_t)address buffer:(void *)buffer size:(size_t)size {
    if (!self.ready || !buffer || size == 0) return NO;
    int status = krw_kreadbuf(address, buffer, size);
    if (status == KRWStatusOK) {
        _lastReadError = @"";
        return YES;
    }
    NSString *error = [krw_last_error() copy] ?: @"unknown";
    _lastReadError = error.length ? error : @"unknown";
    NSTimeInterval age = self.bulkSessionAgeSeconds;
    if (_bulkOpen && [self refreshBulkSessionWithReason:@"kread-failed"]) {
        status = krw_kreadbuf(address, buffer, size);
        if (status == KRWStatusOK) {
            _lastReadError = @"";
            [self emit:[NSString stringWithFormat:
                @"[TweakCore] kread recovered after bulk session refresh address=0x%llx age=%.0fs",
                address, age]];
            return YES;
        }
        error = [krw_last_error() copy] ?: @"unknown";
        _lastReadError = error.length ? error : @"unknown";
    }
    [self emit:[NSString stringWithFormat:
        @"[TweakCore] kread failed address=0x%llx size=0x%zx bulkOpen=%d age=%.0fs error=%@",
        address, size, _bulkOpen ? 1 : 0, age, _lastReadError]];
    return NO;
}

- (NSArray<NSString *> *)diagnoseKernelReadsIncludingAllproc:(uint64_t)allproc {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:
        @"kread bulkOpen=%d sessionAge=%.0fs refreshes=%lu lastError=%@",
        _bulkOpen ? 1 : 0, self.bulkSessionAgeSeconds,
        (unsigned long)_bulkSessionRefreshCount,
        _lastReadError.length ? _lastReadError : @"none"]];
    if (!self.ready) return lines;
    uint64_t probes[5] = {
        _kernelBase,
        _kernelBase + 0x4000,
        _kernelBase + 0x3f4c000,
        allproc,
        allproc ? allproc + 0x60 : 0,
    };
    for (int i = 0; i < 5; ++i) {
        uint64_t address = probes[i];
        if (!address) continue;
        uint64_t value = 0;
        BOOL ok = [self read64:address value:&value];
        [lines addObject:[NSString stringWithFormat:
            @"kread[%d] addr=0x%llx ok=%d value=0x%016llx err=%@",
            i, address, ok ? 1 : 0, ok ? value : 0,
            ok ? @"-" : (_lastReadError.length ? _lastReadError : @"unknown")]];
    }
    return lines;
}

- (BOOL)read64:(uint64_t)address value:(uint64_t *)value {
    uint64_t v = 0;
    if (![self readAddress:address buffer:&v size:sizeof(v)]) return NO;
    if (value) *value = v;
    return YES;
}

- (uint64_t)read64OrZero:(uint64_t)address {
    uint64_t v = 0;
    return [self read64:address value:&v] ? v : 0;
}

- (uint32_t)read32OrZero:(uint64_t)address {
    uint32_t v = 0;
    return [self readAddress:address buffer:&v size:sizeof(v)] ? v : 0;
}

- (BOOL)write64:(uint64_t)address value:(uint64_t)value observed:(BOOL)observed {
    if (!self.ready) return NO;
    int status = observed ? krw_kwrite64_observed(address, value)
                          : krw_kwrite64_exact(address, value);
    return status == KRWStatusOK;
}

- (BOOL)writeBuffer:(uint64_t)address input:(const void *)input size:(size_t)size {
    if (!self.ready || !input || size == 0) return NO;
    return krw_kwritebuf(address, input, size) == KRWStatusOK;
}

- (BOOL)zero64:(uint64_t)address {
    return self.ready && krw_kzero64(address) == KRWStatusOK;
}

- (BOOL)kmax64:(uint64_t)address value:(uint64_t)value {
    return self.ready && krw_kmax64(address, value) == KRWStatusOK;
}

@end
