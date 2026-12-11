use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use holbuild_core::file_sha256;

use crate::Resolved;
use crate::analysis::{Analysis, Request};
use crate::cli::Invocation;
use crate::deps_checkpoint::DepsCheckpoint;
use crate::outputs::{Outputs, load_stem};
use crate::plan::{self, Plan, Sigobj};
use crate::project::{Graph, Project};
use crate::sources::{Kind, Source};
use crate::theory_keys::TheoryKeys;
use crate::toolchain::Toolchain;

pub(crate) struct Start {
    pub(crate) state: PathBuf,
    pub(super) load: Option<String>,
    pub(crate) checkpoint: bool,
}

impl Start {
    pub(crate) fn for_check(
        project: &Project,
        toolchain: &Toolchain,
        plan: &Plan<'_>,
    ) -> Result<Self> {
        let mut targets = plan
            .nodes
            .iter()
            .enumerate()
            .filter_map(|(index, node)| node.target.then_some(index));
        let index = match (targets.next(), targets.next()) {
            (only, None) => only,
            _ => deepest_root_theory(plan),
        };
        if let Some(index) = index
            && let Checkpoint::Ready { path, .. } =
                Checkpoint::from_plan(project, toolchain, plan, index)?
        {
            return Ok(Self {
                state: path,
                load: None,
                checkpoint: true,
            });
        }
        Ok(Self {
            state: toolchain.holdir.join("bin/hol.state"),
            load: None,
            checkpoint: false,
        })
    }

    pub(super) fn remote_target(
        invocation: &Invocation,
        project: &Project,
        resolved: &Resolved<'_>,
        cache: &Path,
    ) -> Result<Option<String>> {
        let explicit = invocation.value("from");
        let scripts = scripts(invocation);
        if explicit.is_none() && scripts.is_empty() {
            return Ok(None);
        }
        let choice = Choice::new(project, resolved, cache);
        let target = |plan: &Plan<'_>, index: usize| plan.nodes[index].source.logical.clone();
        if explicit.is_some() {
            choice.with_selected(explicit, &[], target)
        } else {
            Ok(choice.with_selected(None, &scripts, target).ok().flatten())
        }
    }

    pub(super) fn select(
        invocation: &Invocation,
        project: &Project,
        resolved: &Resolved<'_>,
        cache: &Path,
        heap: Option<&Path>,
    ) -> Result<Self> {
        let (state, fallback_name) = match heap {
            Some(heap) => {
                let state = project.root.join(heap);
                let name = format!("[run].heap {}", state.display());
                (state, name)
            }
            None => (
                resolved.toolchain.holdir.join("bin/hol.state"),
                "the HOL base state".into(),
            ),
        };
        let fallback = Self {
            state,
            load: None,
            checkpoint: false,
        };
        let explicit = invocation.value("from");
        let scripts = scripts(invocation);
        if explicit.is_none() && scripts.is_empty() {
            return Ok(fallback);
        }
        let choice = Choice::new(project, resolved, cache);
        let found = match explicit {
            Some(label) => choice.find(Some(label), &[])?,
            None => match choice.find(None, &scripts) {
                Ok(found) => found,
                Err(error) => {
                    eprintln!(
                        "holbuild: could not infer --from from the scripts' dependencies: {error:#}; starting from {fallback_name}"
                    );
                    return Ok(fallback);
                }
            },
        };
        let Some((label, checkpoint)) = found else {
            return Ok(fallback);
        };
        let inference = if explicit.is_none() {
            " (inferred from the scripts' dependencies)"
        } else {
            ""
        };
        match checkpoint {
            Checkpoint::Ready { path, load } => {
                let note = load.as_ref().map_or_else(
                    || "it is not built for its current source; starting from its deps_loaded checkpoint, which has only its ancestors loaded".into(),
                    |stem| format!("starting from its deps_loaded checkpoint and loading {}", stem.file_name().unwrap_or_default().to_string_lossy()),
                );
                eprintln!("holbuild: --from {label}{inference}: {note}");
                Ok(Self {
                    state: path,
                    load: load.map(|p| p.to_string_lossy().into_owned()),
                    checkpoint: true,
                })
            }
            Checkpoint::Unavailable(reason) => {
                eprintln!(
                    "holbuild: --from {label}{inference}: {reason}; starting from {fallback_name}"
                );
                Ok(fallback)
            }
        }
    }
}

fn scripts(invocation: &Invocation) -> Vec<&Path> {
    invocation
        .targets
        .iter()
        .map(Path::new)
        .filter(|path| {
            path.extension().is_some_and(|ext| ext == "sml") && fs::File::open(path).is_ok()
        })
        .collect()
}

struct Choice<'a> {
    project: &'a Project,
    resolved: &'a Resolved<'a>,
    analysis: Analysis<'a>,
}

impl<'a> Choice<'a> {
    fn new(project: &'a Project, resolved: &'a Resolved<'a>, cache: &'a Path) -> Self {
        Self {
            project,
            resolved,
            analysis: Analysis::new(
                &resolved.toolchain,
                cache,
                resolved.jobs.unwrap_or_else(crate::default_jobs),
            ),
        }
    }

    fn find(
        &self,
        explicit: Option<&String>,
        scripts: &[&Path],
    ) -> Result<Option<(String, Checkpoint)>> {
        self.with_selected(explicit, scripts, |plan, index| {
            let label = explicit
                .cloned()
                .unwrap_or_else(|| plan.nodes[index].source.logical.clone());
            Checkpoint::from_plan(self.project, &self.resolved.toolchain, plan, index)
                .map(|checkpoint| (label, checkpoint))
        })?
        .transpose()
    }

