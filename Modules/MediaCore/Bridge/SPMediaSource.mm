#import "SPMediaSourceInternal.h"
#include "SPPosixFileByteSource.hpp"

#ifndef SP_NETWORK_IO
#define SP_NETWORK_IO 0
#endif

#if SP_NETWORK_IO
#import "SPHttpRangeByteSource.h"
#import "SPSmb2ByteSource.h"
#endif

typedef NS_ENUM(NSInteger, SPMediaSourceKind) {
    SPMediaSourceKindLocalFile = 0,
    SPMediaSourceKindHTTP = 1,
    SPMediaSourceKindSMB = 2,
};

@implementation SPMediaSource {
    SPMediaSourceKind _kind;
    NSURL *_localURL;
    BOOL _securityScopedActive;

    NSURL *_httpURL;
    NSDictionary<NSString *, NSString *> *_httpHeaders;

    NSString *_smbHost;
    uint16_t _smbPort;
    NSString *_smbShare;
    NSString *_smbPath;
    NSString *_smbUsername;
    NSString *_smbPassword;
    NSString *_smbDomain;
}

+ (instancetype)localFileURL:(NSURL *)url {
    SPMediaSource *src = [[SPMediaSource alloc] init];
    src->_kind = SPMediaSourceKindLocalFile;
    src->_localURL = url;
    return src;
}

+ (nullable instancetype)httpURL:(NSURL *)url
                         headers:(nullable NSDictionary<NSString *, NSString *> *)headers {
#if SP_NETWORK_IO
    if (!url || (![url.scheme.lowercaseString isEqualToString:@"http"] &&
                 ![url.scheme.lowercaseString isEqualToString:@"https"])) {
        return nil;
    }
    SPMediaSource *src = [[SPMediaSource alloc] init];
    src->_kind = SPMediaSourceKindHTTP;
    src->_httpURL = url;
    src->_httpHeaders = [headers copy];
    return src;
#else
    (void)url;
    (void)headers;
    return nil;
#endif
}

+ (nullable instancetype)smbServer:(NSString *)host
                              port:(uint16_t)port
                             share:(NSString *)share
                              path:(NSString *)path
                          username:(nullable NSString *)username
                          password:(nullable NSString *)password
                            domain:(nullable NSString *)domain {
#if SP_NETWORK_IO
    if (host.length == 0 || share.length == 0 || path.length == 0) {
        return nil;
    }
    SPMediaSource *src = [[SPMediaSource alloc] init];
    src->_kind = SPMediaSourceKindSMB;
    src->_smbHost = [host copy];
    src->_smbPort = port > 0 ? port : 445;
    src->_smbShare = [share copy];
    src->_smbPath = [path copy];
    src->_smbUsername = [username copy];
    src->_smbPassword = [password copy];
    src->_smbDomain = [domain copy];
    return src;
#else
    (void)host;
    (void)port;
    (void)share;
    (void)path;
    (void)username;
    (void)password;
    (void)domain;
    return nil;
#endif
}

- (void)dealloc {
    [self endAccess];
}

- (NSURL *)localURL {
    return _kind == SPMediaSourceKindLocalFile ? _localURL : nil;
}

- (BOOL)isRemote {
    return _kind != SPMediaSourceKindLocalFile;
}

- (NSString *)displayName {
    switch (_kind) {
        case SPMediaSourceKindLocalFile:
            return _localURL.lastPathComponent ?: @"";
        case SPMediaSourceKindHTTP:
            return _httpURL.lastPathComponent.length > 0
                ? _httpURL.lastPathComponent
                : (_httpURL.absoluteString ?: @"");
        case SPMediaSourceKindSMB:
            return _smbPath.lastPathComponent.length > 0
                ? _smbPath.lastPathComponent
                : (_smbPath ?: @"");
    }
}

- (NSString *)pathHint {
    switch (_kind) {
        case SPMediaSourceKindLocalFile:
            return _localURL.path;
        case SPMediaSourceKindHTTP:
            return _httpURL.absoluteString;
        case SPMediaSourceKindSMB:
            return [NSString stringWithFormat:@"smb://%@:%u/%@/%@",
                    _smbHost ?: @"",
                    (unsigned)_smbPort,
                    _smbShare ?: @"",
                    _smbPath ?: @""];
    }
}

- (void)beginAccess {
    if (_kind == SPMediaSourceKindLocalFile && _localURL && !_securityScopedActive) {
        _securityScopedActive = [_localURL startAccessingSecurityScopedResource];
    }
}

- (void)endAccess {
    if (_securityScopedActive && _localURL) {
        [_localURL stopAccessingSecurityScopedResource];
    }
    _securityScopedActive = NO;
}

- (std::shared_ptr<sp::MediaByteSource>)makeByteSource {
    switch (_kind) {
        case SPMediaSourceKindLocalFile: {
            [self beginAccess];
            NSString *path = _localURL.path;
            if (path.length == 0) return nullptr;
            return sp::PosixFileByteSource::openPath(path.UTF8String);
        }
#if SP_NETWORK_IO
        case SPMediaSourceKindHTTP:
            return sp::makeHttpRangeByteSource(_httpURL, _httpHeaders);
        case SPMediaSourceKindSMB:
            return sp::makeSmb2ByteSource(_smbHost, _smbPort, _smbShare, _smbPath,
                                          _smbUsername, _smbPassword, _smbDomain);
#else
        case SPMediaSourceKindHTTP:
        case SPMediaSourceKindSMB:
            return nullptr;
#endif
    }
}

@end
