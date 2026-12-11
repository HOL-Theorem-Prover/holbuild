use std::fmt::Write as _;
use std::path::Path;

use crate::{kv, runtime, statement_diagnostic};

pub(crate) fn sml_string(text: &str) -> String {
    let mut quoted = String::with_capacity(text.len() + 2);
    quoted.push('"');
    for character in text.chars() {
        match character {
            '\\' => quoted.push_str("\\\\"),
            '"' => quoted.push_str("\\\""),
            '\n' => quoted.push_str("\\n"),
            '\t' => quoted.push_str("\\t"),
            _ => quoted.push(character),
        }
    }
    quoted.push('"');
    quoted
}

pub(crate) fn sml_path(path: &Path) -> String {
    sml_string(&path.to_string_lossy())
}

pub(crate) fn if_structure_has(name: &str, values: &[&str], code: &str) -> String {
    let values = values
        .iter()
        .map(|value| sml_string(value))
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "val _ = case #lookupStruct PolyML.globalNameSpace {} of NONE => () | SOME found => \
         if List.all (Option.isSome o #lookupVal (PolyML.NameSpace.Structures.contents found)) \
         [{values}] then CompilerSpecific.quietbind {} else ();",
        sml_string(name),
        sml_string(code),
    )
}

fn phase_marker(name: &str) -> String {
    format!(
        "val _ = (TextIO.output (TextIO.stdErr, \"\\nholbuild hol-phases {name}=\" ^ \
         LargeInt.toString (Time.toMilliseconds (Time.now ())) ^ \"\\n\"); TextIO.flushOut TextIO.stdErr);"
    )
}

pub(crate) fn preload(
    loads: &[String],
    checkpoint: Option<&[String; 2]>,
    module_heaps: bool,
    pipeline: bool,
    ahead: Option<&Path>,
    promote: bool,
) -> String {
    let root = runtime::root();
    let mut lines = vec![session_runtime(&root)];
    if let Some(dir) = ahead {
        lines.extend(ahead_start(&root, dir, module_heaps));
    }
    lines.extend(
        loads
            .iter()
            .map(|name| format!("HolbuildRuntime.load {};", sml_string(name))),
    );
    if ahead.is_some() {
        lines.extend([
            "val _ = HolbuildAheadLoad.finish ();".to_owned(),
            "structure HolbuildRuntime = HolbuildAheadPlainRuntime;".to_owned(),
        ]);
    }
    if let Some([path, ok]) = checkpoint {
        lines.extend(save_deps_lines(&root, path, ok, module_heaps));
    }
    let statistics = sml_string(
        r#"val _ = let val {hits, misses, writes} = TheoryModules.statistics () in TextIO.output (TextIO.stdErr, "holbuild hol-phases holmodhitn=" ^ Int.toString hits ^ " holmodmissn=" ^ Int.toString misses ^ " holmodwriten=" ^ Int.toString writes ^ "\n") end;"#,
    );
    lines.push(format!(
        "val _ = case #lookupStruct PolyML.globalNameSpace \"TheoryModules\" of NONE => () | SOME modules => \
         if List.all (Option.isSome o #lookupVal (PolyML.NameSpace.Structures.contents modules)) \
         [\"statistics\"] then (CompilerSpecific.quietbind {statistics} handle _ => ()) else ();"
    ));
    if promote {
        lines.push(include_str!("promote_preload.sml").trim_end().to_owned());
    }
    if pipeline {
        lines.push(format!(
            "val _ = HolbuildRuntime.use {};",
            sml_path(&root.join("sml/deferred_proofs_runtime.sml")),
        ));
    }
    kv::render(&lines)
}

fn session_runtime(root: &Path) -> String {
    runtime::SESSION_FILES
        .iter()
        .map(|file| format!("use {};", sml_path(&root.join(file))))
        .collect::<Vec<_>>()
        .join(" ")
}

