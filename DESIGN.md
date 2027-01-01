# holbuild design

`holbuild` is a project-level build model for HOL4. The goal is to make HOL
projects understandable to humans and agents: explicit manifests, logical
targets, deterministic dependency resolution, hidden implementation artifacts,
and cacheable builds that never require users to reason about the cache.

## Principles

- Build targets are logical names, not files: `FooTheory`, not `FooTheory.uo`.
- `.uo` and `.ui` are internal ML load artifacts. Users must never request them.
- Project mode is manifest based. `Holmakefile` semantics are not interpreted.
- The source tree is user-owned; build products live under project `.holbuild/`.
- Target build contexts should be produced by holbuild from declared sources,
  predecessor checkpoints, or validated shared dependency state. The external
  implementation currently starts child HOL actions from the project HOL declared
  by `[dependencies.hol]` and keys that base state in the toolchain; eliminating
  the prebuilt-base dependency is a root-HOL transition goal, not current behavior.
- The cache is an optional accelerator. Local `.holbuild/` is the authoritative
  materialized build view.
- When unsure, rebuild. A bad cache hit is worse than a missed cache hit.

## Packages and manifests

Every package in the resolved graph has a manifest. A source file can enter the
build graph only through a declared package root. Manifests are checked against
the current language: unknown fields in recognized tables are rejected and
`[holbuild].minimum_version` is an optional version floor. The legacy schema-2 marker is optional:

```toml
[holbuild]
schema = 2
minimum_version = "0.10.0"
```

Package roots are declared by one of:

- the current project's manifest
- a dependency's own manifest
- an explicit shim manifest supplied by the consumer
- the built-in/root HOL manifest

A project's or dependency's manifest is `holbuild.toml` if the directory has
one, otherwise `holproject.toml`. Root discovery walks from the source
directory to its parents and stops at the first directory holding either file,
so the nearest project wins and only then does `holbuild.toml` take precedence.
The selected file is parsed on its own with the one manifest schema; the two
are never merged and an invalid `holbuild.toml` is not a fallback to
`holproject.toml`. The second name exists because Holmake reads
`holproject.toml` with a different schema, so a project used by both tools
keeps that file for Holmake and adds `holbuild.toml`. This is a compatibility
step; the workspace, sibling-dependency, and shared-schema questions of issue
#110 remain open.

Committed manifests describe what dependency is required. They should not rely on
ambient search paths such as `HOLPATH`, `HOLDIR`, or user include paths. The
current manifest language uses exact git commits plus explicit shim manifests for subtrees that do not have
their own manifest:

```toml
[dependencies.foo]
git = "https://github.com/acme/foo"
rev = "0123456789abcdef0123456789abcdef01234567"

[dependencies.keccak]
from = "hol"
path = "examples/Crypto/Keccak"
manifest = "shims/keccak.toml"
```

Schema 1 path dependencies are intentionally not part of the current model. A
developer's own source for a dependency goes in the uncommitted `.holconfig.toml`,
as `[overrides.<name>]` with a `path` or a `git` repository. That file is
schema-checked and also holds local build settings such as jobs, excludes, and
tactic timeout.

## Dependency-managed mode

The current manifest language provides dependency management. It has intentionally no
solver: dependencies are exact git commits, and duplicate package names must
resolve to the same source or resolution fails. A resolved package graph must
contain exactly one package named `hol`.

```toml
[holbuild]
schema = 2
minimum_version = "0.10.0"

[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "0123456789abcdef0123456789abcdef01234567"

[dependencies.examples]
from = "hol"
path = "."
manifest = "holexamples.manifest.toml"
```

Supported dependency forms are deliberately narrow:

- `git` + `rev`, where `rev` is a lowercase 40-character commit hash
- `from` + `path` + `manifest`, where `from` names a direct git dependency in
  the same manifest, `path` selects a source subtree inside that checkout, and
  `manifest` is a shim manifest relative to the declaring package's manifest
  root. Both paths are relative and cannot contain `..`.

The current manifest language rejects path dependencies, local overrides, Git
manifests, branches, tags, ranges, registry names, and multiple versions.
`[holbuild].minimum_version` is an optional `MAJOR.MINOR.PATCH` version floor.
When present, the running holbuild version must be at least that version; when
omitted, holbuild performs no minimum-version check. The legacy `schema = 2`
marker is optional, and `required_version` is rejected.

For a root project, all dependency source checkouts are materialized once under:

```text
<root>/.holbuild/src/<package>
```

Each is a symbolic link to a read-only checkout shared by every project using
the cache, one per dependency URL and commit:

```text
$HOLBUILD_CACHE/git/checkouts/<sha1 of URL>-<commit>-v2
```

(Releases before 0.14.75 named them without `-v2` and could write a
dependency's extra outputs into them, so those are never used again; checkout GC
still collects them.)

It holds the commit's tree without git metadata, written from the mirror below
with a private index, its files made read-only (directories stay writable, so
`rm -rf` still removes a cache), and renamed into place under
`git/checkouts/.locks/<key>.lock`, so a checkout directory that exists is
complete. Nothing writes into it: builds write to `.holbuild/packages`, and a
dependency whose package (or a `from` shim in its tree) declares generators,
which write into their package's sources, gets a writable copy at
`.holbuild/src/<package>` instead. Holbuild copies the shared tree under its
usage lease, including in offline mode. The copy's pinned revision is recorded
beside its project lock. Existing private copies and Git clones are reused
at their pinned revision. When the shared checkout is unavailable, creating
a private checkout falls back to the online clone path.
Every process that uses a shared checkout holds a shared usage lease,
`git/checkouts/.locks/<key>.usage`, until it exits, and rewrites its
`<key>.last-used` marker; cache GC removes checkouts unused for the retention
period that no process leases, and a link left pointing at a removed checkout
gets it made again on the project's next build.

Dependency package build artifacts live separately under:

```text
<root>/.holbuild/packages/<package>
```

Nested dependency source checkouts use the root graph materialization directory,
not the parent package artifact directory, so resolving `a -> b` creates
`<root>/.holbuild/src/b`, never `<root>/.holbuild/packages/a/.holbuild/src/b`.
For `from` dependencies, the source root is under `.holbuild/src/<from>/<path>`,
but the shim manifest is read from the package that declares the dependency.

