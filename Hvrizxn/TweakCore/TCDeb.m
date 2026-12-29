#import "TCDeb.h"
#import "TCVirtualFS.h"
#import "TCDecompress.h"
#import <spawn.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <zlib.h>
#import <string.h>
#import <unistd.h>

extern char **environ;

@interface TCDebPackage ()
@property (nonatomic, copy) NSDictionary *controlFields;
@end

@implementation TCDebPackage
@end

static NSError *TCDebError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"TweakCore.Deb" code:code
        userInfo:@{NSLocalizedDescriptionKey: message ?: @"deb error"}];
}

NSData *TCGunzipData(NSData *data, NSError **error) {
    if (!data.length) return nil;
    const uint8_t *bytes = data.bytes;
    if (data.length < 18 || bytes[0] != 0x1f || bytes[1] != 0x8b) {
        if (error) *error = TCDebError(30, @"not a gzip stream");
        return nil;
    }
    z_stream stream = {0};
    if (inflateInit2(&stream, 16 + MAX_WBITS) != Z_OK) {
        if (error) *error = TCDebError(31, @"zlib init failed");
        return nil;
    }
    stream.next_in = (Bytef *)bytes;
    stream.avail_in = (uInt)data.length;
    NSMutableData *out = [NSMutableData dataWithCapacity:data.length * 4];
    uint8_t chunk[16384];
    int status = Z_OK;
    do {
        stream.next_out = chunk;
        stream.avail_out = sizeof(chunk);
        status = inflate(&stream, Z_NO_FLUSH);
        if (status != Z_OK && status != Z_STREAM_END) break;
        size_t produced = sizeof(chunk) - stream.avail_out;
        if (produced) [out appendBytes:chunk length:produced];
    } while (status != Z_STREAM_END && stream.avail_in > 0);
    inflateEnd(&stream);
    if (status != Z_STREAM_END) {
        if (error) *error = TCDebError(32, @"gzip decompression failed");
        return nil;
    }
    return out;
}

static NSArray<NSString *> *TCControlLines(NSData *data) {
    NSString *text = [[NSString alloc] initWithData:data
                                            encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:data
                                             encoding:NSISOLatin1StringEncoding];
    return text ? [text componentsSeparatedByCharactersInSet:
        NSCharacterSet.newlineCharacterSet] : @[];
}

