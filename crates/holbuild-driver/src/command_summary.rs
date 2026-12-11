use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::Result;
use serde::Serialize;

use crate::files::write_atomic;
use crate::plan::{Load, Plan};
use crate::project::Project;
use crate::sources::{Kind, Source};
use crate::status::Outcome;

pub(crate) struct Summary {
    start: u128,
    path: Option<PathBuf>,
    plans: Vec<PlanRecord>,
    local_outcomes: Outcomes,
}

#[derive(Serialize)]
struct Record<'a> {
    schema: &'static str,
    version: &'static str,
    started_at_ms: u128,
    ended_at_ms: u128,
    exit_code: u8,
    plans: &'a [PlanRecord],
    local_outcomes: &'a Outcomes,
    fleet_history_complete: bool,
    fleet_submissions: [(); 0],
    client_phases: [(); 0],
    fleet_follows: [(); 0],
    fleet_batches: [(); 0],
    fleet_actions: [(); 0],
    failures: [(); 0],
}

#[derive(Default, Serialize)]
struct Outcomes {
    built: usize,
    restored_local: usize,
    restored_remote: usize,
    up_to_date: usize,
}

#[derive(Serialize)]
struct PlanRecord {
    project: PathBuf,
    cold_worktree: bool,
    selected_sources: usize,
    source_hashes_complete: bool,
    universe_sources: usize,
    cone_scope: &'static str,
    changed_sources: Vec<Observation>,
    newly_observed_sources: Vec<Observation>,
}

#[derive(Serialize)]
struct Observation {
    package: String,
    path: String,
    name: String,
    kind: &'static str,
    sha256: String,
    affected_theories_in_plan: Option<usize>,
}

impl Summary {
    pub(crate) fn new() -> Self {
        let start = unix_micros();
        let path = env::var("HOLBUILD_COMMAND_RECORD_PID")
            .ok()
            .filter(|pid| *pid == std::process::id().to_string())
            .and_then(|_| env::var_os("HOLBUILD_COMMAND_RECORD"))
            .map(PathBuf::from);
        Self {
            start,
            path,
            plans: Vec::new(),
            local_outcomes: Outcomes::default(),
        }
    }

    pub(crate) fn observe(&mut self, project: &Project, plan: &Plan<'_>, universe: usize) {
        if let Ok(entry) = PlanRecord::observe(project, plan, universe) {
            self.plans.push(entry);
            self.path.get_or_insert_with(|| {
                project.holbuild_dir().join("commands").join(format!(
                    "{}-{}.json",
                    self.start,
                    std::process::id()
                ))
            });
        }
    }

    pub(crate) fn outcome(&mut self, outcome: Outcome) {
        match outcome {
            Outcome::Built => self.local_outcomes.built += 1,
            Outcome::RestoredLocal => self.local_outcomes.restored_local += 1,
            Outcome::RestoredRemote => self.local_outcomes.restored_remote += 1,
            Outcome::Unchanged => self.local_outcomes.up_to_date += 1,
        }
    }

    pub(crate) fn finish(&self, exit_code: u8) {
        if let Some(path) = &self.path {
            let record = Record {
                schema: "holbuild-command-v1",
                version: env!("CARGO_PKG_VERSION"),
                started_at_ms: self.start / 1_000,
                ended_at_ms: unix_micros() / 1_000,
                exit_code,
                plans: &self.plans,
                local_outcomes: &self.local_outcomes,
                fleet_history_complete: true,
                fleet_submissions: [],
                client_phases: [],
                fleet_follows: [],
                fleet_batches: [],
                fleet_actions: [],
                failures: [],
            };
            if let Ok(text) = serde_json::to_string(&record) {
                let _ = write_atomic(path, &format!("{text}\n"));
            }
        }
    }
}

impl PlanRecord {
    fn observe(project: &Project, plan: &Plan<'_>, universe: usize) -> Result<Self> {
        let path = project.holbuild_dir().join("command-sources");
        let previous = read_sources(&path);
        let cold_worktree = previous.is_none();
        let mut hashes = previous.unwrap_or_default();
        let mut record = Self {
            project: project.artifact_root.clone(),
            cold_worktree,
            selected_sources: plan.nodes.len(),
            source_hashes_complete: true,
            universe_sources: universe,
            cone_scope: "requested_plan_including_self",
            changed_sources: Vec::new(),
            newly_observed_sources: Vec::new(),
        };
        for (index, node) in plan.nodes.iter().enumerate() {
            let source = node.source;
            if [source.relative_path.as_str(), source.logical.as_str()]
                .iter()
                .any(|value| value.contains(['\n', '\x01', '\x02', '\x03']))
            {
                return Ok(Self {
                    source_hashes_complete: false,
                    ..record
                });
            }
            let key = format!(
                "{}\0{}\0{}",
                source.package.name, source.relative_path, source.logical
            );
            let fresh = node.source_hash();
            match hashes.insert(key, fresh.to_owned()) {
                None => record
                    .newly_observed_sources
                    .push(Observation::new(source, fresh, None)),
                Some(old) if fresh != old => {
                    let affected = count_affected_theories(plan, index);
                    record
                        .changed_sources
                        .push(Observation::new(source, fresh, Some(affected)));
                }
                Some(_) => (),
            }
        }
        let mut text = String::new();
        for (key, hash) in &hashes {
            let _ = writeln!(text, "{key}\x01{hash}");
        }
        write_atomic(&path, &text)?;
        Ok(record)
    }
}

impl Observation {
    fn new(source: &Source, sha256: &str, affected_theories_in_plan: Option<usize>) -> Self {
        Self {
            package: source.package.name.clone(),
            path: source.relative_path.clone(),
            name: source.logical.clone(),
            kind: source.kind.name(),
            sha256: sha256.to_owned(),
            affected_theories_in_plan,
        }
    }
}

fn read_sources(path: &Path) -> Option<BTreeMap<String, String>> {
    let text = fs::read_to_string(path).ok()?;
    Some(
        text.lines()
            .filter_map(|line| {
                let (key, hash) = line.split_once('\x01')?;
                Some((key.to_owned(), hash.to_owned()))
            })
            .collect(),
    )
}

fn count_affected_theories(plan: &Plan<'_>, changed: usize) -> usize {
    let mut affected = BTreeSet::from([changed]);
    for (index, node) in plan.nodes.iter().enumerate().skip(changed + 1) {
        if node
            .loads
            .iter()
            .any(|load| matches!(load, Load::Node(parent) if affected.contains(parent)))
        {
            affected.insert(index);
        }
    }
    affected
        .into_iter()
        .filter(|&index| plan.nodes[index].source.kind == Kind::TheoryScript)
        .count()
}

fn unix_micros() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_micros()
}
