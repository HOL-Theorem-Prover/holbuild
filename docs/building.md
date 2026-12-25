# Building projects

How holbuild is installed, where it gets HOL from, and what its everyday
commands do. `man holbuild` lists every option.

- [Installing](#installing)
- [HOL toolchains](#hol-toolchains)
- [Building](#building)
- [Checking for cheats and axioms](#checking-for-cheats-and-axioms)
- [Fingerprints](#fingerprints)
- [Run and repl](#run-and-repl)
- [Inspecting a project](#inspecting-a-project)
- [Building offline](#building-offline)
- [Sharing a machine's memory](#sharing-a-machines-memory)
- [Continuous integration](#continuous-integration)

## Installing

### Release archives

Each [release](https://github.com/HOL-Theorem-Prover/holbuild/releases) has:

- `holbuild-vX.Y.Z-linux-x86_64.tar.gz`, for glibc 2.35 or newer
- `holbuild-vX.Y.Z-macos-arm64.tar.gz`, for macOS 15 or newer
- `SHA256SUMS`, to check the archives with `shasum -a 256`

An unpacked archive works from any directory, and `bin/holbuild` can be a symbolic
link to it, but `bin` and `share` must stay together. Read the manual page with
`man -l share/man/man1/holbuild.1`, or add `share/man` to `MANPATH`.

The program contains its own Poly/ML, so `holbuild --version` works without one.
To build HOL you need `poly` and `polyc`, and what else HOL requires. The exact
Poly/ML that holbuild is tested with is the default in
[`setup-polyml`](../.github/actions/setup-polyml/action.yml).

`share/holbuild` has the licences of holbuild, SML/NJ and Poly/ML. The release
also has the Poly/ML sources the programs were built with, as
`polyml-<tag>-source.tar.gz`, configured with `--disable-shared --without-gmp`.

### Building from source

`make` needs only Poly/ML. The few HOL files it compiles are in `vendor/hol`.

```sh
make
bin/holbuild --version
make install
export PATH="$HOME/.local/bin:$PATH"
```

Three settings choose a Poly/ML that isn't on your `PATH`:

| Setting | Chooses |
|---|---|
| `make POLYC=/path/to/polyc` | the compiler that builds holbuild |
| `make POLY=/path/to/poly` | the `poly` used while building it, by default the one beside `POLYC` |
| `HOLBUILD_POLY=/path/to/poly` | the `poly` that holbuild builds and runs HOL with |

`make install` installs to `~/.local`, with the program in `~/.local/bin`. `PREFIX`, `BINDIR`, `MANDIR`, `DATADIR` and
`DESTDIR` change that. If you move an installation, keep `bin` and `share`
together. With your own `BINDIR` or `DATADIR`, the program is rebuilt to look for
its files there and can't be moved.

### Shell completion

`make install` also installs completion for Bash, Zsh and Fish. It completes
commands, options, theories, groups and heaps, and never builds or fetches
anything.

- Bash (with bash-completion) and Fish find it if `PREFIX` is `~/.local` or
  `/usr/local`.
- Zsh needs this in `~/.zshrc`:

  ```sh
  fpath=("$HOME/.local/share/zsh/site-functions" $fpath)
  autoload -Uz compinit && compinit
  ```

Without installing, load `completions/holbuild.bash` or
`completions/holbuild.fish` with `source`, or add `completions` to `fpath`. `BASHCOMPDIR`,
`ZSHCOMPDIR` and `FISHCOMPDIR` change where the files are installed.

## HOL toolchains

holbuild builds the HOL that `[dependencies.hol]` names and calls the result a
toolchain. It is kept in the cache directory, so all your projects with the same
HOL and Poly/ML share it. `HOLDIR` and `HOLBUILD_HOLDIR` are ignored.

`holbuild buildhol` builds the toolchain without building your project, and prints
its path. Any other command that needs it does the same. If another holbuild is
already building it, yours waits and says so.

Only HOL's core is built at first. The other theories in HOL's default build are
built when your project needs them, under the package name `hol`. To work on HOL
itself, use Holmake.

`buildhol --restore-only` takes the toolchain from the cache or the
[remote cache](caches.md#the-remote-cache), and fails with status 75 rather than
build it. It starts the restored HOL once to check it. With `--remote-only` too it
starts no HOL, for a machine whose builds all run on
[remote workers](remote-builds.md). `holbuild buildhol` then checks that HOL before
its first use on this machine, and `buildhol --restore-only` replaces one that
doesn't start.

Without a remote cache, a file can carry the toolchain to another machine:

```sh
holbuild buildhol --archive-out hol.tar              # on the machine that has it
holbuild buildhol --restore-only --archive hol.tar   # on the other one
```

HOL's path is part of the build, so the cache directory must have the same path on
both machines, and Poly/ML, the C library and the platform must match too.
`buildhol --archive-id` prints a hash of all this without building anything. Two
machines that print the same one can use each other's archives. Writing and
restoring an archive need GNU tar as `tar` on `PATH`. macOS comes with another one.

### Proof traces

`holbuild build --trknl MyTheory` uses HOL's tracing kernel and writes a trace of
each theory's proofs to `MyTheory.tr.gz`, beside its other outputs. The tracing
HOL is a separate toolchain, and `buildhol --trknl` prepares it. It needs a
Poly/ML with support for exporting traces, such as the `exportSmall` branch of
[digama0/polyml](https://github.com/digama0/polyml), named in `HOLBUILD_POLY`.

These builds have no proof steps or checkpoints unless you give an option that
needs them, such as `--tactic-timeout` or `--repl-on-failure`.

## Building

`holbuild` alone builds the project's
[default targets](manifest.md#sources-and-default-targets). `build` is the default
command, so `holbuild MyTheory` is `holbuild build MyTheory`. A target is:

- a theory or module, such as `MyTheory` or `MyLib`
- a source file, such as `src/MyScript.sml`, relative to where you are
- a [group](manifest.md#groups), such as `@generated`

If one target fails, holbuild still builds everything that doesn't depend on it,
then lists all failures and exits with status 1. `--fail-fast` stops at the first
one instead. A theory's log is
`.holbuild/logs/current/<package>/<theory>/build.log`.

Global options such as `-j` and `--json` go before the command. Options of a
command go after it.

### Building again

holbuild skips a theory whose sources, inputs and dependencies haven't changed.
A comment in an ancestor doesn't count: if a rebuilt theory has the same contents
as before, what depends on it isn't built again.

| To | Run |
|---|---|
| run a theory although nothing changed | `holbuild build --force=theory MyTheory` |
| do so for all theories of the project | `holbuild build --force=project` |
| do so for its dependencies too | `holbuild build --force` |
| not use the caches | `holbuild build --no-cache` |
| run a theory from its first line | `holbuild clean MyTheory`, then `holbuild build --force=theory MyTheory` |

`--force` alone may resume a failed proof from its
[checkpoint](proofs.md#checkpoints). `clean` removes a theory's outputs and
checkpoints from the project, but not from the cache.

### Checking an edit

- `--watch` builds, then builds again whenever a source or a manifest changes. It
  needs `inotifywait`, so it works on Linux only.
- `--check-only` runs the scripts of the targets and says whether they pass, but
  writes no outputs for them. A target that is up to date passes without running,
  and what the targets depend on is built as usual. It doesn't notice a problem in
  exporting the theory.
- `--dry-run` says what would be built. It plans on this machine. With `--remote-only`
  it fails with status 75 rather than build HOL first.

## Checking for cheats and axioms

```sh
holbuild check MyTheory OtherTheory:my_theorem
```

This builds the theories if needed and prints a line for each problem:

```text
MyTheory.my_theorem: cheat
MyTheory.other: undischarged hypotheses
DepTheory.my_axiom: axiom
mypkg:src/MyScript.sml:12: kernel bypass: disk_thm
```

- A theorem that depends on an oracle, such as `cheat`, or has hypotheses left.
- An axiom in the theory or its ancestors, HOL's own aside. A stored theorem
  doesn't record which axioms it uses, so all of them are listed.
- A use, in the project's sources and those of its dependencies, of a function
  that can make a theorem without a proof, such as `Thm.disk_thm`. This finds
  careless uses, not hidden ones.

It exits with status 0 if there is nothing to report and prints
`MyTheory: clean (N theorems)`.

`check` doesn't apply time limits to proof steps, and reads what was recorded when
the theory was built, perhaps in another checkout. Run
`holbuild build --force=theory --no-cache MyTheory` first if you want it built here.

## Fingerprints

A fingerprint is a hash of a statement. Compare them before and after a change to
see whether any definition or theorem now says something else:

```sh
holbuild check --fingerprint MyTheory | grep '^fingerprint' > before.txt
```

There is a line for each axiom, definition and theorem stored in the theories you
name and all their ancestors, HOL included. The fields are separated by tabs:

```text
fingerprint  MyTheory  theorem  my_theorem  3f1c…  cheat
```

They are the theory, the kind (`axiom`, `definition` or `theorem`), the name, the
fingerprint, and the oracles separated by commas, or `-`. The lines are sorted.
Other output goes to the same stream, hence the `grep`.

The fingerprint is the SHA-256 of the statement with its hypotheses. It uses the
theory and name of constants and types, and ignores the names of bound variables
and how the statement is printed. `[local]` theorems aren't stored, so they have
none. In any script that holbuild runs, `HolbuildFingerprint.thm` gives the
fingerprint of a theorem, and `HolbuildFingerprint.term` that of a statement.

`--fingerprint` always exits with status 0 if it could load the theories.
`--with-fingerprints` prints the same lines and also does what plain `check` does,
in one run.

Unlike plain `check`, both load the theories in HOL, with the modules in
`[run].loads`. With `--remote-exec URL` that happens
[on a worker](remote-builds.md).

## Run and repl

`holbuild repl` starts HOL with the project's theories available to load, and
`holbuild run script.sml` runs a script in it. Both first build and load the
modules in [`[run].loads`](manifest.md#heaps-and-executables), without proof steps.

Loading the ancestors of a theory can take long. `--from MyTheory` starts HOL from
the state that building the theory saved, with all ancestors loaded, and then
loads the theory. It must come before HOL's own arguments. What you get depends on
what is there:

| Situation | HOL starts with |
|---|---|
| the theory is built and unchanged | its ancestors and the theory |
| only the theory changed, or the project was moved | its ancestors |
| otherwise | the heap in `[run]`, or plain HOL |

holbuild prints which it was, and why. "Otherwise" includes a theory that was
restored from the cache or built only because another target needed it, since only
targets that were built here have saved states. To make one:

```sh
holbuild build --force --no-cache MyTheory
```

A saved state sets HOL's traces `TheoryPP.include_docs` and
`TheoryPP.include_html_docs` back to their defaults.

If you give scripts and no `--from`, holbuild chooses the theory: the one with the
most ancestors among those the scripts use.

Other arguments go to HOL. The exceptions are holbuild's global options, `--help`,
and options of the Poly/ML runtime such as `--maxheap`, which don't reach HOL.

## Inspecting a project

`holbuild context` shows how the project was resolved: its packages, where they
come from and the toolchain. It may fetch dependencies but doesn't build HOL or run
generators. For each dependency that came from a Git repository it prints a line
with the path of the shared checkout, for programs that prepare a cache:

```text
package-cache-checkout: <name> <path>
```

`holbuild execution-plan MyTheory:my_theorem` shows how a proof is split into
[steps](proofs.md#proof-steps).

If you mistype a target, a command or a theorem, holbuild suggests up to three
names that are close.

## Building offline

`--offline`, or `HOLBUILD_OFFLINE=1`, makes holbuild use only what is on the
machine. Prepare the project first, with the same cache directory:

```sh
holbuild buildhol
holbuild build MyTheory
holbuild --offline build MyTheory
```

Anything missing is an error that names it. The remote cache configured in the
environment or `.holconfig.toml` is ignored, and `--remote-cache` and
`--remote-exec` are refused.

This covers what holbuild itself does. Generators and scripts can still use the
network.

## Sharing a machine's memory

`-j` limits one holbuild, and `--max-heap MB` limits the heap of each HOL it
starts. If several holbuilds run on one machine, give all of them the same
directory:

```sh
holbuild --cooperate-dir /var/lib/holbuild-memory build
```

Each HOL process then reserves some memory, and starts only when

- the reservations of all processes that use the directory fit in the budget, and
- the machine has enough memory available, with some to spare.

A process that waits shows as "waiting for memory". One that reserves more than the
whole budget fails at once. Nothing is checked once a process has started, so it can
still use more than it reserved.

| | Default | Change it with |
|---|---|---|
| reservation | `--max-heap`, but at most 3072 MB | `--child-charge MB` |
| budget | three quarters of the machine's memory, or all but 30 GiB on a machine with more than 120 GiB | `--machine-max-mem MB`, at first use |

`--machine-max-mem` writes the budget to `budget` in the directory, in bytes. To
change it later, or go back to the default:

```sh
cd /var/lib/holbuild-memory
flock lock sh -c 'echo BYTES > budget.new && mv budget.new budget'
flock lock rm budget
```

- **Several users.** Create the directory on a local file system, writable by all
  of them, for example with mode `1777`.
- **Containers.** Limits set with cgroup v2 are respected. holbuild can't see
  other kinds of limit, so set `--child-charge` to what a process can reach.
- **macOS.** holbuild can't tell how much memory there is, so only the
  reservations count. Set the budget with `--machine-max-mem`, and `--max-heap` or
  `--child-charge`. A reservation is then `--max-heap` plus 1 GiB.

Builds, `run`, `run-action`, fingerprint checks and `call` take part. `repl` and
building HOL don't. `HOLBUILD_COOPERATE_DIR` is the same as the option. holbuild gives up if it
can't lock the directory for `HOLBUILD_COOPERATE_LOCK_TIMEOUT` seconds, 600 unless
you set it. `0` waits for ever.

## Continuous integration

A job needs holbuild, Poly/ML and the project:

```sh
holbuild buildhol
holbuild build
```

Keep `hol-toolchains` in the [cache directory](caches.md#where-things-are) between
jobs, or use a remote cache, or each job builds HOL again. A saved toolchain is
used only with the same HOL commit and Poly/ML at the same path. Setting `HOLDIR`
has no effect.
