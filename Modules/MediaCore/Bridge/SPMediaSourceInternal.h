#import "SPMediaSource.h"
#include "SPMediaByteSource.hpp"
#include <memory>

NS_ASSUME_NONNULL_BEGIN

@interface SPMediaSource ()

/// Creates a C++ byte source instance for a single demuxer open session.
/// Returns nullptr if the underlying source cannot be constructed or opened.
- (std::shared_ptr<sp::MediaByteSource>)makeByteSource;

/// Acquires security-scoped access for local URLs when required. Idempotent.
- (void)beginAccess;

/// Releases any active security-scoped access acquired by `-beginAccess`. Idempotent.
- (void)endAccess;

@end

NS_ASSUME_NONNULL_END
