#import "TCInjector.h"
#import "TCKernel.h"
#import "TCProcess.h"
#import "TCVirtualFS.h"
#import "TCDeb.h"
#import "duo_milestone.h"
#import "duo_worker_io.h"
#import "krw.h"
#import <signal.h>
#import <dispatch/dispatch.h>
#import <limits.h>
#import <errno.h>
#import <string.h>
#import <unistd.h>

extern int proc_pidpath(int, void *, uint32_t);

static NSError *TCInjectError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"TweakCore.Inject" code:code
        userInfo:@{NSLocalizedDescriptionKey: message ?: @"injection failed"}];
}

static BOOL gTCRespringNeedsWatcherExit = NO;

BOOL TCInjectorRespringNeedsWatcherExit(void) {
    return gTCRespringNeedsWatcherExit;
}

@interface TCInjector () {
    // "pid:name" keys of processes already handled since the last reset and
    // of processes whose last injection failed (retried after a cool-down).
    NSMutableDictionary<NSString *, NSNumber *> *_injectedKeys;
    NSMutableDictionary<NSString *, NSNumber *> *_failedKeys;
    NSLock *_injectedLock;
}
- (nullable NSString *)remoteDlerrorText;
@end

@implementation TCInjector

+ (instancetype)shared {
    static TCInjector *injector;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ injector = [TCInjector new]; });
    return injector;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _injectedKeys = [NSMutableDictionary dictionary];
        _failedKeys = [NSMutableDictionary dictionary];
        _injectedLock = [NSLock new];
    }
    return self;
}

// Fallback used only when the app bundle's Info.plist cannot be read from
// this sandbox (another app's container is normally off limits). Keys are
// executable names, values are CFBundleIdentifier strings.
static NSDictionary<NSString *, NSString *> *TCFallbackBundleIDs(void) {
    static NSDictionary<NSString *, NSString *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"SpringBoard": @"com.apple.springboard",
            @"Preferences": @"com.apple.Preferences",
            @"MobileSMS": @"com.apple.MobileSMS",
            @"MobileMail": @"com.apple.mobilemail",
            @"MobileNotes": @"com.apple.mobilenotes",
            @"MobileSlideShow": @"com.apple.mobileslideshow",
            @"MobilePhone": @"com.apple.mobilephone",
            @"MobileCal": @"com.apple.mobilecal",
            @"MobileTimer": @"com.apple.mobiletimer",
            @"MobileAddressBook": @"com.apple.MobileAddressBook",
            @"Maps": @"com.apple.Maps",
            @"Health": @"com.apple.Health",
            @"AppStore": @"com.apple.AppStore",
            @"Music": @"com.apple.Music",
            @"Camera": @"com.apple.camera",
            @"Reminders": @"com.apple.reminders",
        };
    });
    return map;
}

- (nullable NSString *)bundleIDForExecutablePath:(NSString *)execPath {
    NSString *infoPath = [[execPath stringByDeletingLastPathComponent]
        stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if ([info[@"CFBundleIdentifier"] isKindOfClass:NSString.class])
        return info[@"CFBundleIdentifier"];
    return TCFallbackBundleIDs()[execPath.lastPathComponent];
}

- (nullable NSString *)executablePathForPID:(pid_t)pid {
    char pathBuf[PATH_MAX] = {0};
    if (proc_pidpath(pid, pathBuf, sizeof(pathBuf)) > 0)
        return [NSString stringWithUTF8String:pathBuf];
    return nil;
}

- (BOOL)filter:(NSDictionary *)filter allowsProcess:(TCProcessInfo *)proc {
    if (![filter isKindOfClass:NSDictionary.class] || filter.count == 0)
        return YES;
    NSArray *executables = filter[@"Executables"];
    if ([executables isKindOfClass:NSArray.class] &&
        [executables containsObject:proc.name]) return YES;
    NSArray *bundles = filter[@"Bundles"];
    if ([bundles isKindOfClass:NSArray.class]) {
        NSString *execPath = [self executablePathForPID:proc.pid];
        NSString *bundleID = execPath ? [self bundleIDForExecutablePath:execPath] : nil;
        if (bundleID && [bundles containsObject:bundleID]) return YES;
    }
    if (filter[@"Bundles"] || filter[@"Executables"]) return NO;
    return YES;
}

- (NSString *)shimPathNamed:(NSString *)name {
    NSString *inBundle = [NSBundle.mainBundle.resourcePath
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"TweakCoreShims/%@", name]];
    if ([NSFileManager.defaultManager fileExistsAtPath:inBundle]) {
        NSString *rootShims = [TCVirtualFS.shared.rootPath
            stringByAppendingPathComponent:@"Shims"];
        [NSFileManager.defaultManager createDirectoryAtPath:rootShims
                                    withIntermediateDirectories:YES
                                                     attributes:nil error:nil];
        NSString *dest = [rootShims stringByAppendingPathComponent:name];
        if (![NSFileManager.defaultManager fileExistsAtPath:dest])
            [NSFileManager.defaultManager copyItemAtPath:inBundle toPath:dest error:nil];
        return dest;
    }
    NSString *dest = [[TCVirtualFS.shared.rootPath
        stringByAppendingPathComponent:@"Shims"] stringByAppendingPathComponent:name];
    return dest;
}