fn ahead_start(root: &Path, dir: &Path, module_heaps: bool) -> [String; 7] {
    let path = sml_path(dir);
    let no_loader = sml_string("this toolchain's HOL has no Meta.loadPlan");
    [
        format!(
            "val _ = if (case #lookupStruct PolyML.globalNameSpace \"Meta\" of NONE => false | SOME meta => \
             Option.isSome (#lookupVal (PolyML.NameSpace.Structures.contents meta) \"loadPlan\")) then () \
             else (HolbuildRuntime.write_text {} {no_loader}; OS.Process.exit OS.Process.failure);",
            sml_path(&dir.join("abandoned")),
        ),
        format!("HolbuildRuntime.use {};", sml_path(&root.join("sml/ahead_load_runtime.sml"))),
        if_structure_has("Meta", &["moduleSourceLoader"],
            "val _ = let val loader = !Meta.moduleSourceLoader in \
             Meta.moduleSourceLoader := (fn use => fn file => (HolbuildAheadLoad.record file; loader use file)); \
             HolbuildAheadLoad.loader := HolbuildRuntime.load; \
             HolbuildAheadLoad.restore := (fn () => Meta.moduleSourceLoader := loader) end;",
        ),
        "val _ = Meta.loadPath := List.filter (fn dir => not (String.isSubstring \"/.holbuild/checkpoints/\" (dir ^ \"/\") \
         orelse String.isSubstring \"/.holbuild/logs/\" (dir ^ \"/\"))) (!Meta.loadPath);".to_owned(),
        format!("val _ = HolbuildAheadLoad.start {path} false {module_heaps};"),
        "structure HolbuildAheadPlainRuntime = HolbuildRuntime;".to_owned(),
        "structure HolbuildRuntime = struct open HolbuildRuntime val load = HolbuildAheadLoad.load end;".to_owned(),
    ]
}

fn save_deps_lines(root: &Path, path: &str, ok: &str, module_heaps: bool) -> [String; 2] {
    let save_runtime = sml_path(&root.join("sml/checkpoint_save_runtime.sml"));
    let path = sml_string(path);
    let ok = sml_string(ok);
    [
        format!("HolbuildRuntime.use {save_runtime};"),
        format!(
            "val _ = let val start = Time.now () in \
             HolbuildCheckpointSaveRuntime.with_toolchain_load_path (fn () => \
             HolbuildCheckpointSaveRuntime.save_deps_checkpoint {{label = \"deps_loaded\", path = {path}, \
             ok_text = {ok}, depth = HolbuildRuntime.save_hierarchy_depth (), modules = {module_heaps}}}); \
             TextIO.output (TextIO.stdErr, \"holbuild hol-phases holsave=\" ^ \
             LargeInt.toString (LargeInt.max (0, Time.toMilliseconds (Time.- (Time.now (), start)))) ^ \"\\n\") end;"
        ),
    ]
}

pub(crate) fn child_policy(stage: &Path) -> String {
    let objroot = stage.join(".hol");
    let config = format!(
        "val _ = HFS_NameMunge.configure (SOME {{srcroot = {}, objroot = {}}});",
        sml_path(stage),
        sml_path(&objroot),
    );
    let mut policy = format!(
        "(* HOL discovers sibling stages at startup; they can disappear during a load. *)\n\
         val _ = Meta.loadPath := List.filter (fn dir => not \
         (String.isSubstring \"/.holbuild/stage/\" (dir ^ \"/\"))) (!Meta.loadPath);\n{}\n",
        if_structure_has("HFS_NameMunge", &["configure"], &config),
    );
    policy.push_str(&child_traces("set_trace", " 0"));
    policy.push('\n');
    policy.push_str(&statement_diagnostic::child_policy());
    policy
}

pub(crate) fn reset_child_traces() -> String {
    child_traces("reset_trace", "")
}

