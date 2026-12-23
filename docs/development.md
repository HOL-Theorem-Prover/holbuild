# Developing holbuild

How to test holbuild, which HOL versions it supports, and how a release is made.
[DESIGN.md](../DESIGN.md) explains how it works, and [AGENTS.md](../AGENTS.md) has
the coding conventions.

- [Tests](#tests)
- [Supported HOL versions](#supported-hol-versions)
- [Releases](#releases)

## Tests

Build with `make`, then:

```sh
make test                                   # everything
make test TESTS="manpage complete"          # some of tests/cases
HOLBUILD_TEST_JOBS=4 make test              # how many at a time, by default all processors
.githooks/pre-commit --check-shell          # the checks of shell scripts that CI runs
```

The first run builds HOL, or takes it from your cache. The tests need Python 3.12 or
newer as `python3`. On Linux they also need `strace` and `inotifywait`, and
OpenSSL 3 for one case that is otherwise skipped. The shell checks need
[uv](https://docs.astral.sh/uv/). `git config core.hooksPath .githooks` runs the
checks at each commit.

By default the tests use the HOL commit in `vendor/hol/REV`. To use another one, or
a HOL you have already built at that commit:

```sh
env -u HOLDIR -u HOLBUILD_HOLDIR HOLBUILD_TEST_HOL_REV=<full commit> make test
HOLDIR=/path/to/HOL make test
```

Unless you set `HOLBUILD_PLAN_RECORD`, the tests set it to `check`, so each plan
made from [the record](caches.md#the-plan-record) is compared with a full one.

`make golden-key-dump-check`, which is part of `make test`, fails if the cache keys
of a small project changed. A change of keys makes everybody build everything
again, and makes the release a [breaking](#breaking-releases) one.

The coordinator and worker have [their own tests](../remote-exec/README.md#tests).

## Supported HOL versions

holbuild looks at what the installed HOL offers, not at its version. CI tests these
commits:

| Commit in | Tested with |
|---|---|
| `vendor/hol/REV` | all tests |
| `tests/HOL_LEGACY_TACTICS_REV`, the oldest supported | tests of proof steps |
| `tests/HOL_PROOF_STEP_PLAN_REV` | the same tests |
| `tests/HOL_THEORY_MODULES_REV` | tests of loading theories as modules, with `HOLBUILD_TEST_REQUIRE_THEORY_MODULES=1` so that they can't be skipped |

`vendor/hol` has the few HOL files that holbuild itself is compiled from. To update
them and the commit:

```sh
tools/update-vendored-hol.sh [--from /path/to/HOL] <full commit>
```

## Releases

Pushing a version tag makes a draft release. Nobody gets it until it is published,
because installations follow the latest published release. In between, try it on the
projects that use holbuild.

1. Set the version in `sml/version.sml` and merge that to `master`.
2. [Compare the cache keys](#comparing-cache-keys) of the projects that use
   holbuild.
3. Check that **CI** passed on the commit you will tag.
4. Tag it. The tag must be `v` and the version:

   ```sh
   version=X.Y.Z
   git tag -a "v$version" <full commit> -m "holbuild v$version"
   git push origin "v$version"
   ```

5. The **Release binaries** workflow builds the archives and tries them on clean
   machines without Poly/ML. It also puts a coordinator under load. If all of that
   passes, it makes the draft, with the archives, `SHA256SUMS` and the Poly/ML
   sources.
6. Build the projects that use holbuild with the draft. If they pass, publish it:

   ```sh
   gh release edit vX.Y.Z --draft=false --latest
   ```

To build the archives again, rerun the workflow of the tag. It replaces the files
and leaves the notes alone. The workflow also runs on pull requests that change
packaging, and when started by hand, but then publishes nothing.

### Breaking releases

A release is breaking if, since the latest published one,

- the golden cache keys changed, so that it can't use what the old one cached, or
- a commit has a line like this in its message, which says what users must change:

  ```text
  Breaking-change: switch scripts that export source snapshots to a source archive tool
  ```

  Add it when you change a default, an option or the manifest so that users must
  adapt.

`tools/release-breaking.sh BASE TAG` prints the reasons. The workflow puts them in
the draft's notes.

To publish one:

1. Fill the remote cache: build each project's default branch with the draft, with
   the options its CI uses.
2. In each project, open a pull request that moves it to the new version, and wait
   for its CI.
3. Publish the draft with a line in its notes that starts with `Consumers ready:`,
   merge those pull requests, and update everything else that follows the latest
   release, all in one go. Publish older drafts first with `--latest=false`, or
   delete them.

   ```sh
   gh release edit vX.Y.Z --draft=false --latest --notes-file notes.md
   ```

A breaking release published without that line is turned back into a draft by the
workflow. So is any release whose load test of the coordinator failed. If one gets
out by mistake, run `gh release edit vX.Y.Z --draft=true`, then undo the update
wherever it was adopted.

### Comparing cache keys

The golden keys cover one small project, so compare those of real ones before you
tag. In a fresh checkout of each, with its remote cache configured:

```sh
tools/release-key-inventory.sh /path/to/published/holbuild \
  /path/to/new/bin/holbuild [action-spec options and targets...]
```

This lists the theories that the published release finds in the cache and the new one
doesn't. Give the options that the project builds with, since they matter. The exit
status is 1 if there are any, 75 if `--remote-only` finds no HOL, and otherwise 2 or more for
an error. If there are any, the release is breaking: add a `Breaking-change:` line
to a commit before you tag.