// Reads the target's last dlerror() text. Must be called while a Duo general
// session for the target is active.
- (nullable NSString *)remoteDlerrorText {
    uint64_t textPtr = 0;
    NSError *callError = nil;
    if (!krw_duo_general_call_name("dlerror", NULL, &textPtr, &callError) || !textPtr)
        return nil;
    char buf[512] = {0};
    if (!krw_duo_general_read(textPtr, buf, sizeof(buf) - 1, &callError))
        return nil;
    buf[sizeof(buf) - 1] = '\0';
    NSString *text = [NSString stringWithUTF8String:buf];
    text = [text stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length > 320)
        text = [[text substringToIndex:320] stringByAppendingString:@"…"];
    return text.length ? text : nil;
}

- (BOOL)injectDylibAtPath:(NSString *)path
                   intoPID:(pid_t)pid
                 logBlock:(void (^ _Nullable)(NSString *line))logBlock
                    error:(NSError **)error {
    TCKernel *kernel = TCKernel.shared;
    if (!kernel.ready) {
        if (error) *error = TCInjectError(1, @"KRW is not ready");
        return NO;
    }
    TCProcessInfo *proc = [TCProcess.shared processForPID:pid];
    if (!proc || ![TCProcess.shared isAllowedTarget:proc]) {
        if (error) *error = TCInjectError(2, @"target is not an allowed mobile process");
        return NO;
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        if (error) *error = TCInjectError(3, [NSString stringWithFormat:
            @"dylib not found: %@", path]);
        return NO;
    }
    TCSetDuoInjectionTarget(pid, proc.name.UTF8String);
    if (!krw_duo_remotecall_milestone_is_supported()) {
        if (error) *error = TCInjectError(4, @"target has no valid TweakCore executor profile");
        return NO;
    }
    NSError *pacError = nil;
    if (!krw_duo_pac_self_test(NULL, &pacError)) {
        if (error) *error = pacError;
        return NO;
    }

    // The worker server is one-shot by design; give each injection its own
    // authenticated foreground worker thread.
    RCDuoWorkerIOPrepareLocalToken();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RCDuoWorkerIOServer();
    });
    usleep(150000);

    RCDuoWorkerIO io = {.fd = -1};
    NSError *operationError = nil;
    if (!RCDuoWorkerIOConnect(&io, NULL, &operationError)) {
        if (error) *error = operationError;
        return NO;
    }
    if (!krw_duo_attach_worker_io(&io, &operationError)) {
        RCDuoWorkerIOClose(&io);
        if (error) *error = operationError;
        return NO;
    }
    __block BOOL started = NO;
    // Keep the Duo session on a dedicated thread so its exception loop can
    // stay decoupled from the caller and be stopped cleanly afterwards.
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSError *startError = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        started = krw_duo_general_session_start(
            ^(NSString *line) { if (logBlock) logBlock(line); }, &startError);
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (!started) {
        krw_duo_detach_worker_io();
        RCDuoWorkerIOClose(&io);
        if (error) *error = startError ?: TCInjectError(5, @"target executor session failed");
        return NO;
    }

    BOOL ok = NO;
    size_t length = strlen(path.UTF8String) + 1;
    uint64_t mallocArgs[8] = {length, 0, 0, 0, 0, 0, 0, 0};
    uint64_t remoteString = 0;
    if (krw_duo_general_call_name("malloc", mallocArgs, &remoteString,
                                  &operationError) && remoteString) {
        if (krw_duo_general_write(remoteString, path.UTF8String, length,
                                  &operationError)) {
            uint64_t dlArgs[8] = {remoteString, 2 /* RTLD_NOW */, 0, 0, 0, 0, 0, 0};
            uint64_t handle = 0;
            NSError *dlError = nil;
            BOOL called = krw_duo_general_call_name("dlopen", dlArgs, &handle,
                                                    &dlError);
            ok = called && handle != 0;
            if (!ok) {
                if (called && handle == 0) {
                    // Ask the target dyld why it refused the library: the
                    // text tells sandbox denials apart from code-signing or
                    // architecture problems.
                    NSString *reason = [self remoteDlerrorText];
                    operationError = TCInjectError(6, reason.length
                        ? [NSString stringWithFormat:@"target dlopen: %@", reason]
                        : @"target dlopen returned NULL (missing/invalid dylib)");
                } else {
                    operationError = dlError ?: operationError;
                }
            }
        }
    }

    krw_duo_general_session_stop();
    krw_duo_detach_worker_io();
    if (io.fd >= 0) {
        RCDuoWorkerIOQuiesce(&io, NULL);
        RCDuoWorkerIOClose(&io);
    }
    if (!ok) {
        if (error) *error = operationError ?: TCInjectError(7, @"injection failed");
        return NO;
    }
    if (logBlock) logBlock([NSString stringWithFormat:@"Injected %@ into %@ (%d)",
        path.lastPathComponent, proc.name, pid]);
    return YES;
}

