#!/usr/bin/env bash

# write_generator PROJECT THEORY FILE TEXT [LINE...]: a theory that writes
# the SML string TEXT to FILE.
write_generator() {
  local project=$1 theory=$2 file=$3 text=$4
  shift 4
  {
    echo 'open HolKernel Parse boolLib bossLib;'
    printf '%s\n' "$@"
    cat <<SML
val _ = new_theory "$theory";
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["$file"];
val () = let val out = TextIO.openOut "$file"
         in TextIO.output (out, $text); TextIO.closeOut out end;
val _ = export_theory ();
SML
  } > "$project/src/${theory}Script.sml"
}

# read_input FILE: the lines that declare FILE as the script's input.
read_input() {
  printf '%s\n' 'fun holbuild_extra_deps (_ : string list) = ();' "val () = holbuild_extra_deps [\"$1\"];"
}

# copy_of FILE: SML for what FILE holds.
copy_of() {
  printf '%s' "let val f = TextIO.openIn \"$1\" in TextIO.inputAll f before TextIO.closeIn f end"
}
