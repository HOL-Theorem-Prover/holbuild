mod cutoff;
mod hydrate;
mod policy;
mod preloads;
mod shared;
mod spec;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::Result;
use holbuild_core::{
    ActionFailure, ActionResult, ActionSpec, CacheClient, CacheRead, ResultStatus,
};

use crate::analysis::Analysis;
use crate::files::copy_atomic;
use crate::module_store::ModuleStore;
use crate::project::{GeneratorDiagnostics, Generators};
use crate::shared_prefix::SharedPrefix;
use crate::shared_restore::RestorePhases;
use crate::sources::{Kind, Package, Source};
use crate::theory::{Theory, TheoryRequest, WorkerChild};
use crate::theory_cache::{ExtraOutput, TheoryCache, TheoryFiles};
use crate::theory_manifest::TheoryManifest;
use crate::toolchain::Toolchain;
use crate::worker_phases::WorkerPhases;

use self::cutoff::Cutoff;
use self::hydrate::Hydration;
use self::policy::WorkerPolicy;
use self::spec::TheorySpec;
use super::inputs::WorkerFiles;
use super::{
    Failure, HeapSharing, Options, RUN_LOG, WorkerPublications, diagnostics, fail, now_ms, reject,
};

pub(super) fn execute(
    action: &ActionSpec,
    options: &Options,
    inputs: &WorkerFiles<'_>,
    result: &mut ActionResult,
    publications: &mut WorkerPublications,
) -> Result<ResultStatus> {
    let bundle = inputs.dependency_bundle(action)?;
    let plan = TheorySpec::read(action, &bundle)?;
    let policy = WorkerPolicy::read(&plan.policies, options)?;
    let mut execution = Execution {
        action,
        bundle: &bundle,
        options,
        inputs,
        plan: &plan,
        policy: &policy,
        result,
        publications,
    };
    execution.run()
}

struct Execution<'a, 'cache> {
    action: &'a ActionSpec,
    bundle: &'a [holbuild_core::SpecDirective],
    options: &'a Options,
    inputs: &'a WorkerFiles<'cache>,
    plan: &'a TheorySpec<'a>,
    policy: &'a WorkerPolicy,
    result: &'a mut ActionResult,
    publications: &'a mut WorkerPublications,
}

impl Execution<'_, '_> {
    fn run(&mut self) -> Result<ResultStatus> {
        let action = self.action;
        let inputs = self.inputs;
        let plan = self.plan;
        let policy = self.policy;
        let root = inputs.root;
        let cache_dir = inputs.local.root;
        let remote = inputs.cache;
        let cache = TheoryCache::new(cache_dir, Some(remote));
        let forced = policy.force || policy.execution.tracing.steps;
        let path = root
            .join(".holbuild/action-src")
            .join(plan.package)
            .join(&plan.source.path);
        inputs.prepare_theory(path, &plan.deps, &plan.files)?;
        let source = stage_source(plan, root, inputs)?;
        inputs.library_inputs(&plan.files)?;
        let hydration = Hydration::new(inputs, &cache, plan, policy.check_only)?;
        if !forced && action_cached(inputs, &cache, plan, policy)? {
            hydration.install()?;
            hydration.record(self.result);
            return Ok(ResultStatus::Cached);
        }
        let toolchain = toolchain(action, cache_dir, remote)?;
        let cutoff = Cutoff::observe(action, plan, root, hydration.light.as_ref())
            .map_err(|error| {
                eprintln!("holbuild: warning: no early cutoff: {error:#}");
            })
            .ok();
        if !forced && reuse_cutoff(cutoff.as_ref(), &cache, inputs, plan, policy, &hydration) {
            hydration.install()?;
            hydration.record(self.result);
            return Ok(ResultStatus::Cached);
        }
        let status = self.build(&cache, &source, &toolchain, cutoff.as_ref(), &hydration);
        hydration.record(self.result);
        inputs
            .resident
            .lock()
            .expect("action resident")
            .scratch(&root.join(plan.stem), plan.key.to_owned())?;
        let status = status?;
        if status == ResultStatus::Built
            && !policy.check_only
            && let Some(cutoff) = cutoff
        {
            cutoff.publish(remote, plan.key);
        }
        Ok(status)
    }