- (BOOL)injectRegisteredTweaksIntoPID:(pid_t)pid
                             logBlock:(void (^ _Nullable)(NSString *line))logBlock
                                error:(NSError **)error {
    TCProcessInfo *proc = [TCProcess.shared processForPID:pid];
    if (!proc || ![TCProcess.shared isAllowedTarget:proc]) {
        if (error) *error = TCInjectError(10, @"target is not an allowed mobile process");
        return NO;
    }
    BOOL any = NO;
    NSError *lastError = nil;
    NSString *pathShim = [self shimPathNamed:@"TweakCorePathShim.dylib"];
    if ([NSFileManager.defaultManager fileExistsAtPath:pathShim]) {
        if (![self injectDylibAtPath:pathShim intoPID:pid logBlock:logBlock error:&lastError])
            if (logBlock) logBlock([NSString stringWithFormat:
                @"Path shim failed for %@: %@", proc.name,
                lastError.localizedDescription ?: @"unknown"]);
    }
    NSString *compat = [self shimPathNamed:@"TweakCoreCompat.dylib"];
    if ([NSFileManager.defaultManager fileExistsAtPath:compat]) {
        if (![self injectDylibAtPath:compat intoPID:pid logBlock:logBlock error:&lastError])
            if (logBlock) logBlock([NSString stringWithFormat:
                @"Compat shim failed for %@: %@", proc.name,
                lastError.localizedDescription ?: @"unknown"]);
    }
    BOOL matched = NO;
    for (NSDictionary *entry in [TCDeb.shared registeredTweaks]) {
        if (![entry[@"enabled"] boolValue]) continue;
        if (![self filter:entry[@"filter"] allowsProcess:proc]) continue;
        NSString *dylib = entry[@"path"];
        if (![dylib isKindOfClass:NSString.class] || !dylib.length) continue;
        matched = YES;
        NSError *tweakError = nil;
        if ([self injectDylibAtPath:dylib intoPID:pid logBlock:logBlock error:&tweakError]) {
            any = YES;
        } else {
            lastError = tweakError ?: lastError;
            if (logBlock) logBlock([NSString stringWithFormat:
                @"Could not inject %@ into %@: %@", dylib.lastPathComponent,
                proc.name, tweakError.localizedDescription ?: @"unknown"]);
        }
    }
    if (!any) {
        if (error) *error = lastError ?: TCInjectError(11, matched
            ? @"tweak injection failed"
            : [NSString stringWithFormat:@"no enabled tweak matches %@", proc.name]);
        if (logBlock)
            logBlock([NSString stringWithFormat:@"No tweaks injected into %@", proc.name]);
    }
    return any;
}

