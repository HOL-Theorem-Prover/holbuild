# The manifest

A project is a directory with a `holproject.toml`. This page describes every
setting in it, and in `.holconfig.toml`, which holds the settings of your own
machine. Unknown settings are errors in both.

- [Finding the manifest](#finding-the-manifest)
- [Project](#project)
- [Dependencies](#dependencies)
- [Sources and default targets](#sources-and-default-targets)
- [Groups](#groups)
- [Time limits](#time-limits)
- [Actions](#actions)
- [Files a script writes](#files-a-script-writes)
- [Generated sources](#generated-sources)
- [Heaps and executables](#heaps-and-executables)
- [Local configuration](#local-configuration)

Paths are relative to the directory of the manifest, and can't be absolute or
contain `..` unless this page says otherwise.

## Finding the manifest

holbuild looks in the current directory and then in each parent, and uses the
first manifest it finds. `--source-dir PATH`, or `HOLBUILD_SOURCE_DIR`, starts
the search elsewhere. Outputs go in `.holbuild/` beside the manifest, or in the
current directory if you chose the source directory this way.

A manifest can also be called `holbuild.toml`, which wins over a
`holproject.toml` in the same directory. Use that name if the project needs a
`holproject.toml` for Holmake, which reads that file with settings of its own.
The two are never merged.

A subdirectory with a manifest is a project of its own, and its sources aren't
part of the outer one.

## Project

```toml
[holbuild]
minimum_version = "0.15.0"

[project]
name = "example"
```

- `project.name` is required. Projects that depend on this one use the same name.
  It can contain letters, digits, `_`, `.` and `-`.
- `project.version` is optional and only informative.
- `holbuild.minimum_version` makes older versions of holbuild refuse the project.
- `holbuild.schema` is optional, and `2` is its only value.

SML names that start with `Holbuild` are reserved for holbuild.

## Dependencies

```toml
[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "0123456789abcdef0123456789abcdef01234567"

[dependencies.otherproject]
git = "https://github.com/example/otherproject"
rev = "0123456789abcdef0123456789abcdef01234567"
```

A dependency is a Git repository at an exact commit, given as 40 lowercase
hexadecimal digits. Branches, tags and version ranges aren't supported, so a
build never changes because someone pushed to a dependency. The name in brackets
must be the `project.name` of the dependency. For package dependencies, `git`
can also be an absolute path or a relative path containing `..`. A relative
Git path starts at the top-level project's source directory, including when a
dependency declares it.

Dependencies bring their own dependencies. If two projects need the same one,
they must agree on its source and commit. There is exactly one `hol` in a build.
The project usually declares it, and a dependency can do so instead.

The dependency named `hol` is built by holbuild itself, see
[HOL toolchains](building.md#hol-toolchains). Everything in HOL's default build
is available without further declarations.

### Part of another dependency

HOL's `examples/` aren't in its default build and mostly have no manifest. To use
such a directory, write a manifest for it in your own project and name both:

```toml
[dependencies.keccak]
from = "hol"
path = "examples/Crypto/Keccak"
manifest = "shims/keccak.toml"
```

- `from` is a dependency with `git` and `rev` in the same manifest.
- `path` is a directory in that dependency.
- `manifest` is a file in your project. It is an ordinary manifest whose paths
  are relative to `path`.

## Sources and default targets

```toml
[build]
members = ["src", "lib"]
exclude = ["src/old", "src/OneOff.sml"]
exclude_globs = ["*/selftest.sml", "*/examples/*"]
roots = ["MainTheory", "@generated"]
```

- `members` are the directories and files where holbuild looks for sources. The
  default is the whole project. Directories that start with `.` and `_build` are
  skipped.
- `exclude` removes files, and directories with everything in them.
- `exclude_globs` removes what matches a pattern. `*` matches any characters,
  including `/`, and `?` matches one. There is no `**` and no `[...]`.
- `roots` are what `holbuild` builds when you name no target: theories or modules
  by name, source files by path, or [groups](#groups). The roots of dependencies
  are built too. If neither the project nor a dependency has roots, `holbuild`
  builds every source of the project.
- `root_groups` is another way to add groups to the roots.
- `install_dependencies_first = true` is for projects whose scripts open the
  `.sig`, `.sml`, `.dat`, `.ui` or `.uo` files of a dependency themselves. A
  remote worker normally fetches these files only when HOL needs them. This makes
  it fetch all of them before HOL starts. It needs holbuild 0.15.16 or later, so set
  `minimum_version`.

Being a member makes a source available. It is built only if it's a target, a
root, or needed by one. `holbuild --warn-unreachable` lists the theories that the
roots don't reach, and `--deny-unreachable` fails if there are any.

## Groups

A group is a name for a set of sources. The name can have letters, digits, `_` and
`-`:

```toml
[build.groups.generated]
include = ["gen/fixtures"]
include_globs = ["gen/*Script.sml"]
exclude = ["gen/fixtures/broken"]
exclude_globs = ["gen/*ExperimentalScript.sml"]
```

`@generated` then stands for these sources in `holbuild @generated`, in `roots`
and in the `objects` of [heaps and executables](#heaps-and-executables). You can't
use it in `deps` or `loads`: a group isn't something HOL can load.

A group needs `include` or `include_globs`. One that matches nothing is an error
unless it has `allow_empty = true`.

## Time limits

Each step of a proof has a [time limit](proofs.md#time-limits), in seconds. `0`
removes it.

```toml
[build]
tactic_timeout = 10.0

[build.theory_tactic_timeouts]
"SlowTheory" = 30.0

[build.root_tactic_timeouts]
"src/BigScript.sml" = 5.0
```

- `tactic_timeout` applies to the whole project. The default is 2.5.
- `theory_tactic_timeouts` applies to one theory, given by name or script path.
- `root_tactic_timeouts` sets a stricter limit for a root and everything it depends
  on in the project. It can't raise a limit. Write the root as in `roots`, or as a
  path if it comes from a group.

`--tactic-timeout` on the command line overrides all three.

## Actions

holbuild finds most dependencies by reading the sources. Where it can't, say so
under the name of the theory or module:

```toml
[actions.MyTheory]
deps = ["MyProjectLib"]
loads = ["SomeHolLib"]
extra_deps = ["data/table.txt"]
```

- `deps` are theories and modules of the project, or of its dependencies, to
  build first.
- `loads` are modules to load before the script runs. holbuild builds those that
  belong to a project, and looks for others on HOL's load path.
- `extra_deps` are files the script reads. A directory or a pattern stands for all
  files in it. When one changes, the theory is built again. `extra_inputs` means the
  same, and holbuild uses both lists.
- `cache = false` keeps the theory out of the local and remote caches.
- `always_reexecute = true` runs the script in every build, and also keeps it out
  of the caches.
- `impure = true` does the same, and never resumes from a saved state of the
  script.

The script runs in a copy of the project's directory structure, so it reaches a
file by its path from the script: `src/FooScript.sml` opens
`../data/table.txt`. A file you don't declare may not be there, and holbuild
doesn't notice when it changes.

You can also declare the files in the script, relative to it. HOL doesn't
define the function, and holbuild only reads the list, so it must be written out:

```sml
fun holbuild_extra_deps (_ : string list) = ();
val () = holbuild_extra_deps ["../data/table.txt"];
```

## Files a script writes

A script that writes files besides its theory declares them in the same way:

```sml
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["results/test.csv"];
```

holbuild then checks that the script wrote them, caches them with the theory and
removes them with `holbuild clean`.

- Paths are relative to the script and can't contain `.` or `..`, so the files are
  in the script's directory or below it. Patterns aren't allowed.
- The contents must be the same each time the script runs. Put times and other
  things that vary in the log, by printing them.
- Two theories can't write the same file.
- When a build changes a file that another theory reads, the next build runs that theory
  again, and only then caches it.
- When such a script has to run, it runs from the start, since a saved HOL state
  doesn't include files.
- If the theory belongs to a dependency, the files go to
  `.holbuild/packages/<dependency>/extra-outputs/`.

The files can be SML sources, as with EmitML. holbuild then builds the theories
that write sources first and looks at the project again. A source that uses such
a module must name the theory that writes it:

```toml
[actions.UseLib]
deps = ["GenTheory"]
```

## Generated sources

For sources made by a program other than HOL:

```toml
[build]
members = ["src", "gen"]

[[generate]]
name = "opcodes"
command = ["python3", "scripts/gen_opcodes.py", "data/opcodes.toml", "-o", "gen/OpcodeScript.sml"]
inputs = ["scripts/gen_opcodes.py", "data/opcodes.toml"]
outputs = ["gen/OpcodeScript.sml"]
```

holbuild runs the command when a build needs one of its outputs, as a source or
in `extra_deps`, and the command, an input or an output has changed since the last
time. The command runs in the project directory, without a shell, and must write
all its outputs. List the program itself in `inputs`, or changes to it go
unnoticed. `deps` names other generators to run first.

With `HOLBUILD_NO_GENERATORS=1` holbuild runs no generator. It uses outputs that are up
to date, and stops with exit status 4 when planning needs one that isn't, before the
command starts. If files change after planning, the run may fail with another status, as
for any failure. This is for machines without the generators' tools, which get the
outputs together with holbuild's records in `.holbuild`.

If several generators are alike, share their settings in a template:

```toml
[generate_templates.packet]
command = ["python3", "tools/packet.py", "{file}.spec"]
inputs = ["tools/packet.py", "{file}.spec"]
outputs = ["{file}Script.sml"]

[[generate]]
name = "packets"
template = "packet"
files = ["gen/Alpha", "gen/Beta"]
```

An entry with `{file}` in it is repeated for each name in `files`. This generator
is one command, `python3 tools/packet.py gen/Alpha.spec gen/Beta.spec`, with two
outputs. A template can set `command`, `inputs` and `outputs`, and a generator
that sets one of these itself replaces the template's whole list. `files` also
works without a template.

## Heaps and executables

```toml
[[heap]]
name = "main"
output = "build/main.heap"
objects = ["MainTheory"]

[[executable]]
name = "runtests"
output = "tests/runtests.exe"
objects = ["runtests"]
main = "main"

[run]
heap = "build/main.heap"
loads = ["MyLib"]
```

- `holbuild heap main` builds the objects and saves a HOL heap with them loaded.
- `holbuild executable runtests` makes a program that calls the function `main`,
  which is also the default.
- `[run]` sets what [`holbuild run` and `holbuild repl`](building.md#run-and-repl)
  start from: a heap, and modules that are built and loaded each time.

Objects are theories, SML modules or groups. They are built without proof steps,
so time limits don't apply to them. Run `holbuild build` to check those.

## Local configuration

Settings for your machine go in `.holconfig.toml` beside the manifest. Don't
commit it.

```toml
[build]
jobs = 16
tactic_timeout = 10.0
checkpoint_limit_gb = 20
exclude = ["worktrees"]
exclude_globs = ["scratch/*"]

[remote_cache]
url = "https://cache.example.org"
curl_config = "/path/to/cache.curl"

[gc]
auto = true
cache_gb = 10
project_builds = 1000

[overrides.otherproject]
path = "../otherproject"
```

- `jobs` is the default for `-j`. Without it, holbuild uses half the processors.
- `tactic_timeout` replaces the one in the manifest.
- `checkpoint_limit_gb` limits the size of `.holbuild/checkpoints`. The default
  is 5.
- `exclude` and `exclude_globs` add to those in the manifest, for this project
  only.
- `[remote_cache]` is described in [The remote cache](caches.md#the-remote-cache).
- `[gc]` controls [automatic cleaning](caches.md#cleaning-up). The values above
  are the defaults.

### Overrides

An override replaces the source of a dependency:

- `path` uses a directory on your disk as it is, including uncommitted changes.
  It is relative to the project.
- `git` fetches the same commit from another repository.

Both can contain environment variables, as in `git = "$OTHER_REPO"`. An override
also applies to dependencies of dependencies. You can't override `hol`, or a
dependency that uses `from`: override the one it is from.

Without an override, a dependency is a checkout that holbuild manages, usually
read-only and shared by your projects. Don't edit it: use `path` to work on a
dependency.
