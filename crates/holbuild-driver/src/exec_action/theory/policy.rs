use anyhow::Result;
use holbuild_core::{SpecOption, SpecSwitch};

use crate::execution_options::{CheckpointMode, ExecutionOptions, PreloadMode, TacticBudget};
use crate::theory::TheoryCheckpoint;

use super::super::{HeapSharing, Options, reject};

pub(super) struct WorkerPolicy {
    pub(super) execution: ExecutionOptions,
    pub(super) proof: bool,
    pub(super) budget: TacticBudget,
    pub(super) force: bool,
    pub(super) check_only: bool,
    pub(super) build: Build,
    pub(super) checkpoint: TheoryCheckpoint,
}

#[derive(PartialEq, Eq)]
pub(super) enum Build {
    Plain,
    Pipelined,
}

impl WorkerPolicy {
    pub(super) fn read(options: &[&SpecOption], worker: &Options) -> Result<Self> {
        let switch = |switch: SpecSwitch| {
            unique(
                options,
                |option| match option {
                    SpecOption::Switch(name, enabled) if *name == switch => Some(*enabled),
                    _ => None,
                },
                &switch.to_string(),
            )
        };
        let proof = switch(SpecSwitch::ProofSteps)?
            .ok_or_else(|| reject("spec has no option proof-steps"))?;
        let new_ir =
            switch(SpecSwitch::NewIr)?.ok_or_else(|| reject("spec has no option new-ir"))?;
        if proof != new_ir {
            return Err(reject("the spec's proof-steps and new-ir options disagree"));
        }
        let check_only = switch(SpecSwitch::CheckOnly)?.unwrap_or(false);
        let checkpoint = checkpoint(switch, worker.heaps, check_only)?;
        let seconds = unique(
            options,
            |option| {
                if let SpecOption::CheckpointSeconds(seconds) = option {
                    Some(*seconds)
                } else {
                    None
                }
            },
            "checkpoint-seconds",
        )?
        .unwrap_or(2.0);
        let mode = match checkpoint {
            TheoryCheckpoint::None => CheckpointMode::Skip,
            TheoryCheckpoint::Existing => CheckpointMode::ReadOnly,
            TheoryCheckpoint::SaveDeps
            | TheoryCheckpoint::SaveContext
            | TheoryCheckpoint::SaveTheorems => CheckpointMode::Save,
        };
        let execution = ExecutionOptions::for_action(
            worker.cooperation.clone(),
            worker.max_heap,
            mode,
            seconds,
            switch(SpecSwitch::TraceSteps)?.unwrap_or(false),
            if switch(SpecSwitch::PromotePreload)? == Some(true) {
                PreloadMode::Promote
            } else {
                PreloadMode::Plain
            },
        );
        Ok(Self {
            execution,
            proof,
            check_only,
            build: if worker.pipeline && switch(SpecSwitch::Pipeline)? == Some(true) {
                Build::Pipelined
            } else {
                Build::Plain
            },
            budget: budget(options)?,
            force: switch(SpecSwitch::Force)?.unwrap_or(false),
            checkpoint,
        })
    }
}

fn checkpoint(
    switch: impl Fn(SpecSwitch) -> Result<Option<bool>>,
    heaps: HeapSharing,
    check_only: bool,
) -> Result<TheoryCheckpoint> {
    Ok(
        if switch(SpecSwitch::SkipCheckpoints)? == Some(true) || heaps == HeapSharing::Off {
            TheoryCheckpoint::None
        } else if switch(SpecSwitch::NoCheckpointSaves)? == Some(true) {
            TheoryCheckpoint::Existing
        } else if switch(SpecSwitch::CheckpointTarget)? == Some(true) && !check_only {
            if heaps == HeapSharing::Deps {
                TheoryCheckpoint::SaveDeps
            } else {
                TheoryCheckpoint::SaveContext
            }
        } else if heaps == HeapSharing::All
            && switch(SpecSwitch::TheoremCheckpoints)? != Some(false)
        {
            TheoryCheckpoint::SaveTheorems
        } else {
            TheoryCheckpoint::Existing
        },
    )
}

fn budget(options: &[&SpecOption]) -> Result<TacticBudget> {
    let timeout = unique(
        options,
        |option| {
            if let SpecOption::TacticTimeout(timeout) = option {
                Some(*timeout)
            } else {
                None
            }
        },
        "tactic-timeout",
    )?
    .ok_or_else(|| reject("spec has no option tactic-timeout"))?;
    let heavy = unique(
        options,
        |option| {
            if let SpecOption::HeavyTacticTimeout(timeout) = option {
                Some(*timeout)
            } else {
                None
            }
        },
        "heavy-tactic-timeout",
    )?
    .unwrap_or_else(|| timeout.map(|secs| secs * 2.0));
    Ok(TacticBudget {
        step: timeout,
        heavy,
    })
}

fn unique<T>(
    options: &[&SpecOption],
    get: impl Fn(&SpecOption) -> Option<T>,
    name: &str,
) -> Result<Option<T>> {
    let mut values = options.iter().filter_map(|option| get(option));
    let value = values.next();
    if values.next().is_some() {
        return Err(reject(format!("spec has more than one option {name}")));
    }
    Ok(value)
}
