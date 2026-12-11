use std::fmt::Write as _;
use std::io;
use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow};
use holbuild_core::prefix_sha256s;

use crate::execution_options::{ExecutionKind, ExecutionOptions, TacticBudget, real_text};
use crate::failure_repl::{self, FailedProof};
use crate::prelude::{script_source, sml_string};
use crate::proof_analysis::{Proof, ProofAnalysis, ProofPosition, Step, Termination};
use crate::proof_checkpoints::{
    Checkpoint, DefinitionCheckpoint, ProofCheckpoint, ProofCheckpoints,
};
use crate::proof_deferrals::Deferrals;
use crate::runtime;

const RESUME_THEORY_CPU: &str = "val _ = if Option.isSome (!HolbuildTheoryCpuState.carried) andalso \
    Bool.not (Option.isSome (!HolbuildTheoryCpuState.since)) \
    then HolbuildTheoryCpuState.since := SOME (HolbuildCheckpointSaveRuntime.process_cpu ()) else ();\n";

pub(crate) struct ProofScript<'a> {
    source: &'a str,
    filename: &'a str,
    analysis: &'a ProofAnalysis,
    checkpoints: Vec<ProofCheckpoint>,
    definitions: Vec<Option<DefinitionCheckpoint>>,
    lines: Vec<usize>,
}

#[derive(Clone, Copy)]
pub(crate) struct ScriptPolicy<'a> {
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) budget: TacticBudget,
    pub(crate) save: bool,
    pub(crate) contexts: bool,
    pub(crate) share: bool,
    pub(crate) deferrals: Option<&'a Deferrals>,
    pub(crate) timeout_marker: &'a Path,
}

pub(crate) struct ContextReplay<'a> {
    pub(crate) path: &'a Path,
    pub(crate) boundary: usize,
    pub(crate) label: &'a str,
    pub(crate) kind: CheckpointKind,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum CheckpointKind {
    Theorem,
    Definition,
    FailedPrefix,
}

impl CheckpointKind {
    pub(crate) fn tag(self) -> &'static str {
        match self {
            Self::Theorem => "theorem_context",
            Self::Definition => "definition_context",
            Self::FailedPrefix => "failed_prefix",
        }
    }

    pub(crate) fn resume_label(self) -> &'static str {
        match self {
            Self::Theorem => "theorem-context",
            Self::Definition => "definition-context",
            Self::FailedPrefix => "failed-prefix",
        }
    }

    pub(crate) fn sidecars(self) -> &'static [&'static str] {
        match self {
            Self::Theorem | Self::Definition => &["ok"],
            Self::FailedPrefix => &["ok", "meta", "prefix"],
        }
    }
}

pub(crate) struct SharedCandidate<'a> {
    pub(crate) checkpoint: &'a Checkpoint,
    pub(crate) kind: CheckpointKind,
    boundary: usize,
}

impl SharedCandidate<'_> {
    pub(crate) fn key(&self) -> String {
        match self.kind {
            CheckpointKind::FailedPrefix => self.checkpoint.shared_key(),
            CheckpointKind::Theorem | CheckpointKind::Definition => {
                crate::kv::find(&self.checkpoint.marker, "checkpoint_key")
                    .expect("context checkpoint key")
                    .to_owned()
            }
        }
    }

    pub(crate) fn usable(&self) -> bool {
        match self.kind {
            CheckpointKind::FailedPrefix => self.checkpoint.failed_steps().is_some(),
            CheckpointKind::Theorem | CheckpointKind::Definition => self.checkpoint.usable_marker(),
        }
    }
}

pub(crate) struct FailedReplay<'a> {
    step: FailedStep<'a>,
    checkpoint: &'a Checkpoint,
    pub(crate) leaves: usize,
}

#[derive(Clone, Copy)]
enum FailedStep<'a> {
    Theorem(&'a Step<Proof>),
    Termination(&'a Step<Termination>),
}

struct ReplaySource<'a> {
    kind: &'a str,
    position: &'a ProofPosition,
    steps: &'a str,
}

