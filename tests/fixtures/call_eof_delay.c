#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>

ssize_t recv(int fd, void *buf, size_t size, int flags)
{
    ssize_t (*read_socket)(int, void *, size_t, int) = dlsym(RTLD_NEXT, "recv");
    ssize_t result = read_socket(fd, buf, size, flags);
    struct sockaddr_un address = {0};
    socklen_t length = sizeof address;
    if (result == 0 && getsockname(fd, (struct sockaddr *)&address, &length) == 0 &&
        address.sun_family == AF_UNIX && strcmp(address.sun_path, "ch") == 0) {
        fputs("delaying call result EOF\n", stderr);
        struct timespec bound;
        clock_gettime(CLOCK_MONOTONIC, &bound);
        bound.tv_sec += 5;
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &bound, NULL);
    }
    return result;
}