A checkout already at its pinned commit is used without network access. Otherwise
the commit is fetched into a bare mirror under `$HOLBUILD_CACHE/git/remotes`.
The mirror name hashes the Git URL. For a relative local package path, holbuild
resolves the top-level project source directory's symlinks and appends the
dependency path. The resulting path is used for both the clone and the mirror
name. Creating a mirror and fetching into it are serialized by a per-mirror
lock, and a new mirror is cloned to a temporary directory and renamed into
place. Publishing a checkout is serialized by
`.holbuild/locks/src/<package>.lock`, and the link (or a clone's HEAD) is
checked again under that lock.
Temporary clones left by killed processes are removed under the lock that
guards them, and a process waiting on either lock names the pid holding it.
Every process that uses a checkout holds a shared lease,
`.holbuild/locks/src/<package>.lease`, until it exits; replacing a checkout at
another commit takes the lease exclusively and fails while another process holds
it, so no process replaces a tree another one is reading.

The reserved `hol` package is the project HOL toolchain. It is
materialized and built at a canonical shared cache path
`$HOLBUILD_CACHE/hol-toolchains/<key>/hol`; upstream HOL does not need a
manifest, because holbuild uses its built-in HOL manifest for package
metadata. `context` resolves the path but does not build HOL. Commands that need
HOL use the shared cached tree as the project HOL toolchain and build it on
demand with:

```sh
${HOLBUILD_POLY:-poly} --script tools/smart-configure.sml
bin/build --no-helpdocs
```

A built HOL checkout is expected to contain `bin/hol`, `bin/build`, and
`bin/hol.state`, and must be git-clean ignoring ignored build products. If a
shared cache entry is dirty or incomplete, holbuild refuses to use it until the
user removes it manually. The cache key includes the HOL revision, the Poly/ML
runtime (release and architecture variant), the resolved `poly` executable
path, build arguments other than `-j`, and cache format version.

Theory modules are an optional local cache under
`$HOLBUILD_CACHE/theory-modules`. When the installed HOL exposes the loader
API, each child configures it with its exact base saved state. A child that
loads a theory from its `.dat` file saves the decoded theory as a module (a
few per process, since each save costs more the more is loaded), and later
loads use it, still registering the theory and running its load hooks in the
usual order. Missing or incompatible modules fall back to the `.dat` file.
Modules depend on the host's base saved state, so they stay outside portable
theory artifacts and action keys; cache GC and remote-worker byte limits
account for them separately.

The store also keeps the proof runtime compiled, as one module per toolchain
and version of the runtime's sources (`sml/exec/proof_runtime_module.sml`). A
script run from a deps heap loads it instead of compiling the runtime, and
compiles the sources if it's missing or doesn't load. The module holds the
runtime as functors, which the script applies to the heap's own
`HolbuildRuntime` and `HolbuildCheckpointSaveRuntime`: a checkpoint save copies
the state a process took from a module, and code running at that moment would
keep writing to the original. A local build writes the module before its first
theory child, `write-modules` before the listed theories, and a remote worker in
the writer below. `call` and `run-theory` only load it.

On a remote worker an action only reads the store, so that no action can
plant a module another one loads. After a theory action's result, built
or failed, the worker first fetches from the remote cache the missing
modules of the theories the action loads that another worker published, then
has a child that runs no project code write those still missing,
from their restored `.dat` files alone, moves into the store only the files
named for those theories' `.dat` files, and publishes them. A published
module's key names the toolchain's exact identity (its HOL state, so the base
state the module is saved against), the store and the theory's `.dat`
contents; a fetched one is stored only under the file name it is listed for. The action itself loads what the store lacks from
`.dat` files, so it never waits for the writer. The writer goes last after
the result, once the action's directory is emptied, and stops 100 s after
the result, before the worker's kill at 120 s; HOL writes each module whole,
so the modules a stopped writer finished are stored.
Each HOL toolchain has its own directory in the store, named by its HOL
directory (on a worker, by the toolchain's repository, commit and kernel).
A worker may trust any HOL repository and the writer runs the toolchain's
own code, so a toolchain can write only the modules its own actions load.

## Main binary and project-HOL helper direction

The intended split is that `bin/holbuild` becomes a portable build coordinator,
not a HOL program. It should own manifest parsing, package resolution, cache
management, scheduling, artifact movement, and process orchestration. HOL-specific
source understanding should be supplied by the project HOL declared in
`[dependencies.hol]`.

The planned helper is a project-HOL-dependent executable built once per project
HOL/toolchain, for example with HOL heap/executable support after the shared HOL
cache entry exists. Its cache key should include the project HOL key, helper
source/protocol version, and holbuild version. The helper owns HOLSource parsing,
Holdep-compatible dependency extraction, theorem/resume boundary discovery,
`TacticParse` tactic decomposition, and Proof-IR plan generation. The
main binary communicates with it through a stable external protocol such as JSONL
or line records rather than shared SML datatypes.

This split lets the main binary shed compile-time dependencies on `TacticParse`,
`HOLSourceParser`, `HOLSourceAST`, `HOLSource.fileToReader`, `Holdep`, and HOL
load-plan metadata. It also aligns project analysis with dependency-managed
manifests: the HOL used
to understand project sources is the HOL declared by the project, not the HOL
checkout used to compile the holbuild executable.

## Root HOL

Root HOL should be built through holbuild's own model, using an in-tree or
default HOL manifest. HOL is not permanently treated as an opaque legacy build.
The current external implementation vendors the small set of HOL implementation
pieces needed to compile the holbuild executable under `vendor/hol`. That is a
build-time host/tool dependency, not a project semantic state model. During the transition, holbuild
starts target actions from the project HOL's `bin/hol.state` and includes that
heap in the toolchain key of checkpoints and heaps (theory action keys use the
toolchain's semantic identity instead); it does not copy it into a project-local `_base` checkpoint. The target model
replaces this configured seed with declared bootstrap contexts. Root HOL and user
dependencies should be ordinary manifest-resolved package nodes whose contexts
are produced by holbuild. The initial build context is a declared bootstrap
context; later actions start from predecessor checkpoints or validated shared
dependency state.

Target workflow: after `git pull` in a HOL checkout, `hol build` should be able
to rebuild any invalidated bootstrap/base context hermetically into the checkout's
own `.holbuild/` state, or restore a validated equivalent from the global cache.
It should not require the user to run a separate global HOL rebuild first, and it
should not silently depend on a stale configured heap from before the pull.

The root-HOL transition should be explicit rather than inferred from existing
Holmakefiles. The current prototype reserves package identity `hol` for the
built-in root-HOL manifest, enumerates major source roots as normal manifest
members, and declares bootstrap/tool phases as manifest concepts rather than as
ambient directory conventions. External HOL theory dependencies should
become normal resolved package nodes with the same action-key and cache rules as
user packages; they should not be satisfied by loading a configured full HOL heap.
Any HOL subtree that cannot yet be expressed by the manifest model should use an
explicit shim/adaptor package boundary, not Holmakefile interpretation in project
mode.

The default manifest must also preserve the duplicate-logical-name invariant:
root HOL cannot rely on load-path order to distinguish two `FooTheory` or `Foo`
modules. If historical layout contains such ambiguity, the transition has to make
that identity explicit or keep the subtree outside project mode until resolved.

A source audit of a HOL `src` tree with `HOLSourceParser` plus a
comment/string-aware token pass parsed all 1166 non-generated `.sml` files and
found 356 theory scripts. The scripts contain 23,179 modern
`Theorem ... Proof ... QED` declarations, 1,701 simple `Theorem name = thm`
declarations, 10 `Resume` declarations, and 7 `Finalise` declarations. Literal or
dynamic `load`/`use` calls did not appear in theory scripts; older theorem APIs
are present but much smaller in scripts (`store_thm`: 27 calls, `save_thm`: 23,
`Q.store_thm`: 1). This makes AST-derived modern-theorem checkpointing the
highest-value proof-navigation target for root HOL; simple theorem and
`store_thm`-style declarations should remain ordinary build replay until there is
an AST/proof-state model for them.

The same token pass found non-script examples and libraries with literal/dynamic
`load` calls, dynamic `use` calls, file writes, process calls, and other side
effects. A root-HOL manifest should classify such tooling/examples/tests
explicitly instead of treating them as pure cacheable theory-script actions.

A first root-HOL manifest should therefore start with the stable pure theory and
library package roots that already obey project-mode constraints, and push
non-build tooling/examples/tests behind explicit package/action boundaries.
`examples/root-hol/holproject.toml` is the current sketch: it enumerates HOL
`src/*` members, excludes selftests/examples/tool variants that collide on
logical names, and dry-run planned 1461 HOL package nodes in the audited checkout.
A follow-up regression test dry-runs that sketch against a HOL checkout. Attempting to
source-build core theories against an already-built `bin/hol.state` is intentionally wrong:
that state already contains those theories. Executable root-HOL bootstrap needs
manifest-level bootstrap/checkpoint phases that holbuild can rebuild or restore
on demand, not any preconfigured global HOL heap.
A smaller illustrative fragment:

```toml
[project]
name = "HOL"
version = "bootstrap"

[build]
members = [
  "src/bool", "src/num", "src/list", "src/coretypes",
  "src/pred_set", "src/finite_maps", "src/integer",
]
roots = ["src/hol/HolScript.sml"]
exclude_globs = ["*/selftest.sml", "*/examples/*", "*/theory_tests/*"]

[actions.SomeGeneratedTheory]
loads = ["GeneratedSupportLib"]
extra_deps = ["path/to/generated-input"]
cache = false

[actions.SomeImpureSelftest]
impure = true
```

This is deliberately not a Holmakefile translation. Historical directories that
need dynamic `use`, generated files, external solvers, process/file-system side
effects, source files whose dependencies/loadable libraries are not declared in
the source, or platform-variant modules should either be modeled with explicit
action policy / package boundaries or stay outside the initial project-mode root
package until their inputs, dependencies, and outputs are declared.

## Source model

`[build].members` admits package-root-relative source files or directories.
`[build].roots` lists package-root-relative source paths for default entry
points when `holbuild build` has no CLI target; root source paths must be
included by `[build].members`. This defines the package/project entry point
inside the declared source discovery boundary. If `roots` is omitted, no-target
`build` falls back to all discovered members for transition compatibility. When
roots are configured, no-target `build` warns about discoverable theory scripts
that are outside the roots' dependency closure.
`[build].exclude` is an explicit package-root-relative path/subtree filter
applied during source discovery. For backwards compatibility, glob entries are
accepted with a deprecation warning and treated as `[build].exclude_globs`;
new manifests should use that explicit package-root-relative glob filter for
excluding tests, examples, or platform variants from a package boundary.
Neither setting adds search paths or changes dependency resolution. Generated
theory artifacts matching `*Theory.sml` and `*Theory.sig` are ignored by source
discovery by default.

Build groups (`[build.groups.NAME]`, referenced as `@name` or via
`[build].root_groups`) are phony-target grouping metadata. They expand only after
`[[generate]]` outputs are current and source discovery has scanned the package,
so group membership is just a set of ordinary discovered logical build nodes.
Holbuild schedules those nodes directly and does not synthesize, load, or export
an aggregate HOL theory for the group. This avoids the common aggregate-theory
workaround for generated fixture suites, where a wide `Ancestors` theory exists
only to pull the suite into the build but still pays HOL theory load/export costs.

Standard theory convention:

```text
src/FooScript.sml -> FooTheory
```

A theory target owns the logical artifacts:

```text
.holbuild/obj/src/FooTheory.sml
.holbuild/obj/src/FooTheory.sig
.holbuild/obj/src/FooTheory.dat
.holbuild/obj/src/FooTheory.uo
.holbuild/obj/src/FooTheory.ui
```

Theory scripts are modeled as pure build actions by default in v1: no
user-specified side effects are part of the default contract. The manifest can
mark exceptions explicitly:

```toml
[actions.FooTheory]
deps = ["GeneratedSupportTheory"]
loads = ["GeneratedSupportLib"]
extra_deps = ["data/table.txt"]
cache = false
always_reexecute = true
impure = true
```

Source dependencies are inferred with HOL's existing `Holdep` machinery over the
resolved manifest package roots and the configured HOL toolchain objects, so
normal old-style `load`/`open` usage and HOLSource headers become graph edges
without user-facing include paths. `deps` names additional logical project
dependencies when source-level imports are insufficient or intentionally absent;
every listed dependency must resolve to a source in the manifest graph. `loads`
names additional loadable module/library stems for source-implicit predecessors;
matching project modules are resolved in the DAG, otherwise the name is loaded
from the configured HOL toolchain context. `extra_deps` are filesystem
dependencies whose expanded contents are hashed into the action key. Manifest
entries are package-root-relative; source files may also declare source-file-relative
extra dependencies with static literal `holbuild_extra_deps [...]` annotations.
Entries may name files, directories, or simple globs (which skip `.holbuild/`
directories inside them and the scratch files holbuild renames into place), and
entries are staged so matching relative filesystem reads work during the action.

Before loading dependencies or running a theory script, each HOL child removes
`.holbuild/stage` and its subdirectories from `Meta.loadPath`. HOL's project
discovery can add sibling stages at startup, but those directories disappear as
parallel actions finish. Other project directories retain their search order,
including built objects needed by dynamic library loads. The same policy runs
when a child resumes from a checkpoint. A child that loads ahead of late
parents also removes `.holbuild/checkpoints` and `.holbuild/logs`, which hold
no modules, so predicting a parent's loads doesn't search thousands of
directories.

Theory-script sources may declare deterministic, source-file-relative fixed
output files with static literal `holbuild_extra_outputs [...]` annotations.
These paths are part of the action identity and owned output set: successful
execution must produce them, local up-to-date checks require them, action caches
publish and restore them as named blobs, and target cleaning removes them. A
lazy registry under `.holbuild/extra-outputs` records path claims and each
materialized action's last output set. A conflicting claim is checked against
the previous owner's current declarations. As in source discovery, a script
whose declarations cannot be parsed contributes none. If reading an indexed
owner fails, its claim stays in place. A missing theory or declaration allows
takeover and invalidates the previous owner's local build metadata.
Cleanup removes files still owned by the action. Matching claims never need
to read another script.
Absolute paths, `.`/`..` components, directories, and globs are deliberately not
part of the initial contract.
A dependency's theories write theirs under the consuming project's
`.holbuild/packages/<name>/extra-outputs/`, at the same package-relative path,
never into the dependency's sources, which other projects may share. Discovery
takes an SML source there that a theory of the package declares as the
package's, in place of any copy in its source tree, and the package's extra
inputs that name its declared outputs read them there. Beside that directory,
`extra-outputs.source` records the package source its files came from (snapshot,
retrieval, and the real paths of its source and package roots). A command that
takes the project lock first empties a directory whose record doesn't match, as
after a repin or an override; commands outside the lock, such as `--watch`
computing what to watch, take such a directory as empty. A theory's
declarations that a build would reject declare nothing to discovery, so one in
an unselected theory doesn't stop the build.
`cache = false` disables global-cache restore/publish for the action.
`always_reexecute = true` disables local up-to-date skipping; checkpoint replay stays
available, since replay is keyed by the script prefix and dependencies. `impure = true`
is a conservative shorthand for no cache and always re-execute, and also disables
checkpoint saving and replay, because an impure script may compute different values
on each run (a timestamp, say) that a resumed run would take from an earlier one. These fields are
intended for audited exceptions such as generated data, root-HOL SML modules with
explicit predecessor requirements, source-implicit external libraries, or
tool/example side effects; they are not include paths and do not make arbitrary
`use "file"` directives resolvable.

## Dependency resolution

Resolution happens before cache lookup.

```text
manifest graph + source index + imports -> resolved dependency graph
```

The resolved graph must not depend on cache contents. The same project should
resolve the same way with an empty cache.

Important invariant:

```text
one logical theory/module name -> one resolved artifact in a build graph
```

This rejection is intentional. HOL/PolyML process state has global theory and ML
module names; two packages exporting different `FooTheory` or `Foo` modules
cannot safely coexist by relying on load-path order. `holbuild` should reject the
resolved graph before build execution instead of choosing whichever artifact
happens to appear first. A same-package `.sig`/`.sml` pair is one SML module
interface/implementation pair, not a cross-package ambiguity.

## Parallel builds

`holbuild` accepts global job control:

```text
holbuild -j4 build FooTheory
holbuild --jobs 4 heap main
```

The build scheduler runs over the resolved DAG inside one holbuild process.
Actions become ready only after all direct project dependencies complete. Each
action builds in a private staging directory and installs its own outputs/metadata;
dependents are scheduled after successful completion. The parallel scheduler must
not do a separate serial "all nodes up to date" preflight unless those results are
reused by the build phase: large incremental builds often have hundreds of
unchanged prefix nodes before the first dirty frontier, and duplicating those
checks defeats `-j` before workers start. The scheduler should precompute direct
and reverse dependency edges once, maintain ready nodes with remaining-dependency
counts, and treat up-to-date/cache/source outcomes uniformly as completed DAG
nodes. Separate holbuild processes must not concurrently mutate the same project
`.holbuild/`; build and heap commands take a coarse project write lock with an
owner file for diagnostics. If the lock owner is on the same host and its recorded
process no longer exists, holbuild removes the stale lock and retries. The machine
commands that use a checkout (`plan --json` without `--base-slice` and
`run-theory`) hold that lock shared, so several
can run against one checkout while no build does. They plan one at a time under a
planner lock, run each theory under its own lock and claim extra outputs under the
registry lock. `plan --json --base-slice` reads the supplied snapshot without
taking either project lock and requires the snapshot to stay stable while it
runs. With the base plan's tables it resolves the snapshot's packages for a
dependency edit, and takes both as a full plan does. Planning runs no theories:
with `--generated-inputs` the caller runs the theories that write planning's
inputs, in the order the plan gives, and plans again. `run-theory` runs offline: its
dependencies come from the checkout and the local cache only. The default
job count may come from local config or CPU detection because HOL/PolyML heaps can
be memory-heavy and path-sensitive artifact installs need conservative discipline.
Heap targets use `-j` for their declared object build phase, then export the heap
serially from the resolved holbuild-produced base context.

## Artifacts and local materialization

Holmake and HOL tooling already use `.hol` conventions, especially `.hol/objs`
for `HOLFileSys` remapped object paths. To avoid top-level collisions with
Holmake-managed source trees, holbuild owns `.holbuild/` as its project-local
state directory. Any `.hol/objs` directories written by holbuild are nested inside
`.holbuild/` artifact directories as compatibility remap copies, not as the
project root convention.

Project `.holbuild/` is the complete local build view:

```text
project/.holbuild/
  obj/          local ML/theory artifacts, including theory .sig/.sml/.dat bundles
  dep/          action metadata and dependency facts
  heap/         project-local heaps
  checkpoints/  materialized PolyML SaveState checkpoints
```

Path-sensitive files are generated or rebased for this local layout. Older HOL
`Theory.sml` files may contain paths and are rebased when installed; newer HOL
`Theory.sml` files locate their adjacent `.dat` file and are copied unchanged.
Project SML/SIG modules are
built as internal load manifests: `load "Module"`, `open Module`, and qualified
module references are resolved through HOL's `Holdep` scanner against the project
graph plus the configured HOL toolchain objects, not against ambient include
paths. Generated theory modules also get internal load manifests from HOL's
recorded theory metadata (`Theory.current_ML_deps` /
`Theory.add_ML_dependency`), so legitimate generated
`local open ...` dependencies are preserved without parsing generated SML text.
Source-level `use "file"` is rejected in project build actions in v1 because it
is an arbitrary path/input outside the resolved package graph; declare a project
module and `load` it instead. Generated HOL source is modeled by manifest
`[[generate]]` steps that run before source discovery. Their package-root-relative
outputs are visible source-tree files (commonly under `gen/`), may be overwritten,
and are scanned/hashed as ordinary sources after generation. Generator keys decide
whether to rerun the generator; theory/action keys still use the actual generated
source bytes. Discovery builds an inventory for each prepared package, then
combines the resolved source views. The component provider derives declared
dependency, load, signature-companion and extra-input facts from the inventories.
It matches facts by package and relative source path after overlay shadowing.
Dependency extraction runs on the reachable frontier. The provider keeps source
digests and extracted facts in plan-scoped analysis state indexed by package and
relative source path. For the selected reachable closure, planning
materializes one immutable dependency graph containing typed symbolic facts,
reasoned project edges, typed external references, unresolved references, and
reverse dependents. Topological sorting, action keys, diagnostics, and
invalidation-facing queries consume that shared resolution rather than
re-resolving names independently. `.sml` files get a
`.uo` plus an empty companion `.ui` unless a real
`.sig` companion exists, and same-name signatures are implicit dependencies of
their implementation. HOL's current
`HOLFileSys` remaps `.uo`/`.ui` and files ending in
`Theory.dat`/`.sml`/`.sig` through `.hol/objs`, so a project-level layout may
need auxiliary internal load paths or rewritten non-semantic load copies while
preserving canonical artifacts.

Every load list holbuild writes (a theory's preload, a `.uo` manifest, the
manifests a remote worker restores) is in Holmake's order. Holmake's `.uo`
lists a target's direct dependencies sorted by directory, then file name, and
HOL loads them depth first; the order of names in a script's header doesn't
reach it. Load order is observable: a library that registers data as each
theory loads (cv_compute's `cv_rep` theorems, say) keeps the last
registration. holbuild sorts by `(tier, package, directory, file)`. Tier 0 is
HOL's own tree: `sigobj` for HOL's theories and libraries, and the source
directory for a package taken from HOL's repository. Each other package comes
after, by its depth in the package graph counting only packages outside HOL's
tree, then by its name and the directory relative to its root. That is Holmake's order when HOL and the packages are
checked out side by side with HOL sorting first, and unlike Holmake's it
doesn't depend on where the trees are checked out.

A theory's preload leaves out the HOL modules that a session has loaded from
the start: HOL's loader skips them, and naming one in a proof
(`goalStack.print_tac`) would otherwise change the preload, and with it the key
of every saved state. `buildhol` finds them by starting the HOL it built or
restored once, and keeps the list in the cache under the toolchain's exact key.
Without that list a plan names them all, and an edit planned against it once the
list exists falls back to a full plan. Input keys and `.uo` manifests always name
them.

## Invalidation and action keys

Each build action has an input key derived from resolved facts, not raw paths:

```text
input_key = hash(
  holbuild action schema version,
  action kind,
  logical target,
  source package id + relative path,
  source content hash,
  resolved dependency input keys,
  relevant manifest action policy, declared action deps/loads, and extra dependency hashes,
  toolchain/base-context key,
  platform/ML-system facts where relevant
)
```

HOL's existing `Holmake --cachekey` work is a useful precedent: it avoids raw
path ordering, ignores path-sensitive `.uo`/`.ui` files, substitutes theory
`.uo`/`.ui` dependencies with the corresponding `.dat`, and sorts by filename
plus content hash. That points at an important distinction for `holbuild`:

```text
input key   = can I reuse a cached build for these sources and resolved deps?
output key  = what semantic artifact did this build actually produce?
```

Downstream invalidation of cache keys uses dependency input keys. A target's
input key is effectively the hash of its own source content plus the DAG heads
(input keys) of its resolved dependencies, along with toolchain/config facts.
Therefore any source byte change — including proof edits or comments — changes
that action's input key and changes the input keys of dependents. Every key in
a plan is known before anything runs, and no cache key depends on semantic
equivalence of generated theory outputs.

Locally, a key miss isn't always a rebuild (early cutoff). With each theory's
metadata, holbuild records two more hashes:

```text
self_input_key  = hash(the action text, with dependencies named but not keyed)
deps_output_key = hash(the output digest of every node in the transitive
                       project-dependency closure)
```

A theory's output digest covers what its dependents load: `Theory.dat`,
`.sig` and `.sml`, its `.uo`/`.ui` load manifests (which carry its ML
dependencies), its kernel trace if present, and its declared extra outputs. The
`.dat` counts by its digest rather than its bytes: the hash literal in
`Theory.sml`, which the exporter sets to the SHA-1 of the data without the
parts a proof edit changes (each theorem's dependency record and source
location, and the parents' hashes), so an edit that changes only proofs leaves
the digest, and with it every dependent, as it was. Theory data counts by
what it says, not by the string-table indices it says it with, which the
proofs decide: data of a `ThyDataSexp` codec and HOL's own codecs are read
that way, and a theory carrying data of a codec holbuild doesn't know is
hashed as written (a warning says so), since its bare integers could be
indices or integers. Children record that
literal as the parent's hash and HOL's `link_parents` compares it at load, so
a kept child still loads after its parent's proof-only edit. The `.dat` bytes
stay as HOL wrote them, since other tools read the dependency records and
locations. An
ML library's load manifest names only its source, so a library's digest covers
its own `self_input_key` as well as its objects and extra outputs; what it loads
is in the closure with its own digest. When a theory's input key misses, but
its outputs exist, its parent `.dat` hashes match, and both recorded hashes
match the current ones, the outputs on disk are what a build would produce:
holbuild keeps them and rewrites the metadata under the new input key. Any
missing output or mismatch builds as before. When the local cache holds a
usable entry under the old input key and none under the new one, early cutoff
copies that entry to the new key, since it describes the same outputs; this
lets commands that read the cache by current key, such as `export`, find it,
and the copy is published to a configured remote cache as a build's entry would be.

The dependency context of a theory's checkpoints (`deps_loaded.save` and the
theorem checkpoints above it) is keyed the same way, on `deps_output_key`, so a
theory edited after an upstream edit that left outputs unchanged still resumes
from its checkpoints. Remote action specs, which are written before their
dependencies are built, key it on dependency input keys (a worker re-keys it,
below), and so does `run --from` unless every dependency's metadata matches its
current input key, since `run` builds nothing and the outputs on disk may be
stale.

A theory's extra output can be another theory's extra input, and keys are computed
from the files as planning found them. So when installing extra outputs changes a
planned input, or what an input's directory or glob matches, the plan marks every node
that reads it and every node above those. A marked theory runs on the new files and its
dependents load the result, but nothing is stored under its key: no cache entry,
checkpoint or metadata. The next build plans with the new files, and stores the result
under their key. If the input changes while a theory that reads it is running, that
theory runs again. A remote action spec holds the inputs of its theory and of the
libraries below it, and names the theories below by key, so only a change to those
inputs rules it out. Files that other programs change during a build aren't tracked.

### Early cutoff on remote workers

A remote worker (`exec-action`) makes the same decision once it has restored
the action's dependencies. It hashes what the action loads from them, as
restored in its action root: each dependency theory's `.dat` (by its digest,
as above), `.sig`, `.sml` and load manifests, and the library sources and
manifests the spec ships.
With the action text, dependencies named but not keyed, that hash gives a pair
key, and the remote cache maps the pair to the input key of the last build
on it (an action entry `holbuild-early-cutoff-v1` with one `input-key=` line).
The worker looks the pair up beside the action's own entry, since a miss
asks every cache node in turn. On a hit, the worker restores that build's entry with the checks a dependency
restore makes (the timeout contract, the extra outputs, and the parent `.dat`
hashes its `.dat` records), copies it to the action's input key, publishes it
there and reports `cached`. On a miss or any doubt it builds, and then points
the pair at its own entry. The build's dependency context, which keys its
checkpoints and its shared heap, is keyed on the same hash of dependency
outputs, so a theory edited after an output-neutral upstream edit resumes
from the heap and checkpoints shared before it. The dependency digest uses
root-relative theory paths and load manifest lines, so workers can reuse
cutoff pairs across action roots. The legacy shared-heap key includes the
action root. Local builds publish no pairs.

Forced and traced specs skip whole-action cache reuse and early cutoff.
They still compute the dependency-output context key, so valid dependency
heaps and proof checkpoints remain reusable. Tracing replays proof steps
rather than resuming theorem checkpoints. These execution options change
neither the action key nor its outputs; their logs belong to the batch's
execution and return separately through the result record's CAS log hash.
The client's final restore clears force and tracing to avoid executing the
same work again.

A build may also record output hashes for diagnostics (`--emit-output-hashes`).

Different absolute paths under the same declared root may normalize to the same
root-relative identity. Arbitrary outside-root paths are rejected or treated as
uncacheable.

Because input keys hash sources rather than outputs, sharing cache entries
across machines rests on a reproducibility contract: a deterministic script,
with its sources and extra inputs declared, under the same theory toolchain key,
produces a byte-identical `Theory.dat` in any project directory and artifact
cache. The exporter canonicalizes the parent header by theory name, preserving
the remaining payload, and writes the data's digest as the hash in `Theory.sml`.
The generated parent load metadata uses the same order. Every action key
includes `theory_manifest_version`, which changes whenever holbuild changes what
a theory exports, so entries from exporters with different outputs never share
a key (ML library entries are invalidated along with theories); `tests/cases/theory-dat-reproducible/golden-outputs` pins one fixture's
outputs per version to catch an unbumped change.
A script that reads the clock, the environment, undeclared files, or host paths
has to declare the files as `extra_deps` or opt out with `cache = false`.

If the same input key produces different output keys, that indicates
nondeterminism or undeclared inputs. The cache keeps the first entry and warns
on the conflicting publish. Correctness doesn't depend on the contract: a
restored theory whose recorded parent `.dat` hashes differ from the local
parents is rejected and rebuilt. What a nondeterministic theory costs is cache
hits: where the local parent's `.dat` differs from the one the cached children
were built against, its whole subtree misses. A parent-incompatible local entry
is removed after waiting for the publication lock, only if its manifest is
unchanged, so a successful rebuild can publish a replacement; before
rebuilding, the remote cache's entry for the key gets one try, since it may
have been built against the parents being restored. Policy-only
rejections retain the entry until a successful rebuild can publish. Other output
conflicts still keep the first entry; remote publication and archive import
still reject conflicts, except that a remote-exec worker replaces a remote
entry whose recorded parents differ from the parents it restored from the
remote cache, or one that names a blob the remote cache no longer holds
(on each node whose entry does), since no build can use it. An entry that
differs only in its `.dat` (dependency records and locations) is the same
entry ranked by its tactic-timeout contract: a stronger one replaces a weaker
one in the local cache, and a worker's publish replaces it on each node
holding a weaker one. A weaker one never replaces it, and a client's publish
still conflicts, since a client's `.dat` may record parents it built locally.

### Persistent action root on workers

A worker's action root keeps the dependencies one action restored for the
next, at the same absolute paths, so heap and checkpoint keys, which name
those paths, are unchanged. Only `exec-action` writes it, under the worker's
action lock; a theory child reads it and writes only `.holbuild/stage`,
`logs`, `tool-cache` and `ahead`. Around each action the worker removes
everything in the root but `.holbuild/{obj,packages,action-src,action-extra}`,
which the hydrate prunes, and its marker. The
worker records what it installed (`<cache root>/action-resident`): each
dependency theory with its key, the SHA-256 of the local cache manifest it
came from, the parent names its `.uo` was generated from, and the hashes the
parent check and the early cutoff read; each source, input and library by
SHA-256; each library manifest by its text's SHA-256. It trusts them only
while the root holds the marker `.holbuild/resident`, which an older release,
removing the root around its actions, removes with it; emptying the root
removes the records first. A spec must name each path it writes in canonical
form, its files under `.holbuild/action-src` and its objects under
`.holbuild/obj` or `.holbuild/packages`, its outputs as one stem's, and no
path twice: otherwise a kept item could stand for files another replaced. A hydrate keeps an item
whose record matches what the spec names, whose files (with their
`.hol/objs` copies) are all there, and, for a theory, whose local cache
manifest is unchanged (the stale check drops a local copy, which then
reinstalls). Each manifest's `manifest.stat-v1` sidecar holds its device,
inode, size, mtime and ctime beside its hash. As with git's index, the hydrate
trusts the hash only when the stat matches and is more than a second older
than the hydrate's start. It hashes the manifest on a miss and saves the new
stamp atomically if the stat matches before and after that read and is old
enough. The hydrate reads stamps only for its own dependencies and writes
only the stamps it refreshes. Evicting an action directory removes its stamp.
The hydrate rewrites a kept theory's `.uo` when this spec resolves its
parents to other stems, and removes every item the spec doesn't name, so the
root ends as a cold hydrate leaves it. The parent check and the cutoff read
the records rather than hashing ~4 files per dependency. A kept item whose
files went missing is reinstalled with a warning naming the lost path; a HOL
load that can't find a file the records say the hydrate put in the root fails
as `internal`, so the coordinator retries it, and removes the records, so the
next action starts from an empty root. Any other missing file is the script's
own error. The stems the action
writes besides its dependencies (its own outputs, and with loading ahead its
late parents) are emptied and recorded as scratch, which the next hydrate
removes or reinstalls. Extra outputs lie under their theory's key in
`.holbuild/action-extra`; the hydrate removes those of every key it doesn't
record, as an early cutoff restores the action's own under its earlier key.
The hydrate deletes the record file before it changes
the tree and writes it back once it passed, so a worker stopped part way
starts from an empty root. Script runs put every object directory under the
root on `loadPath`, so they start from an empty root, leave no records, and the root is removed
after them. The
cache cap doesn't count the root: it holds one spec's dependencies, plus,
after light hydrates, what earlier actions left until the next full install
prunes it.

A hydrate is light for a `--check-only` action and for a checkpoint target
the build named, unless its package sets `[build] install_dependencies_first`
or the client marks it so (`option install-dependencies-first=true`, for a
target the build didn't name). A light hydrate keeps the action's own files
and the kept items whose stat matches, removes its outdated copies of the
spec's own dependencies, but installs no other dependency, makes no stale check
and leaves the rest of the root as earlier actions left it, but for what stands
in the way of a file it writes: the prune above waits for the full install, so a check that resumes and fails, or a
`--check-only` action that resumes and passes, never prunes. Their records, as an install would
write them, come from their cache manifests (the remote's read without copying
its blobs) and `.sml` blobs (the `.dat` hash from the hash the `.sml` carries;
a theory whose `.sml` carries none makes the hydrate install them all), and the
early cutoff, the parent checks and the preload skip read them, so the context
key is the one the installed files would give. The dependencies' parent-fit
check is skipped: a heap keyed by that context loaded them, past HOL's own
parent check. HOL reads no dependency file once it resumes from one, unless the
script loads one the preload that saved it didn't.

The full install, with its stale check, runs later, and checks the context key
against the files (`internal` if it changed):

- before a fresh preload;
- before passing the action on its cached entry or an early-cutoff pair, which
  no heap vouches for;
- for a named target, after HOL passes and before its outputs are installed or
  published, so they are those a full install gives;
- before a restore weighs declining a short deps heap whose decline is still
  possible (the store holds a module and no action on the host declined that
  heap), since naming the cone's modules reads the dependencies' files.

A failing check installs nothing else. When the log of a light run says HOL
found no file to load (`Cannot find file`, `use: non-existent file`), passing or
failing, and that file's name, extension aside, is a dependency's stem's, the
worker throws the run away, installs every dependency and builds the theory
once more (`lightrerun`), whose verdict and diagnostics are reported. A file no
dependency has would be missing on a full install too, so the light run's
verdict stands. A light child writes that message on a line of its own for
every `load` or `qload` that finds no file, a quiet one too (for which HOL
writes nothing), and the log scan, a chunk at a time, takes a message for a
line's start only after a line break.

A spec whose dependency list comes as one blob (`deps-bundle`) lets the next
check on that list skip reading the dependencies' records. When a light
hydrate's early-cutoff inputs (the dependency-output hash and the preloads HOL
skips) came from manifests the host's cache holds, the worker records them with
the host's manifest generation, under a name keyed by the bundle, the action
root and the exact toolchain (`action-locks/<xx>/cone-<hash>`; GC drops stale
ones as it does action locks). Replacing, dropping or evicting a manifest
changes that generation first, under `action-locks/manifests.lock` (or,
with no space for a new one, removes it: a host with none uses no record
until a check starts a fresh one); a first
write changes nothing, as no record rests on a manifest that wasn't there. GC
moves a stale action's directory out of `actions/` under that lock, so its
batched removal can't take a manifest written at the key later. A worker
takes a record only while that lock is free and the generation is the
recorded one, before and after reading it, and writes one only if the
generation it read before the hydrate is still current, the lock free (phases
`conehit`, `conewrite`; `conestale` for a record of an older generation,
`coneskip` for one looked for or written while the manifests weren't settled,
and `manifestbumps` for the generation changes the action made before its
result; its `after the result` line gives the total, its last cap sweep's
included). Free means no other process holds
`manifests.lock` or `legacy-manifests.lock`, which the fleet worker holds while
a release older than the records changes manifests (`--cone-records` turns
records on; the fleet worker passes it once its operator sets
`REMOTE_EXEC_CONE_RECORDS=1`, and changes the generation as it starts
without it).
On a hit the saved state starts loading once the spec's own files are in
place, and the hydrate still removes outdated copies, but reads a
dependency's record only when a later step asks for one,
and the install recomputes the context key from the installed files (a
passing check-only run, which installs nothing, from the dependencies'
records); a record that key contradicts fails the check as internal and is
removed, and when the generation didn't move it changes, so no other record
of it is used again.
Each record write or hit also touches an empty mark named by the bundle
(`action-locks/cone-deps/<bundle-hash>`). A worker cache sweep evicts the
heaps (toolchains, checkpoints, store families, theory modules) by age, and
reads the cache entries only when that can't reach its goal or the entries and
blobs pass 5% of the limit, then pruning them to 2.5%: unreferenced blobs
first, then entries by age, those a bundle marked within a day names last, and
the marked bundles after them. So a host's sweeps seldom change the generation.

## Global cache

The global cache is optional and immutable:

```text
~/.cache/holbuild/
  actions/<action-key>/manifest
  blobs/<content-hash>
  tmp/
  locks/                    gc.lock, GC bookkeeping
  action-locks/<xx>/<action-key>.lock, <xx>/cone-<hash> records
  action-locks/cone-deps/<bundle-hash>   marks a cone's bundle, touched per record write or hit
  action-locks/             commit.lock, manifests.lock, manifests.generation,
                            legacy-manifests.lock
```

Cache lookup happens only after resolution and action-key computation.

```text
if exact action key validates:
  materialize into local .holbuild/
else:
  build from source into local .holbuild/
  optionally publish bundle to cache
```

The cache should store semantic bundles, shareable state bundles, and metadata.
Local path-sensitive files are regenerated or rebased during materialization. The
prototype currently publishes simple theory bundles containing adjacent
`Theory.sig`, `Theory.sml`, and `Theory.dat` files. The target model also
publishes validated successor-ready checkpoint state for shareable dependencies.
On a cache hit, holbuild restores blobs into local `.holbuild/`, writes local
`.uo/.ui` load manifests plus `HOLFileSys` remap copies, and materializes the checkpoint/state
needed by downstream actions. Missing or corrupt cache entries warn and fall back
to source build. Cache manifests that contain transient `.holbuild/stage` mldeps
are removed under the per-action cache lock as soon as restore detects them, so
an interrupted fallback rebuild should not warn repeatedly about the same known-bad
entry. A successful cache hit refreshes the action manifest mtime for retention;
this avoids relying on filesystem atime policy.

Large theory artifacts are read in 64 KiB pieces to avoid Poly/ML 5.9.2's
small-heap whole-file allocation failure. Initializer path relocation keeps
unmatched substring spans rather than allocating a list entry per character.

Client theory restore hard-links read-only `.dat`, `.sig`, and `.tr.gz` blobs
into `.holbuild/obj/` after verifying them through a temporary link at the
destination. It then atomically renames the link into place. When the filesystem
refuses the link, or `HOLBUILD_NO_BLOB_HARDLINKS=1` is set, restore copies and
verifies those blobs. Other theory artifacts, worker theory restores, and
generic blob fetches also use in-process copies.

Workers also link a build's `--scratch-input` files. Each can be large and is
shared by many actions, so `exec-action`
links the local cache's read-only blob into the action root as
`.holbuild/scratch/<sha256>`, and the theory child reads it there. Its hash
was checked when it entered the cache. On the same file system the link is a
hard link; across file systems (a worker container's action root beside a
host-mounted cache) it is a symbolic link. A blob the cache lacks is fetched
beside its name, made read-only and published with a link,
which, unlike a rename, never replaces a blob another action's child may be
reading; so a host fetches an input once, and every worker sharing its cache
reads it from there. Should that fail, the input is fetched into the action
root instead. The blob is touched at staging and again when a parent the action
waits for arrives, so cache eviction takes it last; a child that fails after its
input left the cache fails as the worker's fault, so the action is retried and
the retry fetches the input again.

Cache-to-cache transfers verify a resident filesystem blob before fetching it
again. The source backend verifies a missing or corrupt blob in a transfer-owned
temporary file before the destination cache consumes it. Publication makes the
temporary file read-only and links it into the cache. It retains a valid
resident inode and refreshes its mtime when permitted. If the link cannot be
made and no valid resident remains, publication atomically renames the file into place,
replacing any corrupt resident. A cross-filesystem transfer first makes a
verified copy on the destination filesystem. Ordinary publication validates
its input too.

Action-spec and run-spec export share file hashes across specs and source uploads
within that export. Reuse requires unchanged device, inode, size, mtime and ctime;
files timestamped within a second of the export's start are rehashed. Library
and context-script hashes must still match the plan. The table is not persisted
between exports, except the `--scratch-input` files' entries: kept in
`.holbuild/scratch-input-stats` under the same rule, with up to eight files
from earlier exports beside the current ones, they spare an unchanged input
another read on a later export, including builds that alternate between
inputs. Run planning computes identities first; only runs selected for
export construct context metadata. Fetch-only calls and cache hits avoid that
work. Run exports upload their sources on every call rather than
using the persistent upload ledger, since they have no missing-input resubmission.

Build actions write to staging locations and atomically install validated
outputs so they can replace existing read-only links. Concurrent source
builds for the same action key serialize cache publication with a per-action
cache lock; losing publishers skip publication because the local source build has
already succeeded. Cache materialization still treats any missing, locked, or
corrupt entry as a cache miss and falls back to source.

Shared dependency state is keyed by the same resolved action key and
base-context key as the semantic artifacts, not by raw `.save` bytes. Two
projects depending on the same package revision/toolchain can therefore
materialize the same dependency state into their own `.holbuild/` views. The state bundle is still only an accelerator: if validation, relocation,
or toolchain checks fail, holbuild rebuilds the dependency from source or earlier
validated state.

## GC / local-state cleanup

Project-local residue and global cache retention should be bounded by default. Initial policy:

```text
retain project-local residue and global cache entries for 7 days by default
```

Expose one user-facing maintenance command:

```text
holbuild gc
holbuild gc --retention-days 7
holbuild --cache-dir /path/to/cache gc
holbuild gc --clean-only
holbuild gc --cache-only
holbuild gc --toolchains-only
```

By default `holbuild gc` takes the project lock, removes stale project-local
`.holbuild/stage`, `.holbuild/logs`, and checkpoint artifacts, then runs global
cache GC. `--clean-only` skips cache GC. `--cache-only` skips project discovery
and locking, so it works without a HOL toolchain. `--toolchains-only` also skips
project discovery and runs only the installed HOL toolchain sweep of cache GC,
leaving tmp, lock, action, and blob entries alone. The three `--*-only` options
are mutually exclusive. The cache root is
`--cache-dir`, else `$HOLBUILD_CACHE`, else `$XDG_CACHE_HOME/holbuild`, else `$HOME/.cache/holbuild`.

Future in-tree spelling may be:

```text
hol build --gc
```

GC should remove stale tmp dirs, remove old action manifests by refreshed mtime,
mark blobs still reachable from non-expired manifests, and sweep old unreferenced
blobs. Races with builds should degrade to cache misses and source rebuilds. Cache GC
uses a cache-local POSIX file lock at `locks/gc.lock` to avoid concurrent GC runs.
For current sharded action locks, it unlinks a stale lock only while holding it,
and lockers retry when the file they locked is no longer at its path, so no
holder is split from a new opener. Older holbuild versions kept one action lock
per key in a flat `locks/`; once no pre-0.14.87 client uses the cache, GC removes
those regular files without an age gate. A pre-0.14.87 client that opened a
flat lock before GC acquired it can publish without that lock after the unlink,
but manifests use tmp-plus-rename and the result is only duplicated work.

## Heaps and checkpoints

PolyML heap checkpoints and `.save` files are materialized as local project
artifacts:

```text
.holbuild/heap/          optional user-requested exported heaps
.holbuild/checkpoints/   local PolyML replay checkpoints
```

Explicit heap targets are requested with `holbuild heap NAME` from `[[heap]]`
manifest entries. Executable heap targets are requested with `holbuild executable
NAME` from `[[executable]]` manifest entries. They are exported artifacts, not
the normal incremental-build primitive: holbuild first builds the declared
logical objects, then invokes HOL's public `buildheap` command on the selected
object stems. Executable targets add `--exe=<main>`. The object build runs without
proof steps: tactic timeouts are a `build` check, and a timeout-free request can
reuse any cached theory, including those built with `--skip-proof-steps`.

Heaps requested by users remain project-local exported artifacts. Checkpoints are
local build/debug state, not exported artifacts. Successful theory builds keep
reusable checkpoints until they are replaced or
evicted, so later builds and `run --from` can start from them. Raw checkpoint bytes are never the semantic identity; they are local replay/debug
breadcrumbs for an already-resolved graph, not retained outputs.

`holbuild` should not use `hol buildheap` as the normal incremental-build
primitive. `buildheap` snapshots a process after loading a closure of `.uo`
modules, and holbuild uses it only for explicit exported heap/executable
artifacts after the relevant logical targets have already been built.

The relevant checkpointing model is the `Holmake --dumpheap` design: while
building a theory, the prover/runtime saves PolyML states at boundaries such as:

```text
deps_loaded.save         after resolved ancestors are loaded in topological order
<thm>_context.save       after the theorem has been stored in the theory context
```

Each context save forces a full garbage collection, so a context is saved only
once the time since the last context save ended reaches max(N, 10 x that
save's duration), counted from when the dependencies are loaded. N is build's
`--checkpoint-seconds` (default 2 s; 0 saves every context). It reaches remote
workers as a spec option and is in no key, since it changes which states are
saved, not what a build produces. Saving costs at most about a tenth of the
proof time, and a resume replays at most that much finished work before the
edit. A skipped context is removed, never left from an earlier run. The test
suite sets `HOLBUILD_CHECKPOINT_EVERY_CONTEXT=1` to save every context.

Holbuild saves no state after the theory is exported. Current HOL versions seal
a theory when it is exported, so saving one would take a second process that
loads the generated theory, and nothing would read the result. Source execution
stops after export; generated modules are loaded by dependent actions or explicit
HOL consumers through their published manifests. A generated module that fails to
load therefore fails the first dependent theory, not its own build.

Those checkpoints answer a different question from action keys:

```text
action key/cache:        can this whole script action be skipped?
syntactic checkpoint:    if the action changed, where can replay resume?
```

A retained/debug checkpoint is replay-eligible only under the same resolved
dependency context, toolchain/base context, and checkpoint schema, and, for a
checkpoint saved after running part of the script, the same contents of the
node's declared extra inputs, which that run may have read. Actions declaring
extra outputs cannot resume from script-prefix checkpoints, because the saved
ML state omits filesystem writes. They replay the whole script from a valid
`deps_loaded` checkpoint or the base context; script checkpoints are still
retained for diagnostics. Raw `.save`
bytes are diagnostic only and must not be used as stable semantic keys. The
default build may retain successful local checkpoints for proof-edit resume.
From the global cache it materializes only `deps_loaded` heaps, from the host
store, and checks each one's parent; cache restore recreates only logical theory
artifacts and internal load manifests.

Proof-edit incrementality should not key failed-prefix checkpoints by the full
proof body hash. That would invalidate exactly the state a proof author needs
after editing a failing suffix. Instead, a failed proof-step run may retain a
proof-navigation checkpoint plus versioned metadata describing the last trusted
structural Proof-IR boundary: successful path, leaf count, source end, focused
state, dynamic replay events, a leaf signature, and a canonical dependency-prefix
signature. The dependency prefix is derived from parsed Proof-IR structure: it
excludes source spans and display labels, while retaining exact opaque tactic
programs, selector semantics, preceding branches, and prior repeated iterations.
Thus structural whitespace normalized by parsing does not invalidate a prefix,
but an edit to an enclosing or preceding proof operation does. On the next
rebuild, holbuild restores the checkpoint, validates that metadata against the
current Proof-IR plan, reconstructs the remaining continuation from the current
plan, and continues from the restored HOL proof state. Hashes remain guardrails
for dependency context and initial goal compatibility; structural path/signature
validation decides whether the saved proof prefix is usable. Failed-prefix
metadata also records per-leaf structural snapshots and the actual proof-history
operation position of each leaf. If the saved endpoint is stale after an edit,
holbuild can opportunistically choose the longest still-valid leaf prefix, rewind
the retained HOL proof history by history operations—not merely successful leaf
count—to that prefix, restore the recorded structural focus state, and continue
from the current Proof-IR plan.
A resumed proof that gets past the restored prefix and fails at a later proof
step saves a new failed-prefix checkpoint in place of the one it resumed from,
so the next rebuild starts from the later failure; one that fails at the
restored step leaves the checkpoint alone. The resumed process runs in the heap
it loaded from that checkpoint, so the new heap is saved one level up Poly's
hierarchy, as a child of the loaded heap's parent: it replaces the loaded heap
in the hierarchy and leaves the parent as it is. A standalone failed prefix
directly on `hol.state` is retained at a companion path when a hard link can
be made. The first advance saves a child pointing at that original prefix and
later advances replace only the child. With an explicit probe depth or an
unavailable hard link the advance uses the ordinary sibling save.
The new checkpoint's files are written under a
temporary name and renamed into place once all of them are complete, so a
process killed mid-save leaves the old checkpoint usable; only the few renames
that install the new one can leave neither. A heap's header names
only its parent, and the failing process saves nothing under the new heap, so
renaming it keeps it loadable.
If snapshot validation, history rewind, or structural resume fails, replay is
rejected and holbuild falls back to an earlier valid checkpoint. Future
incrementality work should make this opportunistic reuse fire in more structural
contexts, especially around dynamic choices and richer structural frame/event
snapshots, while preserving the same fallback-on-mismatch contract.

A checkpoint that cannot be loaded (an unreadable or missing heap, or a heap
without holbuild's runtime) is discarded together with the checkpoints saved
after it, and the build retries from the next earlier context. An ML static
error, such as an undeclared identifier, in the source run after a checkpoint
is a source error: the build fails with it at once and keeps the checkpoint.
holbuild does not try to detect a checkpoint that loads but holds the wrong
state. Checkpoint paths are keyed on the dependency and source-prefix keys,
and every passing build and every tactic failure already trusts the loaded
state, so retrying only when a static error appears would protect nothing.

The prototype currently instruments AST `HOLTheoremDecl` declarations, i.e.
modern goal/proof forms such as `Theorem ... Proof ... QED`. It parses the HOL
source AST before expansion to ML, uses theorem/tactic spans to insert a theorem
marker before expansion, then runs ordinary proof bodies through the shared SML
Proof-IR runtime. That runtime owns tactic parsing, structural step planning,
timeout wrappers, checkpoint saves, prover hook state, failed-prefix replay, and
failure diagnostics. Generated per-theory source contains only loads, runtime
installation/configuration, theorem boundary calls, and original source slices.

Proof IR is the executable stepping IR. Holbuild lowers parsed tactic structure
into a holbuild-owned structural plan whose leaves are executable tactic or
list-tactic fragments and whose internal nodes model HOL tactic/list-tactic
control (`each`, `select`, `cases`, `choice`, `repeat`, and `try`). Each leaf
carries the raw source label, source span, and executable SML fragment used for
timeout messages, failed-fragment source context, and failed-prefix replay.
Normal tactic chains such as `A >> B >> C` should stay as independent leaf steps;
ordinary branch/list/select syntax should introduce Proof-IR structure. Avoid
name-based tactic heuristics for atomicity: opaque tactic calls are leaves, and
shape-specific merging should be justified by the parsed branch/list/select form.
Tactic-level `REPEAT`/`rpt` currently remains an opaque tactic leaf even though
`repeat` is part of the protocol/runtime vocabulary: HOL `REPEAT tac` recursively
repeats per generated goal via `THEN`, so a correct structural implementation
needs repeat traversal/frame metadata for failed-prefix resume. Until that is
implemented, keeping tactic repeats opaque preserves HOL execution semantics and
safe leaf-level checkpointing. Tactic-level goal reordering such as
`REVERSE tac` is likewise kept opaque; explicit list-level reordering such as
`REVERSE_LT` remains a list-step when it is written as a list tactic. List-level
`REPEAT_LT` likewise remains an opaque list-step.

Proof execution attributes (`Proof[...]` and attributed `Resume`) surround the
whole decomposed plan with HOL's native modifier. The analyser preserves ordered
attribute keys and values separately from theorem registration attributes and
Resume's label and `smlname`. The injected tactic entry consumes a one-shot plan
runner inside the original expanded tactic wrapper, preserving custom modifier
construction, composition order, and the installed HOL's context and ambient
simpset behavior. Lazy factories for attributed leaves and selectors are compiled
inside that tactic slot, retaining HOL's lexical context readers while tactic
construction stays within the step timeout. Nested prover calls continue through HOL's ordinary prover.

Attributed bodies retain step diagnostics, timeouts, and traces,
but cannot save or restore mid-proof/failed-prefix checkpoints: a saved heap
inside a temporary modifier cannot replay its unwind. Their normal theorem-context
checkpoint is saved after the native declaration and modifier have returned.
Declarations with no parsed tactic body retain the whole-tactic prover path.
Normal theorem bodies should not fall back to timing the
entire theorem as one coarse tactic; if they need coarser treatment for a
validation-shape bug, the runtime should merge the specific branch/list/select
shape rather than hide the whole theorem inside `TAC_PROOF`. The
`<thm>_context.save` checkpoint is saved after the expanded theorem declaration
stores the theorem in the theory context. If a later source edit leaves an
earlier retained theorem prefix byte-identical and the resolved dependency
context still matches, a dirty/debug rebuild can load the nearest valid
theorem-context checkpoint and replay only the suffix to `export_theory()`.
No state is saved at the end of a successful proof: nothing would resume from
it, since the theorem-context checkpoint is the successor-ready state.

Proof instrumentation is separable from PolyML checkpoint creation and
retention. The command's requested proof-debugging policy applies to root-package
nodes. Dependency-package nodes instead use plain proof execution with checkpoint
creation, proof steps, tactic timeouts, step tracing, and failure REPL
disabled; developers who need those facilities build the
dependency as the root project. Kernel selection remains a toolchain property and
is unchanged for dependency nodes. A tracing-kernel build (`--trknl`) defaults
root-package nodes to the same plain policy, since it collects proof traces
rather than proof-development state; an explicit `--trace-steps`,
`--tactic-timeout` or `--repl-on-failure` re-enables the proof steps (and, for
the REPL, checkpoints) it needs. This effective per-node execution policy does
not enter final theory action keys.

For instrumented root-package actions, holbuild may create several local
checkpoint classes while executing a theory action: `deps_loaded` after loading resolved dependencies,
theorem-context states for modern AST `Theorem ... Proof ... QED`
declarations, failed-prefix proof-navigation state after instrumented proof
failures. Successful builds remove stale
failed-prefix checkpoints for the rebuilt source but retain reusable dependency
and theorem checkpoints for proof-edit resume until they are replaced or evicted.
The project-local checkpoint budget defaults to 5 GiB and can be configured with
`.holconfig.toml`'s local `[build].checkpoint_limit_gb`; old checkpoint families
are evicted when the budget is exceeded at build start/end and between completed
build nodes. Mid-build eviction excludes checkpoint families that may be referenced
by currently running PolyML child heaps. Each child can resume only from its own
node's checkpoint family; resolved project dependencies are loaded from ordinary
theory/object artifacts, so completed dependency checkpoint families remain
evictable. The effective floor is therefore the size of the active node families.
Checkpoint accounting includes save metadata and proof-resume sidecars as well as
the heap files themselves. A versioned local index avoids repeated recursive byte
scans; every build marks it dirty before children can run, maintains it in memory,
and writes it once during finalization. A crash or failed final scan/write leaves
the marker in place and forces a ground-truth scan next time. Indexed families are
also checked for existing artifact roots. A size-free topology walk verifies that
every family present on disk occurs in the index, so families written by an older
unmanaged process cannot hide bytes behind an otherwise valid index. Only a
topology mismatch triggers the recursive size scan and repair. Eviction only
credits a family after its artifact roots have actually disappeared.
`--skip-checkpoints` disables all `.save`/`.ok` creation while still running
modern theorem proofs through the selected instrumentation runtime. `--skip-proof-steps`
opts out of theorem instrumentation: with checkpoints still enabled, the build can
still save and consult `deps_loaded`, but there are no
theorem-context/failed-prefix proof-navigation checkpoints and no
tactic timeout enforcement for that build.
Checkpoints are restored in every theory included by the proof scope
(root-package theories by default). The build's targets save `deps_loaded`
and theorem and declaration contexts as they run; any other theory saves only
a failed proof's prefix, when one fails or times out. With no `deps_loaded`
under it, that prefix is a child of the toolchain's base state carrying every
ancestor, so it is compacted (`shareCommonData`) before it is saved.
`--all-checkpoints` and `--repl-on-failure` make every theory save as a target.
`holbuild run --from THEORY` and `repl --from THEORY` start interactive sessions
from THEORY's `deps_loaded` while it is current, and load THEORY on top when its
metadata matches its current input key. `run` takes no project lock, so `--from`
only reads ok-files and metadata; a concurrent build, `gc`, or eviction that
removes the chosen checkpoint first makes the session fail to start rather than
start from a wrong state. Without `--from`, sessions given `.sml` scripts take
THEORY from the scripts' dependencies, found by the same `load`-call and Holdep
analysis as build sources: of the root-package theories they reach, the one
with the most ancestors.

Current HOL versions also generate per-theory HTML documentation during
`export_theory()` by default. Holbuild disables both historical spellings of that
trace in a first-loaded child policy, including checkpoint-resume children. These
HTML files live only in the disposable stage and are not cache or build artifacts;
skipping them removes pretty-printing and I/O from the theory export transaction.

When proof steps are enabled, holbuild applies a tactic timeout to each
executable proof step, including attributed proofs, and to the whole-tactic path
for declarations with no parsed tactic body. The proof-step engine is holbuild's proof IR: it still
uses HOLSource parser recovery, but lowers `HOLSourceAST.exp` directly.
`--goalfrag` and `goalfrag-plan` have been removed. The CLI default is 2.5 seconds
per tactic step;
`--tactic-timeout SECONDS` overrides all manifest timeout policy for the invocation, and
`--tactic-timeout 0` disables it. Without a CLI override, `[build].tactic_timeout` sets
the package default and `[build.root_tactic_timeouts]` may set per-entry-point timeout
contracts keyed by `[build].roots` source paths. Entry-point contracts apply to the
root-package portion of the build dependency closure; dependency packages do not inherit a
consumer's proof-debug timeout. If multiple declared entry points can reach the same
root-package script, the script uses the minimum effective timeout. This timeout is a
property of the declared entry point graph, not of the current request, except that
`--tactic-timeout` overrides root-package entry point timeouts for the invocation. Timeout policy is not part of final artifact action keys,
but local metadata/cache records the timeout a successful build satisfied; a success under
60s may satisfy a later 180s request, while a success under 180s does not satisfy a later
60s request.

Steps containing a public `HolSmtLib` tactic name (`GENERIC_SMT_TAC`, `CVC_TAC`,
`CVC_ORACLE_TAC`, `YICES_TAC`, `Z3_TAC`, `Z3_ORACLE_TAC`, `cvc_tac`, `cvco_tac`,
`z3_tac`, or `z3o_tac`) run without the step timeout: solver execution and proof
replay can exceed the ordinary tactic budget. Names may be unqualified or under
any structure qualifier. Matching uses identifiers in the tactic program, ignoring
comments and string/term quotations. If one executable step mixes an SMT call with
other work, that entire step is untimed; other planned steps keep their limits.
Aliases with different names are not recognized. Timeout metadata and cache key
formats are unchanged; existing successful builds remain reusable.

Steps containing `metis_tac`, `METIS_TAC`, `BV_DECIDE_TAC`, `AUTO_TAC`, `FORCE_TAC`,
`AESOP_TAC` or `BLAST_TAC`, matched the same way, get twice the theory's timeout: proof
search, replay of proofs found by external provers, and a bit-vector decision
procedure's SAT solver run and proof check often need more than the default.
`--heavy-tactic-timeout SECONDS` sets their budget instead
(`0`: untimed) wherever steps are timed; a spec carries it only when it differs from
the default, and a worker resolves a missing one the same way. An SMT name anywhere in the step keeps it
untimed. The half-timeout retry and the timeout report use the step's own budget. The
default budget only grows with the configured timeout, so the rule above for reusing a
success under another timeout still holds; `--heavy-tactic-timeout` is not part of
that contract, as SMT steps are not. Entries built by 0.15.0, which gave these steps at
least 5 seconds instead, are reused as before, also by a build whose timeout is below 2.5
seconds.

A step that exceeds its timeout runs once more, at once and in the same process, with
half the timeout. Each timed call computes its result from the proof state it was given
and commits it to the proof history only on success, so the first attempt leaves the
proof history unchanged; side effects the tactic itself made before it was stopped (a
reference, a memo table) remain. If the second
attempt finishes, the step passes and the theory's build log gets one line,
`holbuild tactic timeout retry passed: <step> (budget <s>s; retry <ms> ms wall; GC during
first attempt <ms> ms)`. If it times out too, the step fails as a timeout, reported with
the full timeout. The intent is that a step that stalled once (on a loaded host, say)
passes, while one that needs about the timeout of real work still fails. A step that Poly/ML interrupts before
the timeout is not run again.

Before the clock of a timed step starts, holbuild may run a full garbage collection. In a
run that saves no state, Poly/ML can keep the heap the same size while the theory grows,
so its allocation area shrinks and a step that allocates a lot loses its time to minor
collections. holbuild collects when the area is under 192 MB and under half of its largest
size at an earlier step, then not again until the area has grown back. A run that restores
a saved state does not do this, because a collection could add a second to an edit check.

A timeout is not a tactic failure: inside `TRY`, an `ORELSE`/`FIRST` alternative or a
structural repeat body it fails the build at that step instead of taking the combinator's
failure branch. It records no try, choice or repeat event for that body. The failed-prefix
checkpoint is saved where the outermost such combinator started that body rather than
inside it: at the `TRY` or choice's entry, or at the start of the timed-out iteration of a
structural repeat. Tactic-level `REPEAT`/`rpt` is an opaque leaf (see above), so it is
timed as one step and fails like any other leaf.

`holbuild execution-plan THEORY:NAME` prints the proof-step plan for a theorem
or an explicit termination proof. For a shared name, it looks for a top-level
theorem, a top-level termination proof, a theorem in a `local` block, then a
termination proof in a `local` block. Use `THEORY:termination:NAME` to select the
termination proof or `THEORY:theorem:NAME` to select the theorem explicitly.

The command discovers sources and reads the selected proof from the theory
script. It prints the executable proof-IR plan without taking the project
build lock, planning dependencies, consulting the cache or executing the proof.
The pretty form must remain faithful to the IR: each numbered line is one executable tactic/list-tactic operation or structural delimiter; indentation
and parenthesized body text are formatting only. List-step labels describe the
list tactic itself, without legacy `>> list_tac` prefixes; the `list-step` kind
already records that the leaf executes as a list tactic. Structural `each` nodes
represent decomposed RHS tactics of `THEN` that must be applied independently to
each focused goal. Atomic tactic leaves after `>>` do not need an explicit
`each`: they are still executed as HOL tactic fragments, so HOL/proof-manager
sequencing preserves the usual per-goal `THEN` semantics. The explicit `each` is
needed only when holbuild has decomposed the RHS into Proof-IR control such as
`try`, `choice`, or assertion/branch structure. For example,
`CONJ_TAC >> simp[] >> `F` by tac >> rw[]` should plan as an atomic `simp[]`
step followed by an `each` block containing a `by` assertion step and its solving
branch, then an atomic `rw[]` step.  The assertion step must use HOL's `by`
subgoal construction semantics (currently via `BasicProvers.byA`), not explicit
`sg`, because infix `by` has special handling for some goal shapes such as
wildcard equality-chain assertions. The `each` makes the assertion-and-branch body run once for
each goal produced by the preceding tactics rather than once over the aggregate
focused goal list. A future optimization may elide or fast-path `each` when the
runtime (or static planning) knows there is exactly one focused goal, but any such
optimization must preserve the same diagnostic and failed-prefix path semantics.
The goal is that a developer can debug a divergence by inspecting the plan and
knowing the HOL tactic combinator semantics.

`--trace-steps` executes the build and records runtime plans plus before/after
trace lines for all instrumented proofs in the child log. The internal proof-step
trace can also be forced with `HOLBUILD_PROOF_STEPS_TRACE=1` for debugging.
On failure, holbuild
prints the failed theorem's trace excerpt with per-fragment elapsed time and
open-goal counts. Use `--force` with trace when the artifact is already up to date
and you need source execution; `--force` bypasses local up-to-date checks and
global cache restore without disabling cache publication. `--repl-on-failure`
serializes the build and starts `hol repl` from the newest failed-prefix
checkpoint when a theory action fails, falling back to the replay/deps-loaded
checkpoint if no failed-prefix state is available; it requires checkpoints and is
not an action-key input. Planning/tracing are not action-key inputs. Because
timeouts and tracing only exist in the proof-step runtime,
`--skip-proof-steps --tactic-timeout ...`, `--skip-proof-steps --trace-steps ...`, and
`--skip-proof-steps --repl-on-failure ...` are rejected instead of silently ignoring
the request. In JSON mode, failure evidence is structured and bounded for agent/tool
consumers by default; `build --retain-debug-artifacts` is an explicit human/harness
debugging mode that retains durable failure logs and reports them as
`debug_artifacts.log`, without retaining internal stage directories. Proof engine, checkpoint creation, tactic timeout, planning, and tracing are execution/debug policy,
not final artifact semantics. They must not be included in the final theory
action key or local metadata comparison for `.uo/.ui/.dat`: switching
`--skip-proof-steps`, `--skip-checkpoints`, `--all-checkpoints`, or root tactic timeout should not rebuild
an otherwise up-to-date semantic artifact when its recorded timeout contract
satisfies the request. `--allow-cache-timeout-discrepancy` explicitly waives that
completed-artifact check for both project metadata and every build-cache origin;
it does not waive checkpoint compatibility or source-execution watchdogs.
Reuse admitted by this waiver retains the artifact or cache manifest's recorded
timeout in project metadata rather than replacing it with the request. If
proof-step execution and plain source execution produce different final
artifacts or success/failure behavior, that is
an instrumentation bug to fix, not a separate artifact identity.
Checkpoint validity remains separate and is represented by checkpoint paths plus
`.ok` metadata keyed by dependency context and source prefix. On timeout,
holbuild reports the timed-out tactic and does not retry the script through the
plain non-instrumented fallback, since that would remove the only timeout guard.
Current
production dogfooding has shown that some legitimate root-project simplification
steps exceed 30s; use `--tactic-timeout 0` for full semantic production builds
and a larger finite timeout such as 60s for root timeout smoke testing when
appropriate.

Other theorem-producing syntax, such as simple `Theorem name = thm` declarations,
`store_thm` calls, `Resume`, or `Finalise`, is not checkpoint-instrumented in v1.
Those declarations still execute during normal source builds/replays, but they do
not produce theorem-context checkpoints unless later modeled from the
AST with correct proof-manager state. Do not add ad hoc text-scanned wrappers for
these forms.

## Legacy transition

Existing projects can keep using Holmake until they opt into project mode. In
project mode:

```text
- no `.holpath`
- no `HOLPATH` ambient dependency search
- no user-facing INCLUDES
- no Holmakefile interpretation
- dependencies require manifests or explicit shims
- user-specific dependency locations go in uncommitted `.holconfig.toml`
```

A minimal legacy-standard project manifest can be as small as:

```toml
[project]
name = "foo"

[build]
members = ["."]
```

If a project relies on custom Holmakefile behavior, it should either stay on
legacy Holmake during the transition or provide manifest-level declarations for
those behaviors when the schema grows them.
