#!/usr/bin/env bash

write_load_order_fixture() {
  local dep zdep project header
  # sortingTheory is built from HOL's sources (package hol, src/sort) but sits
  # in sigobj in a Holmake build, so it sorts with sumTheory by name.
  #
  # Package dep keeps its theory in a/, which sorts before HOL's sigobj but
  # loads after it: dep is a package, HOL comes first.  dep and zdep are both
  # one level above HOL, as packages taken from HOL's tree count as HOL, so
  # they load by name.
  dep=$1/dep
  mkdir -p "$dep/a" "$dep/shims"
  cat > "$dep/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "dep"

[build]
members = ["a"]

[dependencies.holexamples]
from = "hol"
path = "."
manifest = "shims/holexamples.toml"
TOML
  cat > "$dep/a/depScript.sml" <<'SML'
Theory dep

Theorem dep_thm:
  T
Proof
  simp[]
QED
SML
  zdep=$1/zdep
  mkdir -p "$zdep/a"
  cat > "$zdep/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "zdep"

[build]
members = ["a"]
TOML
  cat > "$zdep/a/zdepScript.sml" <<'SML'
Theory zdep

Theorem zdep_thm:
  T
Proof
  simp[]
QED
SML

  project=$1/project
  mkdir -p "$project/src/a" "$project/src/b" "$project/src/top" "$project/shims"
  write_simple_project "$project" order
  cat >> "$project/holproject.toml" <<'TOML'

[dependencies.dep]
git = "https://example.invalid/dep.git"
rev = "1111111111111111111111111111111111111111"

[dependencies.zdep]
git = "https://example.invalid/zdep.git"
rev = "2222222222222222222222222222222222222222"

[dependencies.holexamples]
from = "hol"
path = "."
manifest = "shims/holexamples.toml"
TOML
  cat > "$project/.holconfig.toml" <<'TOML'
[overrides.dep]
path = "../dep"

[overrides.zdep]
path = "../zdep"
TOML
  cat > "$project/shims/holexamples.toml" <<'TOML'
[holbuild]
minimum_version = "0.10.0"

[project]
name = "holexamples"

[build]
members = ["examples/countchars"]
TOML
  cp "$project/shims/holexamples.toml" "$dep/shims/holexamples.toml"
  cat > "$project/src/a/yScript.sml" <<'SML'
Theory y

Theorem y_thm:
  T
Proof
  simp[]
QED
SML
  cat > "$project/src/b/bScript.sml" <<'SML'
Theory b

Theorem b_thm:
  T
Proof
  simp[]
QED
SML
  cat > "$project/src/b/aLib.sml" <<'SML'
structure aLib =
struct
  val a = true
end
SML
  # The header names its dependencies out of order.
  header='Ancestors b countchars y zdep sum dep sorting arithmetic
Libs aLib'
  cat > "$project/src/top/useScript.sml" <<SML
Theory use
$header

val _ = aLib.a;

Theorem use_thm:
  T
Proof
  simp[]
QED
SML
  cat > "$project/src/top/failScript.sml" <<SML
Theory fail
$header

val _ = raise Fail "keep the stage for preload inspection";
SML
}
