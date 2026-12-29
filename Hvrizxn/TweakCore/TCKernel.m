#import "TCKernel.h"
#import "TCVirtualFS.h"
#import "../Terminus/krw/krw.h"
#import "../Terminus/krw/target_profile.h"
#import <sys/sysctl.h>
#import <sys/time.h>
#import <unistd.h>

@implementation TCKernel {
    // YES once a persistent bulk read session has been opened and is still
    // wanted. The session itself is process-wide and shared with the Duo
    // worker thread, so liveness is always queried from KRW rather than
    // inferred from this flag.
    BOOL _bulkOpen;
    NSTimeInterval _bulkSessionStartUptime;
    NSTimeInterval _nextOpenAttemptUptime;
    NSUInteger _bulkFailureCount;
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
    _bulkSessionRefreshCount = 0;
    _bulkFailureCount = 0;
    _nextOpenAttemptUptime = 0;
    _bulkSessionStartUptime = 0;
    _lastReadError = @"";
    if (info.bulkReadWindowSize != 0) {
        _bulkOpen = YES;
        // krw_init leaves its probe models queued for a delayed ANE unload
        // (1.5 s after load). A session load issued inside that window is
        // refused with "no ANE resources (transient; retry)". Wait for the
        // queue to drain before the first session load, and do not re-load
        // immediately when it is still refused: one attempt per back-off.
        int drain = krw_transport_quiesce(15000);
        if (drain != KRWStatusOK) {
            [self emit:[NSString stringWithFormat:
                @"[TweakCore] pre-session ANE drain: %@",
                krw_last_error() ?: @"unknown"]];
        }
        NSString *openError = nil;
        if (![self tryOpenBulkSessionWithAttempts:1 error:&openError]) {
            _lastReadError = openError.length ? openError : @"unknown";
            NSTimeInterval delay = [self nextOpenDelayAfterFailure];
            _bulkFailureCount += 1;
            _nextOpenAttemptUptime =
                NSProcessInfo.processInfo.systemUptime + delay;
            [self emit:[NSString stringWithFormat:
                @"[TweakCore] bulk session begin failed: %@ (next retry in %.0fs)",
                _lastReadError, delay]];
        }
    }
    _ready = YES;
    [self emit:[NSString stringWithFormat:
        @"[TweakCore] Terminus ready profile=%@ slide=0x%llx base=0x%llx",
        self.profileIdentifier, _kernelSlide, _kernelBase]];
    return YES;
}

- (void)stop {
    if (krw_kread_bulk_session_is_active()) krw_kread_bulk_session_end();
    _bulkOpen = NO;
    krw_deinit();
    [NSFileManager.defaultManager removeItemAtPath:self.markerPath error:nil];
    _ready = NO;
    _bulkSessionStartUptime = 0;
    _nextOpenAttemptUptime = 0;
    _bulkFailureCount = 0;
    _lastReadError = @"";
}

- (NSTimeInterval)bulkSessionAgeSeconds {
    if (_bulkSessionStartUptime <= 0 ||
        !krw_kread_bulk_session_is_active()) return 0;
    NSTimeInterval age = NSProcessInfo.processInfo.systemUptime -
        _bulkSessionStartUptime;
    return age > 0 ? age : 0;
}

- (NSUInteger)bulkSessionRefreshCount { return _bulkSessionRefreshCount; }
- (NSString *)lastReadError { return _lastReadError ?: @""; }

// Back off after repeated open failures: "no ANE resources" is transient, but
// each failed begin already spent several seconds retrying inside Terminus.
- (NSTimeInterval)nextOpenDelayAfterFailure {
    NSUInteger shift = _bulkFailureCount > 3 ? 3 : _bulkFailureCount;
    NSTimeInterval delay = 8.0 * (double)(1u << shift);
    return delay > 60.0 ? 60.0 : delay;
}

