#import "SPSmb2ClientBridge.h"

#include <smb2/smb2.h>
#include <smb2/libsmb2.h>
#include <smb2/libsmb2-raw.h>
#include <smb2/libsmb2-dcerpc-srvsvc.h>

#include <cerrno>
#include <poll.h>
#include <string>

@interface SPSmb2ShareInfo ()
- (instancetype)initWithName:(NSString *)name remark:(nullable NSString *)remark;
@end

@implementation SPSmb2ShareInfo
- (instancetype)initWithName:(NSString *)name remark:(nullable NSString *)remark {
    if ((self = [super init])) {
        _name = [name copy];
        _remark = [remark copy];
    }
    return self;
}
@end

@interface SPSmb2DirectoryEntry ()
- (instancetype)initWithName:(NSString *)name
                 isDirectory:(BOOL)isDirectory
                        size:(int64_t)size
                modifiedDate:(nullable NSDate *)modifiedDate;
@end

@implementation SPSmb2DirectoryEntry
- (instancetype)initWithName:(NSString *)name
                 isDirectory:(BOOL)isDirectory
                        size:(int64_t)size
                modifiedDate:(nullable NSDate *)modifiedDate {
    if ((self = [super init])) {
        _name = [name copy];
        _directory = isDirectory;
        _size = size;
        _modifiedDate = modifiedDate;
    }
    return self;
}
@end

namespace {

struct ShareEnumState {
    bool finished = false;
    int status = 0;
    struct srvsvc_NetrShareEnum_rep *rep = nullptr;
};

static void onShareEnumComplete(struct smb2_context * /*smb2*/,
                                int status,
                                void *commandData,
                                void *privateData) {
    auto *st = static_cast<ShareEnumState *>(privateData);
    st->status = status;
    st->rep = static_cast<struct srvsvc_NetrShareEnum_rep *>(commandData);
    st->finished = true;
}

static NSError *makeSmbError(NSString *message, int code) {
    return [NSError errorWithDomain:@"SPSmb2ErrorDomain"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"SMB2 operation failed"}];
}

static struct smb2_context *createConfiguredContext(NSString * _Nullable username,
                                                    NSString * _Nullable password,
                                                    NSString * _Nullable domain,
                                                    const char **outEffectiveUser) {
    struct smb2_context *ctx = smb2_init_context();
    if (!ctx) return nullptr;
    smb2_set_security_mode(ctx, SMB2_NEGOTIATE_SIGNING_ENABLED);
    smb2_set_timeout(ctx, 15);
    const char *userCStr = (username.length > 0) ? username.UTF8String : "guest";
    smb2_set_user(ctx, userCStr);
    smb2_set_password(ctx, (username.length > 0 && password) ? password.UTF8String : "");
    if (domain.length > 0) {
        smb2_set_domain(ctx, domain.UTF8String);
    }
    if (outEffectiveUser) *outEffectiveUser = userCStr;
    return ctx;
}

static NSString *formatServerAddr(NSString *host, uint16_t port) {
    return (port > 0 && port != 445)
        ? [NSString stringWithFormat:@"%@:%u", host, (unsigned)port]
        : host;
}

static NSString *normalizeDirPath(NSString * _Nullable path) {
    NSString *s = path ?: @"";
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    return s;
}

} // namespace

@implementation SPSmb2ClientBridge