- (BOOL)isInjectedKey:(NSString *)key {
    [_injectedLock lock];
    BOOL seen = _injectedKeys[key] != nil;
    [_injectedLock unlock];
    return seen;
}

- (void)markInjectedKey:(NSString *)key {
    [_injectedLock lock];
    _injectedKeys[key] = @([[NSDate date] timeIntervalSince1970]);
    [_failedKeys removeObjectForKey:key];
    [_injectedLock unlock];
}

- (BOOL)recentlyFailedKey:(NSString *)key {
    [_injectedLock lock];
    NSNumber *when = _failedKeys[key];
    BOOL recent = when && (CFAbsoluteTimeGetCurrent() - when.doubleValue < 45.0);
    [_injectedLock unlock];
    return recent;
}

- (void)markFailedKey:(NSString *)key {
    [_injectedLock lock];
    _failedKeys[key] = @(CFAbsoluteTimeGetCurrent());
    [_injectedLock unlock];
}

- (BOOL)processWasInjected:(TCProcessInfo *)proc {
    NSString *key = [NSString stringWithFormat:@"%d:%@", proc.pid, proc.name];
    return [self isInjectedKey:key];
}

- (void)resetInjectedProcessTracking {
    [_injectedLock lock];
    [_injectedKeys removeAllObjects];
    // Failed processes keep their cool-down: a new install should not hammer
    // a process that cannot be injected right now.
    [_injectedLock unlock];
}

- (BOOL)processHasEnabledTweak:(TCProcessInfo *)proc {
    for (NSDictionary *entry in [TCDeb.shared registeredTweaks]) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        if (![entry[@"enabled"] boolValue]) continue;
        NSString *dylib = entry[@"path"];
        if (![dylib isKindOfClass:NSString.class] || !dylib.length) continue;
        if ([self filter:entry[@"filter"] allowsProcess:proc]) return YES;
    }
    return NO;
}

- (NSInteger)sweepRegisteredTweaksWithLogBlock:
    (void (^ _Nullable)(NSString *line))logBlock {
    if (!TCKernel.shared.isReady) return 0;
    NSArray<TCProcessInfo *> *procs = [TCProcess.shared mobileProcesses];
    NSInteger count = 0;
    for (TCProcessInfo *proc in procs) {
        @autoreleasepool {
            if (proc.pid <= 1 || proc.name.length == 0) continue;
            // Never target ourselves (the app or its detached watcher).
            if ([proc.name isEqualToString:@"Hvrizxn"]) continue;
            NSString *key = [NSString stringWithFormat:@"%d:%@", proc.pid, proc.name];
            if ([self isInjectedKey:key] || [self recentlyFailedKey:key]) continue;
            BOOL springBoard = [proc.name isEqualToString:@"SpringBoard"];
            if (!springBoard) {
                // Only real app bundles are injected proactively; mobile
                // daemons are left alone even for filter-less tweaks.
                NSString *execPath = [self executablePathForPID:proc.pid];
                if (!execPath.length || ![execPath containsString:@".app/"]) continue;
            }
            BOOL matches = [self processHasEnabledTweak:proc];
            if (!springBoard && !matches) continue;
            BOOL ok = NO;
            if (springBoard) {
                // The hook dylib's constructor loads the path shim, the compat
                // shim and every tweak whose filter matches SpringBoard.
                NSError *hookError = nil;
                ok = [self ensureSpringBoardHook:&hookError
                                         logBlock:logBlock];
                if (ok) {
                    if (logBlock) logBlock(@"SpringBoard hook injected");
                } else {
                    if (logBlock) logBlock([NSString stringWithFormat:
                        @"SpringBoard hook failed: %@",
                        hookError.localizedDescription ?: @"unknown"]);
                    if (matches)
                        ok = [self injectRegisteredTweaksIntoPID:proc.pid
                            logBlock:logBlock error:nil];
                }
            } else {
                if (logBlock) logBlock([NSString stringWithFormat:
                    @"Injecting tweaks into %@ (%d)", proc.name, proc.pid]);
                NSError *injectError = nil;
                ok = [self injectRegisteredTweaksIntoPID:proc.pid
                    logBlock:logBlock error:&injectError];
                if (!ok && logBlock) logBlock([NSString stringWithFormat:
                    @"Injection into %@ failed: %@", proc.name,
                    injectError.localizedDescription ?: @"unknown"]);
            }
            if (ok) {
                [self markInjectedKey:key];
                count++;
            } else {
                [self markFailedKey:key];
            }
        }
    }
    return count;
}

