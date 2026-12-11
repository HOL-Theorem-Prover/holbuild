use crate::plan::{Load, Plan};

pub(crate) fn describe(plan: &Plan<'_>, keys: &[String]) {
    for (node, key) in plan.nodes.iter().zip(keys) {
        let source = node.source;
        let object = source.package.obj_dir.join(source.relative_stem());
        println!(
            "{} ({}, package {})",
            source.logical,
            source.kind.name(),
            source.package.name
        );
        println!("  source: {}", source.label());
        println!(
            "  objects: {}.ui, {}.uo",
            object.display(),
            object.display()
        );
        println!("  input_key: {key}");
        let mut local = Vec::new();
        let mut theories = Vec::new();
        let mut libraries = Vec::new();
        for load in &node.loads {
            match load {
                Load::Theory(name) => theories.push(name.as_str()),
                Load::Library(name) => libraries.push(name.as_str()),
                Load::Node(index) => local.push(plan.nodes[*index].source.logical.as_str()),
            }
        }
        show("project deps", &local);
        show("external theories", &theories);
        show("external libs", &libraries);
    }
}

fn show(label: &str, values: &[&str]) {
    if !values.is_empty() {
        println!("  {label}: {}", values.join(", "));
    }
}
