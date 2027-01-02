# Caches

holbuild keeps a theory's outputs under a key computed from everything that
goes into them: the source, its declared inputs, the keys of what it depends on
and the HOL toolchain. A build looks for that key in the project, then in the
local cache, then in the remote cache if there is one, and runs HOL only when
all of them miss.

- [Where things are](#where-things-are)
- [When a cached theory is reused](#when-a-cached-theory-is-reused)
- [The remote cache](#the-remote-cache)
- [What you trust](#what-you-trust)
- [Archives](#archives)
- [Giving tools files and storage](#giving-tools-files-and-storage)
- [Cleaning up](#cleaning-up)
- [The plan record](#the-plan-record)

## Where things are

In the project:

| Path | Contents |
|---|---|
| `.holbuild/obj` | the project's own outputs |
| `.holbuild/packages/<package>` | outputs of its dependencies |
| `.holbuild/src/<package>` | sources of its dependencies |
| `.holbuild/checkpoints` | saved HOL states that builds resume from |
| `.holbuild/logs/current/<package>/<theory>` | the latest log of each theory |
| `.holbuild/commands` | a record of each build, see [Command records](machine-interface.md#command-records) |

In the cache directory, which is `--cache-dir`, else `$HOLBUILD_CACHE`, else
`$XDG_CACHE_HOME/holbuild`, else `~/.cache/holbuild`:

| Path | Contents |
|---|---|
| `actions`, `blobs` | cached theories: an entry for each, and their files |
| `hol-toolchains` | built HOLs |
| `theory-modules` | theories' data, and holbuild's own proof code, in a form HOL loads faster, where HOL and Poly/ML support it |
| `checkpoint-store` | heaps with a theory's dependencies loaded, shared by all checkouts |
| `git` | mirrors and checkouts of dependencies |
| `analysis` | the dependencies found in each source |
| `tool-cache` | storage for [tools run from scripts](#giving-tools-files-and-storage) |

It's safe to delete any of these while no holbuild is running. What was there is
built or fetched again.

Several users or workers can share a cache directory only if they run as the
same user: holbuild updates the times of read-only files in it.

Restored `.dat`, `.sig` and `.tr.gz` files are hard links to read-only files in
the cache where the file system allows it. Set `HOLBUILD_NO_BLOB_HARDLINKS=1` to
get copies instead.

## When a cached theory is reused

Keys cover inputs, not outputs, so a theory can be shared only if building it
twice gives the same `Theory.dat`. A script that reads the clock, the
environment or a file it doesn't declare breaks this. The build stays correct,
because holbuild refuses a cached theory whose parents differ from the ones it
has, but everything below that theory misses the cache. Declare the files in
[`extra_deps`](manifest.md#actions), or set `cache = false` for the theory.

A cached theory also records the time limit its proof steps ran under. It is
reused only if that limit was at least as strict as the one you ask for.
`--allow-cache-timeout-discrepancy` drops this condition for the whole build.
To relax it only for dependencies, add `--strict-target-cache-timeouts` and
name the theories to check.

```sh
holbuild build --allow-cache-timeout-discrepancy --strict-target-cache-timeouts \
  --tactic-timeout 1 MyTheory
```

This checks the recorded limit when restoring a target from cache, when using
its installed outputs, and when keeping those outputs after a dependency
rebuild. The check also applies when another named target depends on it.
With no explicit targets, the modifier has no effect.

`--no-cache` makes a build ignore the local and the remote cache. It still skips
theories that are up to date in the project; add `--force` to run those too.

## The remote cache

A remote cache is an HTTP server with the layout Bazel uses, such as
[bazel-remote](https://github.com/buchgr/bazel-remote): files under
`/cas/<sha256>` and entries under `/ac/<sha256>`. It must accept uploads with
`Content-Encoding: zstd`, as bazel-remote does. Builds read from it and publish
what they build to it, including HOL toolchains.

```sh
holbuild --remote-cache https://cache.example.org build MyTheory
```

The setting is taken from `--remote-cache`, else `HOLBUILD_REMOTE_CACHE_URL`,
else `url` under `[remote_cache]` in `.holconfig.toml`.

A build never depends on the remote cache. A miss or an error means building
locally, and a failed upload is a warning. After three requests in a row that get
no response, holbuild leaves the cache alone for 60 seconds and then tries again.
`--prefetch-concurrency` sets how many entries are downloaded at once, ahead of
the build. Workers are stricter: [`exec-action`](worker-formats.md#exec-action)
reports a cache that doesn't answer as a failure.

A HOL toolchain is restored only onto a machine that matches the one that built
it: the HOL commit and build arguments, the operating system, architecture and C
library, the Poly/ML runtime and the path of `poly`, and the directory the
toolchain is installed in. In practice, machines that share toolchains use the
same user name or the same `HOLBUILD_CACHE`.

### Credentials

Put a user name and password in a file in curl's configuration syntax, readable
only by you:

```text
user = "build-user:secret-password"
```

Name it in `HOLBUILD_REMOTE_CACHE_CURL_CONFIG`, or in `curl_config` under
`[remote_cache]` in `.holconfig.toml`. Never put credentials in the manifest.
A URL of the form `https://user:password@host` works too, but other users can
see it in the process list.

holbuild uses libcurl if it finds version 7.68 or later, and the `curl` command
otherwise. With libcurl it reads only `user` from the file. If the file sets
anything else, holbuild says so and uses the `curl` command, which reads all of
it. `CURL_CA_BUNDLE`, `SSL_CERT_FILE` and `SSL_CERT_DIR` choose the certificates
to trust.

### Several servers

`--remote-cache` takes a list of URLs, separated by commas. Each entry has a home
server, chosen by its key and the URLs. Others take over when that one doesn't
answer. For this to work:

- Every client and worker must give the same list with the same spelling. Another
  host name for a server is another server.
- The servers should share one backing store. Reads stop at the first "not
  found", so an entry that is only on another server is missed.

A client that is closer to some of the servers can name them in
`HOLBUILD_REMOTE_CACHE_PREFERRED_URLS`, and uses those first.

A list can also be discovered while holbuild runs: see
[Cache membership](../remote-exec/README.md#cache-membership).

#### How a server is chosen

Another program that shares such a cache must follow these rules, as the
coordinator and workers in [`remote-exec/`](../remote-exec/README.md) do.

**Names.** URLs in the list can be separated by commas or white space. Trailing
slashes and repeated URLs are dropped. A server's name is its URL without the
`user:password@` part.

**Order.** For a request to `/ac/<digest>` or `/cas/<digest>`, compute the SHA-256
of `<name>:<digest>` for each server, and sort from highest to lowest. If two are
equal, the alphabetically first name goes first. Then move the preferred servers to
the front, keeping the order within each group.

**When a server doesn't answer.** No connection, a timeout, and the statuses 429
and 5xx all count as no answer.

| Request | Goes to |
|---|---|
| ordinary read | the servers in order until one answers; "not found" ends it |
| read of something that must exist, such as a worker's inputs or the result of a finished action | all servers in order; after two say "not found", the others are asked together with `HEAD` |
| write | the first, then the second; further ones only if neither sent any HTTP response |

A server that refuses to store a file under `/cas/` with status 403 or 405 is
skipped: the write goes on to the next one, and it isn't counted as the first or
second.

If some servers say "not found" and the others don't answer, an ordinary read
counts as "not found", so the theory is built and published again. A read of
something that must exist fails instead, because a server that didn't answer may
have it.

A cached theory whose [time limit](#when-a-cached-theory-is-reused) wasn't strict
enough makes holbuild look for a better entry on the other servers. A worker that
publishes or confirms a theory with a stricter limit also replaces entries with a
weaker one on the servers it can reach. It does so only if their outputs are the
same, or differ just in the `.dat` file, and never adds an entry to a server that has
none.

An entry for a [script run](remote-builds.md#running-a-script-on-workers) can
outlive its output files. After a missing output, readers revalidate the entry
to pick up repairs behind a cache proxy. The selected entry supplies any size
checks for its output downloads. A worker revalidates a missing entry on each
destination before inserting a result. A rerun repairs remote entries only
where a referenced file is confirmed missing. A complete conflicting result
blocks repair. A matching result whose files are available can be accepted
when another replica is temporarily unavailable and no entry needs repair.
An unreadable result or a failed repair reports cache unavailability.
The local cache preserves the old entry if an output cannot be read. It can
replace the entry when a file is missing or its digest differs.

## What you trust

**Whoever writes to a cache can run code in your builds.** Cached toolchains are
programs and cached theories are loaded into HOL. The hashes detect damage, not
a malicious writer. Use HTTPS and let only builds you trust write.

**Whoever writes to a checkout can publish results under real keys.** holbuild
believes what it finds in `.holbuild`, and theory scripts run with your
permissions. Build a checkout you don't trust in a container or as another user,
with a cache and workers that trusted builds don't use.

## Archives

An archive carries cached theories to a machine that has no access to your
cache:

```sh
holbuild build MyTheory
holbuild export -o my-build.hbx MyTheory
# on the other machine:
holbuild import my-build.hbx
```

`export` writes the outputs of the targets and of everything they depend on, and
fails if one of them isn't built; `--build` builds them first. `import` puts them
in the local cache, where the next build finds them. Import only archives you
trust.

An archive is a tar file in the format `holbuild-hbx-v2`. `holbuild-cache/` has the
files and entries in the cache's layout, and lists the entries of each package:
those of the project in `project/`, and those of its dependencies in directories
under `deps/`. `--metadata-out FILE` also writes a JSON file with the archive's
SHA-256, size, targets and packages.

## Giving tools files and storage

These two options are for tools that theory scripts run, such as a proof search
that uses an index of earlier theorems. Neither is part of a theory's key, so
**what the script produces must not depend on them**. A file that affects the
result belongs in [`extra_deps`](manifest.md#actions).

`build --tool-cache NAME` gives a tool a directory it can read and write, in
`HOLBUILD_TOOL_CACHE_DIR`, which lasts from one build to the next. Locally it is
`tool-cache/NAME` in the cache directory, and holbuild never cleans it. On a
remote worker it is filled from the remote cache before the theory runs and saved
afterwards, separately for each set of dependencies, and is limited to 16 files
and 256 MiB. Write files under a temporary name and rename them, and expect the
directory to be empty at times or to hold another theory's files.

`build --scratch-input FILE` gives a tool a file to read. `HOLBUILD_SCRATCH_INPUT`
holds its path. If you give the option several times, the variable holds all the
paths in order, separated by `:`, and no path may contain a `:`.

## Cleaning up

Builds clean up by themselves. After a successful `build`, `heap`, `executable`,
`export --build` or `import`, holbuild removes old state

- from the project, once 1000 theories were built or restored in it since the
  last time;
- from the cache, once 10 GiB were written to it since the last time.

What wasn't used for 7 days goes, and so do the oldest checkpoints of a project while
they take more than 5 GB. Automatic cleaning keeps the latest logs,
gives way to another holbuild that is using the same files, and never makes a
command fail. It doesn't run after `check`, `run`, `repl`, `build --dry-run`,
`--watch`, `--detach` or `--no-checkpoint-saves`. Change the thresholds under
[`[gc]` in `.holconfig.toml`](manifest.md#local-configuration), or set
`HOLBUILD_AUTO_GC=0` to turn it off.

To clean now:

```sh
holbuild gc                       # this project and the cache
holbuild gc --retention-days 2    # keep less
holbuild gc --clean-only          # only this project
holbuild gc --cache-only          # only the cache, from any directory
holbuild gc --toolchains-only     # only unused HOLs, from any directory
```

To hold the cache to a size instead of an age:

```sh
holbuild gc --cache-only --cache-limit-gb 100 --cache-min-free-gb 20
```

This removes toolchains and saved states first, the least recently used ones
before others, and cached theories only if that isn't enough. It fails if it
can't reach the limits. The size leaves out Git checkouts, source analyses, tool caches
and temporary files.

`gc` never removes a HOL that a running holbuild uses. If it removes one that a
heap you exported was built on, export the heap again before you use it. A
project's checkpoints are also held to a size, 5 GB unless
`checkpoint_limit_gb` in `.holconfig.toml` says otherwise.

## The plan record

holbuild remembers what it found when it planned a build, in `.holbuild/plan`,
and next time looks again only at files that changed. There is one case it can't
see: if you add, remove or replace files by hand inside HOL or a dependency that
holbuild checked out at its pinned commit, the next build may not notice. Use an
[override](manifest.md#overrides) to work on a dependency.

If you suspect the record, `HOLBUILD_PLAN_RECORD=off` ignores it, and
`HOLBUILD_PLAN_RECORD=check` plans both ways and fails if they differ.
`--verbose` says which way a build was planned.
