#import "HarborObjC.h"
#import <Foundation/Foundation.h>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
int32_t HBLockDirectory(const char *lockPath) {
    int fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    struct stat s;
    if (fstat(fd, &s) != 0 || !S_ISREG(s.st_mode)) { close(fd); return -1; }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) { close(fd); return -1; }
    return fd;
}
void HBUnlockDirectory(int32_t descriptor) {
    if (descriptor >= 0) { flock(descriptor, LOCK_UN); close(descriptor); }
}

int32_t HBInspectPath(const char *path, int64_t *length) {
    struct stat s;
    if (lstat(path, &s) != 0) return errno == ENOENT ? 0 : -errno;
    if (length) *length = s.st_size;
    if (S_ISREG(s.st_mode)) return 1;
    return S_ISDIR(s.st_mode) ? 2 : 3;
}

int32_t HBUnlinkRegular(const char *path) {
    int32_t kind = HBInspectPath(path, NULL);
    if (kind < 0) return -kind;
    if (kind == 0) return 0;
    if (kind != 1) return EINVAL;
    if (unlink(path) == 0 || errno == ENOENT) return 0;
    return errno;
}

int32_t HBOpenContent(const char *path, int64_t expectedLength) {
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return -errno;
    struct stat s;
    if (fstat(fd, &s) != 0) {
        int code = errno;
        close(fd);
        return -code;
    }
    if (!S_ISREG(s.st_mode) || s.st_size != expectedLength) {
        close(fd);
        return -EINVAL;
    }
    return fd;
}
