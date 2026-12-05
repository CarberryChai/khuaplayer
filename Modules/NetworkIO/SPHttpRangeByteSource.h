#pragma once

#import <Foundation/Foundation.h>
#include "SPMediaByteSource.hpp"
#include <memory>

NS_ASSUME_NONNULL_BEGIN

namespace sp {

/// Creates an HTTP/HTTPS (or WebDAV) range-backed MediaByteSource.
/// Probes Content-Length and byte-range capability up front and returns nullptr
/// when the URL is invalid, unreachable, or rejects access.
std::shared_ptr<MediaByteSource> makeHttpRangeByteSource(
    NSURL *url,
    NSDictionary<NSString *, NSString *> * _Nullable headers);

} // namespace sp

NS_ASSUME_NONNULL_END
