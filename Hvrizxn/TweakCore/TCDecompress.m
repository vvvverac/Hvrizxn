#import "TCDecompress.h"
#import "lzma/7zTypes.h"
#import "lzma/7zCrc.h"
#import "lzma/LzmaDec.h"
#import "lzma/Xz.h"
#import "lzma/XzCrc64.h"
#import <stdlib.h>
#import <string.h>
#import <dispatch/dispatch.h>

static const size_t kTCMaxDecodedBytes = (size_t)768 << 20;

static void *TCDecompressAlloc(ISzAllocPtr p, size_t size) {
    (void)p;
    return malloc(size);
}

static void TCDecompressFree(ISzAllocPtr p, void *address) {
    (void)p;
    free(address);
}

static const ISzAlloc gTCDecompressAlloc = { TCDecompressAlloc, TCDecompressFree };

static void TCDecompressInitTables(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CrcGenerateTable();
        Crc64GenerateTable();
    });
}

static NSError *TCDecompressMakeError(NSString *message) {
    return [NSError errorWithDomain:@"TweakCore.Decompress" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

NSData *TCDecompressLZMA(NSData *data, NSError **error) {
    if (data.length < 14) {
        if (error) *error = TCDecompressMakeError(@"lzma stream too short");
        return nil;
    }
    const uint8_t *bytes = data.bytes;
    const Byte *props = bytes;                     // 5 bytes: lc/lp/pb + dict size
    if (props[0] >= 9 * 5 * 5) {
        if (error) *error = TCDecompressMakeError(@"bad lzma properties");
        return nil;
    }
    UInt64 unpackSize = 0;
    for (int i = 12; i >= 5; --i) unpackSize = (unpackSize << 8) | bytes[i];
    if (unpackSize != UINT64_MAX && unpackSize > kTCMaxDecodedBytes) {
        if (error) *error = TCDecompressMakeError(@"lzma payload too large");
        return nil;
    }

    CLzmaDec state;
    LzmaDec_Construct(&state);
    if (LzmaDec_Allocate(&state, props, LZMA_PROPS_SIZE, &gTCDecompressAlloc) != SZ_OK) {
        if (error) *error = TCDecompressMakeError(@"lzma allocation failed");
        return nil;
    }
    // The SDK leaves the decoder uninitialised until Init is called; without
    // this the first block decode fails part-way with SZ_ERROR_FAIL.
    LzmaDec_Init(&state);

    const Byte *src = bytes + 13;
    SizeT srcLen = data.length - 13;
    NSMutableData *out = [NSMutableData dataWithCapacity:
        (unpackSize != UINT64_MAX && unpackSize < kTCMaxDecodedBytes)
            ? (NSUInteger)unpackSize : (NSUInteger)(4 << 20)];
    const size_t chunk = 1 << 20;
    BOOL ok = NO;
    NSString *failure = @"lzma stream truncated";

    while (out.length < kTCMaxDecodedBytes) {
        [out increaseLengthBy:chunk];
        Byte *dest = (Byte *)out.mutableBytes + out.length - chunk;
        SizeT destLen = chunk;
        SizeT inLen = srcLen;
        ELzmaStatus status = LZMA_STATUS_NOT_SPECIFIED;
        SRes res = LzmaDec_DecodeToBuf(&state, dest, &destLen, src, &inLen,
                                       LZMA_FINISH_ANY, &status);
        src += inLen;
        srcLen -= inLen;
        [out setLength:out.length - chunk + destLen];
        if (res != SZ_OK) {
            failure = [NSString stringWithFormat:@"lzma decode failed (%d)", (int)res];
            break;
        }
        if (status == LZMA_STATUS_FINISHED_WITH_MARK) { ok = YES; break; }
        if (unpackSize != UINT64_MAX && out.length >= (NSUInteger)unpackSize) { ok = YES; break; }
        if (srcLen == 0) {
            failure = @"lzma stream truncated";
            break;
        }
        if (destLen == 0 && inLen == 0) {
            failure = @"lzma decoder stalled";
            break;
        }
    }

    LzmaDec_Free(&state, &gTCDecompressAlloc);
    if (!ok) {
        if (error) *error = TCDecompressMakeError(failure);
        return nil;
    }
    return [out copy];
}

NSData *TCDecompressXZ(NSData *data, NSError **error) {
    TCDecompressInitTables();
    CXzUnpacker *unpacker = malloc(sizeof(CXzUnpacker));
    if (!unpacker) {
        if (error) *error = TCDecompressMakeError(@"xz allocation failed");
        return nil;
    }
    XzUnpacker_Construct(unpacker, &gTCDecompressAlloc);
    XzUnpacker_Init(unpacker);

    const Byte *src = data.bytes;
    SizeT total = data.length, pos = 0;
    NSMutableData *out = [NSMutableData data];
    const size_t chunk = 1 << 20;
    BOOL finished = NO;
    NSString *failure = @"xz stream incomplete";

    while (out.length < kTCMaxDecodedBytes) {
        [out increaseLengthBy:chunk];
        Byte *dest = (Byte *)out.mutableBytes + out.length - chunk;
        SizeT destLen = chunk;
        SizeT inLen = total - pos;
        ECoderStatus status = CODER_STATUS_NOT_SPECIFIED;
        // CODER_FINISH_END must not be used with a dest-limited call: when the
        // 1 MB output chunk fills before the block ends the decoder reports
        // SZ_ERROR_DATA. ANY chunks the output; completion is detected with
        // XzUnpacker_IsStreamWasFinished() after the input is consumed.
        SRes res = XzUnpacker_Code(unpacker, dest, &destLen, src + pos, &inLen,
                                   1, CODER_FINISH_ANY, &status);
        pos += inLen;
        [out setLength:out.length - chunk + destLen];
        if (res != SZ_OK) {
            failure = [NSString stringWithFormat:@"xz decode failed (%d)", (int)res];
            break;
        }
        if (XzUnpacker_IsStreamWasFinished(unpacker)) { finished = YES; break; }
        if (pos >= total && destLen == 0) {
            if (XzUnpacker_IsStreamWasFinished(unpacker)) finished = YES;
            break;
        }
        if (inLen == 0 && destLen == 0) {
            failure = @"xz decoder stalled";
            break;
        }
    }

    XzUnpacker_Free(unpacker);
    free(unpacker);
    if (!finished) {
        if (error) *error = TCDecompressMakeError(failure);
        return nil;
    }
    return [out copy];
}
