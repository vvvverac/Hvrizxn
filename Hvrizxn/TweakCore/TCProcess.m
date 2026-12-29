#import "TCProcess.h"
#import "TCKernel.h"
#import "duo_milestone.h"
#import "offsets_24a94425.h"
#import <dlfcn.h>
#import <errno.h>
#import <signal.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

// Process layout comes from the active target's RemoteCall offset table in
// offsets_24a94425.h (allproc, proc_pid, proc_name, proc_task,
// proc_list_next).  Every supported target (iPhone14,2, iPhone15,4/15,5,
// iPhone16,1/16,2 on 24A446, plus the older rows) is described there, so an
// unknown machine/build yields allproc == 0 and process lookup stays off.
enum { TCProcPIDTBSDINFO = 3 };
// libproc is present on iOS, but its declarations are omitted from the
// iPhoneOS SDK. proc_pidinfo describes a pid (name, uid); proc_listallpids
// lists pids, but the app sandbox refuses it on iOS 27 (it returned 0
// processes on device), so pid discovery has non-libproc fallbacks below.
extern int proc_pidinfo(int, int, uint64_t, void *, int);
extern int proc_listallpids(void *buffer, int buffersize);

// SpringBoard's pid without libproc enumeration: SpringBoardServices answers
// it for the display identifier com.apple.springboard. Returns -1 when the
// lookup is unavailable; statusOut then says why (dlopen error, missing
// symbol, or the value it returned) for the DIAG report.
static pid_t TCSpringBoardPIDFromServices(NSString **statusOut) {
    static dispatch_once_t once;
    static int (*lookup)(CFStringRef, pid_t *);
    static NSString *status;
    dispatch_once(&once, ^{
        void *framework = dlopen(
            "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
            RTLD_LAZY | RTLD_LOCAL);
        if (!framework) {
            const char *why = dlerror();
            status = [NSString stringWithFormat:@"dlopen failed: %s",
                why ? why : "no error text"];
            return;
        }
        lookup = (int (*)(CFStringRef, pid_t *))(void *)dlsym(
            framework, "SBSProcessIDForDisplayIdentifier");
        if (!lookup) status = @"SBSProcessIDForDisplayIdentifier missing";
    });
    if (statusOut) *statusOut = status ?: @"ok";
    if (!lookup) return -1;
    pid_t pid = 0;
    int result = lookup((__bridge CFStringRef)@"com.apple.springboard", &pid);
    if (statusOut) *statusOut = [NSString stringWithFormat:
        @"ok lookup=%d out=%d", result, (int)pid];
    if (pid > 1) return pid;
    // Tolerate the variant ABI that returns the pid directly.
    if (result > 1) return (pid_t)result;
    return -1;
}

// SpringBoard's pid as found through the kernel walk (0 = not found yet).
static pid_t gTCSpringBoardKernelPID;

typedef struct {
    uint32_t pid;
    uint32_t name;
    uint32_t task;
    uint32_t next;
} TCProcLayout;

// Kernel list pointers (allproc.lh_first, proc.p_list.le_next) carry the
// arm64e ptrauth/tag bits in memory.  Reading p_pid at the tagged value fails
// and the walk silently produced zero processes; every pointer read from the
// list goes through the same canonicalizer the Duo remote-call code uses.
static uint64_t TCProcCanonicalPointer(uint64_t raw) {
    if (!raw) return 0;
    return RCDuoWorkerCanonicalizePointer(raw);
}

// Same xnu PID mixer used by the kernel's proc hash table (and by the Duo
// RCResolveProcByPID hash lookup).
static uint32_t TCProcPIDHash(uint32_t pid) {
    pid ^= pid >> 16;
    pid *= UINT32_C(0x7feb352d);
    pid ^= pid >> 15;
    pid *= UINT32_C(0x846ca68b);
    pid ^= pid >> 16;
    return pid;
}

// Returns a zeroed layout when the running machine/build has no RemoteCall
// target (the app then never touches kernel memory from here).
static TCProcLayout TCProcLayoutForCurrentTarget(void) {
    TCProcLayout layout = {0};
    const KRWDuoRemoteCallOffsets *offsets =
        KRWDuoRemoteCallOffsetsForCurrentTarget();
    if (offsets && offsets->allproc) {
        layout.pid = offsets->proc_pid;
        layout.name = offsets->proc_name;
        layout.task = offsets->proc_task;
        layout.next = offsets->proc_list_next;
    }
    return layout;
}

