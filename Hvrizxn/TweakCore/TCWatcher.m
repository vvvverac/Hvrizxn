#import "TCWatcher.h"
#import "TCKernel.h"
#import "TCProcess.h"
#import "TCVirtualFS.h"
#import "TCInjector.h"
#import "TCDeb.h"
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <mach-o/dyld.h>
#import <signal.h>
#import <unistd.h>
#import <spawn.h>
#import <stdlib.h>
#import <string.h>
#import <fcntl.h>
#import <limits.h>
#import <dispatch/dispatch.h>
#import <stdatomic.h>
#import <pthread.h>
#import <poll.h>
#import <errno.h>
#import <time.h>
#import <sys/types.h>

extern char **environ;

static const uint16_t kTCWatcherPort = 47211;
static const char *kTCWatcherEnd = ".\n__TC_END__\n";
static pthread_once_t gTCWatcherLogOnce = PTHREAD_ONCE_INIT;
static pthread_mutex_t gTCWatcherLogLock = PTHREAD_MUTEX_INITIALIZER;
static NSString *gTCWatcherLogPath;
static _Atomic BOOL gTCWatcherStarted = NO;

static void TCLogInit(void) {
    gTCWatcherLogPath = [TCVirtualFS.shared.rootPath
        stringByAppendingPathComponent:@"Logs/watcher.log"];
    [NSFileManager.defaultManager createDirectoryAtPath:
        [gTCWatcherLogPath stringByDeletingLastPathComponent]
        withIntermediateDirectories:YES attributes:nil error:nil];
}

void TCTweakCoreWatcherLog(NSString *line) {
    if (!line.length) return;
    pthread_once(&gTCWatcherLogOnce, TCLogInit);
    pthread_mutex_lock(&gTCWatcherLogLock);
    NSString *entry = [NSString stringWithFormat:@"[%ld] %@\n",
        (long)time(NULL), line];
    int fd = open(gTCWatcherLogPath.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        NSData *data = [entry dataUsingEncoding:NSUTF8StringEncoding];
        (void)write(fd, data.bytes, data.length);
        close(fd);
    }
    pthread_mutex_unlock(&gTCWatcherLogLock);
}

BOOL TCTweakCoreIsWatcherInvocation(void) {
    return [NSProcessInfo.processInfo.arguments containsObject:@"--tc-watcher"];
}

static BOOL TCWatcherListen(int *listenerOut, NSError **error) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) {
        if (error) *error = [NSError errorWithDomain:@"TweakCore.Watcher"
            code:1 userInfo:@{NSLocalizedDescriptionKey: @"watcher socket failed"}];
        return NO;
    }
    int reuse = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    struct sockaddr_in addr = {0};
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kTCWatcherPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listener, (struct sockaddr *)&addr, sizeof(addr)) != 0 ||
        listen(listener, 4) != 0) {
        close(listener);
        if (error) *error = [NSError errorWithDomain:@"TweakCore.Watcher"
            code:2 userInfo:@{NSLocalizedDescriptionKey:
                @"watcher port unavailable (another watcher may be running)"}];
        return NO;
    }
    *listenerOut = listener;
    return YES;
}

static int TCWatcherConnect(NSError **error) {
    for (int attempt = 0; attempt < 80; ++attempt) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) break;
        struct sockaddr_in addr = {0};
        addr.sin_len = sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_port = htons(kTCWatcherPort);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0)
            return fd;
        close(fd);
        usleep(50000);
    }
    if (error) *error = [NSError errorWithDomain:@"TweakCore.Watcher"
        code:3 userInfo:@{NSLocalizedDescriptionKey: @"TweakCore watcher is not reachable"}];
    return -1;
}

static BOOL TCWatcherSendAll(int fd, const void *data, size_t len) {
    const uint8_t *p = data;
    while (len) {
        ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
        if (n <= 0) return NO;
        p += n; len -= (size_t)n;
    }
    return YES;
}

static BOOL TCWatcherRecvAll(int fd, void *data, size_t len) {
    uint8_t *p = data;
    while (len) {
        ssize_t n = recv(fd, p, len, 0);
        if (n <= 0) return NO;
        p += n; len -= (size_t)n;
    }
    return YES;
}

