// Objective-C interface exposed to Swift.
// Keep C++ types out of this header because Swift cannot bridge them.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Abstract media byte source exposed to Swift and Objective-C++ playback code.
/// Wraps either a local POSIX file URL or a remote byte source (HTTP/HTTPS/WebDAV
/// or SMB2/3) when built with SP_NETWORK_IO.
@interface SPMediaSource : NSObject

/// Creates a source backed by a local file URL.
+ (instancetype)localFileURL:(NSURL *)url;

/// Creates a source backed by an HTTP or HTTPS URL (including WebDAV file URLs)
/// with optional custom request headers.
+ (nullable instancetype)httpURL:(NSURL *)url
                         headers:(nullable NSDictionary<NSString *, NSString *> *)headers;

/// Creates a source backed by an SMB2/3 server share and relative file path.
+ (nullable instancetype)smbServer:(NSString *)host
                              port:(uint16_t)port
                             share:(NSString *)share
                              path:(NSString *)path
                          username:(nullable NSString *)username
                          password:(nullable NSString *)password
                            domain:(nullable NSString *)domain;

@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, copy, nullable) NSURL *localURL;
@property (nonatomic, readonly, copy, nullable) NSString *pathHint;
@property (nonatomic, readonly, getter=isRemote) BOOL remote;

@end

NS_ASSUME_NONNULL_END
