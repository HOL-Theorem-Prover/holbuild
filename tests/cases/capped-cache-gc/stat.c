#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char *program_invocation_short_name;

static int named(const char *variable, const char *path)
{
    const char *value = getenv(variable);
    return value != NULL && strcmp(path, value) == 0;
}

/* HOLBUILD_TEST_PROBE_EIO: in holbuild itself, stat and access fail with EIO
   on paths starting with this prefix. */
static int probe_fails(const char *path)
{
    const char *prefix = getenv("HOLBUILD_TEST_PROBE_EIO");
    return prefix != NULL && strcmp(program_invocation_short_name, "holbuild") == 0 &&
           strncmp(path, prefix, strlen(prefix)) == 0;
}

int access(const char *path, int mode)
{
    if (probe_fails(path)) {
        errno = EIO;
        return -1;
    }
    int (*next)(const char *, int) = dlsym(RTLD_NEXT, "access");
    return next(path, mode);
}

/* HOLBUILD_TEST_STAT_EIO: stat fails with EIO on this path. */
int stat(const char *path, struct stat *buf)
{
    if (named("HOLBUILD_TEST_STAT_EIO", path) || probe_fails(path)) {
        errno = EIO;
        return -1;
    }
    int (*next)(const char *, struct stat *) = dlsym(RTLD_NEXT, "stat");
    return next(path, buf);
}

/* HOLBUILD_TEST_GONE_EIO: once this path is gone, lstat fails with EIO. */
int lstat(const char *path, struct stat *buf)
{
    int (*next)(const char *, struct stat *) = dlsym(RTLD_NEXT, "lstat");
    int result = next(path, buf);
    if (result != 0 && errno == ENOENT && named("HOLBUILD_TEST_GONE_EIO", path))
        errno = EIO;
    return result;
}
