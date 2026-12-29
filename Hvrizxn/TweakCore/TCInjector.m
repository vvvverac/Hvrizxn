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

@implementation TCInjector

+ (instancetype)shared {
    static TCInjector *injector;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ injector = [TCInjector new]; });
    return injector;
}

- (nullable NSString *)bundleIDForExecutablePath:(NSString *)execPath {
    NSString *infoPath = [[execPath stringByDeletingLastPathComponent]
        stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    return [info[@"CFBundleIdentifier"] isKindOfClass:NSString.class]
        ? info[@"CFBundleIdentifier"] : nil;
}

- (BOOL)filter:(NSDictionary *)filter allowsProcess:(TCProcessInfo *)proc {
    if (![filter isKindOfClass:NSDictionary.class] || filter.count == 0)
        return YES;
    NSArray *executables = filter[@"Executables"];
    if ([executables isKindOfClass:NSArray.class] &&
        [executables containsObject:proc.name]) return YES;
    NSArray *bundles = filter[@"Bundles"];
    if ([bundles isKindOfClass:NSArray.class]) {
        char pathBuf[PATH_MAX] = {0};
        if (proc_pidpath(proc.pid, pathBuf, sizeof(pathBuf)) > 0) {
            NSString *bundleID = [self bundleIDForExecutablePath:
                [NSString stringWithUTF8String:pathBuf]];
            if (bundleID && [bundles containsObject:bundleID]) return YES;
        }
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
            ok = krw_duo_general_call_name("dlopen", dlArgs, &handle,
                                           &operationError) && handle != 0;
            if (!ok && !operationError)
                operationError = TCInjectError(6,
                    @"target dlopen returned NULL (missing/invalid dylib)");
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
    NSString *pathShim = [self shimPathNamed:@"TweakCorePathShim.dylib"];
    if ([NSFileManager.defaultManager fileExistsAtPath:pathShim]) {
        [self injectDylibAtPath:pathShim intoPID:pid logBlock:logBlock error:nil];
    }
    NSString *compat = [self shimPathNamed:@"TweakCoreCompat.dylib"];
    if ([NSFileManager.defaultManager fileExistsAtPath:compat]) {
        [self injectDylibAtPath:compat intoPID:pid logBlock:logBlock error:nil];
    }
    for (NSDictionary *entry in [TCDeb.shared registeredTweaks]) {
        if (![entry[@"enabled"] boolValue]) continue;
        if (![self filter:entry[@"filter"] allowsProcess:proc]) continue;
        NSString *dylib = entry[@"path"];
        if (![dylib isKindOfClass:NSString.class] || !dylib.length) continue;
        if ([self injectDylibAtPath:dylib intoPID:pid logBlock:logBlock error:nil])
            any = YES;
    }
    if (!any && logBlock)
        logBlock([NSString stringWithFormat:@"No matching tweaks for %@", proc.name]);
    return any;
}

- (BOOL)ensureSpringBoardHook:(NSError **)error {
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
    return [self injectDylibAtPath:hook intoPID:sb.pid logBlock:nil error:error];
}

- (BOOL)tcRespring {
    return [self respringSpringBoard:nil];
}

- (BOOL)respringSpringBoard:(NSError **)error {
    TCProcessInfo *sb = [TCProcess.shared processNamed:@"SpringBoard"];
    if (!sb) {
        if (error) *error = TCInjectError(30, @"SpringBoard is not running");
        return NO;
    }
    if (kill(sb.pid, SIGKILL) != 0) {
        if (error) *error = TCInjectError(31, [NSString stringWithFormat:
            @"could not restart SpringBoard: %s", strerror(errno)]);
        return NO;
    }
    return YES;
}

@end
