use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow};
use holbuild_core::prefix_sha256s;

use crate::execution_options::{ExecutionOptions, real_text};
use crate::prelude::{script_source, sml_string};
use crate::proof_analysis::{Proof, ProofAnalysis, Step, Termination};
use crate::proof_checkpoints::{ProofCheckpoint, ProofCheckpoints};
use crate::runtime;

const RESUME_THEORY_CPU: &str = "val _ = if Option.isSome (!HolbuildTheoryCpuState.carried) andalso \
    Bool.not (Option.isSome (!HolbuildTheoryCpuState.since)) \
    then HolbuildTheoryCpuState.since := SOME (HolbuildCheckpointSaveRuntime.process_cpu ()) else ();\n";

pub(crate) struct ProofScript<'a> {
    source: &'a str,
    filename: &'a str,
    analysis: &'a ProofAnalysis,
    checkpoints: Vec<ProofCheckpoint>,
    lines: Vec<usize>,
}

#[derive(Clone, Copy)]
pub(crate) struct ScriptPolicy<'a> {
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) save: bool,
    pub(crate) contexts: bool,
    pub(crate) share: bool,
    pub(crate) timeout_marker: &'a Path,
}

pub(crate) struct ContextReplay<'a> {
    pub(crate) path: &'a Path,
    pub(crate) boundary: usize,
    pub(crate) label: &'a str,
}

pub(crate) struct FailedReplay<'a> {
    step: &'a Step<Proof>,
    checkpoint: &'a ProofCheckpoint,
    pub(crate) leaves: usize,
}

impl FailedReplay<'_> {
    pub(crate) fn path(&self) -> &Path {
        &self.checkpoint.failed.path
    }

    pub(crate) fn boundary(&self) -> usize {
        self.step.declaration.boundary
    }

    pub(crate) fn label(&self) -> &str {
        &self.step.declaration.safe_name
    }
}

impl<'a> ProofScript<'a> {
    pub(crate) fn new(
        source: &'a str,
        filename: &'a str,
        analysis: &'a ProofAnalysis,
        checkpoints: &ProofCheckpoints<'_>,
    ) -> Self {
        let hashes = prefix_sha256s(
            source.as_bytes(),
            analysis.proofs.iter().map(|step| step.declaration.start),
        );
        let checkpoints = analysis
            .proofs
            .iter()
            .zip(hashes)
            .map(|(step, hash)| {
                let proof = &step.declaration;
                checkpoints.theorem(proof, &hash, &source[proof.start..proof.tactic.start])
            })
            .collect();
        Self {
            source,
            filename,
            analysis,
            checkpoints,
            lines: source
                .match_indices('\n')
                .map(|(offset, _)| offset + 1)
                .collect(),
        }
    }

    pub(crate) fn prepare_for_save(&self) -> Result<()> {
        for (step, checkpoint) in self.analysis.proofs.iter().zip(&self.checkpoints) {
            if !step.declaration.local {
                checkpoint.context.prepare_for_save()?;
                checkpoint.failed.prepare_for_save()?;
            }
        }
        Ok(())
    }