impl<'a> FailedStep<'a> {
    fn source(self) -> ReplaySource<'a> {
        let (kind, position, ir) = match self {
            Self::Theorem(step) => (
                step.declaration.kind.as_str(),
                &step.declaration.position,
                &step.ir,
            ),
            Self::Termination(step) => ("termination", &step.declaration.position, &step.ir),
        };
        ReplaySource {
            kind,
            position,
            steps: &ir.steps,
        }
    }
}

impl FailedReplay<'_> {
    pub(crate) fn path(&self) -> &Path {
        &self.checkpoint.path
    }

    pub(crate) fn boundary(&self) -> usize {
        self.step.source().position.boundary
    }

    pub(crate) fn first_changed_byte(&self) -> Option<usize> {
        let saved = std::fs::read(self.path().with_added_extension("prefix")).ok()?;
        let position = self.step.source().position;
        let common = saved
            .iter()
            .zip(position.tactic_text.bytes())
            .take_while(|(old, current)| **old == *current)
            .count();
        position.tactic.start.checked_add(common)
    }

    pub(crate) fn label(&self) -> &str {
        &self.step.source().position.safe_name
    }
}

impl<'a> ProofScript<'a> {
    pub(crate) fn new(
        source: &'a str,
        filename: &'a str,
        analysis: &'a ProofAnalysis,
        checkpoints: &ProofCheckpoints<'_>,
        staged: bool,
    ) -> Self {
        let hashes = prefix_sha256s(
            source.as_bytes(),
            analysis
                .proofs
                .iter()
                .map(|step| step.declaration.position.start),
        );
        let definition_hashes = prefix_sha256s(
            source.as_bytes(),
            analysis
                .terminations
                .iter()
                .map(|step| step.declaration.position.boundary),
        );
        let termination_starts = prefix_sha256s(
            source.as_bytes(),
            analysis
                .terminations
                .iter()
                .map(|step| step.declaration.position.start),
        );
        let definitions = analysis
            .terminations
            .iter()
            .zip(termination_starts.into_iter().zip(definition_hashes))
            .map(|(step, (start_hash, prefix))| {
                let definition = &step.declaration;
                let header = &source[definition.position.start..definition.position.tactic.start];
                (!definition.position.local).then(|| {
                    checkpoints.definition(
                        definition,
                        &prefix,
                        staged.then_some((&start_hash, header)),
                    )
                })
            })
            .collect();
        let checkpoints = analysis
            .proofs
            .iter()
            .zip(hashes)
            .map(|(step, hash)| {
                let proof = &step.declaration;
                checkpoints.theorem(
                    proof,
                    &hash,
                    &source[proof.position.start..proof.position.tactic.start],
                )
            })
            .collect();
        Self {
            source,
            filename,
            analysis,
            checkpoints,
            definitions,
            lines: source
                .match_indices('\n')
                .map(|(offset, _)| offset + 1)
                .collect(),
        }
    }

    pub(crate) fn prepare_for_save(&self) -> Result<()> {
        for (step, checkpoint) in self.analysis.proofs.iter().zip(&self.checkpoints) {
            if !step.declaration.position.local {
                checkpoint.context.prepare_for_save()?;
                checkpoint.failed.prepare_for_save()?;
            }
        }
        for definition in self.definitions.iter().flatten() {
            definition.context.prepare_for_save()?;
            if let Some(failed) = &definition.failed {
                failed.prepare_for_save()?;
            }
        }
        Ok(())
    }