static NSString *TCWatcherReadResponse(int fd, NSError **error) {
    NSMutableData *data = [NSMutableData data];
    const char *end = kTCWatcherEnd;
    size_t endLen = strlen(end);
    uint8_t buf[4096];
    while (data.length < 4 * 1024 * 1024) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        [data appendBytes:buf length:(NSUInteger)n];
        const uint8_t *bytes = data.bytes;
        if (data.length >= endLen &&
            memcmp(bytes + data.length - endLen, end, endLen) == 0) {
            NSUInteger textLen = data.length - endLen;
            return [[NSString alloc] initWithBytes:bytes length:textLen
                                           encoding:NSUTF8StringEncoding] ?: @"";
        }
    }
    if (error) *error = [NSError errorWithDomain:@"TweakCore.Watcher"
        code:4 userInfo:@{NSLocalizedDescriptionKey: @"incomplete watcher response"}];
    return nil;
}

// Injects the tweak registry into every running mobile process that should
// receive it (SpringBoard gets the spawn hook; other apps get their matching
// dylibs directly through the KRW remote-call session). Without "force" this
// is a no-op while no tweak is installed.
static NSInteger TCWatcherSweepTweaks(BOOL force) {
    if (!TCKernel.shared.isReady) return 0;
    if (!force && [TCDeb.shared registeredTweaks].count == 0) return 0;
    return [TCInjector.shared sweepRegisteredTweaksWithLogBlock:^(NSString *line) {
        TCTweakCoreWatcherLog(line);
    }];
}

static NSString *TCWatcherDescribeFilter(NSDictionary *filter) {
    if (![filter isKindOfClass:NSDictionary.class] || filter.count == 0)
        return @"all-processes";
    NSData *json = [NSJSONSerialization dataWithJSONObject:filter options:0
                                                     error:nil];
    return json ? ([[NSString alloc] initWithData:json
                                          encoding:NSUTF8StringEncoding] ?: @"?")
                : filter.description;
}

