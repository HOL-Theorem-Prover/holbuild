use "sml/sml_dependency_scan.sml";

val source = String.concat
  ["val _ = \"a\\\n  \\\";\n",
   "load (* nested (* comment *) *) \"GapLib\";\n",
   "load \"dir/Ga\\ \t\\pOther\";\n",
   "use \"input\\\n  \\/file.sml\";\n",
   "holbuild_extra_deps [\"extra\\  \\/input\"];\n",
   "holbuild_extra_outputs [\"out\\  \\/data\"];\n",
   "val _ = \"escaped quote: \\\" load \\\"NotALoad\\\"\";\n"];

val facts = HolbuildSmlDependencyScan.scan_dependencies source;
val _ =
  if List.exists (fn name => name = "GapLib") (#loads facts) andalso
     List.exists (fn name => name = "dir/GapOther") (#loads facts) andalso
     length (#loads facts) = 2 andalso
     #uses facts = ["input/file.sml"] andalso
     #extra_deps facts = ["extra/input"] andalso
     #extra_outputs facts = ["out/data"]
  then () else raise Fail "dependency literals around SML string gaps";

val _ =
  if HolbuildSmlDependencyScan.header_libs "Theory C\nLibs sortingLib\n\nexport_theory();\n" = ["sortingLib"]
  then () else raise Fail "SML body leaked into Libs";