typedef struct {
    uint32_t flags;
    uint32_t status;
    uint32_t xstatus;
    uint32_t pid;
    uint32_t ppid;
    uid_t uid;
    gid_t gid;
    uid_t ruid;
    gid_t rgid;
    uid_t svuid;
    gid_t svgid;
    uint32_t reserved;
    char command[16];
    char name[32];
    uint32_t nfiles;
    uint32_t pgid;
    uint32_t pjobc;
    uint32_t tdev;
    uint32_t tpgid;
    int32_t nice;
    uint64_t startSeconds;
    uint64_t startMicroseconds;
} TCProcBSDInfo;

_Static_assert(sizeof(TCProcBSDInfo) == 136, "unexpected proc_bsdinfo ABI");

// proc_bsdinfo carries the long name in name[32] and the short comm in
// command[16]; both may be unterminated or space padded.
static NSString *TCProcBSDName(const TCProcBSDInfo *info) {
    const char *source = info->name;
    size_t limit = sizeof(info->name);
    if (strnlen(info->name, limit) == 0) {
        source = info->command;
        limit = sizeof(info->command);
    }
    size_t length = strnlen(source, limit);
    while (length && (source[length - 1] == ' ' || source[length - 1] == '\t'))
        --length;
    if (!length) return @"";
    return [[NSString alloc] initWithBytes:source length:length
                                  encoding:NSUTF8StringEncoding] ?: @"";
}

@implementation TCProcessInfo
@end

@implementation TCProcess

+ (instancetype)shared {
    static TCProcess *process;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ process = [TCProcess new]; });
    return process;
}

- (uint64_t)allprocAddress {
    TCKernel *kernel = TCKernel.shared;
    if (!kernel.ready) return 0;
    const KRWDuoRemoteCallOffsets *offsets =
        KRWDuoRemoteCallOffsetsForCurrentTarget();
    if (!offsets || !offsets->allproc) return 0;
    return offsets->allproc + kernel.kernelSlide;
}

- (BOOL)bsdInfoForPID:(pid_t)pid info:(TCProcBSDInfo *)info {
    if (pid <= 0 || !info) return NO;
    memset(info, 0, sizeof(*info));
    int copied = proc_pidinfo(pid, TCProcPIDTBSDINFO, 0, info,
                              (int)sizeof(*info));
    return copied == (int)sizeof(*info) && info->pid == (uint32_t)pid;
}

- (NSString *)nameAtProc:(uint64_t)proc
                  offset:(uint32_t)nameOffset {
    char name[17] = {0};
    if (!nameOffset ||
        ![TCKernel.shared readAddress:proc + nameOffset
                               buffer:name size:sizeof(name) - 1])
        return @"";
    return [NSString stringWithUTF8String:name] ?: @"";
}

- (uid_t)uidForPID:(pid_t)pid {
    TCProcBSDInfo info = {0};
    return [self bsdInfoForPID:pid info:&info] ? info.uid : (uid_t)-1;
}

