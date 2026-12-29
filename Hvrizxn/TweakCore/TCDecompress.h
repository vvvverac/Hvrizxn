#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Decodes a legacy ".lzma" stream (LZMA1 "alone" format: 5-byte props +
/// 8-byte uncompressed size + range-coded payload), as used by dpkg for
/// data.tar.lzma.
FOUNDATION_EXPORT NSData * _Nullable TCDecompressLZMA(NSData *data,
                                                      NSError **error);

/// Decodes an ".xz" stream (XZ container, CRC32/CRC64/SHA-256 checks),
/// as used by dpkg for data.tar.xz.
FOUNDATION_EXPORT NSData * _Nullable TCDecompressXZ(NSData *data,
                                                    NSError **error);

NS_ASSUME_NONNULL_END
