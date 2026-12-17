structure HolbuildBuiltinManifests : sig
  val empty_hol_manifest_text : string
  val hol_source_manifest_version : string
  val holdir_manifest_name : string
  val manifest_text : string list -> string
  val toml_string : string -> string
end =
struct

val holdir_manifest_name = "builtin:HOLDIR"
val manifest_minimum_version = "0.10.0"
val hol_source_manifest_version = "holbuild-hol-source-manifest-v4"

fun toml_string s =
  "\"" ^ String.translate (fn #"\\" => "\\\\" | #"\"" => "\\\"" | c => str c) s ^ "\""

fun manifest_text members =
  String.concatWith "\n"
    ( ["# " ^ hol_source_manifest_version,
       "# Built-in manifest for the reserved HOL dependency.",
       "# The shared toolchain builds the configured HOL sequence into sigobj;",
       "# remaining default-build source directories are generated per toolchain.",
       "",
       "[holbuild]",
       "schema = 2",
       "minimum_version = " ^ toml_string manifest_minimum_version,
       "",
       "[project]",
       "name = \"hol\"",
       "version = \"builtin-implicit-hol\"",
       "",
       "[build]",
       "members = ["] @
      map (fn member => "  " ^ toml_string member ^ ",") members @
      ["]",
       "exclude_globs = [",
       "  \"*/selftest.sml\",",
       "  \"*/test.sml\",",
       "  \"*/tests/*\",",
       "  \"*/theory_tests/*\",",
       "  \"*/examples/*\",",
       "  \"*/Manual/*\",",
       "  \"src/emit/MLton/*\",",
       "  \"src/portableML/mlton/*\",",
       "  \"src/portableML/mosml/*\",",
       "  \"src/simp/src/mosml/*\",",
       "  \"src/tracing/no/*\",",
       "  \"src/num/reduce/conv-old/*\",",
       "]",
       ""] )

val empty_hol_manifest_text = manifest_text []

end