// Resolve pid -> struct proc through the kernel's SMR PID hash table:
//   descriptor: 0x00ff000000000000 | table pointer, shift/mask in bits 48+
//   bucket:     table + (hash(pid) & mask) * 8, an smrq_slink chain threaded
//               through proc.p_pid_hash_link (proc + 0xa0)
// Three reads on the fast path instead of a full allproc walk.
- (uint64_t)hashProcForPID:(pid_t)pid
                     trace:(NSMutableArray<NSString *> *)trace {
    TCKernel *kernel = TCKernel.shared;
    const KRWDuoRemoteCallOffsets *o =
        KRWDuoRemoteCallOffsetsForCurrentTarget();
    // pid 1 (launchd) is allowed here: the SpringBoard kernel walk starts
    // from it. Callers that target processes still reject pid <= 1.
    if (!kernel.ready || !o || !o->pid_hash_descriptor || pid < 1) {
        if (trace) [trace addObject:
            @"hash skipped: no PID hash descriptor for this target"];
        return 0;
    }
    uint64_t descriptorAddress = o->pid_hash_descriptor + kernel.kernelSlide;
    // The descriptor is fixed for a boot; cache it so repeated lookups cost
    // one ANE window retarget less.
    static uint64_t cachedSlide;
    static uint64_t cachedDescriptor;
    uint64_t descriptor = 0;
    if (cachedSlide == kernel.kernelSlide && cachedDescriptor != 0) {
        descriptor = cachedDescriptor;
    } else {
        if (![kernel read64:descriptorAddress value:&descriptor]) {
            if (trace) [trace addObject:[NSString stringWithFormat:
                @"hash descriptor FAILED addr=0x%llx err=%@",
                descriptorAddress, kernel.lastReadError.length
                    ? kernel.lastReadError : @"unknown"]];
            return 0;
        }
        cachedDescriptor = descriptor;
        cachedSlide = kernel.kernelSlide;
    }
    unsigned shift = (unsigned)((descriptor >> 48) & 0x3f);
    uint64_t mask = UINT64_MAX >> shift;
    BOOL shapeOK = shift >= 32 && shift <= 63 && mask >= 7 &&
        mask <= UINT32_MAX && (mask & (mask + 1)) == 0;
    uint64_t table = descriptor | UINT64_C(0x00ff000000000000);
    uint64_t index = shapeOK ?
        (TCProcPIDHash((uint32_t)pid) & (uint32_t)mask) : 0;
    BOOL tableOK = shapeOK && TCProcCanonicalPointer(table) == table &&
        index <= mask;
    if (trace) [trace addObject:[NSString stringWithFormat:
        @"hash pid=%d descAddr=0x%llx desc=0x%016llx shift=%u mask=0x%llx table=0x%llx index=0x%llx decodes=%d",
        pid, descriptorAddress, descriptor, shift,
        (unsigned long long)mask, table, index,
        shapeOK ? 1 : 0]];
    if (!tableOK) {
        if (trace) [trace addObject:
            @"hash descriptor does not decode as a PID hash table"];
        return 0;
    }
    uint64_t bucket = table + index * sizeof(uint64_t);
    uint64_t rawLink = 0;
    if (![kernel read64:bucket value:&rawLink]) {
        if (trace) [trace addObject:[NSString stringWithFormat:
            @"hash bucket FAILED addr=0x%llx err=%@", bucket,
            kernel.lastReadError.length ? kernel.lastReadError : @"unknown"]];
        return 0;
    }
    uint64_t first = rawLink;
    for (unsigned chain = 0; chain < 24 && rawLink; ++chain) {
        uint64_t link = TCProcCanonicalPointer(rawLink);
        if (!link || link < o->proc_pid_hash_link) break;
        uint64_t proc = link - o->proc_pid_hash_link;
        uint32_t found = 0;
        if (![kernel readAddress:proc + o->proc_pid buffer:&found
                            size:sizeof(found)]) break;
        if (found == (uint32_t)pid) {
            [trace addObject:[NSString stringWithFormat:
                @"hash HIT pid=%d proc=0x%llx bucket=0x%llx chain=%u",
                pid, proc, bucket, chain]];
            return proc;
        }
        uint64_t nextRaw = 0;
        if (![kernel read64:link value:&nextRaw]) break;
        rawLink = nextRaw;
    }
    if (trace) [trace addObject:[NSString stringWithFormat:
        @"hash MISS pid=%d bucket=0x%llx first=0x%016llx", pid, bucket, first]];
    return 0;
}

// Bounded fallback used only when the PID hash lookup yields nothing.
- (uint64_t)walkProcForPID:(pid_t)pid maxEntries:(unsigned)maxEntries {
    TCKernel *kernel = TCKernel.shared;
    uint64_t head = self.allprocAddress;
    if (!kernel.ready || !head || pid <= 1) return 0;
    TCProcLayout layout = TCProcLayoutForCurrentTarget();
    if (!layout.pid) return 0;
    uint64_t rawHead = 0;
    if (![kernel read64:head value:&rawHead]) return 0;
    uint64_t proc = TCProcCanonicalPointer(rawHead);
    for (unsigned i = 0; proc && i < maxEntries; ++i) {
        uint32_t found = 0;
        if (![kernel readAddress:proc + layout.pid buffer:&found
                            size:sizeof(found)]) break;
        if ((pid_t)found == pid) return proc;
        uint64_t rawNext = 0;
        if (![kernel read64:proc + layout.next value:&rawNext]) break;
        uint64_t next = TCProcCanonicalPointer(rawNext);
        if (!next || next == proc) break;
        proc = next;
    }
    return 0;
}

