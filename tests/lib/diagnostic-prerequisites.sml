use "tests/lib/analyser-prerequisites.sml";

use "sml/project/dependencies.sml";
val () = List.app use
  ["sml/version.sml",
   "sml/diagnostic_limits.sml", "sml/mismatch_report.sml",
   "sml/core/suggest.sml",
   "sml/core/manifest_util.sml",
   "sml/project/package_definition.sml",
   "sml/project/package_provenance.sml",
   "sml/project/local_config.sml",
   "sml/project/project.sml",
   "sml/project/project_graph.sml",
   "sml/project/toolchain.sml",
   "sml/project/generators.sml",
   "sml/project/package_prepare.sml",
   "sml/project/source_index.sml",
   "sml/project/names.sml",
   "sml/project/package_component.sml",
   "sml/project/component_provider.sml",
   "sml/plan/build_plan.sml",
   "sml/plan/theory_checkpoints.sml"];