+ (nullable NSArray<SPSmb2ShareInfo *> *)listSharesOnHost:(NSString *)host
                                                     port:(uint16_t)port
                                                 username:(nullable NSString *)username
                                                 password:(nullable NSString *)password
                                                   domain:(nullable NSString *)domain
                                                    error:(NSError **)error {
    if (host.length == 0) {
        if (error) *error = makeSmbError(@"Host is required", EINVAL);
        return nil;
    }

    const char *effectiveUser = nullptr;
    struct smb2_context *ctx = createConfiguredContext(username, password, domain, &effectiveUser);
    if (!ctx) {
        if (error) *error = makeSmbError(@"Failed to allocate SMB2 context", ENOMEM);
        return nil;
    }

    NSString *serverAddr = formatServerAddr(host, port);
    const int connErr = smb2_connect_share(ctx, serverAddr.UTF8String, "IPC$", effectiveUser);
    if (connErr != 0) {
        if (error) {
            const char *detail = smb2_get_error(ctx);
            *error = makeSmbError(detail ? @(detail) : @"Failed to connect to SMB server", connErr);
        }
        smb2_destroy_context(ctx);
        return nil;
    }

    ShareEnumState state{};
    const int startErr = smb2_share_enum_async(ctx, SHARE_INFO_1, onShareEnumComplete, &state);
    if (startErr != 0) {
        if (error) *error = makeSmbError(@"Failed to enumerate SMB shares", startErr);
        smb2_disconnect_share(ctx);
        smb2_destroy_context(ctx);
        return nil;
    }

    while (!state.finished) {
        struct pollfd pfd;
        pfd.fd = smb2_get_fd(ctx);
        pfd.events = static_cast<short>(smb2_which_events(ctx));
        pfd.revents = 0;
        if (pfd.fd < 0) break;
        const int pr = poll(&pfd, 1, 100);
        if (pr < 0 && errno != EINTR) break;
        if (smb2_service(ctx, pfd.revents) < 0) break;
    }

    NSMutableArray<SPSmb2ShareInfo *> *shares = [NSMutableArray array];
    BOOL ok = (state.finished && state.status == 0 && state.rep != nullptr);
    if (ok && state.rep->ses.Level == SHARE_INFO_1 &&
        state.rep->ses.ShareInfo.Level1.Buffer != nullptr) {
        const auto &c = state.rep->ses.ShareInfo.Level1;
        for (uint32_t i = 0; i < c.EntriesRead; ++i) {
            const auto &entry = c.Buffer->share_info_1[i];
            const uint32_t baseType = entry.type & 0x3u;
            const BOOL hidden = (entry.type & SHARE_TYPE_HIDDEN) != 0;
            if (baseType != SHARE_TYPE_DISKTREE || hidden || !entry.netname.utf8) {
                continue;
            }
            NSString *name = @(entry.netname.utf8);
            NSString *remark = entry.remark.utf8 ? @(entry.remark.utf8) : nil;
            [shares addObject:[[SPSmb2ShareInfo alloc] initWithName:name remark:remark]];
        }
    } else if (error) {
        const char *detail = smb2_get_error(ctx);
        *error = makeSmbError(detail ? @(detail) : @"Unable to list SMB shares",
                              state.status != 0 ? state.status : EIO);
    }

    if (state.rep) {
        smb2_free_data(ctx, state.rep);
    }
    smb2_disconnect_share(ctx);
    smb2_destroy_context(ctx);
    return ok ? shares : nil;
}

+ (nullable NSArray<SPSmb2DirectoryEntry *> *)listDirectoryOnHost:(NSString *)host
                                                             port:(uint16_t)port
                                                            share:(NSString *)share
                                                             path:(nullable NSString *)path
                                                         username:(nullable NSString *)username
                                                         password:(nullable NSString *)password
                                                           domain:(nullable NSString *)domain
                                                            error:(NSError **)error {
    if (host.length == 0 || share.length == 0) {
        if (error) *error = makeSmbError(@"Host and share are required", EINVAL);
        return nil;
    }

    const char *effectiveUser = nullptr;
    struct smb2_context *ctx = createConfiguredContext(username, password, domain, &effectiveUser);
    if (!ctx) {
        if (error) *error = makeSmbError(@"Failed to allocate SMB2 context", ENOMEM);
        return nil;
    }

    NSString *serverAddr = formatServerAddr(host, port);
    const int connErr = smb2_connect_share(ctx, serverAddr.UTF8String, share.UTF8String, effectiveUser);
    if (connErr != 0) {
        if (error) {
            const char *detail = smb2_get_error(ctx);
            *error = makeSmbError(detail ? @(detail) : @"Failed to connect to SMB share", connErr);
        }
        smb2_destroy_context(ctx);
        return nil;
    }

    NSString *relPath = normalizeDirPath(path);
    struct smb2dir *dir = smb2_opendir(ctx, relPath.UTF8String);
    if (!dir) {
        if (error) {
            const char *detail = smb2_get_error(ctx);
            *error = makeSmbError(detail ? @(detail) : @"Failed to open directory", EIO);
        }
        smb2_disconnect_share(ctx);
        smb2_destroy_context(ctx);
        return nil;
    }

    NSMutableArray<SPSmb2DirectoryEntry *> *entries = [NSMutableArray array];
    while (struct smb2dirent *ent = smb2_readdir(ctx, dir)) {
        if (!ent->name) continue;
        NSString *name = @(ent->name);
        if ([name isEqualToString:@"."] || [name isEqualToString:@".."]) continue;
        const BOOL isDir = (ent->st.smb2_type == SMB2_TYPE_DIRECTORY);
        const int64_t size = isDir ? 0 : static_cast<int64_t>(ent->st.smb2_size);
        NSDate *modDate = ent->st.smb2_mtime > 0
            ? [NSDate dateWithTimeIntervalSince1970:static_cast<NSTimeInterval>(ent->st.smb2_mtime)]
            : nil;
        [entries addObject:[[SPSmb2DirectoryEntry alloc] initWithName:name
                                                          isDirectory:isDir
                                                                 size:size
                                                         modifiedDate:modDate]];
    }

    smb2_closedir(ctx, dir);
    smb2_disconnect_share(ctx);
    smb2_destroy_context(ctx);

    [entries sortUsingComparator:^NSComparisonResult(SPSmb2DirectoryEntry *a, SPSmb2DirectoryEntry *b) {
        if (a.isDirectory != b.isDirectory) {
            return a.isDirectory ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.name localizedStandardCompare:b.name];
    }];
    return entries;
}

@end
