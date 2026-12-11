use holbuild_core::{
    ActionFailure, ActionResult, ActionSpec, BatchAction, BatchEdge, BatchSubmission, InlineBlob,
    Publication, ResultStatus, SpecHead, SpecIdentity, sha256_hex,
};

#[test]
fn run_spec_keeps_the_key_text_byte_for_byte() {
    let source = sha256_hex("val x = 1;\n");
    let runtime = sha256_hex("runtime");
    let toolchain = sha256_hex("toolchain");
    let key_text = format!(
        "holbuild-run-v1\ntoolchain={toolchain}\ncontext=HOL:boolTheory\nscript={source}\noutput=result\n"
    );
    let run_key = sha256_hex(&key_text);
    let text = format!(
        "holbuild-run-spec-v1\nholbuild-version=0.15.60\nholbuild-runtime={runtime}\n\
         toolchain git=https://github.com/HOL-Theorem-Prover/HOL.git rev={} kernel=stdknl\n\
         run-key={run_key}\ncontext HOL:boolTheory\nscript {source} 11\noutput result\nrun-text\n{key_text}",
        "a".repeat(40),
    );
    let spec: ActionSpec = text.parse().unwrap();
    assert_eq!(spec.identity, SpecIdentity::Run { run_key });
    assert_eq!(spec.key_text, key_text);
    assert_eq!(spec.to_string(), text);
    assert_eq!(spec.sha256(), sha256_hex(&text));
    assert_eq!(SpecHead::parse(&text).unwrap().version, spec.version);
}

#[test]
fn batches_round_trip_and_reject_dependency_cycles() {
    let first = BatchAction::new(
        sha256_hex("first"),
        sha256_hex("spec 1"),
        "p:ATheory".to_owned(),
    );
    let second = BatchAction::new(
        sha256_hex("second"),
        sha256_hex("spec 2"),
        "p:BTheory".to_owned(),
    );
    let edge = BatchEdge {
        input_key: second.input_key.clone(),
        parent: first.input_key.clone(),
    };
    let back = BatchEdge {
        input_key: first.input_key.clone(),
        parent: second.input_key.clone(),
    };
    let mut batch = BatchSubmission {
        actions: vec![first, second],
        edges: vec![edge],
        inline: vec![],
    };
    assert_eq!(batch.to_string().parse::<BatchSubmission>().unwrap(), batch);
    batch.edges.push(back);
    assert!(
        batch
            .to_string()
            .parse::<BatchSubmission>()
            .unwrap_err()
            .contains("cycle")
    );
}

#[test]
fn result_folds_repeated_phase_counts_and_spans() {
    let spec = sha256_hex("spec");
    let key = sha256_hex("input");
    let text = format!(
        "holbuild-action-result-v1\nspec={spec}\ninput-key={key}\nstatus=built\n\
        wall-ms=400\nphase-ms=started:1000,holstart:1040,holstart:1030,holend:1200,holend:1190,\
        publishstart:1210,publishend:1250,logstart:1255,logend:1270,finished:1300,rebuilt:1,\
        holload:30,holload:60,holscript:50,holexport:10,holcompiledn:2,holcompiledn:3\n"
    );
    let result: ActionResult = text.parse().unwrap();
    assert_eq!(result.wall_ms, Some(400));
    let phases = &result.phases_ms;
    assert_eq!(phases["holstart"], 1030);
    assert_eq!(phases["holend"], 1200);
    assert_eq!(phases["holload"], 90);
    assert_eq!(phases["holcompiledn"], 5);
    assert_eq!(phases["rebuilt"], 1);
    assert_eq!(result.to_string().parse::<ActionResult>().unwrap(), result);
}

#[test]
fn result_checks_inline_logs_and_pending_dependency_publication() {
    let spec = sha256_hex("spec");
    let log = InlineBlob::new(b"failed\n".to_vec()).unwrap();
    let text = format!(
        "holbuild-action-result-v1\nspec={spec}\nstatus=failed\nfailure=proof\n\
        publication=pending\npublication-scope=deps\nlog={} 7\nlog-inline=6661696c65640a\n",
        log.sha256()
    );
    let parsed: ActionResult = text.parse().unwrap();
    assert_eq!(parsed.status, ResultStatus::Failed(ActionFailure::Proof));
    assert_eq!(parsed.publication, Publication::Dependencies);
    assert_eq!(parsed.log.unwrap().inline, Some(log));
    assert!(
        text.replace("failure=proof", "failure=memory")
            .parse::<ActionResult>()
            .is_err()
    );
    assert!(
        text.replace("6661696c65640a", "6661696c65640b")
            .parse::<ActionResult>()
            .is_err()
    );
}