static NSDictionary<NSString *, NSString *> *TCParseControl(NSData *data) {
    NSMutableDictionary<NSString *, NSString *> *fields = [NSMutableDictionary dictionary];
    NSString *currentKey = nil;
    for (NSString *raw in TCControlLines(data)) {
        if (raw.length == 0) continue;
        if ([raw hasPrefix:@" "] || [raw hasPrefix:@"\t"]) {
            if (currentKey) {
                NSString *existing = fields[currentKey] ?: @"";
                NSString *joiner = existing.length ? @"\n" : @"";
                fields[currentKey] = [existing stringByAppendingFormat:@"%@%@",
                    joiner, [raw stringByTrimmingCharactersInSet:
                        NSCharacterSet.whitespaceCharacterSet]];
            }
            continue;
        }
        NSRange colon = [raw rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        currentKey = [raw substringToIndex:colon.location];
        NSString *value = [[raw substringFromIndex:colon.location + 1]
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceCharacterSet];
        fields[currentKey] = value;
    }
    return fields;
}

NSArray<TCDebPackage *> *TCParsePackagesIndex(NSData *data, NSString *repoURL,
                                               NSString *repoName) {
    NSMutableArray<TCDebPackage *> *packages = [NSMutableArray array];
    NSData *plain = data;
    if (data.length >= 2 && ((const uint8_t *)data.bytes)[0] == 0x1f &&
        ((const uint8_t *)data.bytes)[1] == 0x8b) {
        plain = TCGunzipData(data, nil);
    }
    if (!plain) return packages;
    NSString *text = [[NSString alloc] initWithData:plain
                                            encoding:NSUTF8StringEncoding];
    if (!text) return packages;
    NSMutableDictionary<NSString *, NSString *> *current = nil;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:
            NSCharacterSet.newlineCharacterSet]) {
        if (raw.length == 0) {
            if (current[@"Package"].length) {
                TCDebPackage *p = [TCDebPackage new];
                p.packageID = current[@"Package"] ?: @"";
                p.name = current[@"Name"].length ? current[@"Name"] : p.packageID;
                p.version = current[@"Version"] ?: @"";
                p.packageDescription = current[@"Description"] ?: @"";
                p.architecture = current[@"Architecture"] ?: @"";
                p.section = current[@"Section"] ?: @"Tweaks";
                p.depiction = current[@"Depiction"] ?: @"";
                p.filename = current[@"Filename"] ?: @"";
                p.repoURL = repoURL ?: @"";
                p.repoName = repoName ?: @"";
                p.nativeTweakCore = [current[@"X-TweakCore-Native"] isEqualToString:@"true"] ||
                    [current[@"X-TweakCore-Native"] isEqualToString:@"yes"];
                [packages addObject:p];
            }
            current = [NSMutableDictionary dictionary];
            continue;
        }
        if (!current) current = [NSMutableDictionary dictionary];
        NSRange colon = [raw rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *key = [raw substringToIndex:colon.location];
        NSString *value = [[raw substringFromIndex:colon.location + 1]
            stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceCharacterSet];
        current[key] = value;
    }
    if (current[@"Package"].length) {
        TCDebPackage *p = [TCDebPackage new];
        p.packageID = current[@"Package"] ?: @"";
        p.name = current[@"Name"].length ? current[@"Name"] : p.packageID;
        p.version = current[@"Version"] ?: @"";
        p.packageDescription = current[@"Description"] ?: @"";
        p.architecture = current[@"Architecture"] ?: @"";
        p.section = current[@"Section"] ?: @"Tweaks";
        p.depiction = current[@"Depiction"] ?: @"";
        p.filename = current[@"Filename"] ?: @"";
        p.repoURL = repoURL ?: @"";
        p.repoName = repoName ?: @"";
        p.nativeTweakCore = [current[@"X-TweakCore-Native"] isEqualToString:@"true"] ||
            [current[@"X-TweakCore-Native"] isEqualToString:@"yes"];
        [packages addObject:p];
    }
    return packages;
}

@implementation TCDeb {
    NSString *_lastSimpleError;
}

+ (instancetype)shared {
    static TCDeb *deb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ deb = [TCDeb new]; });
    return deb;
}

- (NSDictionary<NSString *, NSData *> *)arMembers:(NSData *)data error:(NSError **)error {
    const uint8_t *bytes = data.bytes;
    if (data.length < 8 || memcmp(bytes, "!<arch>\n", 8) != 0) {
        if (error) *error = TCDebError(1, @"not an ar archive");
        return nil;
    }
    NSMutableDictionary<NSString *, NSData *> *members = [NSMutableDictionary dictionary];
    NSUInteger offset = 8;
    while (offset + 60 <= data.length) {
        const char *h = (const char *)bytes + offset;
        if (h[58] != '`' || h[59] != '\n') break;
        char nameBuf[17] = {0};
        memcpy(nameBuf, h, 16);
        for (int i = 15; i >= 0 && nameBuf[i] == ' '; --i) nameBuf[i] = 0;
        NSString *name = [NSString stringWithUTF8String:nameBuf] ?: @"";
        if ([name hasSuffix:@"/"]) name = [name substringToIndex:name.length - 1];
        char sizeBuf[11] = {0};
        memcpy(sizeBuf, h + 48, 10);
        long long size = strtoll(sizeBuf, NULL, 10);
        offset += 60;
        if (size < 0 || offset + (NSUInteger)size > data.length) break;
        NSData *member = [data subdataWithRange:NSMakeRange(offset, (NSUInteger)size)];
        if (name.length && !members[name]) members[name] = member;
        offset += (NSUInteger)size;
        if (offset & 1) offset++;
    }
    return members;
}

- (nullable NSData *)decompressArchiveMember:(NSData *)member
                                            name:(NSString *)memberName
                                           error:(NSError **)error {
    const uint8_t *b = member.bytes;
    NSString *lower = memberName.lowercaseString;
    BOOL looksXZ = member.length >= 6 && b[0] == 0xfd && b[1] == 0x37 &&
        b[2] == 0x7a && b[3] == 0x58 && b[4] == 0x5a && b[5] == 0x00;
    if (looksXZ || [lower hasSuffix:@".xz"])
        return TCDecompressXZ(member, error);
    if ([lower hasSuffix:@".lzma"])
        return TCDecompressLZMA(member, error);
    if (member.length >= 2 && b[0] == 0x1f && b[1] == 0x8b)
        return TCGunzipData(member, error);
    // Uncompressed tar has "ustar" at 257.
    if (member.length > 262 && memcmp(b + 257, "ustar", 5) == 0)
        return member;
    return nil;
}

