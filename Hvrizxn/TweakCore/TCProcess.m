#import "TCProcess.h"
#import "TCKernel.h"
#import "offsets_24a94425.h"

// Process layout comes from the active target's RemoteCall offset table in
// offsets_24a94425.h (allproc, proc_pid, proc_name, proc_task,
// proc_list_next).  Every supported target (iPhone14,2, iPhone15,4/15,5,
// iPhone16,1/16,2 on 24A446, plus the older rows) is described there, so an
// unknown machine/build yields allproc == 0 and process lookup stays off.
enum { TCProcPIDTBSDINFO = 3 };
extern int proc_pidinfo(int, int, uint64_t, void *, int);

typedef struct {
    uint32_t pid;
    uint32_t name;
    uint32_t task;
    uint32_t next;
} TCProcLayout;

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
    int copied = proc_pidinfo(pid, TCProcPIDTBSDINFO, 0, &info,
                              (int)sizeof(info));
    if (copied == (int)sizeof(info) && info.pid == (uint32_t)pid)
        return info.uid;
    return (uid_t)-1;
}

- (NSArray<TCProcessInfo *> *)mobileProcesses {
    NSMutableArray<TCProcessInfo *> *out = [NSMutableArray array];
    TCKernel *kernel = TCKernel.shared;
    uint64_t head = self.allprocAddress;
    if (!kernel.ready || !head) return out;
    TCProcLayout layout = TCProcLayoutForCurrentTarget();
    if (!layout.pid) return out;
    uint64_t proc = [kernel read64OrZero:head];
    for (unsigned i = 0; proc && i < 4096; ++i) {
        uint32_t pid = [kernel read32OrZero:proc + layout.pid];
        if (pid > 1) {
            TCProcessInfo *info = [TCProcessInfo new];
            info.pid = (pid_t)pid;
            info.procAddress = proc;
            info.taskAddress = layout.task ? proc + layout.task : 0;
            info.name = [self nameAtProc:proc offset:layout.name];
            info.uid = [self uidForPID:(pid_t)pid];
            if ([self isAllowedTarget:info]) [out addObject:info];
        }
        uint64_t next = [kernel read64OrZero:proc + layout.next];
        if (!next || next == proc) break;
        proc = next;
    }
    return out;
}

- (nullable TCProcessInfo *)processForPID:(pid_t)pid {
    TCKernel *kernel = TCKernel.shared;
    uint64_t head = self.allprocAddress;
    if (!kernel.ready || !head || pid <= 1) return nil;
    TCProcLayout layout = TCProcLayoutForCurrentTarget();
    if (!layout.pid) return nil;
    uint64_t proc = [kernel read64OrZero:head];
    for (unsigned i = 0; proc && i < 4096; ++i) {
        uint32_t found = [kernel read32OrZero:proc + layout.pid];
        if ((pid_t)found == pid) {
            TCProcessInfo *info = [TCProcessInfo new];
            info.pid = pid;
            info.procAddress = proc;
            info.taskAddress = layout.task ? proc + layout.task : 0;
            info.name = [self nameAtProc:proc offset:layout.name];
            info.uid = [self uidForPID:pid];
            return info;
        }
        uint64_t next = [kernel read64OrZero:proc + layout.next];
        if (!next || next == proc) break;
        proc = next;
    }
    return nil;
}

- (nullable TCProcessInfo *)processNamed:(NSString *)name {
    for (TCProcessInfo *info in [self mobileProcesses]) {
        if ([info.name isEqualToString:name]) return info;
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
