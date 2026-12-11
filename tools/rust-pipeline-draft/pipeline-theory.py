from pathlib import Path
import shutil

scratch = Path(__file__).parent
root = Path('crates/holbuild-driver/src')
for name in ['outline', 'proof_deferrals', 'theory_numbering']:
    shutil.copyfile(scratch / f'{name}.rs', root / f'{name}.rs')
p = root / 'main.rs'
s = p.read_text()
for old, new in [('mod outputs;', 'outline'), ('mod proof_checkpoints;', 'proof_deferrals'), ('mod theory_keys;', 'theory_numbering')]:
    s = s.replace(old, old + f'\nmod {new};')
p.write_text(s)

p = root / 'proof_analysis.rs'
s = p.read_text()
pos = s.index('    pub(crate) fn scan(')
s = s[:pos] + '''    pub(crate) fn boundaries(analysis: &Analysis<'_>, source: &Path) -> Result<Vec<Proof>> {
        let response = analysis.request(&[source], &["boundaries-strict"])?;
        let mut lines = response.lines().filter(|line| !line.is_empty());
        if lines.by_ref().take(3).ne(["version 1", "ok", "begin-file 1"]) {
            bail!("incomplete analyser response for {}: missing file envelope", source.display());
        }
        let mut proofs = Vec::new();
        for line in lines.by_ref().take_while(|line| *line != "end-file 1") {
            match split(line).as_slice() {
                [tag, fields @ ..] if tag == "boundary" => proofs.extend(Proof::parse(fields)?),
                [tag, message] if tag == "parse-error" => bail!("{message}"),
                _ => {}
            }
        }
        if lines.next() != Some("end") {
            bail!("incomplete analyser response for {}: missing end", source.display());
        }
        Ok(proofs)
    }

''' + s[pos:]
p.write_text(s)

p = root / 'proof_script.rs'
s = p.read_text().replace('use crate::runtime;', 'use crate::proof_deferrals::Deferrals;\nuse crate::runtime;')
s = s.replace('    pub(crate) timeout_marker:', "    pub(crate) deferrals: Option<&'a Deferrals>,\n    pub(crate) timeout_marker:")
s = s.replace('self.emit_theorem(&mut result, step, checkpoint, &code_pragma)', 'self.emit_theorem(&mut result, step, checkpoint, &code_pragma, policy.deferrals)')
a = s.index('        code: &str,', s.index('    fn emit_theorem('))
b = s.index('        proof.position.boundary\n', a)
s = s[:a] + '''        code: &str,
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
            write!(text, "{call} (fn () => let {}in () end) (fn () => ", setup.replace('\\n', " ")).ok();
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
            text.push_str("\\nval _ = HolbuildProofRuntime.finish_theorem_declaration();\\n");
        }
''' + s[b:]
p.write_text(s)

p = root / 'prelude.rs'
s = p.read_text()
s = s.replace('    module_heaps: bool,\n) -> String', '    module_heaps: bool,\n    pipeline: bool,\n) -> String', 1)
pos = s.index('    kv::render(&lines)')
s = s[:pos] + '''    if pipeline {
        lines.push(format!(
            "val _ = HolbuildRuntime.use {};",
            sml_path(&root.join("sml/deferred_proofs_runtime.sml")),
        ));
    }
''' + s[pos:]
s = s.replace('pub(crate) fn export(stage: &Path, signature: &Path) -> String {', 'pub(crate) fn export(stage: &Path, signature: &Path, proof_threads: Option<usize>) -> String {')
s = s.replace('''    kv::render(&[
        phase_marker("holscriptend"),''', '''    let mut lines = vec![
        phase_marker("holscriptend"),''')
s = s.replace('''        format!("val _ = HolbuildRuntime.normalize_theory_export {signature};"),
        phase_marker("holexportend"),
        format!(''', '''    ];
    lines.extend(match proof_threads {
        Some(threads) => {
            let outline = stage.join("holbuild-outline");
            vec![
                phase_marker("holexportend"),
                format!("val _ = HolbuildDeferred.publish_outline {{sig_path = {signature}, outline_dir = {}}};", sml_path(&outline)),
                format!("val _ = HolbuildDeferred.prove_all {threads};"),
                format!("val _ = HolbuildDeferred.finalize {signature};"),
                format!("val _ = HolbuildRuntime.write_text {} \\"\\";", sml_path(&outline.join("finalized"))),
            ]
        }
        None => vec![
            format!("val _ = HolbuildRuntime.normalize_theory_export {signature};"),
            phase_marker("holexportend"),
        ],
    });
    lines.push(format!(''')