    fn build(
        &mut self,
        cache: &TheoryCache<'_>,
        source: &Source,
        toolchain: &Toolchain,
        cutoff: Option<&Cutoff>,
        hydration: &Hydration<'_, '_>,
    ) -> Result<ResultStatus> {
        let inputs = self.inputs;
        let plan = self.plan;
        let policy = self.policy;
        let root = inputs.root;
        let cache_dir = inputs.local.root;
        let restore = RestorePhases::default();
        let install = || hydration.install();
        let phases = WorkerPhases::default();
        let mut worker = WorkerChild {
            env: super::private_environment(root)?,
            checkpoint_root: cache_dir.to_owned(),
            capture: None,
            prefix: None,
            restore: &restore,
            hydrate: &install,
            phases: &phases,
        };
        let (loads, context) = self.context(cutoff, toolchain, &worker);
        let context = context.as_deref().unwrap_or(plan.deps_key);
        let mut shared = (self.options.heaps != super::HeapSharing::Off
            && policy.checkpoint != crate::theory::TheoryCheckpoint::None)
            .then(|| shared::Run::new(plan, inputs, toolchain, &loads, context))
            .flatten();
        if let Some(shared) = &mut shared {
            worker.capture = shared.restore(inputs, toolchain, source, context, policy, &restore);
        }
        let prefix = shared
            .as_ref()
            .filter(|_| self.options.heaps == HeapSharing::All)
            .map(|shared| shared.prefix(inputs, plan, &restore));
        worker.prefix = prefix.as_ref();
        let analysis = Analysis::new(toolchain, cache_dir, 1).on_worker(&worker.env, &phases);
        let theory = Theory::new(
            &root.join(".holbuild"),
            source,
            plan.key,
            inputs.cancel,
            policy.budget,
            ModuleStore::new(cache_dir, &toolchain.holdir, toolchain.exact_key()?),
            policy.check_only,
        )
        .on_worker(&worker, &root.join(RUN_LOG));
        let extra_inputs_key = crate::plan::extra_inputs_key(self.action.key_text.lines());
        let request = TheoryRequest {
            loads: &loads,
            source_name: plan.source_name,
            toolchain,
            analysis: &analysis,
            context,
            options: &policy.execution,
            instrument: policy.proof,
            checkpoint: policy.checkpoint,
            extra_inputs_key: extra_inputs_key.as_deref(),
            has_extra_outputs: !plan.extra_outputs.is_empty(),
        };
        let evaluated = evaluate(
            &theory,
            &request,
            inputs,
            plan,
            &root.join(RUN_LOG),
            self.result,
        );
        restore.record(&mut self.result.phases_ms);
        if let Some(&hol) = self.result.phases_ms.get("hol") {
            phases.record(hol, &mut self.result.phases_ms);
        }
        self.publications.prefix = prefix.as_ref().and_then(SharedPrefix::publication);
        if let Some(shared) = &shared {
            self.publications.heap = shared.captured(worker.capture.as_ref(), policy);
        }
        let Some(metadata) = evaluated? else {
            return Ok(ResultStatus::Built);
        };
        publish(cache, plan, policy, &theory, inputs, &metadata, self.result)?;
        Ok(ResultStatus::Built)
    }

    fn context(
        &self,
        cutoff: Option<&Cutoff>,
        toolchain: &Toolchain,
        worker: &WorkerChild<'_>,
    ) -> (Vec<String>, Option<String>) {
        let directives = self.action.directives.iter().chain(self.bundle);
        let skipped = if self.options.heaps == super::HeapSharing::Off || cutoff.is_none() {
            Vec::new()
        } else {
            preloads::skipped(
                directives.clone(),
                self.inputs,
                toolchain,
                self.options,
                &worker.env,
            )
        };
        let loads = self.inputs.load_names(directives.filter(|line| {
            !matches!(line, holbuild_core::SpecDirective::Load(kind, name) if skipped.contains(&(*kind, name.as_str())))
        }));
        let context = cutoff
            .filter(|_| self.options.heaps != super::HeapSharing::Off)
            .map(|cutoff| cutoff.context(self.action, self.plan, &skipped));
        (loads, context)
    }
}