// Human-readable on-device diagnostic: which payload root is in use, what the
// tweak registry contains, which running apps match which tweak, and what
// happens when TweakCore tries to inject into one target app (default
// Preferences = Settings). Printed verbatim in the app's Diagnostics sheet.
static NSString *TCWatcherDiagnosticReport(NSString *targetName) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    TCVirtualFS *fs = TCVirtualFS.shared;
    [lines addObject:[NSString stringWithFormat:
        @"root=%@ realSystemPath=%@ watcherPid=%d",
        fs.rootPath, fs.usingRealSystemPath ? @"YES" : @"NO", getpid()]];
    TCKernel *kernel = TCKernel.shared;
    [lines addObject:[NSString stringWithFormat:
        @"krwReady=%d profile=%@ slide=0x%llx",
        kernel.isReady ? 1 : 0, kernel.profileIdentifier ?: @"none",
        kernel.kernelSlide]];
    NSArray<NSDictionary *> *registry = [TCDeb.shared registeredTweaks];
    [lines addObject:[NSString stringWithFormat:@"registeredTweaks=%lu",
        (unsigned long)registry.count]];
    NSUInteger idx = 0;
    for (NSDictionary *entry in registry) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString *path = [entry[@"path"] isKindOfClass:NSString.class]
            ? entry[@"path"] : @"?";
        [lines addObject:[NSString stringWithFormat:
            @"  tweak[%lu] %@ enabled=%d exists=%d filter=%@",
            (unsigned long)idx++, path.lastPathComponent,
            [entry[@"enabled"] boolValue] ? 1 : 0,
            [NSFileManager.defaultManager fileExistsAtPath:path] ? 1 : 0,
            TCWatcherDescribeFilter(entry[@"filter"])]];
    }
    // Every .dylib actually present under the payload rootfs, whether or not
    // the registry picked it up, plus a note when a package only carries
    // theme assets (no injectable code at all).
    NSMutableArray<NSString *> *rootfsDylibs = [NSMutableArray array];
    NSDirectoryEnumerator *dylibEnum = [NSFileManager.defaultManager
        enumeratorAtPath:fs.rootfsPath];
    for (NSString *rel in dylibEnum) {
        if ([rel.pathExtension isEqualToString:@"dylib"])
            [rootfsDylibs addObject:rel];
    }
    [lines addObject:[NSString stringWithFormat:@"rootfsDylibs=%lu",
        (unsigned long)rootfsDylibs.count]];
    NSUInteger listed = 0;
    for (NSString *rel in rootfsDylibs) {
        if (listed++ >= 12) {
            [lines addObject:@"  dylib …"];
            break;
        }
        [lines addObject:[@"  dylib " stringByAppendingString:rel]];
    }
    if (!kernel.isReady) {
        [lines addObject:@"KRW is not ready in this watcher; run Exploit first."];
        return [lines componentsJoinedByString:@"\n"];
    }
    // Kernel read health: session age, last error, and probe reads across the
    // kernel image and around allproc. A failure here that recovers on the
    // next probe means the bulk read session was renewed.
    for (NSString *line in [kernel diagnoseKernelReadsIncludingAllproc:
            TCProcess.shared.allprocAddress])
        [lines addObject:[@"  " stringByAppendingString:line]];
    TCInjector *injector = TCInjector.shared;
    NSArray<TCProcessInfo *> *procs = [TCProcess.shared mobileProcesses];
    [lines addObject:[NSString stringWithFormat:@"mobileProcesses=%lu",
        (unsigned long)procs.count]];
    for (NSString *line in [TCProcess.shared diagnoseAllprocWalk])
        [lines addObject:[@"  " stringByAppendingString:line]];
    TCProcessInfo *target = nil;
    for (TCProcessInfo *proc in procs) {
        @autoreleasepool {
            BOOL springBoard = [proc.name isEqualToString:@"SpringBoard"];
            NSString *exe = [injector executablePathForPID:proc.pid];
            BOOL appBundle = [exe containsString:@".app/"];
            if (!springBoard && !appBundle) continue;
            NSString *bundle = exe ? [injector bundleIDForExecutablePath:exe] : nil;
            BOOL matches = [injector processHasEnabledTweak:proc];
            [lines addObject:[NSString stringWithFormat:
                @"  pid=%d name=%@ uid=%u app=%@ bundle=%@ match=%d injected=%d exe=%@",
                proc.pid, proc.name, (unsigned)proc.uid, appBundle ? @"YES" : @"NO",
                bundle ?: @"?", matches ? @"YES" : @"NO",
                [injector processWasInjected:proc] ? 1 : 0, exe ?: @"?"]];
            if ([proc.name isEqualToString:targetName]) target = proc;
        }
    }
    if (!target) {
        [lines addObject:[NSString stringWithFormat:
            @"target '%@' is not running / not in the mobile process list", targetName]];
    } else {
        [lines addObject:[NSString stringWithFormat:
            @"--- live injection attempt into %@ (pid=%d, alreadyInjected=%d) ---",
            target.name, target.pid,
            [injector processWasInjected:target] ? 1 : 0]];
        if (registry.count == 0) {
            [lines addObject:@"  note: registry is empty, so there is nothing to load into the target (install a package that ships a .dylib with a Filter plist)"];
        }
        NSMutableArray<NSString *> *attempt = [NSMutableArray array];
        NSError *injectError = nil;
        BOOL ok = [injector injectRegisteredTweaksIntoPID:target.pid
            logBlock:^(NSString *line) { [attempt addObject:line ?: @""]; }
            error:&injectError];
        for (NSString *line in attempt)
            [lines addObject:[@"  > " stringByAppendingString:line]];
        [lines addObject:[NSString stringWithFormat:@"result=%@%@",
            ok ? @"OK" : @"FAILED",
            ok ? @"" : [@" " stringByAppendingString:
                injectError.localizedDescription ?: @"unknown"]]];
    }
    // The last SpringBoard hook attempt (run by the sweep right after
    // EXPLOIT). Its RC DUO lines are written to watcher.log as they happen,
    // but the init-time write64_max lines push them out of the fixed 60-line
    // tail, so echo that attempt verbatim between its RC DUO BEGIN and the
    // final hook result line.
    if (logText.length) {
        NSArray<NSString *> *scanLines =
            [logText componentsSeparatedByString:@"\n"];
        NSInteger attemptEnd = -1, attemptStart = -1;
        for (NSInteger i = (NSInteger)scanLines.count - 1; i >= 0; --i) {
            NSString *line = scanLines[(NSUInteger)i];
            if ([line containsString:@"SpringBoard hook injected"] ||
                [line containsString:@"SpringBoard hook failed"]) {
                attemptEnd = i;
                break;
            }
        }
        if (attemptEnd >= 0) {
            for (NSInteger i = attemptEnd; i >= 0 && attemptEnd - i < 240; --i) {
                if ([scanLines[(NSUInteger)i] containsString:@"RC DUO BEGIN"]) {
                    attemptStart = i;
                    break;
                }
            }
            if (attemptStart < 0) attemptStart = MAX(0, attemptEnd - 40);
            [lines addObject:@"--- watcher.log (last SpringBoard hook attempt) ---"];
            for (NSInteger i = attemptStart; i <= attemptEnd; ++i) {
                NSString *line = scanLines[(NSUInteger)i];
                if (line.length)
                    [lines addObject:[@"  rc| " stringByAppendingString:line]];
            }
        }
    }
    // Session lifecycle lines from anywhere in the log: the init-time
    // session open scrolls out of the tail once reads start, and it is the
    // first thing to check when reads fail.
    NSData *logData = [NSData dataWithContentsOfFile:gTCWatcherLogPath];
    NSString *logText = logData ? [[NSString alloc] initWithData:logData
                                                        encoding:NSUTF8StringEncoding] : nil;
    if (logText.length) {
        NSArray<NSString *> *logLines = [logText componentsSeparatedByString:@"\n"];
        NSUInteger start = logLines.count > 60 ? logLines.count - 60 : 0;
        NSArray<NSString *> *sessionKeys = @[
            @"KRW_API INIT", @"bulk_session_begin", @"bulk session begin",
            @"pre-session ANE drain", @"Terminus ready", @"bulk_session_end",
            @"bulk session end", @"bulk session reopened",
            @"bulk session refresh", @"kread recovered"];
        NSMutableArray<NSString *> *sessionLines = [NSMutableArray array];
        for (NSString *line in logLines) {
            if (sessionLines.count >= 14) break;
            for (NSString *key in sessionKeys) {
                if ([line containsString:key]) {
                    [sessionLines addObject:line];
                    break;
                }
            }
        }
        if (sessionLines.count) {
            [lines addObject:@"--- watcher.log (session lifecycle lines) ---"];
            for (NSString *line in sessionLines)
                [lines addObject:[@"  log| " stringByAppendingString:line]];
        }
        [lines addObject:@"--- watcher.log (last lines) ---"];
        for (NSUInteger i = start; i < logLines.count; ++i) {
            if (logLines[i].length) [lines addObject:[@"  log| " stringByAppendingString:logLines[i]]];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

static NSString *TCWatcherDispatchCommand(NSString *command) {
    NSString *trimmed = [command stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([trimmed isEqualToString:@"PING"]) return @"PONG";
    if ([trimmed isEqualToString:@"STATUS"]) {
        TCKernel *k = TCKernel.shared;
        return [NSString stringWithFormat:@"OK ready=%d slide=0x%llx base=0x%llx profile=%@",
            k.ready, k.kernelSlide, k.kernelBase, k.profileIdentifier ?: @"none"];
    }
    if ([trimmed isEqualToString:@"LOGS"]) {
        NSData *data = [NSData dataWithContentsOfFile:gTCWatcherLogPath];
        return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
                    : @"";
    }
    if ([trimmed isEqualToString:@"EXPLOIT"]) {
        TCKernel *k = TCKernel.shared;
        k.logger = ^(NSString *line) { TCTweakCoreWatcherLog(line); };
        NSError *error = nil;
        if (![k start:&error]) return [NSString stringWithFormat:@"ERR %@",
            error.localizedDescription ?: @"exploit failed"];
        // Hook SpringBoard and load every installed tweak into the running
        // apps it matches right away (SpringBoard itself, Settings, ...).
        TCWatcherSweepTweaks(YES);
        return [NSString stringWithFormat:@"OK slide=0x%llx base=0x%llx",
            k.kernelSlide, k.kernelBase];
    }
    if ([trimmed hasPrefix:@"INSTALL "]) {
        NSString *path = [[trimmed substringFromIndex:8]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSError *error = nil;
        BOOL ok = [TCDeb.shared installDebAtPath:path
            logBlock:^(NSString *line) { TCTweakCoreWatcherLog(line); }
            error:&error];
        if (!ok) return [NSString stringWithFormat:@"ERR %@",
            error.localizedDescription ?: @"install failed"];
        // New dylibs were registered: reload the whole registry into every
        // running process that should receive it (SpringBoard through the
        // hook, every other matching app including Settings directly).
        [TCInjector.shared resetInjectedProcessTracking];
        TCWatcherSweepTweaks(YES);
        return @"OK installed";
    }
    if ([trimmed hasPrefix:@"INSPECT "]) {
        NSString *path = [[trimmed substringFromIndex:8]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSError *error = nil;
        TCDebPackage *pkg = [TCDeb.shared inspectDebAtPath:path error:&error];
        if (!pkg) return [NSString stringWithFormat:@"ERR %@",
            error.localizedDescription ?: @"inspect failed"];
        return [NSString stringWithFormat:@"OK id=%@\nname=%@\nversion=%@\narch=%@\ndesc=%@\nnative=%d",
            pkg.packageID, pkg.name, pkg.version, pkg.architecture,
            pkg.packageDescription, pkg.nativeTweakCore];
    }
    if ([trimmed hasPrefix:@"INJECT "]) {
        pid_t pid = (pid_t)atoi([[trimmed substringFromIndex:7]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].UTF8String);
        NSError *error = nil;
        if (![TCInjector.shared injectRegisteredTweaksIntoPID:pid
            logBlock:^(NSString *line) { TCTweakCoreWatcherLog(line); }
            error:&error])
            return [NSString stringWithFormat:@"ERR %@",
                error.localizedDescription ?: @"inject failed"];
        return @"OK injected";
    }
    if ([trimmed isEqualToString:@"DIAG"] || [trimmed hasPrefix:@"DIAG "]) {
        NSString *target = @"Preferences";
        if (trimmed.length > 5) {
            NSString *arg = [[trimmed substringFromIndex:5]
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (arg.length) target = arg;
        }
        NSString *report = TCWatcherDiagnosticReport(target);
        TCTweakCoreWatcherLog(@"DIAG report generated");
        return report.length ? report : @"(empty diagnostics)";
    }
    if ([trimmed isEqualToString:@"INJECTALL"]) {
        [TCInjector.shared resetInjectedProcessTracking];
        NSInteger injected = TCWatcherSweepTweaks(YES);
        return [NSString stringWithFormat:@"OK injected=%ld", (long)injected];
    }
    if ([trimmed isEqualToString:@"RESPRING"]) {
        NSError *error = nil;
        if (![TCInjector.shared respringSpringBoard:&error])
            return [NSString stringWithFormat:@"ERR %@",
                error.localizedDescription ?: @"respring failed"];
        return @"OK respring";
    }
    if ([trimmed isEqualToString:@"SHUTDOWN"]) return @"OK shutdown";
    return @"ERR unknown command";
}

static void TCWatcherHandleClient(int client) {
    struct timeval tv = {.tv_sec = 30, .tv_usec = 0};
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    char line[4096] = {0};
    size_t used = 0;
    while (used + 1 < sizeof(line)) {
        ssize_t n = recv(client, line + used, sizeof(line) - 1 - used, 0);
        if (n <= 0) break;
        used += (size_t)n;
        char *nl = memchr(line, '\n', used);
        if (nl) { *nl = 0; break; }
    }
    if (!used) { close(client); return; }
    NSString *command = [NSString stringWithUTF8String:line] ?: @"";
    NSString *response = TCWatcherDispatchCommand(command);
    NSData *data = [response dataUsingEncoding:NSUTF8StringEncoding];
    TCWatcherSendAll(client, data.bytes, data.length);
    TCWatcherSendAll(client, kTCWatcherEnd, strlen(kTCWatcherEnd));
    // After a respring whose remote kill was launched from inside
    // SpringBoard the watcher must exit even if the reply was ERR (for
    // example SpringBoard took slightly longer than the poll window to die):
    // its Duo session thread is parked in the dead task for good.
    BOOL shouldExit = [command isEqualToString:@"SHUTDOWN"] ||
        ([command hasPrefix:@"RESPRING"] && TCInjectorRespringNeedsWatcherExit());
    if (shouldExit && TCTweakCoreIsWatcherInvocation()) {
        // Detached watcher only: when the respring had to be fired from
        // inside SpringBoard the thread that issued it stays parked in the
        // dead task, so release the port for a fresh watcher (the app re-runs
        // the exploit on demand). Never exit when serving inside the app.
        close(client);
        exit(0);
    }
    close(client);
}

@implementation TCWatcher

+ (instancetype)shared {
    static TCWatcher *watcher;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ watcher = [TCWatcher new]; });
    return watcher;
}

+ (void)runServerForever {
    [TCVirtualFS.shared prepareDirectories:nil];
    TCKernel.shared.logger = ^(NSString *line) { TCTweakCoreWatcherLog(line); };
    [NSProcessInfo.processInfo beginActivityWithOptions:
        NSActivityUserInitiatedAllowingIdleSystemSleep
        reason:@"TweakCore KRW watcher"];
    int listener = -1;
    NSError *error = nil;
    if (!TCWatcherListen(&listener, &error)) {
        TCTweakCoreWatcherLog([NSString stringWithFormat:
            @"Watcher listen failed: %@", error.localizedDescription]);
        return;
    }
    TCTweakCoreWatcherLog(@"Watcher listening on 127.0.0.1:47211");
    while (YES) {
        // Wait up to 1.5 s for a command, otherwise run an automatic sweep so
        // tweaks also reach apps that are launched after the exploit or after
        // a package was installed (for example Settings for Colorant).
        struct pollfd pfd = {.fd = listener, .events = POLLIN, .revents = 0};
        int ready = poll(&pfd, 1, 1500);
        if (ready > 0 && (pfd.revents & POLLIN)) {
            int client = accept(listener, NULL, NULL);
            if (client >= 0) TCWatcherHandleClient(client);
        } else if (ready == 0) {
            @autoreleasepool {
                TCWatcherSweepTweaks(NO);
            }
        } else if (errno != EINTR) {
            usleep(100000);
        }
    }
}

- (BOOL)ensureRunning:(NSError **)error {
    [TCVirtualFS.shared prepareDirectories:nil];
    if ([self sendCommand:@"PING" error:nil] != nil) return YES;

    // The previous watcher may have exited (for example after a respring
    // that had to fire the kill from inside SpringBoard), so always try a
    // fresh detached watcher instead of latching "already started" for the
    // lifetime of this process. TCWatcherConnect already retries for ~4 s,
    // which covers the child process starting up.
    char exe[PATH_MAX] = {0};
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) == 0) {
        pid_t pid = 0;
        const char *argv[] = {exe, "--tc-watcher", NULL};
        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);
        int rc = posix_spawn(&pid, exe, NULL, &attr,
                             (char *const *)argv, environ);
        posix_spawnattr_destroy(&attr);
        if (rc == 0) TCTweakCoreWatcherLog(
            [NSString stringWithFormat:@"Spawned detached watcher pid=%d", pid]);
    }
    if ([self sendCommand:@"PING" error:nil]) return YES;

    // No detached watcher came up: serve inside this process (once).
    static atomic_flag inProcessStarted = ATOMIC_FLAG_INIT;
    if (!atomic_flag_test_and_set(&inProcessStarted)) {
        atomic_store_explicit(&gTCWatcherStarted, YES, memory_order_relaxed);
        dispatch_async(dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{
            [TCWatcher runServerForever];
        });
        if ([self sendCommand:@"PING" error:nil]) return YES;
    }
    if (error) *error = [NSError errorWithDomain:@"TweakCore.Watcher"
        code:5 userInfo:@{NSLocalizedDescriptionKey: @"watcher failed to start"}];
    return NO;
}

- (nullable NSString *)sendCommand:(NSString *)command error:(NSError **)error {
    int fd = TCWatcherConnect(error);
    if (fd < 0) return nil;
    NSString *line = [command stringByAppendingString:@"\n"];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!TCWatcherSendAll(fd, data.bytes, data.length)) {
        close(fd);
        return nil;
    }
    NSString *response = TCWatcherReadResponse(fd, error);
    close(fd);
    return response;
}

- (BOOL)tcEnsureRunning {
    return [self ensureRunning:nil];
}

- (nullable NSString *)tcSend:(NSString *)command {
    return [self sendCommand:command error:nil];
}

- (NSString *)tailLogs:(NSUInteger)lines {
    NSString *logs = [self sendCommand:@"LOGS" error:nil];
    if (logs.length == 0) {
        NSData *data = [NSData dataWithContentsOfFile:
            [TCVirtualFS.shared.rootPath stringByAppendingPathComponent:@"Logs/watcher.log"]];
        logs = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    }
    NSArray<NSString *> *all = [logs componentsSeparatedByString:@"\n"];
    if (all.count <= lines) return logs ?: @"";
    return [[all subarrayWithRange:NSMakeRange(all.count - lines, lines)]
        componentsJoinedByString:@"\n"];
}

@end

void TCTweakCoreRunWatcherIfRequested(void) {
    if (!TCTweakCoreIsWatcherInvocation()) return;
    [TCWatcher runServerForever];
}

BOOL TCTweakCoreIsRequestedWatcher(void) {
    return TCTweakCoreIsWatcherInvocation();
}