- (BOOL)extractArchiveData:(NSData *)archiveData
                     name:(NSString *)archiveName
                      into:(NSString *)destination
                    native:(BOOL)native
                  logBlock:(void (^ _Nullable)(NSString *line))logBlock
                     error:(NSError **)error {
    NSString *scratch = [destination stringByAppendingPathComponent:
        [NSString stringWithFormat:@".tc-archive-%@", NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager createDirectoryAtPath:scratch
                                withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *decompressError = nil;
    NSData *plain = [self decompressArchiveMember:archiveData name:archiveName error:&decompressError];
    if (!plain && logBlock) {
        logBlock([NSString stringWithFormat:@"Archive %@: %@", archiveName,
            decompressError.localizedDescription ?: @"not decompressible in-app"]);
    }
    NSString *archivePath = [scratch stringByAppendingPathComponent:@"archive.tar"];
    NSData *toWrite = plain ?: archiveData;
    if (![toWrite writeToFile:archivePath atomically:YES]) {
        if (error) *error = TCDebError(2, @"could not stage archive");
        return NO;
    }
    int status = 0;
    NSUInteger extractedFiles = 0;
    NSMutableArray<NSString *> *writtenDylibs = [NSMutableArray array];
    if (!plain) {
        // xz/lzma/zstd archives are delegated to the system tar when present.
        const char *tarPaths[] = {"/usr/bin/tar", "/bin/tar", NULL};
        int spawned = -1;
        for (int i = 0; tarPaths[i]; ++i) {
            if (access(tarPaths[i], X_OK) != 0) continue;
            pid_t pid = 0;
            const char *argv[] = {tarPaths[i], "-xf",
                archivePath.fileSystemRepresentation, "-C",
                destination.fileSystemRepresentation, NULL};
            if (posix_spawn(&pid, tarPaths[i], NULL, NULL,
                            (char *const *)argv, environ) == 0) {
                int st = 0;
                if (waitpid(pid, &st, 0) > 0 && WIFEXITED(st)) {
                    spawned = WEXITSTATUS(st);
                    status = spawned;
                    break;
                }
            }
        }
        if (spawned != 0) {
            [NSFileManager.defaultManager removeItemAtPath:scratch error:nil];
            if (error) *error = TCDebError(3, @"unsupported deb compression or tar extraction failed");
            return NO;
        }
    } else {
        const uint8_t *bytes = plain.bytes;
        NSUInteger len = plain.length;
        NSUInteger offset = 0;
        NSString *longName = nil;
        NSDictionary<NSString *, NSString *> *pax = nil;
        while (offset + 512 <= len) {
            const char *h = (const char *)bytes + offset;
            char name[101] = {0}, prefix[156] = {0}, linkname[101] = {0};
            memcpy(name, h, 100);
            memcpy(linkname, h + 157, 100);
            memcpy(prefix, h + 345, 155);
            char sizeBuf[13] = {0};
            memcpy(sizeBuf, h + 124, 12);
            unsigned long long size = strtoull(sizeBuf, NULL, 8);
            char modeBuf[9] = {0};
            memcpy(modeBuf, h + 100, 8);
            mode_t mode = (mode_t)strtoul(modeBuf, NULL, 8);
            char type = h[156];
            offset += 512;
            if (offset + size > len) break;
            NSData *payload = [plain subdataWithRange:NSMakeRange(offset, (NSUInteger)size)];
            NSUInteger advance = (NSUInteger)((size + 511) & ~511ULL);
            offset += advance;
            if (name[0] == 0 && memcmp(h, "\0\0\0\0\0\0\0\0", 8) == 0) break;

            NSString *path = [NSString stringWithUTF8String:name] ?: @"";
            if (prefix[0]) path = [NSString stringWithFormat:@"%s/%s", prefix, name];
            if (type == 'L') {
                longName = [[NSString alloc] initWithData:payload
                                                 encoding:NSUTF8StringEncoding];
                continue;
            }
            if (type == 'x') {
                NSString *paxText = [[NSString alloc] initWithData:payload
                                                           encoding:NSUTF8StringEncoding];
                NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];
                for (NSString *field in [paxText componentsSeparatedByString:@"\n"]) {
                    NSRange sp = [field rangeOfString:@" "];
                    if (sp.location == NSNotFound) continue;
                    NSString *rest = [field substringFromIndex:sp.location + 1];
                    NSRange eq = [rest rangeOfString:@"="];
                    if (eq.location == NSNotFound) continue;
                    // key comes from the "key=value" pair, not from the
                    // record length in front of it: "23 path=..." is
                    // key "path", value "...".
                    NSString *key = [rest substringToIndex:eq.location];
                    NSString *val = [rest substringFromIndex:eq.location + 1];
                    out[key] = val;
                }
                pax = out;
                continue;
            }
            if (longName.length) {
                path = longName;
                longName = nil;
            }
            if (pax[@"path"].length) path = pax[@"path"];
            if (pax[@"linkpath"].length && linkname[0] == 0)
                strlcpy(linkname, pax[@"linkpath"].UTF8String, sizeof(linkname));
            pax = nil;

            path = [path stringByTrimmingCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:@"./"]];
            if (!path.length) continue;
            if ([path containsString:@".."]) continue;
            NSString *dest = [TCVirtualFS.shared resolvePackagePayloadPath:path
                                                                    native:native];
            if (type == '5') {
                [NSFileManager.defaultManager createDirectoryAtPath:dest
                    withIntermediateDirectories:YES attributes:nil error:nil];
                continue;
            }
            NSString *parent = [dest stringByDeletingLastPathComponent];
            [NSFileManager.defaultManager createDirectoryAtPath:parent
                withIntermediateDirectories:YES attributes:nil error:nil];
            if (type == '2' || type == '1') {
                [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
                NSString *target = [NSString stringWithUTF8String:linkname] ?: @"";
                if ([target hasPrefix:@"/var/jb"] || [target hasPrefix:@"/var/mobile"]) {
                    target = [TCVirtualFS.shared resolveVirtualPath:target];
                }
                if ([target hasPrefix:TCVirtualFS.shared.rootfsPath]) {
                    target = [target substringFromIndex:
                        TCVirtualFS.shared.rootfsPath.length + 1];
                }
                [NSFileManager.defaultManager createSymbolicLinkAtPath:dest
                    withDestinationPath:target error:nil];
                continue;
            }
            if (type == '0' || type == '\0') {
                if ([payload writeToFile:dest atomically:YES]) {
                    extractedFiles++;
                    if ([path.pathExtension isEqualToString:@"dylib"])
                        [writtenDylibs addObject:path];
                }
                chmod(dest.fileSystemRepresentation, mode ? (mode & 07777) : 0644);
            }
        }
    }
    [NSFileManager.defaultManager removeItemAtPath:scratch error:nil];
    if (logBlock) {
        NSMutableString *extra = [NSMutableString string];
        if (writtenDylibs.count) {
            NSArray<NSString *> *shown = writtenDylibs.count > 6
                ? [writtenDylibs subarrayWithRange:NSMakeRange(0, 6)] : writtenDylibs;
            [extra appendFormat:@" dylibs=[%@%@", [shown componentsJoinedByString:@", "],
                writtenDylibs.count > 6 ? @", …" : @""];
            [extra appendString:@"]"];
        }
        logBlock([NSString stringWithFormat:@"Extracted payload to %@ (%lu files%@)",
            destination, (unsigned long)extractedFiles, extra]);
    }
    return YES;
}

- (nullable NSData *)controlDataFromMembers:(NSDictionary<NSString *, NSData *> *)members
                                      error:(NSError **)error {
    NSString *key = nil;
    for (NSString *name in members) {
        if ([name hasPrefix:@"control.tar"]) { key = name; break; }
    }
    if (!key) {
        if (error) *error = TCDebError(4, @"control.tar missing");
        return nil;
    }
    NSData *archive = members[key];
    NSData *plain = [self decompressArchiveMember:archive name:key error:nil];
    if (!plain) {
        // Use tar to read control when compressed with xz/lzma.
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
            NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:tmp
                                    withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *arc = [tmp stringByAppendingPathComponent:@"control.tar"];
        [archive writeToFile:arc atomically:YES];
        const char *tar = access("/usr/bin/tar", X_OK) == 0 ? "/usr/bin/tar" : "/bin/tar";
        if (access(tar, X_OK) != 0) {
            if (error) *error = TCDebError(5, @"unsupported control compression");
            return nil;
        }
        pid_t pid = 0;
        const char *argv[] = {tar, "-xf", arc.fileSystemRepresentation,
            "-C", tmp.fileSystemRepresentation, NULL};
        if (posix_spawn(&pid, tar, NULL, NULL, (char *const *)argv, environ) == 0)
            waitpid(pid, NULL, 0);
        NSData *data = [NSData dataWithContentsOfFile:
            [tmp stringByAppendingPathComponent:@"control"]];
        [NSFileManager.defaultManager removeItemAtPath:tmp error:nil];
        return data;
    }
    const uint8_t *b = plain.bytes;
    NSUInteger len = plain.length, off = 0;
    while (off + 512 <= len) {
        const char *h = (const char *)b + off;
        char name[101] = {0}, sizeBuf[13] = {0};
        memcpy(name, h, 100);
        memcpy(sizeBuf, h + 124, 12);
        unsigned long long size = strtoull(sizeBuf, NULL, 8);
        off += 512;
        if (off + size > len) break;
        NSString *n = [NSString stringWithUTF8String:name] ?: @"";
        n = [n stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"./"]];
        if ([n isEqualToString:@"control"]) {
            return [plain subdataWithRange:NSMakeRange(off, (NSUInteger)size)];
        }
        off += (NSUInteger)((size + 511) & ~511ULL);
    }
    if (error) *error = TCDebError(6, @"control file missing from control.tar");
    return nil;
}