// proc_listallpids when the sandbox allows it. Its two calls are stored in
// separate buffers so the returned count form and the byte-count form both
// work.
- (NSArray<NSNumber *> *)libprocAllPIDs {
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return out;
    int capacity = count + 64;
    if (capacity < 1024) capacity = 1024;
    if (capacity > 8192) capacity = 8192;
    pid_t *pids = calloc(1, (size_t)capacity * sizeof(pid_t));
    if (!pids) return out;
    int filled = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    int limit = filled > capacity ? capacity : filled;
    for (int i = 0; i < limit; ++i) {
        if (pids[i] > 1) [out addObject:@(pids[i])];
    }
    free(pids);
    return out;
}

// Sandbox-proof pid discovery with no kernel reads: probe the pid space with
// kill(pid, 0). ESRCH means the slot is free; 0 or EPERM means a process
// exists. The scan is a few thousand cheap syscalls.
- (NSArray<NSNumber *> *)killScannedPIDs {
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    for (pid_t pid = 2; pid <= 4096; ++pid) {
        errno = 0;
        if (kill(pid, 0) == 0 || errno == EPERM) [out addObject:@(pid)];
    }
    return out;
}

- (NSArray<NSNumber *> *)allPIDs {
    NSArray<NSNumber *> *pids = [self libprocAllPIDs];
    if (!pids.count) pids = [self killScannedPIDs];
    return pids;
}

// SpringBoard's pid through the kernel when SpringBoardServices has no answer
// and proc_pidinfo cannot name other processes. Resolve launchd (pid 1)
// through the PID hash table, then follow proc.p_list.le_prev: p_list is
// inserted at the allproc head, so le_prev walks from launchd (the oldest
// process) toward newer ones, and SpringBoard is launched early. Each entry
// costs two bulk-read windows: the 3-byte name prefix "Spr" and le_prev; the
// full name and pid are read only on a prefix hit.
- (pid_t)kernelSpringBoardPIDWithTrace:(NSMutableArray<NSString *> *)trace {
    TCKernel *kernel = TCKernel.shared;
    const KRWDuoRemoteCallOffsets *o =
        KRWDuoRemoteCallOffsetsForCurrentTarget();
    TCProcLayout layout = TCProcLayoutForCurrentTarget();
    if (!kernel.ready || !o || !layout.pid || !layout.name || !layout.task)
        return -1;
    uint64_t proc = [self hashProcForPID:1 trace:nil];
    if (!proc) {
        if (trace) [trace addObject:@"sbwalk launchd pid=1 hash MISS"];
        return -1;
    }
    enum { kSBWalkLimit = 192 };
    unsigned steps = 0;
    for (; proc && steps < kSBWalkLimit; ++steps) {
        char prefix[3] = {0};
        if (![kernel readAddress:proc + layout.name buffer:prefix
                            size:sizeof(prefix)]) break;
        if (prefix[0] == 'S' && prefix[1] == 'p' && prefix[2] == 'r') {
            NSString *name = [self nameAtProc:proc offset:layout.name];
            if ([name isEqualToString:@"SpringBoard"]) {
                uint32_t pid = 0;
                if (![kernel readAddress:proc + layout.pid buffer:&pid
                                    size:sizeof(pid)]) break;
                if (pid > 1) {
                    if (trace) [trace addObject:[NSString stringWithFormat:
                        @"sbwalk HIT pid=%d proc=0x%llx steps=%u",
                        (int)pid, proc, steps]];
                    return (pid_t)pid;
                }
                break;
            }
        }
        // le_next is at proc + layout.next (0); le_prev sits 8 bytes further
        // and points at the previous entry's le_next field, which is the
        // previous entry's own address.
        uint64_t rawPrev = 0;
        if (![kernel read64:proc + layout.next + 8 value:&rawPrev]) break;
        uint64_t prev = TCProcCanonicalPointer(rawPrev);
        if (!prev || prev == proc) break;
        proc = prev;
    }
    if (trace) [trace addObject:[NSString stringWithFormat:
        @"sbwalk MISS steps=%u last=0x%llx", steps, proc]];
    return -1;
}

