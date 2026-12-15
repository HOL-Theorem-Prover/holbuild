#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statvfs.h>
#include <unistd.h>

int statvfs(const char *path, struct statvfs *stats)
{
    const char *root = getenv("HOLBUILD_TEST_STATVFS_ROOT");
    if (root == NULL || strcmp(path, root) != 0) {
        int (*next)(const char *, struct statvfs *) = dlsym(RTLD_NEXT, "statvfs");
        return next(path, stats);
    }

    memset(stats, 0, sizeof(*stats));
    stats->f_frsize = 1024 * 1024;
    stats->f_bavail = access(getenv("HOLBUILD_TEST_STATVFS_OLD"), F_OK) == 0 ? 768 : 1280;
    stats->f_files = 100000;
    stats->f_favail = 1;
    return 0;
}
