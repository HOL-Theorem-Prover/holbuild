structure HolbuildDescriptorDependencies : sig
  exception InputsChanged of string
  val track_inputs : Time.time ->
    {hash : string -> string,
     expand : (unit -> (string * string) list) -> (string * string) list,
     check : unit -> unit}
  val prepare :
    {root : string, tc : HolbuildToolchain.t, discovery_holdir : string,
     resolver : HolbuildTheoryCone.resolver, allow_timeout_discrepancy : bool, check : unit -> unit} ->
    {install : HolbuildPlanDeps.entry -> unit,
     parents_match : (string * string) list -> bool,
     snapshot : HolbuildPlanDeps.entry list -> HolbuildTheoryCone.snapshot}
end =
struct
  structure Base = HolbuildBuildExecBase
  structure Cache = HolbuildBuildExecTheoryCache
  structure Actions = HolbuildBuildExecTheoryActions
  structure Proof = HolbuildBuildExecProofSetup
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Failure = HolbuildBuildExecWorkerInputs
  structure Descriptor = HolbuildTheoryDescriptor
  structure PlanDeps = HolbuildPlanDeps
  structure Path = OS.Path
  structure Stat = HolbuildStatCache

  exception InputsChanged of string

  fun track_inputs started =
    let
      val started_ns = Time.toNanoseconds started
      val files = ref (Binarymap.mkDict String.compare)
      val expansions = ref []
      val failure = ref NONE
      fun changed detail = (failure := SOME detail; raise InputsChanged detail)
      fun check_failure () = Option.app (fn detail => raise InputsChanged detail) (!failure)
      fun read path =
        let val (st, digest) = HolbuildFileUtil.hash_regular_with_stat path
        in (Stat.ident_of_stat st, digest) end
      fun hash path =
        case Binarymap.peek (!files, path) of
            SOME (_, digest) => digest
          | NONE =>
              let val result as (_, digest) = read path
              in files := Binarymap.insert (!files, path, result); digest end
      fun sorted_paths files =
        HolbuildBuildPlan.sort_strings (map (fn (rel, path) => rel ^ "\000" ^ path) files)
      fun expand f =
        let val observed = f ()
        in expansions := (f, sorted_paths observed) :: !expansions; observed end
      fun matches path ident =
        case Stat.regular_ident path of SOME current => Stat.same_ident (ident, current) | NONE => false
      fun verify_file (path, (ident, expected)) =
        let
          fun invalid () = changed ("declared source or input changed: " ^ path)
          val _ = if matches path ident then () else invalid ()
        in
          if Stat.racy_at started_ns ident then
            let
              val (opened, digest) = read path
                handle IO.Io _ => invalid () | OS.SysErr _ => invalid ()
            in
              if digest = expected andalso Stat.same_ident (opened, ident) andalso matches path ident
              then () else invalid ()
            end
          else ()
        end
      fun verify_expansion (expand, expected) =
        let val actual = expand ()
              handle HolbuildBuildPlan.Error detail => changed detail
                   | HolbuildProject.Error detail => changed detail
                   | IO.Io _ => changed "library extra inputs are unavailable"
                   | OS.SysErr _ => changed "library extra inputs are unavailable"
        in if sorted_paths actual = expected then () else changed "library extra inputs changed" end
      fun check () =
        (check_failure ();
         List.app verify_expansion (!expansions);
         Binarymap.app verify_file (!files))
    in {hash = hash, expand = expand, check = check} end

  fun prepare {root, tc, discovery_holdir, resolver = {load_stem, owner_declares, extra_output_dir},
               allow_timeout_discrepancy, check} =
    let
      val holdir = #holdir (tc : HolbuildToolchain.t)
      val cache = HolbuildCache.cache_root ()
      val path = Descriptor.resolve_path {root = root, holdir = SOME discovery_holdir}
      val parents = ref (Binarymap.mkDict String.compare)
      val signatures = ref (Binarymap.mkDict String.compare)
      val exact_timeouts = ref true
      val digests = ref (Binarymap.mkDict String.compare)
      fun missing key detail = raise Failure.ActionFailed (Failure.InputMissing ["theory " ^ key], detail)
      fun matches (name, hash) =
        case Binarymap.peek (!parents, name) of
            SOME actual => actual = hash
          | NONE => Storage.installed_parent_matches holdir (name, hash)
      fun load line =
        case PlanDeps.decode_load line of Base.LoadObject stem => path stem
                                 | load => Base.load_name load
      fun text_hash owner lines = Base.load_manifest_hash root owner (Base.manifest_text lines)
      fun manifest file lines owner =
        (Base.write_object_manifest file lines; text_hash owner lines)
      fun doubled roles = roles @ map (fn (role, hash) => ("remapped " ^ role, hash)) roles
      fun digest head roles = Proof.output_digest (head @ map (fn (role, hash) => role ^ " " ^ hash) roles)
      fun library_digest keys ({stem, relative_path, source_file, ordered_loads, has_sig_companion, sig_ui, ...} : PlanDeps.library) =
        let
          val stem = path stem
          val source = path source_file
          val loads = map load ordered_loads
          val signature_only = Base.has_suffix ".sig" source_file
          val owner = SOME {path = source, package_relative = SOME relative_path, loads = fn () => loads}
          val hash = manifest (stem ^ (if signature_only then ".ui" else ".uo")) (loads @ [source]) owner
          val hashes =
            if signature_only then
              (signatures := Binarymap.insert (!signatures, stem ^ ".ui", hash); [hash])
            else
              let
                val ui =
                  if has_sig_companion then
                    (case Binarymap.peek (!signatures, path sig_ui) of
                         SOME hash => hash | NONE => raise PlanDeps.Invalid "signature was not restored before its implementation")
                  else manifest (stem ^ ".ui") [] NONE
              in [ui, hash] end
          val roles = map (fn hash => ("object", hash)) hashes
        in digest ["self " ^ #self_input_key (keys : PlanDeps.change)] (doubled roles) end
      fun theory_digest ({key, input_key, ...} : PlanDeps.change) source_file timeout
                        ({stem, script_loads, extra_outputs, require_trace, ...} : PlanDeps.theory) =
        let
          val (package, relative_path, logical) =
            case String.fields (fn c => c = #"\000") key of
                [package, relative_path, logical] => (package, relative_path, logical)
              | _ => raise PlanDeps.Invalid "invalid theory dependency key"
          val stem = path stem
          val source = path source_file
          val metadata = Base.build_metadata_path_at root {package = package, source = relative_path}
          val owner = Base.ExtraOutputOwner {package = package, source = relative_path, logical = logical}
          val destinations = map (path o #2) extra_outputs
          val outputs = {sig_path = stem ^ ".sig", sml_path = stem ^ ".sml", data_path = stem ^ ".dat"}
          val {sig_path, sml_path, data_path} = outputs
          val trace = stem ^ ".tr.gz"
          val script_uo = Path.concat (Path.dir stem, Path.base (Path.file source) ^ ".uo")
          val requested_timeout = case Cache.parse_timeout_text timeout of
              SOME value => value | NONE => raise PlanDeps.Invalid "invalid dependency timeout"
          val entry = Cache.checked_cache_entry allow_timeout_discrepancy
            {root = cache, input_key = input_key, subject = logical,
             expected_extra_outputs = SOME (map #1 extra_outputs), requested_timeout = requested_timeout,
             require_trace = require_trace}
          val {sig_hash, sml_hash, trace_hash, extra_hashes, ...} = #blobs entry
          val _ = Base.claim_extra_outputs_at root owner owner_declares destinations
          val _ = Base.remove_file metadata
          val _ = if isSome trace_hash then () else List.app Base.remove_file [trace, Base.hfs_remapped_path trace]
          fun extra name =
            case List.find (fn (decl, _) => decl = name) extra_outputs of
                SOME (_, dst) => path dst
              | NONE => raise PlanDeps.Invalid "missing extra-output destination"
          fun scope () =
            if String.isPrefix (Path.concat (root, ".holbuild/obj") ^ "/") stem
            then SOME root else SOME (extra_output_dir owner)
          val manifest_hashes = ref []
          fun write generated =
            let
              val ui = manifest (stem ^ ".ui") [sig_path] (SOME {path = sig_path, package_relative = NONE, loads = fn () => []})
              val uo = manifest (stem ^ ".uo") (Cache.generated_theory_loads load_stem generated @ [sml_path])
                       (SOME {path = sml_path, package_relative = NONE, loads = fn () => []})
              val _ = Base.write_object_manifest script_uo (map load script_loads @ [source])
            in manifest_hashes := [("ui", ui), ("uo", uo)] end
          fun verify () =
            if List.all (fn {thy, hash} => matches (thy, hash)) (Actions.read_dat_parents data_path)
            then () else missing input_key ("parent outputs changed for " ^ logical)
          fun install () =
            Cache.install_local_cache_entry cache input_key logical entry
              {outputs = outputs, extra_output_path = extra,
               materialize_extras = Base.materialize_extra_outputs_at root owner scope destinations,
               verify = verify, write_manifests = write}
          fun clean () =
            let val files = [stem ^ ".ui", stem ^ ".uo", script_uo, sig_path, sml_path, data_path, trace]
            in List.app Base.remove_file (files @ map Base.hfs_remapped_path files) end
          fun restore () =
            let
              val {sml_text, ...} = install ()
              val dat = Storage.written_dat_hash data_path sml_text
              val name = Actions.theory_name_from_logical logical
              val _ = if size dat = 40 andalso CharVector.all Char.isHexDigit dat andalso
                           getOpt (Binarymap.peek (!parents, name), dat) = dat then ()
                      else missing input_key ("invalid or conflicting parent digest for " ^ logical)
              val _ = parents := Binarymap.insert (!parents, name, dat)
              val _ = exact_timeouts := (!exact_timeouts andalso Cache.cache_timeout_satisfies false requested_timeout (#proof_timeout entry))
              val roles = [("dat", dat), ("sig", sig_hash), ("sml", sml_hash)] @ !manifest_hashes @
                          (case trace_hash of NONE => [] | SOME hash => [("trace", hash)])
              (* The file in place can differ from the cache's. *)
              fun installed (name, hash) =
                ("extra " ^ name,
                 if HolbuildSourceIndex.takes_generated_inputs () then HolbuildHash.file_sha256 (extra name) else hash)
            in digest [] (doubled roles @ map installed extra_hashes) end
        in restore () handle e => (clean (); raise e) end
      fun restore_entry ({keys, source_file, timeout, library, theory, ...} : PlanDeps.entry) =
        (check ();
         (case (library, theory, timeout) of
              (SOME library, NONE, NONE) => library_digest keys library
            | (NONE, SOME theory, SOME timeout) => theory_digest keys source_file timeout theory
            | _ => raise PlanDeps.Invalid "invalid dependency recipe")
         handle Base.Error detail => missing (#input_key keys) detail
              | Cache.NonportableTheorySml detail => missing (#input_key keys) detail
              | Actions.DatParentHeaderError detail => missing (#input_key keys) detail)
      fun key (entry : PlanDeps.entry) = #key (#keys entry)
      fun install entry =
        let val digest = restore_entry entry
        in digests := Binarymap.insert (!digests, key entry, digest) end
      fun snapshot dependencies =
        let
          val deps_output_key = valOf (Proof.deps_output_key_for key dependencies
            (fn entry => Binarymap.peek (!digests, key entry)))
        in {deps_output_key = deps_output_key, parents = Binarymap.listItems (!parents), exact_timeouts = !exact_timeouts} end
    in {install = install, parents_match = List.all matches, snapshot = snapshot} end
end