// SpringBoard resolved through the kernel walk, cached so repeated sweeps and
// DIAG probes do not repeat it. A cached pid is re-verified through
// processForPID: (kernel name check), so a SpringBoard restart falls back to a
// fresh walk instead of returning a stale process.
- (nullable TCProcessInfo *)springBoardFromKernel {
    static pid_t cachedPID;
    if (cachedPID > 1) {
        TCProcessInfo *info = [self processForPID:cachedPID];
        if ([info.name isEqualToString:@"SpringBoard"]) return info;
        cachedPID = 0;
        gTCSpringBoardKernelPID = 0;
    }
    pid_t pid = [self kernelSpringBoardPIDWithTrace:nil];
    if (pid <= 1) return nil;
    TCProcessInfo *info = [self processForPID:pid];
    if (![info.name isEqualToString:@"SpringBoard"]) return nil;
    cachedPID = pid;
    gTCSpringBoardKernelPID = pid;
    return info;
}

// Slow-path enumeration if proc_listallpids is unavailable: bounded allproc
// walk, reading p_pid for each entry and the name only for mobile processes.
- (NSArray<TCProcessInfo *> *)walkMobileProcesses {
    NSMutableArray<TCProcessInfo *> *out = [NSMutableArray array];
    TCKernel *kernel = TCKernel.shared;
    uint64_t head = self.allprocAddress;
    if (!kernel.ready || !head) return out;
    TCProcLayout layout = TCProcLayoutForCurrentTarget();
    if (!layout.pid) return out;
    uint64_t rawHead = 0;
    if (![kernel read64:head value:&rawHead]) return out;
    uint64_t proc = TCProcCanonicalPointer(rawHead);
    for (unsigned i = 0; proc && i < 1024; ++i) {
        uint32_t pid = 0;
        if (![kernel readAddress:proc + layout.pid buffer:&pid
                            size:sizeof(pid)]) break;
        if (pid > 1) {
            TCProcBSDInfo bsd = {0};
            BOOL haveBSD = [self bsdInfoForPID:(pid_t)pid info:&bsd];
            uid_t uid = haveBSD ? bsd.uid : (uid_t)-1;
            TCProcessInfo *info = [TCProcessInfo new];
            info.pid = (pid_t)pid;
            info.procAddress = proc;
            info.taskAddress = layout.task ? proc + layout.task : 0;
            info.uid = uid;
            // Root daemons are never targets: do not spend a kernel read on
            // their name. Only mobile processes and unknown-uid entries need
            // the kernel name.
            if (uid == 501 || uid == (uid_t)-1) {
                info.name = [self nameAtProc:proc offset:layout.name];
                if (!info.name.length && haveBSD)
                    info.name = TCProcBSDName(&bsd);
                if ([self isAllowedTarget:info]) [out addObject:info];
            }
        }
        uint64_t rawNext = 0;
        if (![kernel read64:proc + layout.next value:&rawNext]) break;
        uint64_t next = TCProcCanonicalPointer(rawNext);
        if (!next || next == proc) break;
        proc = next;
    }
    return out;
}

- (TCProcessInfo *)infoForPID:(pid_t)pid springBoardPID:(pid_t)sbPID {
    TCProcBSDInfo bsd = {0};
    BOOL haveBSD = [self bsdInfoForPID:pid info:&bsd];
    TCProcessInfo *info = [TCProcessInfo new];
    info.pid = pid;
    info.uid = haveBSD ? bsd.uid : (uid_t)-1;
    info.name = haveBSD ? TCProcBSDName(&bsd) : @"";
    // proc_pidinfo may be refused for other processes; the SpringBoard pid
    // from SpringBoardServices is still usable as a target because
    // processForPID: re-verifies its kernel name before any injection.
    if (!info.name.length && pid == sbPID) info.name = @"SpringBoard";
    return info;
}

- (NSArray<TCProcessInfo *> *)mobileProcesses {
    NSMutableArray<TCProcessInfo *> *out = [NSMutableArray array];
    NSArray<NSNumber *> *pids = [self allPIDs];
    pid_t sbPID = TCSpringBoardPIDFromServices(NULL);
    if (sbPID <= 1) {
        // SpringBoardServices gave no pid (and the sandboxed proc_pidinfo
        // cannot name other processes to find it): ask the kernel.
        TCProcessInfo *sb = [self springBoardFromKernel];
        if (sb) sbPID = sb.pid;
    }
    BOOL listedSpringBoard = NO;
    for (NSNumber *number in pids) {
        @autoreleasepool {
            pid_t pid = (pid_t)number.intValue;
            if (pid <= 1) continue;
            TCProcessInfo *info = [self infoForPID:pid springBoardPID:sbPID];
            if ([self isAllowedTarget:info]) [out addObject:info];
            if (pid == sbPID) listedSpringBoard = YES;
        }
    }
    if (sbPID > 1 && !listedSpringBoard) {
        TCProcessInfo *info = [self infoForPID:sbPID springBoardPID:sbPID];
        if ([self isAllowedTarget:info]) [out addObject:info];
    }
    return out;
}