    pub(crate) fn remove_incomplete_residue(&self) -> io::Result<()> {
        for (checkpoint, _) in self.contexts() {
            crate::proof_checkpoints::remove_incomplete_residue(&checkpoint.path)?;
        }
        for (step, checkpoint) in self.analysis.proofs.iter().zip(&self.checkpoints) {
            if step.declaration.allows_failed_prefix() {
                crate::proof_checkpoints::remove_incomplete_residue(&checkpoint.failed.path)?;
            }
        }
        for failed in self
            .definitions
            .iter()
            .flatten()
            .filter_map(|definition| definition.failed.as_ref())
        {
            crate::proof_checkpoints::remove_incomplete_residue(&failed.path)?;
        }
        Ok(())
    }

    pub(crate) fn clear_failed_prefixes(&self) -> io::Result<()> {
        for (step, checkpoint) in self.analysis.proofs.iter().zip(&self.checkpoints) {
            if !step.declaration.position.local {
                crate::proof_checkpoints::remove_checkpoint(&checkpoint.failed.path)?;
            }
        }
        for failed in self
            .definitions
            .iter()
            .flatten()
            .filter_map(|definition| definition.failed.as_ref())
        {
            crate::proof_checkpoints::remove_checkpoint(&failed.path)?;
        }
        Ok(())
    }