    pub(crate) fn context_replay(&self, parent: &Path) -> Option<ContextReplay<'_>> {
        self.analysis
            .proofs
            .iter()
            .zip(&self.checkpoints)
            .rev()
            .find_map(|(step, checkpoint)| {
                let proof = &step.declaration;
                (!proof.local && checkpoint.context.usable(parent)).then_some(ContextReplay {
                    path: &checkpoint.context.path,
                    boundary: proof.boundary,
                    label: &proof.safe_name,
                })
            })
    }

    pub(crate) fn failed_replay(
        &self,
        base: &Path,
        deps: Option<&Path>,
    ) -> Option<FailedReplay<'_>> {
        self.analysis
            .proofs
            .iter()
            .zip(&self.checkpoints)
            .rev()
            .find_map(|(step, checkpoint)| {
                let proof = &step.declaration;
                if proof.local || !proof.attrs.is_empty() {
                    return None;
                }
                let leaves = checkpoint.failed.failed_steps()?;
                let parent = checkpoint.failed.parent()?;
                let current = parent == base
                    || deps.is_some_and(|deps| {
                        parent == deps
                            || self.checkpoints.iter().any(|checkpoint| {
                                checkpoint.context.path == parent && checkpoint.context.usable(deps)
                            })
                    });
                current.then_some(FailedReplay {
                    step,
                    checkpoint,
                    leaves,
                })
            })
    }

    pub(crate) fn render_failed(
        &self,
        policy: &ScriptPolicy<'_>,
        replay: &FailedReplay<'_>,
    ) -> Result<String> {
        let proof = &replay.step.declaration;
        let failed = &replay.checkpoint.failed;
        let steps = &replay.step.ir.steps;
        let call = format!(
            "HolbuildProofRuntime.finish_failed_prefix {} {} {} {} {} {}",
            sml_string(&proof.kind),
            sml_string(&proof.name),
            proof.start,
            sml_string(&proof.tactic_text),
            sml_string(&failed.path.to_string_lossy()),
            sml_string(&failed.marker),
        );
        let mut output = format!(
            "#(LINE={})\n{RESUME_THEORY_CPU}{}",
            self.lines.len() + 2,
            runtime_install(policy)
        );
        writeln!(
            output,
            "#(FILE={})\nval _ = HolbuildProofRuntime.set_theorem_plan (SOME ({steps}));\n\
            val _ = HolbuildProofRuntime.end_gap \"holplan\";",
            sml_string(self.filename)
        )
        .ok();
        output.push_str(&self.location(proof.start));
        if proof.kind == "resume" {
            output.push_str(&self.source[proof.start..proof.tactic.start]);
            write!(output, "(ACCEPT_TAC ({call}))").ok();
            output.push_str(&self.source[proof.tactic.end..proof.boundary]);
            output.push('\n');
        } else {
            let header = &self.source.as_bytes()[proof.start..proof.tactic.start];
            let colon = header_end(header)
                .ok_or_else(|| anyhow!("no header colon in theorem {}", proof.name))?;
            output.push_str(&self.source[proof.start..proof.start + colon]);
            writeln!(output, " =\n  ({call});").ok();
        }
        output.push_str(&self.render_suffix(policy, proof.boundary, true));
        Ok(output)
    }

    pub(crate) fn location_text(&self, path: &Path, offset: usize) -> String {
        let (line, column) = self.position(offset);
        format!("{}:{}:{}", path.display(), line + 1, column + 1)
    }

    pub(crate) fn render(&self, policy: &ScriptPolicy<'_>, offset: usize) -> String {
        self.render_suffix(policy, offset, false)
    }

    fn render_suffix(&self, policy: &ScriptPolicy<'_>, offset: usize, installed: bool) -> String {
        let mut events: Vec<_> = self
            .analysis
            .proofs
            .iter()
            .zip(&self.checkpoints)
            .filter(|(step, _)| step.declaration.boundary > offset)
            .map(|(step, checkpoint)| Event::Theorem(step, checkpoint))
            .chain(
                self.analysis
                    .terminations
                    .iter()
                    .filter(|step| step.declaration.start >= offset)
                    .map(Event::Termination),
            )
            .collect();
        if events.is_empty() && offset == 0 {
            return script_source(self.filename, self.source);
        }
        events.sort_by_key(Event::start);
        let code_pragma = format!("#(LINE={})\n", self.lines.len() + 2);
        let mut result = code_pragma.clone();
        if !installed {
            let prelude = if events.is_empty() {
                save_runtime(policy.options.checkpoint_seconds)
            } else {
                runtime_prelude(policy)
            };
            result.push_str(&prelude);
        }
        if events
            .iter()
            .any(|event| matches!(event, Event::Termination(_)))
        {
            result.push_str(TERMINATION_RUNTIME);
        }
        writeln!(result, "#(FILE={})", sml_string(self.filename)).ok();
        result.push_str(&self.location(offset));
        let mut position = offset;
        for event in events {
            if event.start() < position {
                continue;
            }
            result.push_str(&self.source[position..event.start()]);
            position = match event {
                Event::Theorem(step, checkpoint) => {
                    self.emit_theorem(&mut result, step, checkpoint, &code_pragma)
                }
                Event::Termination(step) => self.emit_termination(&mut result, step, &code_pragma),
            };
            result.push_str(&self.location(position));
        }
        result.push_str(&self.source[position..]);
        result
    }

    fn emit_theorem(
        &self,
        text: &mut String,
        step: &Step<Proof>,
        checkpoint: &ProofCheckpoint,
        code: &str,
    ) -> usize {
        let proof = &step.declaration;
        text.push_str(&begin_theorem(step, checkpoint));
        text.push_str(&self.location(proof.start));
        text.push_str(&self.source[proof.start..proof.tactic.start]);
        text.push_str("HolbuildProofRuntime.proof_ir_tactic (fn () => (");
        text.push_str(&self.source[proof.tactic.clone()]);
        text.push_str("))");
        let factories =
            (proof.local || !proof.attrs.is_empty()).then_some(step.ir.factories.as_str());
        text.push_str(&factories_arg(code, factories));
        text.push_str(&self.source[proof.tactic.end..proof.boundary]);
        text.push_str("\nval _ = HolbuildProofRuntime.finish_theorem_declaration();\n");
        proof.boundary
    }

    fn emit_termination(&self, text: &mut String, step: &Step<Termination>, code: &str) -> usize {
        let definition = &step.declaration;
        let name = sml_string(&definition.name);
        let start = definition.start;
        let steps = &step.ir.steps;
        let tactic_text = sml_string(&definition.tactic_text);
        writeln!(
            text,
            "val _ = HolbuildTerminationDiagnosticsRuntime.begin_definition {name} {start};"
        )
        .ok();
        text.push_str(&self.location(start));
        text.push_str(&self.source[start..definition.tactic.start]);
        write!(
            text,
            "(HolbuildTerminationDiagnosticsRuntime.report_goal {name} {start} \
             ((HolbuildProofRuntime.termination_tactic {name} {start} {tactic_text} ({steps}) \
             (HolbuildTacticCompat.delay_tactic (fn () => ("
        )
        .ok();
        text.push_str(&self.source[definition.tactic.clone()]);
        text.push_str(")))");
        text.push_str(&factories_arg(
            code,
            definition.local.then_some(step.ir.factories.as_str()),
        ));
        text.push_str(" NONE)))");
        text.push_str(&self.source[definition.tactic.end..definition.boundary]);
        writeln!(
            text,
            "\nval _ = HolbuildTerminationDiagnosticsRuntime.end_definition {name} {start};"
        )
        .ok();
        definition.boundary
    }

    fn location(&self, offset: usize) -> String {
        let (line, col) = self.position(offset);
        format!("#(LINE={line})\n{}", " ".repeat(col))
    }

    fn position(&self, offset: usize) -> (usize, usize) {
        let line = self.lines.partition_point(|&start| start <= offset);
        let start = line
            .checked_sub(1)
            .map_or(0, |previous| self.lines[previous]);
        (line, offset - start)
    }
}