s = s.replace('''        ),
    ])
}''', '''        ));
    kv::render(&lines)
}''',1)
p.write_text(s)

p = root / 'theory.rs'
s = p.read_text()
s = s.replace('use std::path::{Path, PathBuf};', '''use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;''')
s = s.replace('use crate::outputs::', 'use crate::outline::{Export, Outline, OutlineView, map_loads};\nuse crate::outputs::',1)
s = s.replace('use crate::proof_checkpoints::ProofCheckpoints;', 'use crate::proof_checkpoints::ProofCheckpoints;\nuse crate::proof_deferrals::Deferrals;')
pos = s.index('struct TheoryRun')
s = s[:pos] + '''pub(crate) struct TheoryInput<'a> {
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) toolchain: &'a Toolchain,
    pub(crate) analysis: &'a Analysis<'a>,
    pub(crate) context: &'a str,
    pub(crate) options: &'a ExecutionOptions,
}

pub(crate) struct PipelineRun<'a> {
    pub(crate) threads: usize,
    pub(crate) view: &'a OutlineView,
    pub(crate) pruning: bool,
    pub(crate) on_outline: &'a (dyn Fn(Result<Arc<Outline>, String>) + Sync),
}

''' + s[pos:]
s = s.replace('    options: &\'a ExecutionOptions,\n    source_name:', '    options: &\'a ExecutionOptions,\n    pipeline: Option<&\'a PipelineRun<\'a>>,\n    source_name:', 1)
a=s.index('    pub(crate) fn build(')
b=s.index('        let run = TheoryRun {',a)
s=s[:a]+'''    pub(crate) fn build(&self, input: &TheoryInput<'_>) -> Result<()> {
        self.execute(input, None)?;
        self.commit(input.plan)
    }

    pub(crate) fn speculative(mut self, input: &TheoryInput<'_>, pipeline: &PipelineRun<'_>) -> Result<Self> {
        self.log = self.stage_root.join("attempt.log");
        let result = self.execute(input, Some(pipeline));
        if result.is_err() {
            self.discard();
        }
        result?;
        if !self.stage.join("holbuild-outline/finalized").is_file() {
            self.discard();
            bail!("{}: the pipelined build ended before its deferred proofs were finalized", self.node.source.logical);
        }
        Ok(self)
    }

    fn execute(&self, input: &TheoryInput<'_>, pipeline: Option<&PipelineRun<'_>>) -> Result<()> {
        self.prepare(pipeline.map(|run| run.threads))?;
        let source = self.node.source;
        let in_scope = pipeline.is_none() && input.options.includes_package(self.node);
        let saves = in_scope && input.options.checkpoints == CheckpointMode::Save;
        let source_text = fs::read_to_string(&source.path)?;
        write_atomic(&self.stage.join(source.path.file_name().unwrap_or_default()), &source_text)?;
''' + s[b:]
s = s.replace('''            plan,
            toolchain,
            options,
            in_scope,''','''            plan: input.plan,
            toolchain: input.toolchain,
            options: input.options,
            pipeline,
            in_scope,''',1)
s = s.replace('''            saves_contexts: saves && (self.node.target || options.all_checkpoints),''','''            saves_contexts: saves && (self.node.target || input.options.all_checkpoints),''',1)
s = s.replace('''            source_text: fs::read_to_string(&source.path)?,
            checkpoint: DepsCheckpoint::new(&self.holbuild_dir, source, context),
            base_state: toolchain.holdir.join("bin/hol.state"),''','''            source_text,
            checkpoint: DepsCheckpoint::new(&self.holbuild_dir, source, input.context),
            base_state: input.toolchain.holdir.join("bin/hol.state"),''',1)