fn child_traces(action: &str, value: &str) -> String {
    let mut policy = String::new();
    for trace in ["TheoryPP.include_docs", "TheoryPP.include_html_docs"] {
        let call = sml_string(&format!(".{action} \"{trace}\"{value} handle _ => ());"));
        writeln!(
            policy,
            "val _ = CompilerSpecific.quietbind (\"val _ = (\" ^ \
             (if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HOLFlags\") then \"HOLFlags\" else \"Feedback\") ^ {call});",
        ).ok();
    }
    policy
}

pub(crate) fn script_start(file: &str) -> String {
    let phase = phase_marker("holscriptstart");
    let q_use = if_structure_has(
        "QUse",
        &["failOnError"],
        "val HolbuildQUseFailOnError = QUse.failOnError;",
    );
    let file = sml_string(file);
    format!(
        r#"{phase}
val HolbuildQUseFailOnError = ref false;
{q_use}
val _ = let
  val file = {file}
  fun parse_error msg = (TextIO.print msg; OS.Process.exit OS.Process.failure)
  val input = HOLFileSys.openIn ".hol/holbuild-script.sml"
  val {{read, fileline, eof}} = HOLSource.streamToReader {{quietOpen = false, print = parse_error}} file input
  fun line () = #line (fileline ()) + 1
in
  while not (eof ()) do (
    PolyML.compiler (read, [PolyML.Compiler.CPFileName file, PolyML.Compiler.CPLineNo line]) ();
    if !HolbuildQUseFailOnError andalso QUse.hadError () then OS.Process.exit OS.Process.failure else ());
  HOLFileSys.closeIn input
end;
"#
    )
}

pub(crate) fn script_source(source_name: &str, source: &str) -> String {
    format!("#(FILE={})\n#(LINE=0)\n{source}", sml_string(source_name))
}

pub(crate) fn export(
    stage: &Path,
    signature: &Path,
    proof_threads: Option<usize>,
    check_only: bool,
) -> String {
    if check_only {
        return kv::render(&[phase_marker("holscriptend"), phase_marker("holexportend")]);
    }
    let signature = sml_path(signature);
    let parents = sml_path(&stage.join("holbuild-theory-parents.txt"));
    let mldeps = sml_path(&stage.join("holbuild-theory-mldeps.txt"));
    let rss = sml_path(&stage.join("holbuild-peak-rss.txt"));
    let mut lines = vec![
        phase_marker("holscriptend"),
        format!("val _ = HolbuildRuntime.write_parent_report {parents};"),
        format!("val _ = HolbuildRuntime.write_mldeps_report {mldeps};"),
        format!("val _ = HolbuildRuntime.export_theory_if_needed {signature};"),
    ];
    lines.extend(match proof_threads {
        Some(threads) => {
            let outline = stage.join("holbuild-outline");
            vec![
                phase_marker("holexportend"),
                format!("val _ = HolbuildDeferred.publish_outline {{sig_path = {signature}, outline_dir = {}}};", sml_path(&outline)),
                format!("val _ = HolbuildDeferred.prove_all {threads};"),
                format!("val _ = HolbuildDeferred.finalize {signature};"),
                format!("val _ = HolbuildRuntime.write_text {} \"\";", sml_path(&outline.join("finalized"))),
            ]
        }
        None => vec![
            format!("val _ = HolbuildRuntime.normalize_theory_export {signature};"),
            phase_marker("holexportend"),
        ],
    });
    lines.push(format!(
        "val _ = let fun find s = case TextIO.inputLine s of NONE => \"\" \
             | SOME l => if String.isPrefix \"VmHWM:\" l then l else find s; \
             val s = TextIO.openIn \"/proc/self/status\"; val l = find s before TextIO.closeIn s; \
             val out = TextIO.openOut {rss} \
             in TextIO.output (out, l); TextIO.closeOut out end handle _ => ();"
    ));
    kv::render(&lines)
}