// Opens the shared bulk read session unless another caller (the Duo worker
// thread) already opened it. Retries a transient ANE resource refusal with a
// pause so delayed unloads can finish.
- (BOOL)tryOpenBulkSessionWithAttempts:(NSUInteger)attempts
                                 error:(NSString **)errorOut {
    if (errorOut) *errorOut = @"";
    // Deliberately not gated on self.ready: start: opens the first session
    // before it flips _ready, so gating here made every init-time open fail
    // with "KRW is not ready" and left no session open for the first reads.
    // Every caller (start:, refresh, readAddress:) runs after krw_init.
    if (krw_kread_bulk_session_is_active()) {
        _bulkOpen = YES;
        if (_bulkSessionStartUptime <= 0)
            _bulkSessionStartUptime = NSProcessInfo.processInfo.systemUptime;
        _bulkFailureCount = 0;
        _nextOpenAttemptUptime = 0;
        return YES;
    }
    if (attempts == 0) attempts = 1;
    NSString *lastError = @"unknown";
    for (NSUInteger attempt = 1; attempt <= attempts; ++attempt) {
        int status = krw_kread_bulk_session_begin();
        if (status == KRWStatusOK ||
            krw_kread_bulk_session_is_active()) {
            _bulkOpen = YES;
            _bulkSessionStartUptime = NSProcessInfo.processInfo.systemUptime;
            _bulkFailureCount = 0;
            _nextOpenAttemptUptime = 0;
            return YES;
        }
        lastError = [krw_last_error() copy] ?: @"unknown";
        if (attempt < attempts) {
            // Terminus unloads a replaced ANE model after a visibility delay;
            // give that window time to close before loading again.
            usleep(1500 * 1000);
        }
    }
    _bulkSessionStartUptime = 0;
    if (errorOut) *errorOut = lastError.length ? lastError : @"unknown";
    return NO;
}

// The acknowledged bulk read session has a hard lifetime bound (30 minutes)
// and a per-session window budget. The watcher keeps one session open for as
// long as it runs, so a read issued long after EXPLOIT fails even though the
// same read worked during init. Closing and reopening the session starts a
// fresh clock and window budget without touching KRW initialization.
//
// attemptedOut tells the caller whether a renewal was actually tried; when
// it was tried and failed, the session is closed and the caller should retry
// its read through the sealed single-read fallback. When no attempt was made
// (inside the back-off window) the caller should fail fast.
- (BOOL)refreshBulkSessionWithReason:(NSString *)reason
                           attempted:(BOOL *)attemptedOut {
    if (attemptedOut) *attemptedOut = NO;
    if (!self.ready || !_bulkOpen) return NO;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now < _nextOpenAttemptUptime) return NO;
    if (attemptedOut) *attemptedOut = YES;
    NSTimeInterval age = self.bulkSessionAgeSeconds;
    int endStatus = KRWStatusOK;
    NSString *endError = @"";
    if (krw_kread_bulk_session_is_active()) {
        endStatus = krw_kread_bulk_session_end();
        if (endStatus != KRWStatusOK)
            endError = [krw_last_error() copy] ?: @"unknown";
    }
    _bulkSessionStartUptime = 0;
    NSString *openError = nil;
    if ([self tryOpenBulkSessionWithAttempts:3 error:&openError]) {
        _bulkSessionRefreshCount += 1;
        [self emit:[NSString stringWithFormat:
            @"[TweakCore] bulk session refreshed reason=%@ age=%.0fs refreshes=%lu end=%d%@",
            reason, age, (unsigned long)_bulkSessionRefreshCount, endStatus,
            endError.length ? [@" " stringByAppendingString:endError] : @""]];
        return YES;
    }
    _lastReadError = openError.length ? openError : @"unknown";
    NSTimeInterval delay = [self nextOpenDelayAfterFailure];
    _bulkFailureCount += 1;
    _nextOpenAttemptUptime =
        NSProcessInfo.processInfo.systemUptime + delay;
    [self emit:[NSString stringWithFormat:
        @"[TweakCore] bulk session refresh FAILED reason=%@ age=%.0fs end=%d%@ openFailed: %@ nextRetryIn=%.0fs",
        reason, age, endStatus,
        endError.length ? [@" " stringByAppendingString:endError] : @"",
        _lastReadError, delay]];
    return NO;
}

