#include "SPPosixFileByteSource.hpp"

#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

namespace sp {

std::shared_ptr<PosixFileByteSource> PosixFileByteSource::openPath(const std::string& path) {
    if (path.empty() || path.find("://") != std::string::npos) return nullptr;
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return nullptr;
    struct stat sb {};
    if (::fstat(fd, &sb) != 0 || !S_ISREG(sb.st_mode)) {
        ::close(fd);
        return nullptr;
    }
    (void)::fcntl(fd, F_RDAHEAD, 1);
    bool remote = false;
    struct statfs sfs {};
    if (::fstatfs(fd, &sfs) == 0) {
        const char* t = sfs.f_fstypename;
        remote = std::strcmp(t, "smbfs") == 0 || std::strcmp(t, "afpfs") == 0 ||
                 std::strcmp(t, "nfs") == 0 || std::strcmp(t, "webdav") == 0;
    }
    return std::make_shared<PosixFileByteSource>(fd, (int64_t)sb.st_size, remote, path);
}

PosixFileByteSource::PosixFileByteSource(int fd, int64_t size, bool remote, std::string path)
    : fd_(fd), size_(size), remote_(remote), path_(std::move(path)) {}

PosixFileByteSource::~PosixFileByteSource() {
    if (fd_ >= 0) {
        ::close(fd_);
        fd_ = -1;
    }
}

ByteReadResult PosixFileByteSource::readAt(int64_t offset, uint8_t* dst, size_t len,
                                           const std::atomic<bool>* abortFlag) {
    if (fd_ < 0 || offset < 0 || (!dst && len > 0)) return {-1, EINVAL};
    if (len == 0) return {0, 0};
    ssize_t n = -1;
    int err = 0;
    do {
        if (abortFlag && abortFlag->load(std::memory_order_acquire)) {
            return {-1, EINTR};
        }
        n = ::pread(fd_, dst, len, (off_t)offset);
        err = n < 0 ? errno : 0;
    } while (n < 0 && err == EINTR && !(abortFlag && abortFlag->load(std::memory_order_acquire)));
    if (n < 0) return {-1, err};
    return {(int64_t)n, 0};
}

} // namespace sp