- (NSArray<NSString *> *)diagnoseAllprocWalk {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    TCKernel *kernel = TCKernel.shared;
    TCProcLayout layout = TCProcLayoutForCurrentTarget();
    uint64_t head = self.allprocAddress;
    [lines addObject:[NSString stringWithFormat:
        @"walk layout pid=0x%x name=0x%x task=0x%x next=0x%x",
        layout.pid, layout.name, layout.task, layout.next]];
    // PID hash resolution for the two processes TweakCore cares about: this
    // is the same lookup processForPID uses, with every step printed.
    NSArray<NSString *> *targets = @[@"SpringBoard", @"Preferences"];
    // Discovery health without any kernel read: does proc_pidinfo describe
    // our own pid and SpringBoard, and how many pids does each enumerator
    // (proc_listallpids, kill(pid,0) scan) return?
    NSArray<NSNumber *> *libprocPIDs = [self libprocAllPIDs];
    NSArray<NSNumber *> *killPIDs = [self killScannedPIDs];
    NSString *sbStatus = nil;
    pid_t sbPID = TCSpringBoardPIDFromServices(&sbStatus);
    TCProcBSDInfo selfBSD = {0};
    BOOL selfOK = [self bsdInfoForPID:getpid() info:&selfBSD];
    [lines addObject:[NSString stringWithFormat:
        @"walk pidinfo self pid=%d ok=%d name=%@ uid=%d",
        (int)getpid(), selfOK ? 1 : 0,
        selfOK ? TCProcBSDName(&selfBSD) : @"?",
        (int)(selfOK ? selfBSD.uid : (uid_t)-1)]];
    TCProcBSDInfo sbBSD = {0};
    BOOL sbOK = sbPID > 1 && [self bsdInfoForPID:sbPID info:&sbBSD];
    [lines addObject:[NSString stringWithFormat:
        @"walk springboard services pid=%d ok=%d name=%@ uid=%d status=%@",
        (int)sbPID, sbOK ? 1 : 0,
        sbOK ? TCProcBSDName(&sbBSD) : @"?",
        (int)(sbOK ? sbBSD.uid : (uid_t)-1), sbStatus ?: @"?"]];
    NSArray<TCProcessInfo *> *mobile = [self mobileProcesses];
    [lines addObject:[NSString stringWithFormat:
        @"walk springboard kernel pid=%d (launchd le_prev walk)",
        (int)gTCSpringBoardKernelPID]];
    [lines addObject:[NSString stringWithFormat:
        @"walk libproc pids=%lu killscan pids=%lu mobile=%lu",
        (unsigned long)libprocPIDs.count, (unsigned long)killPIDs.count,
        (unsigned long)mobile.count]];
    for (NSString *target in targets) {
        pid_t pid = 0;
        for (TCProcessInfo *info in mobile) {
            if ([info.name isEqualToString:target]) { pid = info.pid; break; }
        }
        if (pid <= 1) {
            [lines addObject:[NSString stringWithFormat:
                @"walk hash target=%@ not-running", target]];
            continue;
        }
        [lines addObject:[NSString stringWithFormat:
            @"walk hash target=%@ pid=%d", target, (int)pid]];
        [self hashProcForPID:pid trace:lines];
    }
    if (!kernel.ready || !head) {
        [lines addObject:[NSString stringWithFormat:
            @"walk skipped ready=%d head=0x%llx", kernel.ready ? 1 : 0, head]];
        return lines;
    }
    // Bounded raw list probe: enough to show whether allproc itself reads and
    // chains, without spending hundreds of ANE retargets on a full walk.
    enum { kDiagWalkLimit = 2 };
    uint64_t rawHead = 0;
    BOOL readOK = [kernel read64:head value:&rawHead];
    uint64_t proc = readOK ? TCProcCanonicalPointer(rawHead) : 0;
    [lines addObject:[NSString stringWithFormat:
        @"walk head=0x%llx readOK=%d raw=0x%016llx canonical=0x%llx",
        head, readOK ? 1 : 0, rawHead, proc]];
    NSString *stop = proc ? @"list-end-or-limit"
        : (readOK ? @"head-not-a-kernel-pointer" : @"head-read-failed");
    unsigned count = 0;
    for (unsigned i = 0; proc && i < kDiagWalkLimit; ++i) {
        uint32_t pid = 0;
        BOOL pidOK = [kernel readAddress:proc + layout.pid
                                  buffer:&pid size:sizeof(pid)];
        if (!pidOK) { stop = @"pid-read-failed"; break; }
        NSString *name = [self nameAtProc:proc offset:layout.name];
        uid_t uid = [self uidForPID:(pid_t)pid];
        count++;
        [lines addObject:[NSString stringWithFormat:
            @"walk[%u] proc=0x%llx pid=%d name=%@ uid=%d",
            i, proc, (int)pid, name.length ? name : @"?", (int)uid]];
        uint64_t rawNext = 0;
        if (![kernel read64:proc + layout.next value:&rawNext]) {
            stop = @"next-read-failed";
            break;
        }
        if (!rawNext) { stop = @"next-null"; break; }
        uint64_t next = TCProcCanonicalPointer(rawNext);
        if (!next) { stop = @"next-not-a-kernel-pointer"; break; }
        if (next == proc) { stop = @"next-self-loop"; break; }
        proc = next;
    }
    if (count >= kDiagWalkLimit && [stop isEqualToString:@"list-end-or-limit"])
        stop = @"probe-limit";
    [lines addObject:[NSString stringWithFormat:@"walk probe entries=%u stop=%@",
        count, stop]];
    return lines;
}

