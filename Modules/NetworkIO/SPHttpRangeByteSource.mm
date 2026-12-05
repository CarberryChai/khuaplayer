#import "SPHttpRangeByteSource.h"
#include "SPChunkedRangeCache.hpp"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <string>
#include <thread>

namespace sp {
namespace {

static int64_t parseContentRangeTotal(NSString *headerValue) {
    if (headerValue.length == 0) return -1;
    // Expected form: "bytes <start>-<end>/<total>" or "bytes */<total>"
    NSRange slash = [headerValue rangeOfString:@"/" options:NSBackwardsSearch];
    if (slash.location == NSNotFound || slash.location + 1 >= headerValue.length) return -1;
    NSString *totalStr = [[headerValue substringFromIndex:slash.location + 1]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if ([totalStr isEqualToString:@"*"]) return -1;
    long long parsed = totalStr.longLongValue;
    return parsed > 0 ? static_cast<int64_t>(parsed) : -1;
}

static bool headerHasBytesRange(NSHTTPURLResponse *resp) {
    for (id key in resp.allHeaderFields) {
        if (![key isKindOfClass:[NSString class]]) continue;
        if ([(NSString *)key caseInsensitiveCompare:@"Accept-Ranges"] == NSOrderedSame) {
            NSString *val = [NSString stringWithFormat:@"%@", resp.allHeaderFields[key]];
            if ([val.lowercaseString containsString:@"bytes"]) return true;
        }
    }
    return false;
}

static bool isTransientURLError(NSError *err) {
    if (!err || ![err.domain isEqualToString:NSURLErrorDomain]) return false;
    switch (err.code) {
        case NSURLErrorTimedOut:
        case NSURLErrorNetworkConnectionLost:
        case NSURLErrorCannotConnectToHost:
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorDNSLookupFailed:
            return true;
        default:
            return false;
    }
}

class HttpRangeByteSource final : public MediaByteSource {
public:
    HttpRangeByteSource(NSURL *url,
                        NSDictionary<NSString *, NSString *> * _Nullable headers)
        : originalURL_(url),
          resolvedURL_(url),
          headers_([headers copy]),
          cache_(ChunkedRangeCache::kDefaultChunkSize, ChunkedRangeCache::kDefaultMaxChunks) {
        NSURLSessionConfiguration *cfg =
            [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 30.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.URLCache = nil;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        session_ = [NSURLSession sessionWithConfiguration:cfg];
    }

    ~HttpRangeByteSource() override {
        [session_ invalidateAndCancel];
        session_ = nil;
    }

    bool probe() {
        // First try HEAD to fetch Content-Length and Accept-Ranges without transfer.
        NSMutableURLRequest *headReq = [NSMutableURLRequest requestWithURL:originalURL_];
        headReq.HTTPMethod = @"HEAD";
        applyCustomHeaders(headReq);

        NSHTTPURLResponse *resp = nil;
        NSData *data = nil;
        NSError *err = nil;
        bool cancelled = false;
        if (executeRequest(headReq, nullptr, &resp, &data, &err, &cancelled) && resp) {
            const NSInteger code = resp.statusCode;
            if (code >= 200 && code < 300) {
                if (resp.URL) resolvedURL_ = resp.URL;
                if (resp.expectedContentLength > 0) {
                    totalSize_ = resp.expectedContentLength;
                }
                if (headerHasBytesRange(resp)) {
                    seekable_ = true;
                }
            } else if (code == 401 || code == 403 || code == 404) {
                return false;
            }
        }

        // Confirm byte-range capability and total size with a 1-byte Range GET
        // if HEAD was inconclusive or rejected (e.g. HTTP 405).
        if (totalSize_ < 0 || !seekable_) {
            NSMutableURLRequest *probeReq = [NSMutableURLRequest requestWithURL:resolvedURL_];
            probeReq.HTTPMethod = @"GET";
            applyCustomHeaders(probeReq);
            [probeReq setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
            [probeReq setValue:@"bytes=0-0" forHTTPHeaderField:@"Range"];

            resp = nil;
            data = nil;
            err = nil;
            cancelled = false;
            if (!executeRequest(probeReq, nullptr, &resp, &data, &err, &cancelled) || !resp) {
                return false;
            }
            if (resp.URL) resolvedURL_ = resp.URL;
            const NSInteger code = resp.statusCode;
            if (code == 206) {
                seekable_ = true;
                NSString *cr = nil;
                for (id k in resp.allHeaderFields) {
                    if ([k isKindOfClass:[NSString class]] &&
                        [(NSString *)k caseInsensitiveCompare:@"Content-Range"] == NSOrderedSame) {
                        cr = [NSString stringWithFormat:@"%@", resp.allHeaderFields[k]];
                        break;
                    }
                }
                const int64_t parsedTotal = parseContentRangeTotal(cr);
                if (parsedTotal > 0) totalSize_ = parsedTotal;
            } else if (code >= 200 && code < 300) {
                if (totalSize_ < 0 && resp.expectedContentLength > 0) {
                    totalSize_ = resp.expectedContentLength;
                }
            } else {
                return false;
            }
        }

        return true;
    }

    ByteReadResult readAt(int64_t offset,
                          uint8_t *dst,
                          size_t len,
                          const std::atomic<bool> *abortFlag) override {
        return cache_.read(
            offset, dst, len, totalSize_, abortFlag,
            [this](int64_t chunkStart, uint8_t *buf, size_t want,
                   const std::atomic<bool> *abort) -> ByteReadResult {
                return fetchChunk(chunkStart, buf, want, abort);
            });
    }

    int64_t size() const override { return totalSize_; }
    bool isSeekable() const override { return seekable_; }
    bool isRemote() const override { return true; }
    std::string nameHint() const override {
        NSString *s = resolvedURL_.absoluteString ?: originalURL_.absoluteString ?: @"";
        return s.UTF8String;
    }
    int nativeFd() const override { return -1; }

private:
    void applyCustomHeaders(NSMutableURLRequest *req) const {
        if (!headers_) return;
        for (NSString *key in headers_) {
            NSString *val = headers_[key];
            if (key.length > 0 && val) {
                [req setValue:val forHTTPHeaderField:key];
            }
        }
    }

    bool executeRequest(NSURLRequest *req,
                        const std::atomic<bool> *abortFlag,
                        NSHTTPURLResponse **outResp,
                        NSData **outData,
                        NSError **outError,
                        bool *outCancelled) {
        if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
            if (outCancelled) *outCancelled = true;
            return false;
        }

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSHTTPURLResponse *blockResp = nil;
        __block NSData *blockData = nil;
        __block NSError *blockErr = nil;

        NSURLSessionDataTask *task = [session_
            dataTaskWithRequest:req
              completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                  blockData = data;
                  if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                      blockResp = (NSHTTPURLResponse *)response;
                  }
                  blockErr = error;
                  dispatch_semaphore_signal(sem);
              }];
        [task resume];

        while (true) {
            if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
                [task cancel];
                dispatch_semaphore_wait(
                    sem, dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC));
                if (outCancelled) *outCancelled = true;
                return false;
            }
            const long waited = dispatch_semaphore_wait(
                sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC));
            if (waited == 0) break;
        }

