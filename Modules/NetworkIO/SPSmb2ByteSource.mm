#import "SPSmb2ByteSource.h"
#include "SPChunkedRangeCache.hpp"

#include <smb2/smb2.h>
#include <smb2/libsmb2.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <string>

namespace sp {
namespace {

struct AsyncPreadState {
    bool finished = false;
    int status = 0;
};

static void onSmb2PreadComplete(struct smb2_context * /*smb2*/,
                                int status,
                                void * /*commandData*/,
                                void *privateData) {
    auto *st = static_cast<AsyncPreadState *>(privateData);
    st->status = status;
    st->finished = true;
}

static std::string normalizeSmbPath(NSString *path) {
    NSString *s = path ?: @"";
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    while ([s hasPrefix:@"/"]) {
        s = [s substringFromIndex:1];
    }
    return s.length > 0 ? std::string(s.UTF8String) : std::string();
}

static int runEventLoopUntilFinished(struct smb2_context *ctx,
                                     AsyncPreadState *state,
                                     const std::atomic<bool> *abortFlag) {
    while (!state->finished) {
        if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
            return -ECANCELED;
        }
        struct pollfd pfd;
        pfd.fd = smb2_get_fd(ctx);
        pfd.events = static_cast<short>(smb2_which_events(ctx));
        pfd.revents = 0;

        if (pfd.fd < 0) {
            return -ENOTCONN;
        }

        const int pr = poll(&pfd, 1, 50);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
            return -ECANCELED;
        }
        if (smb2_service(ctx, pfd.revents) < 0) {
            return -EIO;
        }
    }
    return state->status;
}

class Smb2ByteSource final : public MediaByteSource {
public:
    Smb2ByteSource(NSString *host,
                   uint16_t port,
                   NSString *share,
                   NSString *path,
                   NSString * _Nullable username,
                   NSString * _Nullable password,
                   NSString * _Nullable domain)
        : host_(host.UTF8String ?: ""),
          port_(port > 0 ? port : 445),
          share_(share.UTF8String ?: ""),
          relPath_(normalizeSmbPath(path)),
          username_(username.UTF8String ?: ""),
          password_(password.UTF8String ?: ""),
          domain_(domain.UTF8String ?: ""),
          cache_(ChunkedRangeCache::kDefaultChunkSize, ChunkedRangeCache::kDefaultMaxChunks) {}

    ~Smb2ByteSource() override {
        std::lock_guard<std::mutex> lk(ioMtx_);
        closeLocked();
    }

    bool connectInitial() {
        std::lock_guard<std::mutex> lk(ioMtx_);
        return reconnectLocked();
    }

    ByteReadResult readAt(int64_t offset,
                          uint8_t *dst,
                          size_t len,
                          const std::atomic<bool> *abortFlag) override {
        return cache_.read(
            offset, dst, len, size_, abortFlag,
            [this](int64_t chunkStart, uint8_t *buf, size_t want,
                   const std::atomic<bool> *abort) -> ByteReadResult {
                return fetchChunk(chunkStart, buf, want, abort);
            });
    }

    int64_t size() const override { return size_; }
    bool isSeekable() const override { return true; }
    bool isRemote() const override { return true; }
    std::string nameHint() const override {
        return "smb://" + host_ + "/" + share_ + "/" + relPath_;
    }
    int nativeFd() const override { return -1; }

private:
    void closeLocked() {
        if (ctx_ && fh_) {
            smb2_close(ctx_, fh_);
        }
        fh_ = nullptr;
        if (ctx_) {
            smb2_disconnect_share(ctx_);
            smb2_destroy_context(ctx_);
        }
        ctx_ = nullptr;
    }

