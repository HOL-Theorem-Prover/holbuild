use std::env;
use std::ffi::{OsStr, OsString};
use std::fmt::Write as _;
use std::fs;
use std::num::NonZeroU32;
use std::path::{Path, PathBuf};

use anyhow::Result;
use holbuild_core::{
    ActionFailure, ActionResult, ChildOutput, ChildSpec, ResultStatus, SETUP_FAILED, file_sha256,
};

use crate::diagnostics::log_tail;
use crate::remote::{CacheBlob, CacheClient, CacheRead, RemoteAction};
use crate::toolchain::hol_run_args;

use super::child::Observation;
use super::diagnostics::{Diagnostic, child_failure, oom_kills};
use super::inputs::{HydratePhases, WorkerFiles};
use super::spec::{RunContext, RunPlan, SCRIPT_NAME};
use super::{Failure, Options, RUN_LOG, fail};

pub(super) struct RunStage {
    root: PathBuf,
    src: PathBuf,
    outputs: PathBuf,
    scratch: PathBuf,
    home: PathBuf,
    tmp: PathBuf,
}

impl RunStage {
    pub(super) fn create(root: &Path) -> Result<Self> {
        let local = root.join(".holbuild");
        let home = local.join("sandbox-home");
        let stage = Self {
            root: root.to_path_buf(),
            src: local.join("run-src"),
            outputs: local.join("run-output"),
            scratch: local.join("run-scratch"),
            tmp: home.join("tmp"),
            home,
        };
        for dir in [&stage.src, &stage.outputs, &stage.scratch, &stage.tmp] {
            fs::create_dir_all(dir)?;
        }
        Ok(stage)
    }

    pub(super) fn execute(
        &self,
        plan: &RunPlan<'_>,
        holdir: &Path,
        options: &Options,
        cache: &CacheClient,
        files: &WorkerFiles<'_>,
        result: &mut ActionResult,
    ) -> Result<()> {
        let theory_cache = crate::theory_cache::TheoryCache::new(&options.cache_root, Some(cache));
        let phases = HydratePhases::default();
        let hydrate = phases.measure("hydrate", || {
            phases.measure("hydfiles", || self.install_files(files, plan))?;
            phases.measure("hyddeps", || {
                files.restore_dependencies(&theory_cache, &plan.dependencies, &plan.files, &phases)
            })
        });
        phases.record(result);
        hydrate?;
        let directories = files.load_directories(&plan.dependencies, &plan.files);
        let loads = plan
            .loads
            .iter()
            .map(|name| files.run_load(name, &plan.files))
            .collect::<Result<Vec<_>>>()?;
        let prelude = self.root.join(".holbuild/run-prelude.sml");
        fs::write(&prelude, prelude_text(&directories, &loads))?;
        let log = self.root.join(RUN_LOG);
        let child = self.child(plan, holdir, options.max_heap, &log, &prelude);
        let oom_before = oom_kills();
        let mut observation = Observation::begin();
        let outcome = observation.run(
            &child,
            options.cooperation.as_ref(),
            plan.timeout,
            files.cancel,
        );
        result.phases_ms.extend(observation.phases());
        let outcome = outcome?;
        if outcome.timed_out {
            let seconds = plan.timeout.expect("only timed runs can expire");
            return Err(fail(
                ActionFailure::Timeout,
                format!("the script ran past its timeout of {seconds} s and was killed"),
            ));
        }
        let code = outcome.code;
        if code == SETUP_FAILED {
            return Err(fail(
                ActionFailure::Internal,
                format!("could not start {} (see its log)", child.program.display()),
            ));
        }
        if code != 0 {
            let (default, message) = child_failure(code, &log);
            let Diagnostic {
                kind,
                message,
                memory_cause,
            } = Diagnostic::from_failure(default, message, &log, oom_before, true);
            return Err(Failure {
                kind,
                message: format!("{message}\n{}", log_tail(&log)),
                memory_cause,
                missing: Vec::new(),
            }
            .into());
        }
        Ok(())
    }

    fn install_files(&self, files: &WorkerFiles<'_>, plan: &RunPlan<'_>) -> Result<()> {
        for file in std::iter::once(&plan.script).chain(plan.support.iter().copied()) {
            files.install_file(file, &self.src.join(&file.path))?;
        }
        for file in &plan.staged {
            files.install_file(file, &self.root.join(&file.path))?;
        }
        files.library_inputs(&plan.files)
    }

