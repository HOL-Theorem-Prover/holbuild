#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static atomic_int scratch_fd = -1;
static unsigned opens;

static void require(int ok, const char *operation)
{
    if (!ok) {
        perror(operation);
        _exit(99);
    }
}

static void mutate(const char *path, const char *mode)
{
    char *aside;
    require(asprintf(&aside, "%s.aside", path) >= 0, "asprintf");
    // Separate ctime changes even on a filesystem that uses coarse timestamps.
    struct timespec tick = {.tv_nsec = 20000000};
    nanosleep(&tick, NULL);

    if (strcmp(mode, "link") == 0) {
        require(link(path, aside) == 0, "link");
    } else if (strcmp(mode, "unlink") == 0) {
        require(unlink(aside) == 0, "unlink");
    } else if (strcmp(mode, "rewrite") == 0) {
        struct stat stamp;
        int fd = open(path, O_WRONLY);
        require(fd >= 0 && fstat(fd, &stamp) == 0, "open rewrite");
        const struct timespec times[] = {stamp.st_atim, stamp.st_mtim};
        require(pwrite(fd, "X", 1, 0) == 1, "rewrite");
        require(futimens(fd, times) == 0 && close(fd) == 0, "restore mtime");
    } else if (strcmp(mode, "replace") == 0) {
        require(rename(aside, path) == 0, "replace");
    } else {
        require(rename(path, aside) == 0, "rename");
        if (strcmp(mode, "fifo") == 0)
            require(mkfifo(path, 0600) == 0, "mkfifo");
    }
    free(aside);
    fprintf(stderr, "scratch mutation: %s\n", mode);
}

static int open_input(int (*real_open)(const char *, int, ...),
                      const char *path, int flags, mode_t permissions)
{
    const char *input = getenv("EXPORT_RACE_INPUT");
    if (!input || strcmp(input, path) != 0 || !(flags & O_NONBLOCK) ||
        (flags & O_ACCMODE) != O_RDONLY)
        return real_open(path, flags, permissions);

    const char *mode = getenv("EXPORT_RACE_MODE");
    const char *phase = getenv("EXPORT_RACE_PHASE");
    ++opens;
    fprintf(stderr, "scratch open: %u\n", opens);
    if ((strcmp(phase, "open") == 0 && opens == 1) ||
        (strcmp(phase, "reopen") == 0 && opens == 2))
        mutate(path, mode);
    int fd = real_open(path, flags, permissions);
    if (strcmp(phase, "read") == 0)
        scratch_fd = fd;
    return fd;
}

#define WRAP_OPEN(name)                                                        \
    int name(const char *path, int flags, ...)                                  \
    {                                                                          \
        mode_t permissions = 0;                                                \
        if ((flags & O_CREAT) || (flags & O_TMPFILE) == O_TMPFILE) {             \
            va_list args;                                                      \
            va_start(args, flags);                                             \
            permissions = va_arg(args, mode_t);                                \
            va_end(args);                                                      \
        }                                                                      \
        return open_input(dlsym(RTLD_NEXT, #name), path, flags, permissions);    \
    }

WRAP_OPEN(open)
WRAP_OPEN(open64)

ssize_t read(int fd, void *buffer, size_t count)
{
    ssize_t (*real_read)(int, void *, size_t) = dlsym(RTLD_NEXT, "read");
    ssize_t bytes = real_read(fd, buffer, count);
    if (fd != scratch_fd || bytes <= 0)
        return bytes;

    scratch_fd = -1;
    const char *mode = getenv("EXPORT_RACE_MODE");
    const char *path = getenv("EXPORT_RACE_INPUT");
    if (strcmp(mode, "churn") == 0)
        mutate(path, opens % 2 ? "link" : "unlink");
    else if (opens == 1)
        mutate(path, mode);
    return bytes;
}