s = s.replace('''        let scan = options
            .proof_enabled(self.node)
            .then(|| self.proof_analysis(analysis, options))
            .transpose()?;
        let status = if let Some(scan) = &scan {
''','''        let scan = if input.options.proof_enabled(self.node) {
            Some(self.proof_analysis(input.analysis, input.options)?)
        } else {
            None
        };
        let status = self.execute_theorems(input, &run, scan.as_ref())?;
        if status != 0 {
            return Err(self.failure(&run, scan.as_ref(), status)?.into());
        }
        Ok(())
    }

    fn execute_theorems(&self, input: &TheoryInput<'_>, run: &TheoryRun<'_>, scan: Option<&ProofAnalysis>) -> Result<i32> {
        if let Some(scan) = scan {
            let source = self.node.source;
''')
s = s.replace('''ProofCheckpoints::new(&self.holbuild_dir, source, context, options.tactic_timeout)?;''','''ProofCheckpoints::new(&self.holbuild_dir, source, input.context, input.options.tactic_timeout)?;''',1)
s = s.replace('''fs::read_to_string(toolchain.holdir.join("src/num/termination/TotalDefn.sig"))''','''fs::read_to_string(input.toolchain.holdir.join("src/num/termination/TotalDefn.sig"))''',1)
s = s.replace('''            if saves {
                script.prepare_for_save()?;
            }
            self.run_selected(&run, Some(&script))?
        } else {
            self.run_selected(&run, None)?
        };
        if status != 0 {
            return Err(self.failure(&run, scan.as_ref(), status)?.into());
        }
        if std::env::var("HOLBUILD_ECHO_CHILD_LOGS").as_deref() == Ok("1") {
            io::stdout().write_all(&fs::read(&self.log)?)?;
        }
        self.cancel.check()?;
        self.install(plan)?;
        drop(fs::remove_file(
            self.log.with_file_name("instrumented-failure.log"),
        ));
        fs::remove_dir_all(&self.stage_root)?;
        Ok(())
    }
''','''            if run.saves {
                script.prepare_for_save()?;
            }
            let deferrals = run.pipeline.map(|pipeline| {
                let proofs: Vec<_> = scan.proofs.iter().map(|step| &step.declaration).collect();
                Deferrals::new(&run.source_text, &proofs, pipeline.pruning)
            });
            self.run_selected(run, Some(&script), deferrals.as_ref())
        } else if let Some(pipeline) = run.pipeline {
            let proofs = ProofAnalysis::boundaries(input.analysis, &self.node.source.path)?;
            let definitions = Deferrals::new(&run.source_text, &proofs.iter().collect::<Vec<_>>(), pipeline.pruning);
            let rewritten = definitions.splice(&run.source_text, &proofs);
            let text = prelude::script_source(&run.source_name, &rewritten);
            write_atomic(&self.stage.join(".hol/holbuild-script.sml"), &text)?;
            self.run_fresh(run)
        } else {
            self.run_selected(run, None, None)
        }
    }

    pub(crate) fn commit(&self, plan: &Plan<'_>) -> Result<()> {
        if std::env::var("HOLBUILD_ECHO_CHILD_LOGS").as_deref() == Ok("1") {
            io::stdout().write_all(&fs::read(&self.log)?)?;
        }
        self.cancel.check()?;
        self.install(plan)?;
        let log = self.holbuild_dir.join("logs/current").join(&self.node.source.package.name)
            .join(&self.node.source.logical).join("build.log");
        if self.log != log {
            copy_atomic(&self.log, &log)?;
        }
        drop(fs::remove_file(log.with_file_name("instrumented-failure.log")));
        fs::remove_dir_all(&self.stage_root)?;
        Ok(())
    }

    pub(crate) fn discard(&self) {
        drop(fs::remove_dir_all(&self.stage_root));
    }

    pub(crate) fn withheld_reason(&self) -> Option<String> {
        fs::read_to_string(self.stage.join("holbuild-outline/withheld"))
            .ok().map(|text| text.trim().to_owned())
    }

    pub(crate) fn finalized(&self, plan: &Plan<'_>) -> Result<Export> {
        Ok(Export {
            sig: self.staged("sig"),
            sml: self.staged("sml"),
            dat: self.staged("dat"),
            loads: generated_loads(plan, &self.stage)?,
        })
    }

    fn publish_outline(&self, plan: &Plan<'_>, pipeline: &PipelineRun<'_>) -> Result<Arc<Outline>> {
        let published = self.stage.join("holbuild-outline");
        let logical = &self.node.source.logical;
        let installed = TheoryPaths::new(self.node);
        let emitted = Export {
            sig: published.join(format!("{logical}.sig")),
            sml: published.join(format!("{logical}.sml")),
            dat: published.join(format!("{logical}.dat")),
            loads: generated_loads(plan, &self.stage)?,
        };
        let outline = Outline::publish(&self.holbuild_dir.join("outline"), logical, &installed, &self.stage, emitted, pipeline.view)?;
        Ok(Arc::new(outline))
    }
''',1)
s = s.replace("    fn run_selected(&self, run: &TheoryRun<'_>, script: Option<&ProofScript<'_>>) -> Result<i32> {","    fn run_selected(&self, run: &TheoryRun<'_>, script: Option<&ProofScript<'_>>, deferrals: Option<&Deferrals>) -> Result<i32> {")
s = s.replace('''            share: false,
            timeout_marker:''','''            share: false,
            deferrals,
            timeout_marker:''',1)