    pub(crate) fn context_replays(&self) -> Vec<ContextReplay<'_>> {
        let mut candidates: Vec<_> = self.contexts().collect();
        candidates.sort_unstable_by_key(|(_, context)| context.boundary);
        candidates
            .into_iter()
            .filter_map(|(checkpoint, replay)| checkpoint.usable_marker().then_some(replay))
            .collect()
    }

    fn contexts(&self) -> impl Iterator<Item = (&Checkpoint, ContextReplay<'_>)> {
        self.analysis
            .proofs
            .iter()
            .zip(&self.checkpoints)
            .filter(|(step, _)| !step.declaration.position.local)
            .map(|(step, checkpoint)| {
                let proof = &step.declaration;
                (
                    &checkpoint.context,
                    ContextReplay {
                        path: &checkpoint.context.path,
                        boundary: proof.position.boundary,
                        label: &proof.position.safe_name,
                        kind: CheckpointKind::Theorem,
                    },
                )
            })
            .chain(
                self.analysis
                    .terminations
                    .iter()
                    .zip(&self.definitions)
                    .filter_map(|(step, checkpoint)| {
                        let checkpoint = &checkpoint.as_ref()?.context;
                        let definition = &step.declaration;
                        Some((
                            checkpoint,
                            ContextReplay {
                                path: &checkpoint.path,
                                boundary: definition.position.boundary,
                                label: &definition.position.safe_name,
                                kind: CheckpointKind::Definition,
                            },
                        ))
                    }),
            )
    }

    fn failed_steps(&self) -> impl Iterator<Item = (FailedStep<'_>, &Checkpoint)> {
        let proofs = self
            .analysis
            .proofs
            .iter()
            .zip(&self.checkpoints)
            .filter(|(step, _)| step.declaration.allows_failed_prefix())
            .map(|(step, checkpoint)| (FailedStep::Theorem(step), &checkpoint.failed));
        let terminations = self
            .analysis
            .terminations
            .iter()
            .zip(&self.definitions)
            .filter_map(|(step, checkpoint)| {
                Some((
                    FailedStep::Termination(step),
                    checkpoint.as_ref()?.failed.as_ref()?,
                ))
            });
        proofs.chain(terminations)
    }

    pub(crate) fn shared_candidates(&self) -> Vec<SharedCandidate<'_>> {
        let contexts = self.contexts().map(|(checkpoint, replay)| SharedCandidate {
            checkpoint,
            kind: replay.kind,
            boundary: replay.boundary,
        });
        let failed = self
            .failed_steps()
            .map(|(step, checkpoint)| SharedCandidate {
                checkpoint,
                kind: CheckpointKind::FailedPrefix,
                boundary: step.source().position.boundary,
            });
        let mut candidates: Vec<_> = contexts.chain(failed).collect();
        candidates.sort_by_key(|candidate| {
            std::cmp::Reverse((
                candidate.boundary,
                candidate.kind == CheckpointKind::FailedPrefix,
            ))
        });
        candidates
    }

    pub(crate) fn failed_replays(&self) -> Vec<FailedReplay<'_>> {
        let mut replays: Vec<_> = self
            .failed_steps()
            .filter_map(|(step, checkpoint)| {
                Some(FailedReplay {
                    step,
                    checkpoint,
                    leaves: checkpoint.failed_steps()?,
                })
            })
            .collect();
        replays.sort_unstable_by_key(FailedReplay::boundary);
        replays
    }

    pub(crate) fn failure_repl<'b>(
        &'b self,
        log: &str,
        termination: &'b Path,
    ) -> Option<FailedProof<'b>> {
        let start = failure_repl::failed_start(log)?;
        if let Some(step) = self
            .analysis
            .terminations
            .iter()
            .find(|step| step.declaration.position.start == start)
        {
            let definition = &step.declaration;
            return failure_repl::is_termination_heap(termination, start).then_some(FailedProof {
                path: termination,
                termination: Some((&definition.position.name, &definition.induction)),
            });
        }
        let (_, proof) = self
            .analysis
            .proofs
            .iter()
            .zip(&self.checkpoints)
            .find(|(step, _)| step.declaration.position.start == start)?;
        proof.failed.failed_steps()?;
        Some(FailedProof {
            path: &proof.failed.path,
            termination: None,
        })
    }

    pub(crate) fn render_failed(
        &self,
        policy: &ScriptPolicy<'_>,
        replay: &FailedReplay<'_>,
    ) -> Result<String> {
        let source = replay.step.source();
        let position = source.position;
        let failed = replay.checkpoint;
        let steps = source.steps;
        let call = format!(
            "HolbuildProofRuntime.finish_failed_prefix {} {} {} {} {} {}",
            sml_string(source.kind),
            sml_string(&position.name),
            position.start,
            sml_string(&position.tactic_text),
            sml_string(&failed.path.to_string_lossy()),
            sml_string(&failed.marker),
        );
        let mut output = format!(
            "#(LINE={})\n{RESUME_THEORY_CPU}{}",
            self.lines.len() + 2,
            runtime_install(policy)
        );
        if matches!(replay.step, FailedStep::Termination(_)) {
            output.push_str(TERMINATION_RUNTIME);
        }
        writeln!(
            output,
            "#(FILE={})\nval _ = HolbuildProofRuntime.set_theorem_plan (SOME ({steps}));\n\
            val _ = HolbuildProofRuntime.end_gap \"holplan\";",
            sml_string(self.filename)
        )
        .ok();
        output.push_str(&self.location(position.start));
        match replay.step {
            FailedStep::Theorem(step) => {
                self.emit_resumed_theorem(&mut output, &step.declaration, &call)?;
            }
            FailedStep::Termination(step) => {
                let definition = &step.declaration;
                let name = &definition.position.name;
                let induction = &definition.induction;
                let at = format!("{} {}", sml_string(name), definition.position.start);
                writeln!(output, "val _ = HolbuildTerminationDiagnosticsRuntime.begin_definition {at};\n\
                    val _ = HolbuildTerminationDiagnosticsRuntime.print_goal {at} \
                    (HolbuildTerminationDiagnosticsRuntime.goal_text (HolbuildProofRuntime.project_history goalStack.initial_goal));\n\
                    val {name} = {call};\n\
                    val {induction} = HolbuildTerminationCheckpointRuntime.induction {};\n\
                    val _ = HolbuildTerminationDiagnosticsRuntime.end_definition {at};",
                    sml_string(induction),
                ).ok();
            }
        }
        output.push_str(&self.render_suffix(policy, position.boundary, true));
        Ok(output)
    }

    fn emit_resumed_theorem(&self, output: &mut String, proof: &Proof, call: &str) -> Result<()> {
        if proof.kind == "resume" {
            output.push_str(&self.source[proof.position.start..proof.position.tactic.start]);
            write!(output, "(ACCEPT_TAC ({call}))").ok();
            output.push_str(&self.source[proof.position.tactic.end..proof.position.boundary]);
            output.push('\n');
        } else {
            let header = &self.source.as_bytes()[proof.position.start..proof.position.tactic.start];
            let colon = header_end(header)
                .ok_or_else(|| anyhow!("no header colon in theorem {}", proof.position.name))?;
            output.push_str(&self.source[proof.position.start..proof.position.start + colon]);
            writeln!(output, " =\n  ({call});").ok();
        }
        Ok(())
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
            .filter(|(step, _)| step.declaration.position.boundary > offset)
            .map(|(step, checkpoint)| Event::Theorem(step, checkpoint))
            .chain(
                self.analysis
                    .terminations
                    .iter()
                    .zip(&self.definitions)
                    .filter(|(step, _)| step.declaration.position.start >= offset)
                    .map(|(step, checkpoint)| Event::Termination(step, checkpoint.as_ref())),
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
            .any(|event| matches!(event, Event::Termination(..)))
        {
            result.push_str(TERMINATION_RUNTIME);
            if policy.save
                && self
                    .definitions
                    .iter()
                    .flatten()
                    .any(|definition| definition.failed.is_some())
            {
                let load =
                    use_file(&runtime::root().join("sml/termination_checkpoint_runtime.sml"));
                let runtime = if_missing("HolbuildTerminationCheckpointRuntime", &load);
                writeln!(result, "val _ = {runtime};").ok();
            }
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
                Event::Theorem(step, checkpoint) => self.emit_theorem(
                    &mut result,
                    step,
                    checkpoint,
                    &code_pragma,
                    policy.deferrals,
                ),
                Event::Termination(step, checkpoint) => {
                    self.emit_termination(&mut result, step, checkpoint, &code_pragma, policy)
                }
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
        deferrals: Option<&Deferrals>,
    ) -> usize {
        let proof = &step.declaration;
        let setup = begin_theorem(step, checkpoint);
        let defer = deferrals.and_then(|table| table.call(proof, true));
        if defer.is_none() {
            text.push_str(&setup);
        }
        text.push_str(&self.location(proof.position.start));
        text.push_str(&self.source[proof.position.start..proof.position.tactic.start]);
        if let Some(call) = &defer {
            write!(
                text,
                "{call} (fn () => let {}in () end) (fn () => ",
                setup.replace('\n', " ")
            )
            .ok();
        }
        text.push_str("HolbuildProofRuntime.proof_ir_tactic (fn () => (");
        text.push_str(&self.source[proof.position.tactic.clone()]);
        text.push_str("))");
        let factories = (proof.position.local || !proof.attrs.is_empty() || defer.is_some())
            .then_some(step.ir.factories.as_str());
        text.push_str(&factories_arg(code, factories));
        if defer.is_some() {
            text.push(')');
        }
        text.push_str(&self.source[proof.position.tactic.end..proof.position.boundary]);
        if defer.is_none() {
            text.push_str("\nval _ = HolbuildProofRuntime.finish_theorem_declaration();\n");
        }
        proof.position.boundary
    }

    fn emit_termination(
        &self,
        text: &mut String,
        step: &Step<Termination>,
        checkpoint: Option<&DefinitionCheckpoint>,
        code: &str,
        policy: &ScriptPolicy<'_>,
    ) -> usize {
        let definition = &step.declaration;
        let name = sml_string(&definition.position.name);
        let start = definition.position.start;
        let steps = &step.ir.steps;
        let tactic_text = sml_string(&definition.position.tactic_text);
        writeln!(
            text,
            "val _ = HolbuildTerminationDiagnosticsRuntime.begin_definition {name} {start};"
        )
        .ok();
        text.push_str(&self.location(start));
        text.push_str(&self.source[start..definition.position.tactic.start]);
        write!(
            text,
            "(HolbuildTerminationDiagnosticsRuntime.report_goal {name} {start} \
             ((HolbuildProofRuntime.termination_tactic {name} {start} {tactic_text} ({steps}) \
             (HolbuildTacticCompat.delay_tactic (fn () => ("
        )
        .ok();
        text.push_str(&self.source[definition.position.tactic.clone()]);
        text.push_str(")))");
        text.push_str(&factories_arg(
            code,
            definition
                .position
                .local
                .then_some(step.ir.factories.as_str()),
        ));
        if let Some(failed) = checkpoint
            .and_then(|definition| definition.failed.as_ref())
            .filter(|_| policy.save)
        {
            let scope = definition
                .scope
                .iter()
                .map(|attr| sml_string(attr))
                .collect::<Vec<_>>()
                .join(", ");
            write!(
                text,
                " (SOME ({}, {}, HolbuildTerminationCheckpointRuntime.prepare {name} [{scope}])))))",
                sml_string(&failed.path.to_string_lossy()),
                sml_string(&failed.marker),
            ).ok();
        } else {
            text.push_str(" NONE)))");
        }
        text.push_str(&self.source[definition.position.tactic.end..definition.position.boundary]);
        writeln!(
            text,
            "\nval _ = HolbuildTerminationDiagnosticsRuntime.end_definition {name} {start};"
        )
        .ok();
        if let Some(checkpoint) = checkpoint.filter(|_| policy.contexts) {
            text.push_str(&save_definition(definition, &checkpoint.context));
        }
        definition.position.boundary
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

fn save_definition(definition: &Termination, checkpoint: &Checkpoint) -> String {
    format!(
        "val _ = HolbuildProofRuntime.timed_hol_phase \"holsave\" (fn () => \
         HolbuildCheckpointSaveRuntime.save_context_checkpoint {{label = {}, default_share = false, \
         path = {}, ok_text = {}, depth = HolbuildRuntime.save_hierarchy_depth ()}});\n",
        sml_string(&format!(
            "definition_context:{}",
            definition.position.safe_name
        )),
        sml_string(&checkpoint.path.to_string_lossy()),
        sml_string(&checkpoint.marker),
    )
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
    Termination(&'a Step<Termination>, Option<&'a DefinitionCheckpoint>),
}

impl Event<'_> {
    fn start(&self) -> usize {
        match self {
            Self::Theorem(step, _) => step.declaration.position.start,
            Self::Termination(step, _) => step.declaration.position.start,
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
    let context = if proof.position.local {
        String::new()
    } else {
        checkpoint.context.path.display().to_string()
    };
    let failed = if proof.position.local {
        String::new()
    } else {
        checkpoint.failed.path.display().to_string()
    };
    format!(
        "val _ = HolbuildProofRuntime.set_theorem_plan (SOME ({steps}));\n\
         val _ = HolbuildProofRuntime.begin_theorem({}, {}, {}, {}, {}, {}, {}, {}, [{attrs}]);\n",
        sml_string(&proof.kind),
        sml_string(&proof.position.name),
        proof.position.start,
        sml_string(&proof.position.tactic_text),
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
    let termination = if options.kind == ExecutionKind::ReplOnFailure {
        failure_repl::runtime_path(policy.timeout_marker)
    } else {
        "NONE : string option".to_owned()
    };
    format!(
        "val _ = HolbuildProofRuntime.install {{checkpoint_enabled = {}, context_checkpoints = {}, \
         share_failed_prefix = {}, checkpoint_seconds = {}, tactic_timeout = {}, heavy_tactic_timeout = {}, \
         timeout_marker = SOME {}, termination_repl = {termination}, plan_theorem = NONE : string option, \
         trace_all = {}, plan_only_marker = NONE : string option}};\n",
        policy.save,
        policy.contexts,
        policy.share,
        real_text(options.checkpoint_seconds),
        real(policy.budget.step),
        real(policy.budget.heavy),
        sml_string(&policy.timeout_marker.to_string_lossy()),
        options.tracing.steps,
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
