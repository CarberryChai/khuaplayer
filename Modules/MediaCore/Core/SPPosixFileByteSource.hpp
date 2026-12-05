#pragma once

#include "SPMediaByteSource.hpp"
#include <memory>
#include <string>

namespace sp {

// POSIX file-descriptor-backed MediaByteSource for local and OS-mounted files.
class PosixFileByteSource final : public MediaByteSource {
public:
    static std::shared_ptr<PosixFileByteSource> openPath(const std::string& path);

    PosixFileByteSource(int fd, int64_t size, bool remote, std::string path);
    ~PosixFileByteSource() override;

    PosixFileByteSource(const PosixFileByteSource&) = delete;
    PosixFileByteSource& operator=(const PosixFileByteSource&) = delete;

    ByteReadResult readAt(int64_t offset, uint8_t* dst, size_t len,
                          const std::atomic<bool>* abortFlag) override;
    int64_t size() const override { return size_; }
    bool isSeekable() const override { return true; }
    bool isRemote() const override { return remote_; }
    std::string nameHint() const override { return path_; }
    int nativeFd() const override { return fd_; }

private:
    int fd_ = -1;
    int64_t size_ = 0;
    bool remote_ = false;
    std::string path_;
};

} // namespace sp