s = s.replace('''self.run(run.toolchain, run.options, path, false)?''','''self.run(run, path, false)?''',1)
s = s.replace('''    fn prepare(&self) -> Result<()> {''','''    fn prepare(&self, proof_threads: Option<usize>) -> Result<()> {''',1)
s = s.replace('''prelude::export(&self.stage, &self.staged("sig")),''','''prelude::export(&self.stage, &self.staged("sig"), proof_threads),''',1)
a=s.index('        let text = prelude::preload(')
b=s.index('\n    fn proof_analysis(',a)
s=s[:a]+'''        let mut loads = ordered_load_names(run.plan, self.node);
        if let Some(pipeline) = run.pipeline {
            loads = map_loads(pipeline.view, loads);
        }
        let text = prelude::preload(&loads, checkpoint.as_ref(), modules, run.pipeline.is_some());
        write_atomic(&self.stage.join("holbuild-preload.sml"), &text)?;
        self.run(run, &run.base_state, true)
    }
''' + s[b:]
s = s.replace('''        toolchain: &Toolchain,
        options: &ExecutionOptions,
        state: &Path,''','''        run: &TheoryRun<'_>,
        state: &Path,''',1)
s = s.replace('''        if let Some(heap) = options.max_heap''','''        let options = run.options;
        if let Some(heap) = options.max_heap''',1)
s = s.replace('''program: toolchain.holdir.join("bin/hol")''','''program: run.toolchain.holdir.join("bin/hol")''',1)
s = s.replace('''        let status = child.wait()?.code;''','''        let status = if let Some(pipeline) = run.pipeline {
            self.wait_for_outline(run.plan, pipeline, child)?.code
        } else {
            child.wait()?.code
        };''',1)
pos=s.index('    fn failure(')
s=s[:pos]+'''    fn wait_for_outline(
        &self,
        plan: &Plan<'_>,
        pipeline: &PipelineRun<'_>,
        child: Supervised,
    ) -> io::Result<holbuild_core::Finished> {
        let finished = AtomicBool::new(false);
        let marker = self.stage.join("holbuild-outline/ready");
        thread::scope(|scope| {
            let observer = scope.spawn(|| {
                while !finished.load(Ordering::Acquire) && !marker.is_file() {
                    thread::sleep(Duration::from_millis(30));
                }
                if marker.is_file() {
                    let result = self.publish_outline(plan, pipeline).map_err(|error| error.to_string());
                    (pipeline.on_outline)(result);
                }
            });
            let status = child.wait();
            finished.store(true, Ordering::Release);
            observer.join().map_err(|_| io::Error::other("outline watcher panicked"))?;
            status
        })
    }

''' + s[pos:]
s=s.replace('fn relocate_dat(mut sml', 'pub(crate) fn relocate_dat(mut sml',1)
p.write_text(s)
