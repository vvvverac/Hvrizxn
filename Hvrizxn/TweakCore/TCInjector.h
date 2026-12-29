#import <Foundation/Foundation.h>
#import "TCProcess.h"

NS_ASSUME_NONNULL_BEGIN

/// TweakCore injects dylibs into mobile processes using Terminus KRW via the
/// guarded exception-port executor. No ucred, SPTM, launchd or root-daemon
/// memory is modified.
@interface TCInjector : NSObject
+ (instancetype)shared;
- (BOOL)injectDylibAtPath:(NSString *)path
                   intoPID:(pid_t)pid
                 logBlock:(void (^ _Nullable)(NSString *line))logBlock
                    error:(NSError **)error;
- (BOOL)injectRegisteredTweaksIntoPID:(pid_t)pid
                             logBlock:(void (^ _Nullable)(NSString *line))logBlock
                                error:(NSError **)error;
/// Injects enabled tweaks into every running mobile process whose filter
/// matches (SpringBoard gets the spawn hook, which loads its tweaks).
/// Processes already handled since the last reset are skipped. Returns how
/// many processes were injected during this call.
- (NSInteger)sweepRegisteredTweaksWithLogBlock:
    (void (^ _Nullable)(NSString *line))logBlock;
/// Forgets which processes were already injected, so the next sweep reloads
/// the registry into them (used after installing or removing a package).
- (void)resetInjectedProcessTracking;
/// YES when the sweep already injected `proc` since the last reset.
- (BOOL)processWasInjected:(TCProcessInfo *)proc;
/// YES when at least one enabled tweak's Executables/Bundles filter allows proc.
- (BOOL)processHasEnabledTweak:(TCProcessInfo *)proc;
/// Path of the running executable for pid (proc_pidpath), nil if unavailable.
- (nullable NSString *)executablePathForPID:(pid_t)pid;
/// Bundle identifier from the Info.plist next to the executable (falls back to
/// a built-in table when the plist cannot be read from this sandbox).
- (nullable NSString *)bundleIDForExecutablePath:(NSString *)execPath;
- (BOOL)ensureSpringBoardHook:(NSError **)error
                       logBlock:(void (^ _Nullable)(NSString *line))logBlock;
- (BOOL)respringSpringBoard:(NSError **)error;
- (BOOL)tcRespring;
@end

/// Low-level override consumed by the TweakCore Duo executor.
FOUNDATION_EXPORT void TCSetDuoInjectionTarget(pid_t pid, const char *name);

/// YES when the last respring needed the remote-call fallback (the caller
/// thread in the watcher stays parked in the dead target, so the watcher
/// process should exit after replying and let the app spawn a fresh one).
FOUNDATION_EXPORT BOOL TCInjectorRespringNeedsWatcherExit(void);

NS_ASSUME_NONNULL_END
