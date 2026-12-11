use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use holbuild_core::sha256_hex;

use crate::prelude::{if_structure_has, sml_path};

pub(crate) struct ModuleStore {
    path: PathBuf,
}

impl ModuleStore {
    pub(crate) fn new(cache: &Path, holdir: &Path, toolchain_key: &str) -> Self {
        let id = sha256_hex(format!("{}\n{toolchain_key}", holdir.display()));
        Self {
            path: cache.join("theory-modules").join(format!("v5-{id}")),
        }
    }

    pub(crate) fn child_policy(&self, base: &Path) -> String {
        drop(fs::File::open(&self.path).and_then(|store| store.set_modified(SystemTime::now())));
        let configure = if_structure_has(
            "Meta",
            &["configureTheoryModuleCache"],
            &format!(
                "val _ = Meta.configureTheoryModuleCache {{directory = {}, base_state = {}}};",
                sml_path(&self.path),
                sml_path(base),
            ),
        );
        let release = if std::env::var("HOLBUILD_TEST_RELEASE_MODULE_FAILS").as_deref() == Ok("1") {
            r#"(fn _ => raise Fail "releaseModule")"#
        } else {
            "PolyML.SaveState.releaseModule"
        };
        let loader = if_structure_has(
            "TheoryModules",
            &["found", "usable", "report_refused"],
            &format!(
                r#"val _ = let
val loader = !Meta.moduleSourceLoader
fun hex id = String.concat (map (fn b => StringCvt.padLeft #"0" 2 (Word8.toString b)) (Word8Vector.foldr op:: [] id))
fun release base =
  case List.find (fn (b, _) => b = base) (!TheoryModules.found) of
      SOME (_, f as {{module = SOME m, ...}}) =>
        if TheoryModules.usable m then ()
        else (({release} (#id m)
                 handle e as Interrupt => PolyML.Exception.reraise e
                      | _ => holbuild_unreleased_modules := hex (#id m) :: !holbuild_unreleased_modules);
              TheoryModules.report_refused (#1 (#header f));
              TheoryModules.found := map (fn (b, g) =>
                if b = base then
                  (b, {{module = NONE, refused = false, header = #header f, dat_digest = #dat_digest f}})
                else (b, g)) (!TheoryModules.found))
    | _ => ()
in Meta.moduleSourceLoader := (fn use => fn file =>
  ((if OS.Path.ext file <> SOME "sig" andalso String.isSuffix "Theory.sml" file
    then release (OS.Path.base file) else ()); loader use file)) end;"#,
            ),
        );
        format!(
            "{configure}\nval holbuild_unreleased_modules = ref ([] : string list);\n{loader}\n"
        )
    }
}

#[cfg(test)]
mod tests {
    use std::{fs, path::Path, time::SystemTime};

    use holbuild_core::sha256_hex;

    use super::ModuleStore;

    #[test]
    fn exact_toolchain_and_path_partition_module_stores() {
        let directory = tempfile::tempdir().unwrap();
        let cache = directory.path();
        let holdir = Path::new("/h1");
        let store = ModuleStore::new(cache, holdir, "key1");
        let id = sha256_hex("/h1\nkey1");
        assert_eq!(
            store.path,
            cache.join("theory-modules").join(format!("v5-{id}"))
        );
        assert_ne!(
            store.path,
            ModuleStore::new(cache, Path::new("/h2"), "key1").path
        );
        assert_ne!(store.path, ModuleStore::new(cache, holdir, "key2").path);
    }

    #[test]
    fn enabled_local_children_touch_the_store_and_configure_optional_hol_support() {
        let directory = tempfile::tempdir().unwrap();
        let store = ModuleStore::new(directory.path(), Path::new("/h1"), "key");
        fs::create_dir_all(&store.path).unwrap();
        fs::File::open(&store.path)
            .unwrap()
            .set_modified(SystemTime::UNIX_EPOCH)
            .unwrap();
        let stage = directory.path().join("stage");
        let plain_policy = crate::prelude::child_policy(&stage);
        assert!(!plain_policy.contains("configureTheoryModuleCache"));
        assert_eq!(
            fs::metadata(&store.path).unwrap().modified().unwrap(),
            SystemTime::UNIX_EPOCH
        );
        let policy = store.child_policy(Path::new("/h1/bin/hol.state"));
        assert!(fs::metadata(&store.path).unwrap().modified().unwrap() > SystemTime::UNIX_EPOCH);
        assert!(policy.contains(&format!(
            r#"configureTheoryModuleCache {{directory = \"{}\", base_state = \"/h1/bin/hol.state\"}}"#,
            store.path.display(),
        )));
        assert!(policy.contains(r#"["configureTheoryModuleCache"]"#));
        assert!(!policy.contains("Meta.theoryModuleWriteLimit := 0"));
    }
}
