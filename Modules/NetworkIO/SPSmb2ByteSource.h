#pragma once

#import <Foundation/Foundation.h>
#include "SPMediaByteSource.hpp"
#include <cstdint>
#include <memory>

NS_ASSUME_NONNULL_BEGIN

namespace sp {

/// Creates an SMB2/3 MediaByteSource backed by libsmb2 and a chunked LRU cache.
/// Connects to the specified host/share/path and stats the file synchronously;
/// returns nullptr on connection, authentication, or open failure.
std::shared_ptr<MediaByteSource> makeSmb2ByteSource(
    NSString *host,
    uint16_t port,
    NSString *share,
    NSString *path,
    NSString * _Nullable username,
    NSString * _Nullable password,
    NSString * _Nullable domain);

} // namespace sp

NS_ASSUME_NONNULL_END