fn header_end(header: &[u8]) -> Option<usize> {
    let mut at = 0;
    let mut comment = 0_usize;
    let mut attrs = 0_usize;
    while let Some(&next) = header.get(at) {
        match (header.get(at..at + 2), next, comment) {
            (Some(b"(*"), _, _) => {
                comment += 1;
                at += 1;
            }
            (Some(b"*)"), _, 1..) => {
                comment -= 1;
                at += 1;
            }
            (_, b'[', 0) => attrs += 1,
            (_, b']', 0) => attrs = attrs.saturating_sub(1),
            (_, b':', 0) if attrs == 0 => return Some(at),
            _ => {}
        }
        at += 1;
    }
    None
}

enum Event<'a> {
    Theorem(&'a Step<Proof>, &'a ProofCheckpoint),
    Termination(&'a Step<Termination>),
}

impl Event<'_> {
    fn start(&self) -> usize {
        match self {
            Self::Theorem(step, _) => step.declaration.start,
            Self::Termination(step) => step.declaration.start,
        }
    }
}

fn begin_theorem(step: &Step<Proof>, checkpoint: &ProofCheckpoint) -> String {
    let proof = &step.declaration;
    let steps = &step.ir.steps;
    let attrs = proof
        .attrs
        .iter()
        .map(|attribute| {
            let name = sml_string(&attribute.name);
            let arguments = attribute
                .arguments
                .iter()
                .map(|arg| sml_string(arg))
                .collect::<Vec<_>>()
                .join(", ");
            format!("({name}, [{arguments}])")
        })
        .collect::<Vec<_>>()
        .join(", ");
    let context = if proof.local {
        String::new()
    } else {
        checkpoint.context.path.display().to_string()
    };
    let failed = if proof.local {
        String::new()
    } else {
        checkpoint.failed.path.display().to_string()
    };
    format!(
        "val _ = HolbuildProofRuntime.set_theorem_plan (SOME ({steps}));\n\
         val _ = HolbuildProofRuntime.begin_theorem({}, {}, {}, {}, {}, {}, {}, {}, [{attrs}]);\n",
        sml_string(&proof.kind),
        sml_string(&proof.name),
        proof.start,
        sml_string(&proof.tactic_text),
        sml_string(&context),
        sml_string(&checkpoint.context.marker),
        sml_string(&failed),
        sml_string(&checkpoint.failed.marker),
    )
}

