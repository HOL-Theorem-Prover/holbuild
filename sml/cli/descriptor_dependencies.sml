structure HolbuildDescriptorDependencies : sig
  val restore : {roots : HolbuildTheorySources.roots,
                 nodes : HolbuildPlanDeps.node list, resolver : HolbuildTheoryCone.resolver,
                 ordered_loads : HolbuildPlanDeps.node -> HolbuildBuildExecBase.theory_load list,
                 allow_timeout_discrepancy : bool, check : unit -> unit} ->
    {output_key : string, parents : (string * string) list,
     parents_match : (string * string) list -> bool, exact_timeouts : bool, confirm : unit -> unit}
end =
struct
  structure Base = HolbuildBuildExecBase
  structure Cache = HolbuildBuildExecTheoryCache
  structure Actions = HolbuildBuildExecTheoryActions
  structure Proof = HolbuildBuildExecProofSetup
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Failure = HolbuildBuildExecWorkerInputs
  structure Sources = HolbuildTheorySources
  structure Table = HolbuildPlanDeps
  structure Cone = HolbuildTheoryCone
  structure Path = OS.Path
  structure Stat = HolbuildStatCache

  fun restore {roots as {root, holdir}, nodes, ordered_loads,
               resolver = {load_stem, owner_declares, extra_output_dir} : Cone.resolver,
               allow_timeout_discrepancy, check} =
    let
      val cache = HolbuildCache.cache_root ()
      val path = Sources.resolve roots
      val restored = ref (Binarymap.mkDict String.compare)
      val exact_timeouts = ref true
      val verified_inputs = ref []
      val verified_manifests = ref []
      fun missing key detail = raise Failure.ActionFailed (Failure.InputMissing ["theory " ^ key], detail)
      fun parent_matches (name, hash) =
        case Binarymap.peek (!restored, name) of
            SOME (_, actual) => actual = hash
          | NONE => Storage.installed_parent_matches holdir (name, hash)
      fun verify key logical data =
        if List.all (fn {thy, hash} => parent_matches (thy, hash)) (Actions.read_dat_parents data) then ()
        else missing key ("parent outputs changed for " ^ logical)
      fun load (Base.LoadObject stem) = path stem
        | load entry = Base.load_name entry
      fun loads node () = map load (ordered_loads node)
      fun theory_paths stem =
        let val stem = path stem
        in {sig_path = stem ^ ".sig", sml_path = stem ^ ".sml", data_path = stem ^ ".dat"} end
      fun scoped (owner, outputs, stem) =
        Base.materialize_extra_outputs_at root owner (Cone.extra_scope root extra_output_dir owner stem) outputs
      fun library_inputs ({keys, logical, source_file, library_inputs, kind, ...} : Table.node) =
        case kind of
            Table.Theory _ => []
          | Table.Library _ =>
              (case #source_sha256 keys of
                   NONE => raise Table.Invalid "missing library source digest"
                 | SOME hash => map (fn (file, digest) => (#input_key keys, logical, path file, digest))
                                  ((source_file, hash) :: library_inputs))
      fun verify_source (key, logical, file, expected) =
        let
          val started = Time.toNanoseconds (Time.now ())
          val stamp = Option.mapPartial (Option.filter (not o Stat.racy_at started)) (Stat.regular_ident file)
          val actual = HolbuildFileUtil.hash_regular file
              handle IO.Io _ => missing key ("library input is unavailable: " ^ logical)
        in
          if actual = expected then (file, stamp)
          else missing key ("library input changed since planning: " ^ logical)
        end
      fun same (file, SOME before_read) =
            (case Stat.regular_ident file of SOME now => Stat.same_ident (before_read, now) | NONE => false)
        | same (_, NONE) = false
      fun write_library_manifest file lines =
        let
          val expected = Base.manifest_text lines
          val _ = Base.write_object_manifest file lines
          val started = Time.toNanoseconds (Time.now ())
          fun record name =
            let
              val stamp = Option.mapPartial (Option.filter (not o Stat.racy_at started)) (Stat.regular_ident name)
            in verified_manifests := ((name, stamp), expected) :: !verified_manifests end
        in
          record file;
          record (Base.hfs_remapped_path file)
        end
      fun verify_library_manifest (stamp as (file, _), expected) =
        if same stamp then ()
        else if (HolbuildFileUtil.read_regular_text file = expected handle IO.Io _ => false) then ()
        else raise Cone.Invalid "library load manifest changed during descriptor execution"
      fun install (node as {keys, package, relative_path, logical, source_file, stem, kind, extra_outputs, ...} : Table.node) =
        let
          val key = #input_key keys
          val source = path source_file
          val manifest = path stem
          val metadata = Base.build_metadata_path_at root {package = package, source = relative_path}
          fun run () =
            case kind of
                Table.Library {signature_only, sig_ui} =>
                  (List.app (fn input => verified_inputs := (input, verify_source input) :: !verified_inputs)
                     (library_inputs node);
                   write_library_manifest (manifest ^ (if signature_only then ".ui" else ".uo"))
                     (loads node () @ [source]);
                   if signature_only orelse isSome sig_ui then () else write_library_manifest (manifest ^ ".ui") [])
              | Table.Theory {timeout, require_trace, cache_only} =>
                  let
                    val _ = if cache_only then missing key ("dependency cannot be restored: " ^ logical) else ()
                    val owner = Base.ExtraOutputOwner {package = package, source = relative_path, logical = logical}
                    val destinations = map (path o #2) extra_outputs
                    fun output name =
                      case List.find (fn (declaration, _) => name = declaration) extra_outputs of
                          SOME (_, destination) => path destination
                        | NONE => raise Table.Invalid "missing extra-output destination"
                    val outputs as {sig_path, sml_path, data_path} = theory_paths stem
                    val script_manifest = Path.concat (Path.dir manifest, Path.base (Path.file source) ^ ".uo")
                    val ui = manifest ^ ".ui"
                    val uo = manifest ^ ".uo"
                    val trace = manifest ^ ".tr.gz"
                    fun clean () =
                      let val files = [ui, uo, script_manifest, sig_path, sml_path, data_path, trace]
                      in List.app Base.remove_file (files @ map Base.hfs_remapped_path files) end
                    val entry =
                      Cache.checked_cache_entry allow_timeout_discrepancy
                        {root = cache, input_key = key, subject = logical,
                         expected_extra_outputs = SOME (map #1 extra_outputs), requested_timeout = timeout,
                         require_trace = require_trace}
                    val exact = Cache.cache_timeout_satisfies false timeout (#proof_timeout entry)
                    val _ = Base.claim_extra_outputs_at root owner owner_declares destinations
                    val _ = Base.remove_file metadata
                    val _ = if isSome (#trace_hash (#blobs entry)) then ()
                            else List.app Base.remove_file [trace, Base.hfs_remapped_path trace]
                    fun write generated =
                      (Base.write_object_manifest ui [sig_path];
                       Base.write_object_manifest uo (Cache.generated_theory_loads load_stem generated @ [sml_path]);
                       Base.write_object_manifest script_manifest (loads node () @ [source]))
                    val {sml_text, ...} = Cache.install_local_cache_entry cache key logical entry
                      {outputs = outputs, extra_output_path = output, materialize_extras = scoped (owner, destinations, stem),
                       verify = fn () => verify key logical data_path, write_manifests = write}
                      handle e => (clean (); raise e)
                    val digest = Storage.written_dat_hash data_path sml_text
                    val parent = Actions.theory_name_from_logical logical
                  in
                    restored := Binarymap.insert (!restored, parent, (data_path, digest));
                    exact_timeouts := (!exact_timeouts andalso exact)
                  end
        in
          check ();
          HolbuildFileLock.with_exclusive_path_wait_checked check {path = metadata ^ ".run.lock"} run
          handle Base.Error detail => missing key detail
               | Cache.NonportableTheorySml detail => missing key detail
               | Actions.DatParentHeaderError detail => missing key detail
        end
      val _ = List.app install nodes
      fun signature_entry (node : Table.node, dict) =
        case #kind node of
            Table.Library {signature_only = true, ...} =>
              Binarymap.insert (dict, #stem node ^ ".ui", node)
          | _ => dict
      val signatures = List.foldl signature_entry (Binarymap.mkDict String.compare) nodes
      fun parts (node as {keys, relative_path, source_file, stem, kind, extra_outputs, ...} : Table.node) =
        let
          val absolute = path stem
          val extras = map (fn (name, target) => (name, path target)) extra_outputs
        in
          case kind of
              Table.Theory _ =>
                let val {data_path, sig_path, sml_path} = theory_paths stem
                in Proof.theory_output_parts Storage.file_exists
                     {data_path = data_path, sig_path = sig_path, sml_path = sml_path,
                      theory_ui = absolute ^ ".ui", theory_uo = absolute ^ ".uo"} extras end
            | Table.Library {signature_only, sig_ui} =>
                let
                  val ui = absolute ^ ".ui"
                  val objects = if signature_only then [ui] else [ui, absolute ^ ".uo"]
                  fun signature_loads () =
                    if signature_only then loads node ()
                    else case Option.mapPartial (fn ui => Binarymap.peek (signatures, ui)) sig_ui of
                             SOME sig_node => loads sig_node ()
                           | NONE => []
                in
                  Proof.library_output_parts
                    {source = path source_file, relative = relative_path, loads = loads node,
                     signature_loads = signature_loads, objects = objects, self_input_key = #self_input_key keys} extras
                end
        end
      fun node_key (node : Table.node) = #node_key (#keys node)
      fun stamps node = map (fn (_, file, _) => (file, Stat.regular_ident file)) (#2 (parts node))
      val outputs = map (fn node => (node, stamps node)) nodes
      val digests = Proof.installed_output_digests root parts nodes
      val by_key = List.foldl (fn ((node, digest), dict) => Binarymap.insert (dict, node_key node, digest))
        (Binarymap.mkDict String.compare) digests
      fun confirm () =
        let
          val changed = List.mapPartial (fn (node, files) => if List.all same files then NONE else SOME node) outputs
          val actual = Proof.installed_output_digests root parts changed
          val _ = if length actual = length changed andalso
                     List.all (fn (node, digest) => Binarymap.peek (by_key, node_key node) = SOME digest) actual
                  then () else raise Cone.Invalid "dependency files changed during descriptor execution"
        in
          List.app verify_library_manifest (!verified_manifests);
          List.app (fn (input, stamp) => if same stamp then () else ignore (verify_source input)) (!verified_inputs)
        end
      val output_key =
        case Proof.deps_output_key_for node_key nodes (fn node => Binarymap.peek (by_key, node_key node)) of
            SOME key => key
          | NONE => raise Cone.Invalid "cannot verify dependency outputs"
      val _ = confirm ()
      val parents = map (fn (name, (_, hash)) => (name, hash)) (Binarymap.listItems (!restored))
      fun parents_match parents = List.all parent_matches parents
    in
      {output_key = output_key, parents = parents, parents_match = parents_match,
       exact_timeouts = !exact_timeouts, confirm = confirm}
    end
end
