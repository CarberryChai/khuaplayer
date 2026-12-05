#pragma once

#include "SPMediaByteSource.hpp"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <functional>
#include <list>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace sp {

// Thread-safe LRU cache over fixed-size aligned byte chunks.
// Avoids issuing tiny sequential AVIO reads directly as network round trips and
// supports concurrent readers while polling abortFlag.
class ChunkedRangeCache {
public:
    static constexpr size_t kDefaultChunkSize = 512 * 1024;
    static constexpr size_t kDefaultMaxChunks = 24;

    using FetchChunkFn = std::function<ByteReadResult(int64_t chunkStart,
                                                      uint8_t* dst,
                                                      size_t wantBytes,
                                                      const std::atomic<bool>* abortFlag)>;

    explicit ChunkedRangeCache(size_t chunkSize = kDefaultChunkSize,
                               size_t maxChunks = kDefaultMaxChunks)
        : chunkSize_(chunkSize > 0 ? chunkSize : kDefaultChunkSize),
          maxChunks_(maxChunks > 0 ? maxChunks : kDefaultMaxChunks) {}

    ByteReadResult read(int64_t offset,
                        uint8_t* dst,
                        size_t len,
                        int64_t totalSize,
                        const std::atomic<bool>* abortFlag,
                        const FetchChunkFn& fetchChunk) {
        if (!dst && len > 0) return {-1, EINVAL};
        if (offset < 0) return {-1, EINVAL};
        if (totalSize >= 0 && offset >= totalSize) return {0, 0};
        if (len == 0) return {0, 0};

        const size_t wantTotal = (totalSize >= 0)
            ? std::min(len, static_cast<size_t>(totalSize - offset))
            : len;

        size_t copied = 0;
        while (copied < wantTotal) {
            if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
                return copied > 0 ? ByteReadResult{static_cast<int64_t>(copied), 0}
                                  : ByteReadResult{-1, ECANCELED};
            }

            const int64_t curPos = offset + static_cast<int64_t>(copied);
            const int64_t chunkIdx = curPos / static_cast<int64_t>(chunkSize_);
            const size_t inChunkOffset = static_cast<size_t>(curPos % static_cast<int64_t>(chunkSize_));

            std::shared_ptr<const std::vector<uint8_t>> chunkData;
            {
                std::unique_lock<std::mutex> lk(mtx_);
                auto it = chunks_.find(chunkIdx);
                if (it != chunks_.end()) {
                    lruOrder_.splice(lruOrder_.begin(), lruOrder_, it->second.lruIt);
                    chunkData = it->second.data;
                } else if (inFlight_.count(chunkIdx) != 0) {
                    cv_.wait_for(lk, std::chrono::milliseconds(20));
                    continue;
                } else {
                    inFlight_.insert(chunkIdx);
                }
            }

            if (!chunkData) {
                const int64_t chunkStart = chunkIdx * static_cast<int64_t>(chunkSize_);
                const size_t fetchLen = (totalSize >= 0)
                    ? std::min(chunkSize_, static_cast<size_t>(totalSize - chunkStart))
                    : chunkSize_;
                auto buf = std::make_shared<std::vector<uint8_t>>(fetchLen);
                const ByteReadResult fr = fetchChunk(chunkStart, buf->data(), fetchLen, abortFlag);

                {
                    std::lock_guard<std::mutex> lk(mtx_);
                    inFlight_.erase(chunkIdx);
                    if (fr.bytes > 0) {
                        buf->resize(static_cast<size_t>(fr.bytes));
                        storeLocked(chunkIdx, buf);
                    }
                    cv_.notify_all();
                }

                if (fr.bytes < 0) {
                    return copied > 0 ? ByteReadResult{static_cast<int64_t>(copied), 0}
                                      : ByteReadResult{-1, fr.err != 0 ? fr.err : EIO};
                }
                if (fr.bytes == 0) {
                    break;
                }
                chunkData = std::move(buf);
            }

            if (inChunkOffset >= chunkData->size()) {
                break;
            }
            const size_t avail = chunkData->size() - inChunkOffset;
            const size_t take = std::min(wantTotal - copied, avail);
            std::memcpy(dst + copied, chunkData->data() + inChunkOffset, take);
            copied += take;

            // Stop at a short chunk that terminates before the chunk boundary.
            if (avail < chunkSize_ - inChunkOffset) {
                break;
            }
        }
        return {static_cast<int64_t>(copied), 0};
    }

    size_t cachedChunkCount() const {
        std::lock_guard<std::mutex> lk(mtx_);
        return chunks_.size();
    }

    void clear() {
        std::lock_guard<std::mutex> lk(mtx_);
        chunks_.clear();
        lruOrder_.clear();
    }

private:
    void storeLocked(int64_t chunkIdx, const std::shared_ptr<const std::vector<uint8_t>>& buf) {
        auto it = chunks_.find(chunkIdx);
        if (it != chunks_.end()) {
            lruOrder_.splice(lruOrder_.begin(), lruOrder_, it->second.lruIt);
            it->second.data = buf;
            return;
        }
        while (chunks_.size() >= maxChunks_ && !lruOrder_.empty()) {
            const int64_t victim = lruOrder_.back();
            lruOrder_.pop_back();
            chunks_.erase(victim);
        }
        lruOrder_.push_front(chunkIdx);
        chunks_.emplace(chunkIdx, CacheEntry{buf, lruOrder_.begin()});
    }

    struct CacheEntry {
        std::shared_ptr<const std::vector<uint8_t>> data;
        std::list<int64_t>::iterator lruIt;
    };

    const size_t chunkSize_;
    const size_t maxChunks_;
    mutable std::mutex mtx_;
    std::condition_variable cv_;
    std::list<int64_t> lruOrder_;
    std::unordered_map<int64_t, CacheEntry> chunks_;
    std::unordered_set<int64_t> inFlight_;
};

} // namespace sp