fn factories_arg(code: &str, factories: Option<&str>) -> String {
    let factories = factories.map_or_else(|| "NONE".to_owned(), |body| format!("SOME ({body})"));
    format!(" (let\n{code}in {factories} end)")
}

fn use_file(path: &Path) -> String {
    format!(
        "HolbuildRuntime.use {}",
        sml_string(&path.to_string_lossy())
    )
}

fn if_missing(name: &str, body: &str) -> String {
    format!("if Option.isSome (#lookupStruct PolyML.globalNameSpace {name:?}) then () else {body}")
}

fn checkpoint_runtime(root: &Path) -> String {
    if_missing(
        "HolbuildCheckpointSaveRuntime",
        &use_file(&root.join("sml/checkpoint_save_runtime.sml")),
    )
}

fn save_runtime(checkpoint_seconds: f64) -> String {
    format!(
        "val _ = {};\n{RESUME_THEORY_CPU}\
         val _ = HolbuildCheckpointSaveRuntime.reset_context_checkpoint_gate {};\n",
        checkpoint_runtime(&runtime::root()),
        real_text(checkpoint_seconds),
    )
}

fn runtime_prelude(policy: &ScriptPolicy<'_>) -> String {
    let root = runtime::root();
    let proof_runtime = std::env::var_os("HOLBUILD_PROOF_IR_RUNTIME")
        .map_or_else(|| root.join("sml/proof_runtime.sml"), PathBuf::from);
    let load = |name| use_file(&root.join(name));
    let loads = [
        load("sml/diagnostic_limits.sml"),
        if_missing("HolbuildSha256", &load("sml/sha256.sml")),
        load("sml/proof_ir_types.sml"),
        checkpoint_runtime(&root),
        load("sml/tactic_compat_runtime.sml"),
        use_file(&proof_runtime),
    ]
    .join("; ");
    let install = runtime_install(policy);
    format!(
        "val _ = {};\n{RESUME_THEORY_CPU}{install}",
        if_missing("HolbuildProofRuntime", &format!("({loads})"))
    )
}

fn runtime_install(policy: &ScriptPolicy<'_>) -> String {
    let options = policy.options;
    let real = |timeout: Option<f64>| {
        timeout.map_or_else(
            || "NONE : real option".to_owned(),
            |value| format!("SOME {}", real_text(value)),
        )
    };
    format!(
        "val _ = HolbuildProofRuntime.install {{checkpoint_enabled = {}, context_checkpoints = {}, \
         share_failed_prefix = {}, checkpoint_seconds = {}, tactic_timeout = {}, heavy_tactic_timeout = {}, \
         timeout_marker = SOME {}, termination_repl = NONE : string option, plan_theorem = NONE : string option, \
         trace_all = {}, plan_only_marker = NONE : string option}};\n",
        policy.save,
        policy.contexts,
        policy.share,
        real_text(options.checkpoint_seconds),
        real(options.tactic_timeout),
        real(options.heavy_tactic_timeout),
        sml_string(&policy.timeout_marker.to_string_lossy()),
        options.trace_steps,
    )
}

const TERMINATION_RUNTIME: &str = r#"structure HolbuildTerminationDiagnosticsRuntime = struct
fun print_line text = HolbuildBoundedOutput.print (text ^ "\n")
fun assumptions_text [] = ""
  | assumptions_text asms = String.concat (map (fn tm => "asm: " ^ Parse.term_to_string tm ^ "\n") asms)
fun goal_text (asms, concl) = assumptions_text asms ^ "goal: " ^ Parse.term_to_string concl
fun marker name start = String.concat ["holbuild termination condition goal for ", name, " at ", Int.toString start, ":"]
fun print_goal name start text = (print_line (marker name start); print_line text; print_line "holbuild termination condition goal end")
fun begin_definition name start = print_line (String.concat ["holbuild termination definition start for ", name, " at ", Int.toString start])
fun end_definition name start = print_line (String.concat ["holbuild termination definition end for ", name, " at ", Int.toString start])
fun report_goal name start tac =
  HolbuildTacticCompat.lift_context_tactic (fn ctxt => fn g =>
    (print_goal name start (goal_text g); HolbuildTacticCompat.run_tactic ctxt tac g))
end;
"#;