- (nullable TCDebPackage *)packageFromDebData:(NSData *)data
                                     error:(NSError **)error {
    NSDictionary<NSString *, NSData *> *members = [self arMembers:data error:error];
    if (!members) return nil;
    NSData *control = [self controlDataFromMembers:members error:error];
    if (!control) return nil;
    NSDictionary<NSString *, NSString *> *fields = TCParseControl(control);
    TCDebPackage *p = [TCDebPackage new];
    p.controlFields = fields;
    p.packageID = fields[@"Package"] ?: @"";
    p.name = fields[@"Name"].length ? fields[@"Name"] : p.packageID;
    p.version = fields[@"Version"] ?: @"";
    p.packageDescription = fields[@"Description"] ?: @"";
    p.architecture = fields[@"Architecture"] ?: @"";
    p.section = fields[@"Section"] ?: @"";
    p.depiction = fields[@"Depiction"] ?: @"";
    p.nativeTweakCore = [fields[@"X-TweakCore-Native"] isEqualToString:@"true"] ||
        [fields[@"X-TweakCore-Native"] isEqualToString:@"yes"] ||
        [fields[@"Architecture"] isEqualToString:@"tweakcore-arm64"];
    return p;
}

- (nullable TCDebPackage *)inspectDebAtPath:(NSString *)path error:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:error];
    if (!data) return nil;
    TCDebPackage *p = [self packageFromDebData:data error:error];
    p.localPath = path;
    return p;
}

