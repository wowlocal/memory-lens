#ifdef __linux__
#define _GNU_SOURCE
#include "CLensControl.h"
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/syscall.h>
#include <unistd.h>

// Swift cannot call variadic syscall(). Leave unsupported kernels read-only.
int lens_pidfd_open(pid_t pid) {
#ifdef SYS_pidfd_open
    return (int)syscall(SYS_pidfd_open, pid, 0);
#else
    errno = ENOSYS;
    return -1;
#endif
}

int lens_pidfd_signal(int fd, int signal) {
#ifdef SYS_pidfd_send_signal
    return (int)syscall(SYS_pidfd_send_signal, fd, signal, NULL, 0);
#else
    errno = ENOSYS;
    return -1;
#endif
}

int lens_open_directory(int parent, const char *path, int isRoot) {
#ifdef SYS_openat2
    // The static Swift SDK has syscall numbers, but no Linux UAPI headers.
    // open_how v0. Never resolve symlinks, including procfs magic links.
    const uint64_t no_symlinks = 0x04, beneath = 0x08, no_xdev = 0x01;
    struct { uint64_t flags, mode, resolve; } how = {
        O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0,
        no_symlinks | (isRoot ? 0 : (beneath | no_xdev))
    };
    return (int)syscall(SYS_openat2, parent, path, &how, sizeof(how));
#else
    errno = ENOSYS;
    return -1;
#endif
}
#endif
