#pragma once
#ifdef __linux__
#include <sys/types.h>
int lens_pidfd_open(pid_t pid);
int lens_pidfd_signal(int fd, int signal);
int lens_open_directory(int parent, const char *path, int isRoot);
#endif