- (BOOL)ensureSpringBoardHook:(NSError **)error
                       logBlock:(void (^)(NSString *line))logBlock {
    TCProcessInfo *sb = [TCProcess.shared processNamed:@"SpringBoard"];
    if (!sb) {
        if (error) *error = TCInjectError(20, @"SpringBoard is not running");
        return NO;
    }
    NSString *hook = [self shimPathNamed:@"TweakCoreHook.dylib"];
    if (![NSFileManager.defaultManager fileExistsAtPath:hook]) {
        if (error) *error = TCInjectError(21, @"SpringBoard hook dylib is missing");
        return NO;
    }
    return [self injectDylibAtPath:hook intoPID:sb.pid logBlock:logBlock
                              error:error];
}

- (BOOL)tcRespring {
    return [self respringSpringBoard:nil];
}

// Runs a remote call on SpringBoard inside a fresh Duo session. The caller
// supplies the function name and arguments; the session is always torn down
// afterwards, so the call must return on its own.
- (BOOL)remoteCallOnSpringBoard:(TCProcessInfo *)sb
                         symbol:(const char *)symbol
                           args:(const uint64_t *)args
                         result:(uint64_t *)resultOut
                          error:(NSError **)error {
    TCKernel *kernel = TCKernel.shared;
    if (!kernel.isReady) {
        if (error) *error = TCInjectError(32, @"KRW is not ready");
        return NO;
    }
    TCSetDuoInjectionTarget(sb.pid, sb.name.UTF8String);
    if (!krw_duo_remotecall_milestone_is_supported()) {
        if (error) *error = TCInjectError(33, @"SpringBoard has no valid TweakCore executor profile");
        return NO;
    }
    NSError *pacError = nil;
    if (!krw_duo_pac_self_test(NULL, &pacError)) {
        if (error) *error = pacError;
        return NO;
    }
    RCDuoWorkerIOPrepareLocalToken();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        RCDuoWorkerIOServer();
    });
    usleep(150000);
    RCDuoWorkerIO io = {.fd = -1};
    NSError *operationError = nil;
    if (!RCDuoWorkerIOConnect(&io, NULL, &operationError)) {
        if (error) *error = operationError;
        return NO;
    }
    if (!krw_duo_attach_worker_io(&io, &operationError)) {
        RCDuoWorkerIOClose(&io);
        if (error) *error = operationError;
        return NO;
    }
    __block BOOL started = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSError *startError = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        started = krw_duo_general_session_start(nil, &startError);
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (!started) {
        krw_duo_detach_worker_io();
        RCDuoWorkerIOClose(&io);
        if (error) *error = startError ?: TCInjectError(34, @"SpringBoard executor session failed");
        return NO;
    }
    uint64_t ignored = 0;
    BOOL ok = krw_duo_general_call_name(symbol, args,
        resultOut ?: &ignored, &operationError);
    krw_duo_general_session_stop();
    krw_duo_detach_worker_io();
    if (io.fd >= 0) {
        RCDuoWorkerIOQuiesce(&io, NULL);
        RCDuoWorkerIOClose(&io);
    }
    if (!ok) {
        if (error) *error = operationError ?: TCInjectError(35,
            [NSString stringWithFormat:@"remote %s failed", symbol]);
        return NO;
    }
    return YES;
}