    fn child(
        &self,
        plan: &RunPlan<'_>,
        holdir: &Path,
        max_heap: Option<NonZeroU32>,
        log: &Path,
        prelude: &Path,
    ) -> ChildSpec {
        let mut args = hol_run_args(&holdir.join("bin/hol.state"), max_heap);
        args.extend([prelude.as_os_str().to_owned(), SCRIPT_NAME.into()]);
        let source = match plan.theory {
            RunContext::Hol(context) => theory_script(holdir, context.trim_start_matches("HOL:")),
            RunContext::Project(_) => plan
                .context_source
                .map_or_else(PathBuf::new, |source| self.root.join(&source.path)),
        };
        let mut child_env: Vec<_> = env::vars_os()
            .filter(|(name, _)| {
                let name = name.to_string_lossy();
                matches!(name.as_ref(), "PATH" | "LANG" | "LC_ALL" | "TZ")
                    || name.starts_with("HOL4_")
            })
            .collect();
        let private = [
            ("HOME", self.home.as_os_str()),
            ("TMPDIR", self.tmp.as_os_str()),
            ("TMP", self.tmp.as_os_str()),
            ("TEMP", self.tmp.as_os_str()),
            ("HOLBUILD_ACTION_ROOT", self.root.as_os_str()),
            ("HOLBUILD_RUN_ROOT", self.root.as_os_str()),
            ("HOLBUILD_RUN_CONTEXT", OsStr::new(plan.context)),
            ("HOLBUILD_RUN_CONTEXT_KEY", OsStr::new(plan.context_key)),
            ("HOLBUILD_RUN_SOURCE", source.as_os_str()),
            ("HOLBUILD_RUN_OUTPUT_DIR", self.outputs.as_os_str()),
            ("HOLBUILD_RUN_SCRATCH", self.scratch.as_os_str()),
        ];
        child_env.extend(
            private
                .into_iter()
                .map(|(name, value)| (OsString::from(name), value.to_owned())),
        );
        ChildSpec {
            program: holdir.join("bin/hol").into_os_string(),
            args,
            env: child_env,
            dir: self.src.clone(),
            output: ChildOutput::File(log.to_path_buf()),
            oom_score: None,
            mutation_lease: None,
        }
    }

    pub(super) fn publish(
        &self,
        plan: &RunPlan<'_>,
        key: &str,
        cache: &CacheClient,
    ) -> Result<ResultStatus> {
        let files = plan
            .outputs
            .iter()
            .map(|&name| {
                let path = self.outputs.join(name);
                if !fs::metadata(&path).is_ok_and(|info| info.is_file()) {
                    return Err(fail(
                        ActionFailure::Script,
                        format!("the script did not write its declared output {name}"),
                    ));
                }
                Ok((name, path))
            })
            .collect::<Result<Vec<_>>>()?;
        let mut manifest = format!("holbuild-cache-action-v4\ninput_key={key}\nkind=run\n");
        if let RunContext::Project(dependency) = plan.theory {
            writeln!(manifest, "parent {}", dependency.key)?;
        }
        let mut blobs = Vec::new();
        for (name, path) in files {
            let hash = file_sha256(&path)?;
            if !blobs.iter().any(|blob: &CacheBlob| blob.digest() == hash) {
                if !cache.put_blob(&hash, &path)? {
                    return Err(fail(
                        ActionFailure::Publish,
                        format!("could not publish output {name}"),
                    ));
                }
                blobs.push(CacheBlob::new(hash.clone(), fs::metadata(&path)?.len())?);
            }
            writeln!(manifest, "blob output:{name} {hash}")?;
        }
        publish_manifest(cache, key, &RemoteAction { manifest, blobs })
    }
}

fn publish_manifest(cache: &CacheClient, key: &str, action: &RemoteAction) -> Result<ResultStatus> {
    let policy = CacheRead {
        required: true,
        revalidate: false,
    };
    if cache.get_action(key, policy, |_| true)?.is_none() {
        cache.put_action(key, action)?;
    }
    let Some(actual) = cache.get_action(key, policy, |_| true)? else {
        return Err(fail(
            ActionFailure::Publish,
            "the remote cache holds no entry for the run after publishing",
        ));
    };
    if actual.manifest != action.manifest {
        return Err(fail(
            ActionFailure::Publish,
            "the remote cache holds different outputs for the run",
        ));
    }
    Ok(ResultStatus::Built)
}

fn theory_script(holdir: &Path, theory: &str) -> PathBuf {
    fs::canonicalize(holdir.join("sigobj").join(format!("{theory}.uo")))
        .ok()
        .and_then(|object| {
            let mut dir = object.parent()?;
            if dir.ends_with(".hol/objs") {
                dir = dir.parent()?.parent()?;
            }
            let path = dir.join(format!("{}Script.sml", theory.strip_suffix("Theory")?));
            path.is_file().then_some(path)
        })
        .unwrap_or_default()
}

fn prelude_text(directories: &[PathBuf], loads: &[String]) -> String {
    let root = crate::runtime::root();
    let mut prelude = String::new();
    for file in crate::runtime::SESSION_FILES {
        let file = root.join(file);
        writeln!(prelude, "use {};", sml_string(file.as_os_str()))
            .expect("writes to String succeed");
    }
    if !directories.is_empty() {
        let paths = directories
            .iter()
            .map(|path| sml_string(path.as_os_str()))
            .collect::<Vec<_>>()
            .join(", ");
        writeln!(
            prelude,
            "val _ = Meta.loadPath := [{paths}] @ !Meta.loadPath;"
        )
        .expect("writes to String succeed");
    }
    for name in loads {
        writeln!(
            prelude,
            "val _ = HolbuildRuntime.load {};",
            sml_string(OsStr::new(name))
        )
        .expect("writes to String succeed");
    }
    prelude
}

fn sml_string(value: &OsStr) -> String {
    let mut literal = String::from("\"");
    for &byte in value.as_encoded_bytes() {
        match byte {
            b'"' | b'\\' => {
                literal.push('\\');
                literal.push(char::from(byte));
            }
            b' '..=b'~' => literal.push(char::from(byte)),
            _ => write!(literal, "\\{byte:03}").expect("writes to String succeed"),
        }
    }
    literal.push('"');
    literal
}