- (NSArray<TCDebPackage *> *)installedPackages {
    NSArray *raw = [NSArray arrayWithContentsOfFile:
        TCVirtualFS.shared.installedPlistPath];
    NSMutableArray<TCDebPackage *> *out = [NSMutableArray array];
    for (NSDictionary *dict in raw) {
        if (![dict isKindOfClass:NSDictionary.class]) continue;
        TCDebPackage *p = [TCDebPackage new];
        p.packageID = dict[@"packageID"] ?: @"";
        p.name = dict[@"name"] ?: p.packageID;
        p.version = dict[@"version"] ?: @"";
        p.packageDescription = dict[@"description"] ?: @"";
        p.architecture = dict[@"architecture"] ?: @"";
        p.section = dict[@"section"] ?: @"Tweaks";
        p.nativeTweakCore = [dict[@"native"] boolValue];
        p.tweakPaths = dict[@"tweakPaths"] ?: @[];
        [out addObject:p];
    }
    return out;
}

- (NSArray<NSDictionary *> *)registeredTweaks {
    NSArray *raw = [NSArray arrayWithContentsOfFile:
        TCVirtualFS.shared.tweakRegistryPath];
    return [raw isKindOfClass:NSArray.class] ? raw : @[];
}

- (BOOL)setTweak:(NSString *)path enabled:(BOOL)enabled {
    NSMutableArray *tweaks = [[self registeredTweaks] mutableCopy];
    for (NSUInteger i = 0; i < tweaks.count; ++i) {
        if (![tweaks[i] isKindOfClass:NSMutableDictionary.class])
            tweaks[i] = [tweaks[i] mutableCopy];
        if ([tweaks[i][@"path"] isEqualToString:path])
            tweaks[i][@"enabled"] = @(enabled);
    }
    return [tweaks writeToFile:TCVirtualFS.shared.tweakRegistryPath atomically:YES];
}