    fn with_selected<T>(
        &self,
        explicit: Option<&String>,
        scripts: &[&Path],
        selected: impl FnOnce(&Plan<'_>, usize) -> T,
    ) -> Result<Option<T>> {
        let toolchain = &self.resolved.toolchain;
        let sources = self.resolved.graph.sources(toolchain)?;
        let targets = match explicit {
            Some(label) => self
                .resolved
                .graph
                .targets(&sources, std::slice::from_ref(label), None)
                .with_context(|| format!("--from {label}"))?,
            None => self.infer_targets(&self.resolved.graph, &sources, scripts)?,
        };
        if targets.is_empty() {
            return Ok(None);
        }
        let sigobj = toolchain.holdir.join("sigobj");
        let planned = Plan::new(&sources, &targets, &self.analysis, &Sigobj(&sigobj));
        let plan = if let Some(label) = explicit {
            planned.with_context(|| format!("--from {label}"))?
        } else {
            planned?
        };
        let node = match explicit {
            Some(_) => {
                let mut selected = plan
                    .nodes
                    .iter()
                    .enumerate()
                    .filter(|(_, node)| node.target);
                if let Some(theory) = selected
                    .clone()
                    .find(|(_, node)| node.source.kind == Kind::TheoryScript)
                {
                    Some(theory)
                } else if let Some((_, other)) = selected.next() {
                    bail!(
                        "--from requires a theory target, not {}",
                        other.source.logical
                    );
                } else {
                    None
                }
            }
            None => deepest_root_theory(&plan).map(|index| (index, &plan.nodes[index])),
        };
        Ok(node.map(|(index, _)| selected(&plan, index)))
    }

    fn infer_targets(
        &self,
        graph: &Graph<'_>,
        sources: &[Source],
        scripts: &[&Path],
    ) -> Result<Vec<usize>> {
        let dir = self.project.holbuild_dir().join("analysis");
        let requests = scripts
            .iter()
            .map(|&script| {
                let hash = file_sha256(script)?;
                Ok(Request {
                    source: fs::canonicalize(script)?,
                    cache: dir.join(&hash),
                    source_hash: hash,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        let root = sources
            .iter()
            .filter(|source| source.package.is_project_root)
            .map(|source| source.logical.as_str())
            .collect::<std::collections::BTreeSet<_>>();
        let names = self
            .analysis
            .deps(&requests)?
            .into_iter()
            .flat_map(|facts| facts.loads.into_iter().chain(facts.mentions))
            .filter(|name| root.contains(name.as_str()))
            .collect::<std::collections::BTreeSet<_>>();
        if names.is_empty() {
            return Ok(Vec::new());
        }
        graph.targets(sources, &names.into_iter().collect::<Vec<_>>(), None)
    }
}

fn deepest_root_theory(plan: &Plan<'_>) -> Option<usize> {
    plan.nodes
        .iter()
        .enumerate()
        .filter(|(_, node)| {
            node.source.package.is_project_root && node.source.kind == Kind::TheoryScript
        })
        .rev()
        .max_by_key(|(_, node)| {
            plan.dependency_order(node)
                .into_iter()
                .filter(|&i| plan.nodes[i].source.kind == Kind::TheoryScript)
                .count()
        })
        .map(|(index, _)| index)
}

enum Checkpoint {
    Ready {
        path: PathBuf,
        load: Option<PathBuf>,
    },
    Unavailable(String),
}

impl Checkpoint {
    fn from_plan(
        project: &Project,
        toolchain: &Toolchain,
        plan: &Plan<'_>,
        index: usize,
    ) -> Result<Self> {
        let heap_runtime = plan::heap_runtime_key()?;
        let context = TheoryKeys {
            plan,
            toolchain: toolchain.exact_key()?,
            heap_runtime: &heap_runtime,
        };
        let keys = plan.input_keys(&toolchain.action_key);
        let holbuild = project.holbuild_dir();
        let outputs = Outputs::new(&holbuild, toolchain);
        Ok(Self::find(&context, &keys, index, &outputs, &holbuild))
    }

    fn find(
        context: &TheoryKeys<'_>,
        keys: &[String],
        index: usize,
        outputs: &Outputs<'_>,
        holbuild: &Path,
    ) -> Self {
        let node = &context.plan.nodes[index];
        let name = &node.source.logical;
        if !node.source.package.is_project_root {
            return Self::Unavailable(format!(
                "{name} is in dependency package {}; holbuild keeps checkpoints only for root-package theories",
                node.source.package.name
            ));
        }
        let built = |index: usize| {
            let dep = &context.plan.nodes[index];
            outputs
                .of(context.plan, dep)
                .current_input_metadata(&keys[index])
                .is_some_and(|text| TheoryKeys::installed_output_matches(dep, &text))
        };
        let key = if context.plan.dependency_order(node).into_iter().all(built) {
            context.output_context(node, keys)
        } else {
            context
                .plan
                .dependency_key(node, keys, context.toolchain, context.heap_runtime)
        };
        let deps = DepsCheckpoint::new(holbuild, node.source, &key);
        if deps.marked() {
            Self::Ready {
                path: deps.path,
                load: built(index).then(|| load_stem(node.source)),
            }
        } else if deps.has_other_context() {
            Self::Unavailable(format!(
                "the dependencies or HOL toolchain of {name} changed since its checkpoints were saved"
            ))
        } else {
            Self::Unavailable(format!(
                "{name} has no current checkpoint (not built yet, restored from the cache without a local build, built with --skip-checkpoints, or removed by gc)"
            ))
        }
    }
}