- (BOOL)readAddress:(uint64_t)address buffer:(void *)buffer size:(size_t)size {
    if (!self.ready || !buffer || size == 0) return NO;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    // The session may have been closed by a failed renewal or by the Duo
    // worker's own read-session end. Reopen it once the back-off allows.
    if (_bulkOpen && !krw_kread_bulk_session_is_active() &&
        now >= _nextOpenAttemptUptime) {
        NSString *openError = nil;
        if ([self tryOpenBulkSessionWithAttempts:1 error:&openError]) {
            [self emit:@"[TweakCore] bulk session reopened before read"];
        } else {
            _lastReadError = openError.length ? openError : @"unknown";
            NSTimeInterval delay = [self nextOpenDelayAfterFailure];
            _bulkFailureCount += 1;
            _nextOpenAttemptUptime =
                NSProcessInfo.processInfo.systemUptime + delay;
            [self emit:[NSString stringWithFormat:
                @"[TweakCore] bulk session reopen FAILED %@ nextRetryIn=%.0fs",
                _lastReadError, delay]];
        }
    }
    int status = krw_kreadbuf(address, buffer, size);
    if (status == KRWStatusOK) {
        _lastReadError = @"";
        if (krw_kread_bulk_session_is_active()) {
            if (!_bulkOpen) {
                _bulkOpen = YES;
                _bulkSessionStartUptime =
                    NSProcessInfo.processInfo.systemUptime;
            }
            _bulkFailureCount = 0;
            _nextOpenAttemptUptime = 0;
        }
        return YES;
    }
    NSString *error = [krw_last_error() copy] ?: @"unknown";
    _lastReadError = error.length ? error : @"unknown";
    NSTimeInterval age = self.bulkSessionAgeSeconds;
    BOOL attempted = NO;
    BOOL refreshed = [self refreshBulkSessionWithReason:@"kread-failed"
                                              attempted:&attempted];
    // Retry once when the session was renewed, and also when a renewal was
    // tried but failed: krw_kreadbuf then takes the sealed single-read path,
    // which may still work while an ANE reload is refused.
    if (refreshed || (attempted && !krw_kread_bulk_session_is_active())) {
        NSString *route = refreshed ? @"bulk" : @"sealed";
        status = krw_kreadbuf(address, buffer, size);
        if (status == KRWStatusOK) {
            _lastReadError = @"";
            [self emit:[NSString stringWithFormat:
                @"[TweakCore] kread recovered via %@ retry address=0x%llx age=%.0fs",
                route, address, age]];
            return YES;
        }
        error = [krw_last_error() copy] ?: @"unknown";
        _lastReadError = error.length ? error : @"unknown";
    }
    [self emit:[NSString stringWithFormat:
        @"[TweakCore] kread failed address=0x%llx size=0x%zx bulkOpen=%d active=%d age=%.0fs error=%@",
        address, size, _bulkOpen ? 1 : 0,
        krw_kread_bulk_session_is_active() ? 1 : 0, age, _lastReadError]];
    return NO;
}

- (NSArray<NSString *> *)diagnoseKernelReadsIncludingAllproc:(uint64_t)allproc {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSTimeInterval nextIn = _nextOpenAttemptUptime -
        NSProcessInfo.processInfo.systemUptime;
    [lines addObject:[NSString stringWithFormat:
        @"kread bulkOpen=%d active=%d sessionAge=%.0fs refreshes=%lu openFailures=%lu nextOpenIn=%.0fs lastError=%@",
        _bulkOpen ? 1 : 0, krw_kread_bulk_session_is_active() ? 1 : 0,
        self.bulkSessionAgeSeconds,
        (unsigned long)_bulkSessionRefreshCount,
        (unsigned long)_bulkFailureCount,
        nextIn > 0 ? nextIn : 0,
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
