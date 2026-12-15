#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

int stat(const char *path, struct stat *buf)
{
    const char *failing = getenv("HOLBUILD_TEST_STAT_EIO");
    if (failing != NULL && strcmp(path, failing) == 0) {
        errno = EIO;
        return -1;
    }
    int (*next)(const char *, struct stat *) = dlsym(RTLD_NEXT, "stat");
    return next(path, buf);
}