- (BOOL)installDebAtPath:(NSString *)path
                logBlock:(void (^ _Nullable)(NSString *line))logBlock
                   error:(NSError **)error {
    [TCVirtualFS.shared prepareDirectories:nil];
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:error];
    if (!data) return NO;
    NSDictionary<NSString *, NSData *> *members = [self arMembers:data error:error];
    if (!members) return NO;
    TCDebPackage *pkg = [self packageFromDebData:data error:error];
    if (!pkg.packageID.length) {
        if (error) *error = TCDebError(7, @"deb control has no Package field");
        return NO;
    }
    NSString *dataKey = nil;
    for (NSString *name in members) {
        if ([name hasPrefix:@"data.tar"]) { dataKey = name; break; }
    }
    if (!dataKey) {
        if (error) *error = TCDebError(8, @"data.tar missing");
        return NO;
    }
    if (logBlock) logBlock([NSString stringWithFormat:@"Installing %@ %@ (%@)",
        pkg.name, pkg.version, pkg.nativeTweakCore ? @"native TweakCore" : @"rootless translated"]);
    if (![self extractArchiveData:members[dataKey]
                             name:dataKey
                              into:TCVirtualFS.shared.rootfsPath
                            native:pkg.nativeTweakCore
                          logBlock:logBlock error:error]) return NO;

    // Move/copy the deb into TweakCore's local deb cache.
    NSString *cacheDir = [TCVirtualFS.shared.rootPath stringByAppendingPathComponent:@"Debs"];
    NSString *cached = [cacheDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@_%@.deb", pkg.packageID, pkg.version]];
    [NSFileManager.defaultManager removeItemAtPath:cached error:nil];
    [NSFileManager.defaultManager copyItemAtPath:path toPath:cached error:nil];

    // Discover injected dylibs and their MobileSubstrate filter plists.
    NSMutableArray<NSString *> *tweakPaths = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *registry = [[self registeredTweaks] mutableCopy] ?: [NSMutableArray array];
    NSDirectoryEnumerator *en = [NSFileManager.defaultManager
        enumeratorAtPath:TCVirtualFS.shared.rootfsPath];
    for (NSString *rel in en) {
        if (![rel.pathExtension isEqualToString:@"dylib"]) continue;
        // Classic substrate locations are always candidates.  Anything else
        // (e.g. a tweak that installs its dylib under its own Library folder)
        // only counts when it ships a filter plist next to it, so framework
        // and app-bundle dylibs are never registered by accident.
        BOOL classic = [rel containsString:@"DynamicLibraries"] ||
                       [rel containsString:@"TweakInject"];
        if (!classic) {
            if ([rel containsString:@".framework/"] || [rel containsString:@".app/"] ||
                [rel containsString:@"/Applications/"]) continue;
        }
        NSString *dylibAbs = [TCVirtualFS.shared.rootfsPath stringByAppendingPathComponent:rel];
        NSString *plist = [[dylibAbs stringByDeletingPathExtension]
            stringByAppendingPathExtension:@"plist"];
        NSDictionary *filter = nil;
        if ([NSFileManager.defaultManager fileExistsAtPath:plist]) {
            NSDictionary *plistDict = [NSDictionary dictionaryWithContentsOfFile:plist];
            if ([plistDict isKindOfClass:NSDictionary.class]) filter = plistDict[@"Filter"];
        }
        if (!classic && filter == nil) continue;
        [tweakPaths addObject:dylibAbs];
        NSMutableDictionary *entry = [@{
            @"path": dylibAbs,
            @"package": pkg.packageID,
            @"enabled": @YES,
            @"filter": filter ?: @{},
        } mutableCopy];
        BOOL updated = NO;
        for (NSUInteger i = 0; i < registry.count; ++i) {
            if ([registry[i][@"path"] isEqualToString:dylibAbs]) {
                registry[i] = entry; updated = YES; break;
            }
        }
        if (!updated) [registry addObject:entry];
    }
    [registry writeToFile:TCVirtualFS.shared.tweakRegistryPath atomically:YES];

    NSMutableArray *installed = [[NSArray arrayWithContentsOfFile:
        TCVirtualFS.shared.installedPlistPath] mutableCopy] ?: [NSMutableArray array];
    NSDictionary *record = @{
        @"packageID": pkg.packageID,
        @"name": pkg.name,
        @"version": pkg.version,
        @"description": pkg.packageDescription,
        @"architecture": pkg.architecture,
        @"section": pkg.section,
        @"native": @(pkg.nativeTweakCore),
        @"tweakPaths": tweakPaths,
        @"installedAt": @([[NSDate date] timeIntervalSince1970]),
    };
    BOOL replaced = NO;
    for (NSUInteger i = 0; i < installed.count; ++i) {
        if ([installed[i][@"packageID"] isEqualToString:pkg.packageID]) {
            installed[i] = record; replaced = YES; break;
        }
    }
    if (!replaced) [installed addObject:record];
    [installed writeToFile:TCVirtualFS.shared.installedPlistPath atomically:YES];
    if (logBlock) {
        logBlock([NSString stringWithFormat:@"Installed %@ (%lu tweak dylib(s))",
            pkg.name, (unsigned long)tweakPaths.count]);
        if (tweakPaths.count == 0) {
            logBlock([NSString stringWithFormat:
                @"%@ has no injectable .dylib (theme/asset-only package: needs a theme engine such as SnowBoard, not TweakCore injection)",
                pkg.name]);
        }
    }
    return YES;
}

