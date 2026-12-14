#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static void delay_call(const char *message)
{
    fputs(message, stderr);
    struct timespec bound;
    clock_gettime(CLOCK_MONOTONIC, &bound);
    bound.tv_sec += 5;
    clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &bound, NULL);
}

ssize_t recv(int fd, void *buf, size_t size, int flags)
{
    ssize_t (*read_socket)(int, void *, size_t, int) = dlsym(RTLD_NEXT, "recv");
    ssize_t result = read_socket(fd, buf, size, flags);
    struct sockaddr_un address = {0};
    socklen_t length = sizeof address;
    if (result == 0 && getsockname(fd, (struct sockaddr *)&address, &length) == 0 &&
        address.sun_family == AF_UNIX && strcmp(address.sun_path, "ch") == 0)
        delay_call("delaying call result EOF\n");
    return result;
}

int flock(int fd, int operation)
{
    int (*lock_file)(int, int) = dlsym(RTLD_NEXT, "flock");
    int result = lock_file(fd, operation);
    if (result == 0 && getenv("HOLBUILD_TEST_CALL_ADMIT") != NULL) {
        unsetenv("HOLBUILD_TEST_CALL_ADMIT");
        delay_call("delaying call memory admission\n");
    }
    return result;
}

ssize_t write(int fd, const void *buf, size_t size)
{
    ssize_t (*write_file)(int, const void *, size_t) = dlsym(RTLD_NEXT, "write");
    static _Thread_local int checked_fd = -1;
    static _Thread_local int shortened;
    if (fd == checked_fd) {
        if (!shortened) {
            shortened = 1;
            return write_file(fd, buf, size / 2);
        }
        checked_fd = -1;
        unsetenv("HOLBUILD_TEST_CALL_SHORT_WRITE");
        errno = ENOSPC;
        return -1;
    }
    if (getenv("HOLBUILD_TEST_CALL_SHORT_WRITE") && size > 8 &&
        memcmp(buf, "checked ", 8) == 0)
        checked_fd = fd;
    return write_file(fd, buf, size);
}