fn action_cached(
    inputs: &WorkerFiles<'_>,
    cache: &TheoryCache<'_>,
    plan: &TheorySpec<'_>,
    policy: &WorkerPolicy,
) -> Result<bool> {
    if !policy.check_only
        && cache.repair_worker_entry(
            plan.key,
            |manifest| acceptable(plan, policy, manifest),
            |dat| {
                let parents = plan.deps.iter().map(|dep| cutoff::parent(inputs.root, dep));
                Ok(crate::theory_keys::dat_parents_match(
                    dat,
                    parents,
                    crate::theory_keys::dat_hash,
                )?)
            },
        )?
    {
        return Ok(true);
    }
    cached(inputs.cache, plan, policy)
}

fn reuse_cutoff(
    cutoff: Option<&Cutoff>,
    cache: &TheoryCache<'_>,
    inputs: &WorkerFiles<'_>,
    plan: &TheorySpec<'_>,
    policy: &WorkerPolicy,
    hydration: &Hydration<'_, '_>,
) -> bool {
    cutoff.is_some_and(|cutoff| {
        cutoff
            .reuse(
                cache,
                inputs.cache,
                plan,
                policy,
                inputs.root,
                hydration.light.as_ref(),
            )
            .unwrap_or_else(|error| {
                eprintln!("holbuild: warning: early cutoff failed, building: {error:#}");
                false
            })
    })
}

fn publish(
    cache: &TheoryCache<'_>,
    plan: &TheorySpec<'_>,
    policy: &WorkerPolicy,
    theory: &Theory<'_>,
    inputs: &WorkerFiles<'_>,
    metadata: &crate::theory_manifest::TheoryMetadata,
    result: &mut ActionResult,
) -> Result<()> {
    let root = inputs.root;
    let remote = inputs.cache;
    let paths = WorkerOutputs::new(root, plan, theory)?;
    result.phases_ms.insert("publishstart".to_owned(), now_ms());
    let extra: Vec<_> = plan
        .extra_outputs
        .iter()
        .zip(&paths.extra)
        .map(|(declaration, path)| ExtraOutput { declaration, path })
        .collect();
    cache
        .publish(plan.key, plan.target, &paths.files(&extra), metadata)
        .map_err(|error| fail(ActionFailure::Publish, error.to_string()))?;
    if !cached(remote, plan, policy)? {
        return Err(fail(
            ActionFailure::Publish,
            "remote cache did not retain the published theory",
        ));
    }
    result.phases_ms.insert("publishend".to_owned(), now_ms());
    Ok(())
}

fn toolchain(action: &ActionSpec, cache_dir: &Path, remote: &CacheClient) -> Result<Toolchain> {
    let toolchain = super::worker_toolchain(&action.toolchain, cache_dir, remote)?;
    if crate::kv::find(&action.key_text, "toolchain") != Some(toolchain.action_key.as_str()) {
        return Err(reject(
            "the toolchain's identity does not match the action text",
        ));
    }
    Ok(toolchain)
}

fn evaluate(
    theory: &Theory<'_>,
    request: &TheoryRequest<'_>,
    inputs: &WorkerFiles<'_>,
    plan: &TheorySpec<'_>,
    log: &Path,
    result: &mut ActionResult,
) -> Result<Option<crate::theory_manifest::TheoryMetadata>> {
    let before = diagnostics::oom_kills();
    let started = now_ms();
    result.phases_ms.insert("holstart".to_owned(), started);
    let evaluated = theory.evaluate(request, None, |stage| {
        inputs.stage_theory_inputs(stage, plan.source, &plan.files, &plan.extra_outputs)
    });
    let finished = now_ms();
    result.peak_rss_mb = theory.peak_rss_mb();
    result.phases_ms.insert("holend".to_owned(), finished);
    result
        .phases_ms
        .insert("hol".to_owned(), finished.saturating_sub(started));
    evaluated.map_err(|error| {
        if error.is::<Failure>() {
            return error;
        }
        let marker = theory
            .stage_root()
            .join(
                Path::new(&plan.source.path)
                    .parent()
                    .unwrap_or(Path::new("")),
            )
            .join("holbuild-tactic-timeout.txt");
        let proof = error.downcast_ref::<crate::diagnostics::Failure>();
        let kind = if marker.is_file() {
            ActionFailure::TacticTimeout
        } else if proof.is_some() {
            ActionFailure::Proof
        } else {
            ActionFailure::Internal
        };
        let child_failed = matches!(kind, ActionFailure::Proof | ActionFailure::TacticTimeout);
        let diagnostics::Diagnostic {
            kind,
            message,
            memory_cause,
        } = diagnostics::Diagnostic::from_failure(
            kind,
            proof.map_or_else(|| error.to_string(), |failure| failure.detail.clone()),
            log,
            before,
            child_failed,
        );
        Failure {
            kind,
            message,
            memory_cause,
            missing: None,
        }
        .into()
    })
}

