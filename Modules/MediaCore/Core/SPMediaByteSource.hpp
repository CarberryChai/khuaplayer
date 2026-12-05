#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>

namespace sp {

struct ByteReadResult {
    int64_t bytes = 0; // >0 bytes read, 0 EOF, <0 error
    int err = 0;       // POSIX errno (e.g., EIO, ETIMEDOUT, EINTR)
};

// Random-access media byte source feeding Demuxer's custom AVIOContext.
// Implementations must be safe to call from Demuxer's dedicated I/O worker
// thread and respect abortFlag promptly when cancelled.
class MediaByteSource {
public:
    virtual ~MediaByteSource() = default;

    virtual ByteReadResult readAt(int64_t offset, uint8_t* dst, size_t len,
                                  const std::atomic<bool>* abortFlag) = 0;
    virtual int64_t size() const = 0; // <0 when stream length is unknown
    virtual bool isSeekable() const = 0;
    virtual bool isRemote() const = 0;
    virtual std::string nameHint() const = 0;
    virtual int nativeFd() const { return -1; }
};

} // namespace sp