- (BOOL)springBoard:(pid_t)oldPID exitedWithin:(NSTimeInterval)seconds {
    NSInteger attempts = (NSInteger)(seconds / 0.1);
    for (NSInteger i = 0; i < attempts; ++i) {
        usleep(100000);
        if (kill(oldPID, 0) != 0 && errno == ESRCH) return YES;
        TCProcessInfo *now = [TCProcess.shared processNamed:@"SpringBoard"];
        if (!now || now.pid != oldPID) return YES;
    }
    return NO;
}

- (BOOL)respringSpringBoard:(NSError **)error {
    gTCRespringNeedsWatcherExit = NO;
    TCProcessInfo *sb = [TCProcess.shared processNamed:@"SpringBoard"];
    if (!sb) {
        if (error) *error = TCInjectError(30, @"SpringBoard is not running");
        return NO;
    }
    // 1. The cheap path: signal SpringBoard ourselves. Sandboxed apps are
    //    normally refused with EPERM, but if the sandbox allows it the
    //    restart is instant.
    if (kill(sb.pid, SIGKILL) == 0) return YES;
    int directErrno = errno;

    // 2. Make SpringBoard terminate itself after a short delay: alarm(1)
    //    inside SpringBoard raises SIGALRM one second after the remote call
    //    has returned (default action: terminate). A signal a process sends
    //    itself is always permitted, and because the call returns first the
    //    Duo session is torn down cleanly and the watcher keeps its KRW
    //    session for injecting tweaks into the new SpringBoard.
    uint64_t alarmArgs[8] = {1, 0, 0, 0, 0, 0, 0, 0};
    uint64_t alarmResult = 0;
    NSError *alarmError = nil;
    if ([self remoteCallOnSpringBoard:sb symbol:"alarm" args:alarmArgs
                               result:&alarmResult error:&alarmError]) {
        if ([self springBoard:sb.pid exitedWithin:5.0]) return YES;
        // SpringBoard ignored SIGALRM; fall through to the forceful path.
    }

    // 3. Last resort: kill(SpringBoard, SIGKILL) issued from a thread inside
    //    SpringBoard. The target dies before that remote call can return, so
    //    the calling thread stays parked in the dead task for good; the
    //    watcher process must exit after sending its reply (the flag tells
    //    the watcher to do that) and the app spawns a fresh watcher.
    //    The flag is only raised once the remote call has really been
    //    launched, so a failure before that leaves the watcher usable.
    TCSetDuoInjectionTarget(sb.pid, sb.name.UTF8String);
    if (krw_duo_pac_self_test(NULL, NULL)) {
        RCDuoWorkerIOPrepareLocalToken();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            RCDuoWorkerIOServer();
        });
        usleep(150000);
        RCDuoWorkerIO io = {.fd = -1};
        NSError *operationError = nil;
        if (RCDuoWorkerIOConnect(&io, NULL, &operationError) &&
            krw_duo_attach_worker_io(&io, &operationError)) {
            __block BOOL started = NO;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                started = krw_duo_general_session_start(nil, NULL);
                dispatch_semaphore_signal(sem);
            });
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            if (started) {
                gTCRespringNeedsWatcherExit = YES;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    uint64_t killArgs[8] = {(uint64_t)(uint32_t)sb.pid, SIGKILL,
                        0, 0, 0, 0, 0, 0};
                    uint64_t killResult = 0;
                    NSError *killError = nil;
                    krw_duo_general_call_name("kill", killArgs, &killResult,
                                              &killError);
                });
                if ([self springBoard:sb.pid exitedWithin:3.0]) return YES;
            }
        }
    }
    if (error) *error = alarmError ?: TCInjectError(31, [NSString stringWithFormat:
        @"could not restart SpringBoard: %s", strerror(directErrno)]);
    return NO;
}

@end
