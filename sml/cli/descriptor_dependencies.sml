structure HolbuildDescriptorDependencies : sig
  val restore :
    {root : string, tc : HolbuildToolchain.t, discovery_holdir : string, dependencies : HolbuildPlanDeps.entry list,
     resolver : HolbuildTheoryCone.resolver, allow_timeout_discrepancy : bool, check : unit -> unit} ->
    HolbuildTheoryCone.snapshot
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

  type installed = {name : string, dat : string, digest : string, exact_timeout : bool}

  (* INSTALL puts a theory's files in place beside others and leaves its parents unchecked.
     FINISH checks them, in plan order. CLEAN removes what INSTALL placed. *)
  datatype step =
      Ahead of {install : unit -> unit, finish : unit -> string, clean : unit -> unit}
    | InOrder of unit -> string

  val install_width = 4

  fun restore {root, tc, discovery_holdir, dependencies, resolver = {load_stem, owner_declares, extra_output_dir},
               allow_timeout_discrepancy, check} =
    let
      val holdir = #holdir (tc : HolbuildToolchain.t)
      val cache = HolbuildCache.cache_root ()
      val path = Descriptor.resolve_path {root = root, holdir = SOME discovery_holdir}
      val parents = ref (Binarymap.mkDict String.compare)
      val signatures = ref (Binarymap.mkDict String.compare)
      val exact_timeouts = ref true
      fun missing key detail = raise Failure.ActionFailed (Failure.InputMissing ["theory " ^ key], detail)
      fun matches (name, hash) =
        case Binarymap.peek (!parents, name) of
            SOME actual => actual = hash
          | NONE => Storage.installed_parent_matches holdir (name, hash)
      fun load line =
        case String.tokens (fn c => c = #" ") line of
            ["theory", name] => name
          | ["library", name] => name
          | "object" :: _ => path (String.extract (line, size "object ", NONE))
          | _ => raise PlanDeps.Invalid "invalid dependency load"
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
      fun theory_step ({key, input_key, ...} : PlanDeps.change) source_file timeout
                      ({stem, script_loads, extra_outputs, require_trace} : PlanDeps.theory) =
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
          fun extra name =
            case List.find (fn (decl, _) => decl = name) extra_outputs of
                SOME (_, dst) => path dst
              | NONE => raise PlanDeps.Invalid "missing extra-output destination"
          fun scope () =
            if String.isPrefix (Path.concat (root, ".holbuild/obj") ^ "/") stem
            then SOME root else SOME (extra_output_dir owner)
          fun clean () =
            let val files = [stem ^ ".ui", stem ^ ".uo", script_uo, sig_path, sml_path, data_path, trace]
            in List.app Base.remove_file (files @ map Base.hfs_remapped_path files) end
          fun check_parents parents =
            if List.all (fn {thy, hash} => matches (thy, hash)) parents
            then () else missing input_key ("parent outputs changed for " ^ logical)
          fun place entry with_parents : installed =
            let
              val {sig_hash, sml_hash, trace_hash, extra_hashes, ...} = #blobs entry
              val manifest_hashes = ref []
              fun write generated =
                let
                  val ui = manifest (stem ^ ".ui") [sig_path] (SOME {path = sig_path, package_relative = NONE, loads = fn () => []})
                  val uo = manifest (stem ^ ".uo") (Cache.generated_theory_loads load_stem generated @ [sml_path])
                           (SOME {path = sml_path, package_relative = NONE, loads = fn () => []})
                  val _ = Base.write_object_manifest script_uo (map load script_loads @ [source])
                in manifest_hashes := [("ui", ui), ("uo", uo)] end
              val {sml_text, ...} =
                Cache.install_local_cache_entry cache input_key logical entry
                  {outputs = outputs, extra_output_path = extra,
                   materialize_extras = Base.materialize_extra_outputs_at root owner scope destinations,
                   verify = fn () => with_parents (Actions.read_dat_parents data_path), write_manifests = write}
              val dat = Storage.written_dat_hash data_path sml_text
              val roles = [("dat", dat), ("sig", sig_hash), ("sml", sml_hash)] @ !manifest_hashes @
                          (case trace_hash of NONE => [] | SOME hash => [("trace", hash)])
              (* The file in place can differ from the cache's. *)
              fun installed (name, hash) =
                ("extra " ^ name,
                 if HolbuildSourceIndex.takes_generated_inputs () then HolbuildHash.file_sha256 (extra name) else hash)
            in
              {name = Actions.theory_name_from_logical logical, dat = dat,
               digest = digest [] (doubled roles @ map installed extra_hashes),
               exact_timeout = Cache.cache_timeout_satisfies false requested_timeout (#proof_timeout entry)}
            end
          fun install with_parents =
            let
              val entry = Cache.checked_cache_entry allow_timeout_discrepancy
                {root = cache, input_key = input_key, subject = logical,
                 expected_extra_outputs = SOME (map #1 extra_outputs), requested_timeout = requested_timeout,
                 require_trace = require_trace}
              val _ = Base.claim_extra_outputs_at root owner owner_declares destinations
              val _ = Base.remove_file metadata
              val _ = if isSome (#trace_hash (#blobs entry)) then ()
                      else List.app Base.remove_file [trace, Base.hfs_remapped_path trace]
            in place entry with_parents handle e => (clean (); raise e) end
          fun record ({name, dat, digest, exact_timeout} : installed) =
            (if size dat = 40 andalso CharVector.all Char.isHexDigit dat andalso
                getOpt (Binarymap.peek (!parents, name), dat) = dat then ()
             else missing input_key ("invalid or conflicting parent digest for " ^ logical);
             parents := Binarymap.insert (!parents, name, dat);
             exact_timeouts := (!exact_timeouts andalso exact_timeout);
             digest)
          val has_extra_outputs = not (null destinations) orelse
            (not (null (Base.recorded_extra_outputs_at root owner)) handle Base.Error _ => true)
        in
          if has_extra_outputs then
            InOrder (fn () =>
              let val installed = install check_parents
              in record installed handle e => (clean (); raise e) end)
          else
            let
              val placed = ref NONE
              fun install_ahead () =
                let
                  val unchecked = ref []
                  val installed = install (fn found => unchecked := found)
                in placed := SOME (!unchecked, installed) end
              fun finish () =
                let val (unchecked, installed) = valOf (!placed)
                in check_parents unchecked; record installed end
            in
              Ahead {install = install_ahead, finish = finish, clean = fn () => if isSome (!placed) then clean () else ()}
            end
        end
      fun entry_step ({keys, source_file, timeout, library, theory, ...} : PlanDeps.entry) =
        let
          fun checked run () =
            (check (); run ())
            handle Base.Error detail => missing (#input_key keys) detail
                 | Cache.NonportableTheorySml detail => missing (#input_key keys) detail
                 | Actions.DatParentHeaderError detail => missing (#input_key keys) detail
        in
          case (library, theory, timeout) of
              (SOME library, NONE, NONE) => InOrder (checked (fn () => library_digest keys library))
            | (NONE, SOME theory, SOME timeout) =>
                (case theory_step keys source_file timeout theory of
                     Ahead {install, finish, clean} =>
                       Ahead {install = checked install, finish = checked finish, clean = clean}
                   | InOrder run => InOrder (checked run))
            | _ => raise PlanDeps.Invalid "invalid dependency recipe"
        end
      val steps = map entry_step dependencies
      val ahead = List.mapPartial (fn Ahead step => SOME step | InOrder _ => NONE) steps
      fun finish (Ahead {finish, ...}) = finish ()
        | finish (InOrder run) = run ()
      val digests =
        (Proof.parallel_all install_width (fn {install, ...} => install ()) ahead;
         ListPair.map (fn (entry : PlanDeps.entry, step) => (#key (#keys entry), finish step)) (dependencies, steps))
        handle e => (List.app (fn {clean, ...} => clean ()) ahead; raise e)
      val deps_output_key = valOf (Proof.deps_output_key_for #1 digests (SOME o #2))
    in
      {deps_output_key = deps_output_key, parents = Binarymap.listItems (!parents), exact_timeouts = !exact_timeouts}
    end
end
