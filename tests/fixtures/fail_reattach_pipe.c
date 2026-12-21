#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <string.h>
#include <unistd.h>

static _Thread_local int fail_next_pipe;

ssize_t write(int fd, const void *buffer, size_t count)
{
    ssize_t (*write_bytes)(int, const void *, size_t) = dlsym(RTLD_NEXT, "write");
    const char reattach[] = "; reattaching\n";
    const char json_reattach[] = "; reattaching\\n";
    if (fd == STDERR_FILENO && memmem(buffer, count, reattach, sizeof(reattach) - 1))
        fail_next_pipe = 1;
    if (fd == STDOUT_FILENO && memmem(buffer, count, json_reattach, sizeof(json_reattach) - 1))
        fail_next_pipe = 2;
    return write_bytes(fd, buffer, count);
}

int pipe(int descriptors[2])
{
    int (*make_pipe)(int[2]) = dlsym(RTLD_NEXT, "pipe");
    if (fail_next_pipe) {
        --fail_next_pipe;
        errno = EMFILE;
        return -1;
    }
    return make_pipe(descriptors);
}
