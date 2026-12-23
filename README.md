# holbuild

`holbuild` builds [HOL4](https://hol-theorem-prover.org) projects. You describe
a project in one file, `holproject.toml`: its sources, the exact HOL revision it
needs, and the other projects it depends on. `holbuild MyTheory` then fetches
and builds whatever is missing, HOL included, and builds your theory.

If you know Holmake, these are the differences:

- **HOL is part of the project.** The manifest names a HOL commit, and holbuild
  builds that HOL once per machine and reuses it. `HOLDIR` isn't used, so
  everyone who builds the project uses the same HOL.
- **You name theories, not files.** There are no Holmakefiles or `INCLUDES`:
  holbuild finds the sources under the directories you list and works out their
  dependencies. Its outputs go in `.holbuild/`, not beside your sources.
- **Proofs run step by step.** A failure names the tactic and shows the goals it
  was given, each step has a time limit (2.5 seconds unless you change it), and
  the next build resumes from the last good step of a failed proof.
- **Results are cached** by the content of their inputs. Another checkout, or
  another machine sharing a remote cache, restores a theory instead of
  rebuilding it.

**Status.** holbuild is used daily on large HOL projects but is still
experimental: the manifest format and the command line can change between
releases.

## Install

### From a release

There are archives for Linux x86_64 (glibc 2.35 or newer) and Apple Silicon
(macOS 15 or newer) on the
[releases page](https://github.com/HOL-Theorem-Prover/holbuild/releases). On
other machines, build from source. Unpack the archive and put its `bin` directory
on your `PATH`:

```sh
tar -xzf holbuild-vX.Y.Z-linux-x86_64.tar.gz
export PATH="$PWD/holbuild-vX.Y.Z-linux-x86_64/bin:$PATH"
holbuild --version
```

Keep the unpacked directory in one piece: the program loads files from its
`share/holbuild`.

### From source

```sh
git clone https://github.com/HOL-Theorem-Prover/holbuild.git
cd holbuild
make
make install      # to ~/.local; set PREFIX to change it
export PATH="$HOME/.local/bin:$PATH"      # or $PREFIX/bin
```

Either way you need Git, [Poly/ML](https://github.com/polyml/polyml) with `poly` and
`polyc` on your `PATH`, and what else HOL needs to build. holbuild is tested with
Poly/ML 5.9.2.
[Building projects](docs/building.md#installing) has the details: checksums,
other install locations, and completion for Bash, Zsh and Fish.

## A first project

Make a directory with these two files.

`holproject.toml`:

```toml
[project]
name = "example"

[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "07f506c1fe2ddbc1f76473a7262cfdca5d9f21e3"

[build]
members = ["src"]
```

`src/doubleScript.sml`:

```sml
Theory double
Ancestors arithmetic

Definition double_def:
  double n = n + n
End

Theorem double_even:
  EVEN (double n)
Proof
  rw[double_def, EVEN_DOUBLE]
QED
```

Then, in that directory:

```sh
holbuild
```

The first build also builds HOL, which takes a while. Later builds, in this
project or any other with the same HOL revision, reuse it.

## Everyday commands

```sh
holbuild                          # build the project's default targets
holbuild doubleTheory             # build one theory and what it needs
holbuild --dry-run                # say what would be built
holbuild --watch doubleTheory     # rebuild whenever a source changes (Linux)
holbuild repl --from doubleTheory # HOL with the theory and its ancestors loaded
holbuild check doubleTheory       # report cheats, oracles and new axioms
holbuild clean doubleTheory       # remove a theory's local outputs
holbuild gc                       # remove old build state and unused HOLs
```

A build carries on past a failed theory with everything that doesn't depend on
it, and lists all failures at the end. Useful options:

- `-j N` runs N jobs at once. The default is half the processors.
- `--tactic-timeout SECONDS` changes the time limit of a proof step, and `0`
  removes it. Set `tactic_timeout` under `[build]` to change it for the project.
- `--repl-on-failure` opens HOL at the failed proof.

Each theory's build log is `.holbuild/logs/current/<project>/<theory>/build.log`.

`holbuild --help` lists the commands, `holbuild COMMAND --help` describes one,
and `man holbuild` has every option.

## Choosing the HOL revision

`[dependencies.hol]` must give a full 40-character commit. Any commit from
[HOL](https://github.com/HOL-Theorem-Prover/HOL) will do that is
[recent enough](docs/development.md#supported-hol-versions);
[`vendor/hol/REV`](vendor/hol/REV) holds the one this version of holbuild is
tested with. To move to another, change `rev` and build again.

HOL is built under `~/.cache/holbuild` by default, once for each revision and Poly/ML. To
build it ahead of time, for example in CI, run `holbuild buildhol`.

Theories that come with HOL's default build need no declaration. Theories from
its `examples/` do: see
[Dependencies](docs/manifest.md#dependencies).

## Depending on another project

Add the project's repository and commit. The name must be the one in its own
manifest:

```toml
[dependencies.otherproject]
git = "https://github.com/example/otherproject"
rev = "0123456789abcdef0123456789abcdef01234567"
```

Its theories can then be used as ancestors like your own. To build against a
checkout on your disk while you work on both, put this in `.holconfig.toml`,
which is for your machine and isn't committed:

```toml
[overrides.otherproject]
path = "../otherproject"
```

## Documentation

For users:

- [The manifest](docs/manifest.md): every setting in `holproject.toml` and
  `.holconfig.toml`, generated sources, heaps
- [Building projects](docs/building.md): installing, HOL toolchains, builds,
  `check`, `run` and `repl`, offline builds, CI
- [Proofs](docs/proofs.md): proof steps, time limits, failure output,
  checkpoints
- [Caches](docs/caches.md): the local and remote cache, archives, cleaning up
- [Building on remote workers](docs/remote-builds.md)

For programs that work with holbuild:

- [Machine interface](docs/machine-interface.md): exit statuses, JSON events,
  plans, running one theory, probing proofs
- [Worker formats](docs/worker-formats.md): what a remote worker reads and writes
- [Coordinator and workers](remote-exec/README.md): running your own

## Contributing

[DESIGN.md](DESIGN.md) explains how holbuild works and why, and
[AGENTS.md](AGENTS.md) has the coding conventions. Run the tests with
`make test`; [Development](docs/development.md) says what they need and how
releases are made. Bug reports and pull requests are welcome on
[GitHub](https://github.com/HOL-Theorem-Prover/holbuild/issues).