- (nullable TCProcessInfo *)processForPID:(pid_t)pid {
    TCKernel *kernel = TCKernel.shared;
    if (!kernel.ready || pid <= 1) return nil;
    TCProcLayout layout = TCProcLayoutForCurrentTarget();
    if (!layout.pid || !layout.task) return nil;

    TCProcBSDInfo bsd = {0};
    BOOL haveBSD = [self bsdInfoForPID:pid info:&bsd];
    TCProcessInfo *info = [TCProcessInfo new];
    info.pid = pid;
    info.uid = haveBSD ? bsd.uid : (uid_t)-1;
    info.name = haveBSD ? TCProcBSDName(&bsd) : @"";
    // A described process that is not a mobile target (root daemon, our own
    // watcher, ...) is rejected before any kernel read is spent on it.
    if (haveBSD && ![self isAllowedTarget:info]) return nil;

    uint64_t proc = [self hashProcForPID:pid trace:nil];
    if (!proc) proc = [self walkProcForPID:pid maxEntries:512];
    if (!proc) return nil;
    NSString *kernelName = [self nameAtProc:proc offset:layout.name];
    if (kernelName.length) info.name = kernelName;
    info.procAddress = proc;
    info.taskAddress = proc + layout.task;
    if (![self isAllowedTarget:info]) return nil;
    return info;
}

- (nullable TCProcessInfo *)processNamed:(NSString *)name {
    if (!name.length) return nil;
    // SpringBoard is the one target needed on every sweep: resolve its pid
    // directly so a refused libproc enumeration cannot hide it.
    if ([name isEqualToString:@"SpringBoard"]) {
        pid_t sbPID = TCSpringBoardPIDFromServices(NULL);
        if (sbPID > 1) {
            TCProcessInfo *info = [self processForPID:sbPID];
            if ([info.name isEqualToString:@"SpringBoard"]) return info;
        }
        TCProcessInfo *sb = [self springBoardFromKernel];
        if (sb) return sb;
    }
    for (TCProcessInfo *info in [self mobileProcesses]) {
        if ([info.name isEqualToString:name])
            return [self processForPID:info.pid];
    }
    return nil;
}

- (BOOL)isAllowedTarget:(TCProcessInfo *)process {
    if (!process || process.pid <= 1) return NO;
    static NSSet<NSString *> *forbidden;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        forbidden = [NSSet setWithArray:@[
            @"launchd", @"kernel_task", @"thermalmonitord", @"watchdogd",
            @"amfid", @"securityd", @"installd", @"backboardd"
        ]];
    });
    if ([forbidden containsObject:process.name]) return NO;
    // Root daemons are never TweakCore targets.
    if (process.uid != (uid_t)-1) return process.uid == 501;
    // If proc_pidinfo could not describe the process, only known mobile
    // front-end processes are admitted.
    return [process.name isEqualToString:@"SpringBoard"] ||
           [process.name isEqualToString:@"Preferences"];
}

@end