fn cached(remote: &CacheClient, plan: &TheorySpec<'_>, policy: &WorkerPolicy) -> Result<bool> {
    let read = CacheRead {
        required: true,
        revalidate: false,
    };
    let Some(entry) = remote.get_action(plan.key, read, |entry| {
        TheoryManifest::parse(&entry.manifest, plan.key)
            .is_ok_and(|manifest| acceptable(plan, policy, &manifest))
    })?
    else {
        return Ok(false);
    };
    Ok(remote.has_blobs(&entry, read)?)
}

fn acceptable(plan: &TheorySpec<'_>, policy: &WorkerPolicy, manifest: &TheoryManifest) -> bool {
    manifest
        .check_extra_outputs(plan.extra_outputs.iter().copied())
        .is_ok()
        && policy.budget.step.is_none_or(|timeout| {
            manifest
                .metadata
                .proof_timeout
                .is_some_and(|built| built <= timeout)
        })
}

fn stage_source(plan: &TheorySpec<'_>, root: &Path, inputs: &WorkerFiles<'_>) -> Result<Source> {
    let source_dir = root.join(".holbuild/action-src").join(plan.package);
    let path = source_dir.join(&plan.source.path);
    inputs.install_file(plan.source, &path)?;
    Ok(Source {
        package: Arc::new(Package {
            root: source_dir,
            name: plan.package.to_owned(),
            obj_dir: root.join(".holbuild/obj"),
            actions: Arc::new(BTreeMap::new()),
            generators: Arc::new(Generators::default()),
            generator_diagnostics: GeneratorDiagnostics::default(),
            tier: 1,
            is_project_root: true,
            toolchain_dir: None,
            extra_outputs: None,
        }),
        relative_path: plan.source.path.clone(),
        logical: plan.logical.to_owned(),
        kind: Kind::TheoryScript,
        path,
    })
}

struct WorkerOutputs {
    sig: PathBuf,
    sml: PathBuf,
    dat: PathBuf,
    trace: PathBuf,
    extra: Vec<PathBuf>,
}

impl WorkerOutputs {
    fn new(root: &Path, plan: &TheorySpec<'_>, theory: &Theory<'_>) -> Result<Self> {
        let stem = root.join(plan.stem);
        let sig = stem.with_added_extension("sig");
        let sml = stem.with_added_extension("sml");
        let dat = stem.with_added_extension("dat");
        let trace = stem.with_added_extension("tr.gz");
        copy_atomic(&theory.staged("sig"), &sig)?;
        copy_atomic(&theory.staged("dat"), &dat)?;
        theory.install_sml(&sml, &dat)?;
        let extra = plan
            .extra_outputs
            .iter()
            .map(|path| {
                theory
                    .stage_root()
                    .join(
                        Path::new(&plan.source.path)
                            .parent()
                            .unwrap_or(Path::new("")),
                    )
                    .join(path)
            })
            .collect();
        Ok(Self {
            sig,
            sml,
            dat,
            trace,
            extra,
        })
    }

    fn files<'a>(&'a self, extra: &'a [ExtraOutput<'a>]) -> TheoryFiles<'a> {
        TheoryFiles {
            sig: &self.sig,
            sml: &self.sml,
            dat: &self.dat,
            trace: &self.trace,
            extra: Some(extra),
        }
    }
}
