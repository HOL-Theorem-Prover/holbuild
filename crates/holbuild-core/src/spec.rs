use crate::hash::sha256_hex;

/// How holbuild may reuse an action's result, from the project's `[actions]`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct ActionPolicy {
    pub cache: bool,
    pub always_reexecute: bool,
}

impl ActionPolicy {
    /// The policy of a source no `[actions]` entry names.
    pub const DEFAULT: Self = Self {
        cache: true,
        always_reexecute: false,
    };

    /// The policy's lines in action texts and key records.
    #[must_use]
    pub fn lines(self) -> [String; 2] {
        [
            format!("cache={}", self.cache),
            format!("always_reexecute={}", self.always_reexecute),
        ]
    }
}

/// What an action loads before its source, named in its input key.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum ActionDep {
    /// A theory HOL provides, named but not hashed.
    HolTheory(String),
    /// A library HOL provides, named but not hashed.
    HolLibrary(String),
    /// A source of the build, by its own input key.
    Source {
        package: String,
        logical: String,
        key: String,
    },
}

impl ActionDep {
    fn line(&self) -> String {
        match self {
            Self::HolTheory(name) => format!("dep=HOL:{name}"),
            Self::HolLibrary(name) => format!("dep=HOLLIB:{name}"),
            Self::Source {
                package,
                logical,
                key,
            } => format!("dep={package}:{logical}@{key}"),
        }
    }
}

/// Everything an action's input key covers.
pub struct ActionText<'a> {
    pub toolchain: &'a str,
    pub kind: &'a str,
    pub package: &'a str,
    pub logical: &'a str,
    pub source: &'a str,
    pub source_sha256: &'a str,
    pub policy: ActionPolicy,
    /// Build-wide configuration lines, the same for every action.
    pub config: &'a [&'a str],
    /// In load order: a change of order changes the key.
    pub deps: &'a [ActionDep],
}

impl ActionText<'_> {
    #[must_use]
    pub fn render(&self) -> String {
        let mut lines = vec![
            "holbuild-action-v1".to_owned(),
            format!("toolchain={}", self.toolchain),
            format!("kind={}", self.kind),
            format!("package={}", self.package),
            format!("logical={}", self.logical),
            format!("source={}", self.source),
            format!("source-sha256={}", self.source_sha256),
        ];
        lines.extend(self.policy.lines());
        lines.extend(self.config.iter().map(|line| (*line).to_owned()));
        lines.extend(self.deps.iter().map(ActionDep::line));
        lines.push(String::new());
        lines.join("\n")
    }

    #[must_use]
    pub fn key(&self) -> String {
        sha256_hex(self.render())
    }
}

#[cfg(test)]
mod tests {
    use super::{ActionDep, ActionPolicy, ActionText};

    #[test]
    fn text_lists_fields_policy_config_then_deps_in_the_given_order() {
        let deps = [
            ActionDep::HolTheory("listTheory".to_owned()),
            ActionDep::HolLibrary("bossLib".to_owned()),
            ActionDep::Source {
                package: "p".to_owned(),
                logical: "B".to_owned(),
                key: "k".to_owned(),
            },
        ];
        let text = ActionText {
            toolchain: "t",
            kind: "sml",
            package: "p",
            logical: "A",
            source: "src/A.sml",
            source_sha256: "h",
            policy: ActionPolicy::DEFAULT,
            config: &["theory_manifest_version=5"],
            deps: &deps,
        };
        assert_eq!(
            text.render(),
            "holbuild-action-v1\ntoolchain=t\nkind=sml\npackage=p\nlogical=A\nsource=src/A.sml\n\
             source-sha256=h\ncache=true\nalways_reexecute=false\ntheory_manifest_version=5\n\
             dep=HOL:listTheory\ndep=HOLLIB:bossLib\ndep=p:B@k\n"
        );
    }
}