- (nullable TCDebPackage *)tcInspect:(NSString *)path {
    NSError *error = nil;
    TCDebPackage *pkg = [self inspectDebAtPath:path error:&error];
    _lastSimpleError = error.localizedDescription ?: @"";
    return pkg;
}

- (BOOL)tcInstall:(NSString *)path {
    NSError *error = nil;
    BOOL ok = [self installDebAtPath:path logBlock:nil error:&error];
    _lastSimpleError = error.localizedDescription ?: @"";
    return ok;
}

- (BOOL)tcUninstall:(NSString *)packageID {
    NSError *error = nil;
    BOOL ok = [self uninstallPackageWithID:packageID error:&error];
    _lastSimpleError = error.localizedDescription ?: @"";
    return ok;
}

- (NSString *)lastSimpleError { return _lastSimpleError ?: @""; }

- (BOOL)uninstallPackageWithID:(NSString *)packageID error:(NSError **)error {
    NSMutableArray *installed = [[NSArray arrayWithContentsOfFile:
        TCVirtualFS.shared.installedPlistPath] mutableCopy];
    NSDictionary *found = nil;
    NSUInteger idx = NSNotFound;
    for (NSUInteger i = 0; i < installed.count; ++i) {
        if ([installed[i][@"packageID"] isEqualToString:packageID]) {
            found = installed[i]; idx = i; break;
        }
    }
    if (!found) {
        if (error) *error = TCDebError(9, @"package is not installed");
        return NO;
    }
    NSMutableArray *registry = [[self registeredTweaks] mutableCopy];
    for (NSString *dylib in found[@"tweakPaths"] ?: @[]) {
        [NSFileManager.defaultManager removeItemAtPath:dylib error:nil];
        [registry filterUsingPredicate:[NSPredicate predicateWithBlock:
            ^BOOL(NSDictionary *e, NSDictionary *bindings) {
                return ![e[@"path"] isEqualToString:dylib];
            }]];
    }
    [registry writeToFile:TCVirtualFS.shared.tweakRegistryPath atomically:YES];
    [installed removeObjectAtIndex:idx];
    [installed writeToFile:TCVirtualFS.shared.installedPlistPath atomically:YES];
    return YES;
}

@end