        if (outResp) *outResp = blockResp;
        if (outData) *outData = blockData;
        if (outError) *outError = blockErr;
        if (outCancelled) {
            *outCancelled = (blockErr &&
                             [blockErr.domain isEqualToString:NSURLErrorDomain] &&
                             blockErr.code == NSURLErrorCancelled);
        }
        return blockErr == nil && blockResp != nil;
    }

    ByteReadResult fetchChunk(int64_t chunkStart,
                              uint8_t *buf,
                              size_t want,
                              const std::atomic<bool> *abortFlag) {
        if (want == 0) return {0, 0};

        const int64_t chunkEnd = chunkStart + static_cast<int64_t>(want) - 1;
        for (int attempt = 0; attempt < 2; ++attempt) {
            if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
                return {-1, ECANCELED};
            }

            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:resolvedURL_];
            req.HTTPMethod = @"GET";
            applyCustomHeaders(req);
            [req setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
            [req setValue:[NSString stringWithFormat:@"bytes=%lld-%lld",
                                    (long long)chunkStart, (long long)chunkEnd]
                forHTTPHeaderField:@"Range"];

            NSHTTPURLResponse *resp = nil;
            NSData *data = nil;
            NSError *err = nil;
            bool cancelled = false;
            const bool ok = executeRequest(req, abortFlag, &resp, &data, &err, &cancelled);
            if (cancelled) return {-1, ECANCELED};

            if (ok && resp) {
                const NSInteger code = resp.statusCode;
                if (code == 206 || (code >= 200 && code < 300 && chunkStart == 0)) {
                    const size_t n = std::min(want, static_cast<size_t>(data.length));
                    if (n > 0) {
                        std::memcpy(buf, data.bytes, n);
                    }
                    return {static_cast<int64_t>(n), 0};
                }
                if (code == 416) {
                    return {0, 0};
                }
                if (code == 401 || code == 403) {
                    return {-1, EACCES};
                }
                if (code == 404) {
                    return {-1, ENOENT};
                }
                if (code >= 500 && attempt == 0) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(100));
                    continue;
                }
                return {-1, EIO};
            }

            if (attempt == 0 && isTransientURLError(err)) {
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
                continue;
            }
            return {-1, EIO};
        }
        return {-1, EIO};
    }

    NSURL *originalURL_;
    NSURL *resolvedURL_;
    NSDictionary<NSString *, NSString *> *headers_;
    NSURLSession *session_;
    ChunkedRangeCache cache_;
    int64_t totalSize_ = -1;
    bool seekable_ = false;
};

} // namespace

std::shared_ptr<MediaByteSource> makeHttpRangeByteSource(
    NSURL *url,
    NSDictionary<NSString *, NSString *> * _Nullable headers) {
    if (!url) return nullptr;
    auto src = std::make_shared<HttpRangeByteSource>(url, headers);
    if (!src->probe()) return nullptr;
    return src;
}

} // namespace sp
