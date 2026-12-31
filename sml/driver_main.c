/* holbuild's entry point, in place of the main in Poly/ML's libpolymain.  It
   starts holbuild's own runtime with a bounded heap, --minheap=128 and
   --maxheap=4096, by putting those options first on the command line the
   runtime parses.

   Workaround for a released Poly/ML, to drop with the analyser's floor
   (analyser_min_heap_mb in sml/dependencies.sml; #280 tracks the removal) once
   the toolchain's Poly/ML has the heap-sizing and segmentation rework of
   Poly/ML master: from Poly's 8 MB initial heap, an allocation of a few MB can
   fail - the collector reports "Completed with insufficient space", the
   runtime prints "Run out of store - interrupting threads", waits 5 s and
   holbuild stops with "interrupted".  Poly/ML 5.9.2 reads its runtime options
   only from the command line, so the floor goes in here.

   A user who sizes the heap (-H, --minheap or --maxheap) gets no defaults:
   Poly refuses an initial or maximum size below the minimum, so the defaults
   would turn "-H 64" into a usage error.  The match is Poly's own: an
   argument that starts with the option's name.  The kernel's copy of the
   command line (/proc/self/cmdline, which holbuild reads for the runtime
   options a user gave) doesn't hold the defaults.

   `holbuild call` also gets --gcthreads=1: Poly/ML starts a GC thread per
   CPU, which on a 64-CPU host is much of the start of a command that does
   little work of its own.  A user's own --gcthreads comes later and wins. */

#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>

struct _exportDescription;
extern struct _exportDescription poly_exports;
extern int polymain(int argc, char **argv, struct _exportDescription *exports);
extern char **environ;

/* Preserve the distinction between an exit code and a signal across the
   process group's shell. The status file exists only after a child ran. */
static int record_child_status(const char *path, char **argv)
{
    pid_t pid;
    int status;
    int error = posix_spawnp(&pid, argv[0], NULL, NULL, argv, environ);
    if (error != 0) {
        fprintf(stderr, "%s: %s\n", argv[0], strerror(error));
        return 125;
    }
    pid_t waited;
    do {
        waited = waitpid(pid, &status, 0);
    } while (waited == -1 && errno == EINTR);
    if (waited == -1) {
        perror("waitpid");
        return 125;
    }
    struct rusage usage;
    if (getrusage(RUSAGE_CHILDREN, &usage) != 0) {
        perror("getrusage");
        return 125;
    }
    long long cpu_ms =
        ((long long)usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000 +
        (usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000;
#if defined(__APPLE__)
    long peak_mb = usage.ru_maxrss / (1024 * 1024);
#else
    long peak_mb = usage.ru_maxrss / 1024;
#endif
    FILE *result = fopen(path, "w");
    if (result == NULL) {
        perror(path);
        return 125;
    }
    int exited = WIFEXITED(status);
    int written = fprintf(result, "%s %d %lld %ld\n",
        exited ? "exit" : "signal", exited ? WEXITSTATUS(status) : WTERMSIG(status),
        cpu_ms, peak_mb);
    int closed = fclose(result);
    return written >= 0 && closed == 0 ? 0 : 125;
}

static int sizes_heap(const char *arg)
{
    return strncmp(arg, "-H", 2) == 0 || strncmp(arg, "--minheap", 9) == 0
        || strncmp(arg, "--maxheap", 9) == 0;
}

int main(int argc, char **argv)
{
    if (argc >= 4 && strcmp(argv[1], "--internal-record-child-status") == 0)
        return record_child_status(argv[2], argv + 3);
    char **args = malloc(((size_t)argc + 4) * sizeof *args);
    if (args == NULL)
        return polymain(argc, argv, &poly_exports);
    int added = 0;
    args[0] = argv[0];
    if (argc >= 2 && strcmp(argv[1], "call") == 0)
        args[++added] = "--gcthreads=1";
    int sized = 0;
    for (int i = 1; i < argc; i++)
        sized |= sizes_heap(argv[i]);
    if (!sized) {
        args[++added] = "--minheap=128";
        args[++added] = "--maxheap=4096";
    }
    /* argv[argc] is the terminating NULL. */
    memcpy(args + added + 1, argv + 1, argc * sizeof *args);
    return polymain(argc + added, args, &poly_exports);
}
