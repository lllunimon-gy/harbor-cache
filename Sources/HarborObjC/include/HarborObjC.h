#include <stdint.h>
/// Nonblocking exclusive advisory lock; -1 means unavailable. Caller owns the descriptor.
int32_t HBLockDirectory(const char *lockPath);
void HBUnlockDirectory(int32_t descriptor);
/// Returns 0 for absent, 1 for a regular file, 2 for a directory, 3 for other, or negative errno.
int32_t HBInspectPath(const char *path, int64_t *length);
/// Missing files count as success. Refuses symlinks and never removes a directory.
int32_t HBUnlinkRegular(const char *path);
/// Open a regular file of the expected length without following the final symlink.
int32_t HBOpenContent(const char *path, int64_t expectedLength);