    bool reconnectLocked() {
        closeLocked();
        if (host_.empty() || share_.empty() || relPath_.empty()) {
            return false;
        }

        ctx_ = smb2_init_context();
        if (!ctx_) return false;

        smb2_set_security_mode(ctx_, SMB2_NEGOTIATE_SIGNING_ENABLED);
        smb2_set_timeout(ctx_, 15);
        const char *effectiveUser = username_.empty() ? "guest" : username_.c_str();
        smb2_set_user(ctx_, effectiveUser);
        smb2_set_password(ctx_, username_.empty() ? "" : password_.c_str());
        if (!domain_.empty()) {
            smb2_set_domain(ctx_, domain_.c_str());
        }

        const std::string serverAddr = (port_ != 445)
            ? (host_ + ":" + std::to_string(port_))
            : host_;
        if (smb2_connect_share(ctx_, serverAddr.c_str(), share_.c_str(), effectiveUser) != 0) {
            closeLocked();
            return false;
        }

        fh_ = smb2_open(ctx_, relPath_.c_str(), O_RDONLY);
        if (!fh_) {
            closeLocked();
            return false;
        }

        struct smb2_stat_64 st{};
        if (smb2_fstat(ctx_, fh_, &st) == 0 && st.smb2_type == SMB2_TYPE_FILE) {
            size_ = static_cast<int64_t>(st.smb2_size);
        } else {
            closeLocked();
            return false;
        }
        return true;
    }

    ByteReadResult fetchChunk(int64_t chunkStart,
                              uint8_t *buf,
                              size_t want,
                              const std::atomic<bool> *abortFlag) {
        if (want == 0) return {0, 0};

        std::lock_guard<std::mutex> lk(ioMtx_);
        for (int attempt = 0; attempt < 2; ++attempt) {
            if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
                return {-1, ECANCELED};
            }
            if ((!ctx_ || !fh_) && !reconnectLocked()) {
                return {-1, EIO};
            }

            uint32_t maxRead = smb2_get_max_read_size(ctx_);
            if (maxRead == 0) maxRead = 64 * 1024;

            size_t totalGot = 0;
            bool needReconnect = false;
            int fatalErr = 0;

            while (totalGot < want) {
                if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
                    // Abort leaves an async PDU in flight; tear down the socket so a
                    // subsequent open/reconnect starts cleanly without stale PDUs.
                    closeLocked();
                    return {-1, ECANCELED};
                }

                const uint32_t step = static_cast<uint32_t>(
                    std::min<size_t>(want - totalGot, maxRead));
                AsyncPreadState state{};
                if (smb2_pread_async(ctx_, fh_, buf + totalGot, step,
                                     static_cast<uint64_t>(chunkStart) + totalGot,
                                     onSmb2PreadComplete, &state) != 0) {
                    needReconnect = true;
                    break;
                }

                const int rc = runEventLoopUntilFinished(ctx_, &state, abortFlag);
                if (rc == -ECANCELED) {
                    closeLocked();
                    return {-1, ECANCELED};
                }
                if (rc < 0) {
                    fatalErr = -rc;
                    needReconnect = true;
                    break;
                }
                if (rc == 0) {
                    break; // EOF
                }
                totalGot += static_cast<size_t>(rc);
                if (static_cast<uint32_t>(rc) < step) {
                    break; // Short read at EOF
                }
            }

            if (!needReconnect) {
                return {static_cast<int64_t>(totalGot), 0};
            }
            if (attempt == 0) {
                closeLocked();
                continue;
            }
            return {-1, fatalErr != 0 ? fatalErr : EIO};
        }
        return {-1, EIO};
    }

    std::string host_;
    uint16_t port_;
    std::string share_;
    std::string relPath_;
    std::string username_;
    std::string password_;
    std::string domain_;

    std::mutex ioMtx_;
    struct smb2_context *ctx_ = nullptr;
    struct smb2fh *fh_ = nullptr;
    int64_t size_ = -1;
    ChunkedRangeCache cache_;
};

} // namespace

std::shared_ptr<MediaByteSource> makeSmb2ByteSource(
    NSString *host,
    uint16_t port,
    NSString *share,
    NSString *path,
    NSString * _Nullable username,
    NSString * _Nullable password,
    NSString * _Nullable domain) {
    if (host.length == 0 || share.length == 0 || path.length == 0) return nullptr;
    auto src = std::make_shared<Smb2ByteSource>(
        host, port, share, path, username, password, domain);
    if (!src->connectInitial()) return nullptr;
    return src;
}

} // namespace sp
