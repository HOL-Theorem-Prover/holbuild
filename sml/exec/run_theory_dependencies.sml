structure HolbuildRunTheoryDependencies : sig
  type t
  val resolve : {cache : string, project : HolbuildProject.t, plan : HolbuildBuildPlan.t,
                 toolchain_key : string, deps : HolbuildBuildPlan.node list,
                 input_key : HolbuildBuildPlan.node -> string,
                 policy : HolbuildBuildPlan.node -> HolbuildBuildExecProofSetup.checkpoint_policy,
                 allow_timeout_discrepancy : bool} -> t option
  val output_key : t -> string
  val parent_hashes : t -> string -> string list
  val revalidate : t -> bool
  val refresh : t -> unit
end =
struct

structure Base = HolbuildBuildExecBase
structure Proof = HolbuildBuildExecProofSetup
structure Actions = HolbuildBuildExecTheoryActions
structure Cache = HolbuildBuildExecTheoryCache
structure Storage = HolbuildBuildExecCheckpointStorage
structure Stat = HolbuildStatCache

type t = {key : string, hashes : (string, string list) Binarymap.dict,
          current : unit -> bool, touch : unit -> unit}

fun output_key ({key, ...} : t) = key
fun parent_hashes ({hashes, ...} : t) name = getOpt (Binarymap.peek (hashes, name), [])
fun revalidate ({current, ...} : t) = current ()
fun refresh ({touch, ...} : t) = touch ()

exception Unavailable

fun usable f =
  SOME (f ())
  handle Unavailable => NONE | Base.Error _ => NONE | IO.Io _ => NONE | OS.SysErr _ => NONE
       | Cache.NonportableTheorySml _ => NONE | Actions.DatParentHeaderError _ => NONE
       | Option.Option => NONE

fun resolve {cache, project, plan, toolchain_key, deps, input_key, policy, allow_timeout_discrepancy} =
  usable (fn () =>
    let
      fun require ok = if ok then () else raise Unavailable
      fun entry dep =
        if #kind (HolbuildBuildPlan.source_of dep) <> HolbuildSourceIndex.TheoryScript then NONE
        else
          let
            val _ = require (not (isSome (Base.cache_only_restriction dep)))
            val key = input_key dep
            val text = valOf (HolbuildCache.get_action cache key)
            val p = policy dep
            val {blobs, ...} = Cache.validated_cache_entry allow_timeout_discrepancy
              {input_key = key, expected_extra_outputs = SOME (Base.source_extra_output_declarations plan dep),
               requested_timeout = Proof.tactic_timeout p, require_trace = Proof.trknl_enabled p} text
          in SOME (key, text, blobs) end
      val entries = map (fn dep => (dep, entry dep)) deps
      val theories = List.mapPartial #2 entries
      fun blobs (_, _, {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes, ...}) =
        [sig_hash, sml_hash, dat_hash] @ (case trace_hash of SOME hash => [hash] | NONE => []) @ map #2 extra_hashes
      val hashes = Base.unique_strings (List.concat (map blobs theories))
      fun path hash = HolbuildCache.blob_path cache hash
      fun verified hashes = length (HolbuildCache.verified_blobs cache hashes) = length hashes
      val started = Time.toNanoseconds (Time.now ())
      val stamps = map (fn hash => (hash, valOf (Stat.regular_ident (path hash)))) hashes
      fun same (hash, stamp) =
        case Stat.regular_ident (path hash) of
            SOME now => Stat.same_ident (stamp, now)
          | NONE => false
      val _ = require (verified hashes)
      fun add ((dep, entry), (digests, dats, headers)) =
        let
          val (theory, dats, headers) =
            case entry of
                NONE => (NONE, dats, headers)
              | SOME (_, _, {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes, parents, mldeps}) =>
                  let
                    val data = path dat_hash
                    val sml = Base.read_text (path sml_hash)
                    val _ = Cache.require_portable_theory_sml (#sml_path (Base.theory_outputs dep)) sml
                    val hash = Storage.written_dat_hash data sml
                    val name = Actions.theory_name_from_logical (Base.logical_name dep)
                    val dats = Binarymap.insert (dats, name, hash :: getOpt (Binarymap.peek (dats, name), []))
                  in
                    (SOME {dat = hash, sig_hash = sig_hash, sml_hash = sml_hash, trace_hash = trace_hash,
                           extra_hashes = extra_hashes, parents = parents, mldeps = mldeps},
                     dats, Actions.read_dat_parents data :: headers)
                  end
          val digest = Proof.cache_output_digest project toolchain_key plan dep theory
        in (Binarymap.insert (digests, HolbuildBuildPlan.key dep, digest), dats, headers) end
      val (digests, dats, headers) = List.foldl add (Binarymap.mkDict String.compare, Binarymap.mkDict String.compare, []) entries
      fun matches {thy, hash} =
        List.all (fn actual => actual = hash) (getOpt (Binarymap.peek (dats, thy), []))
      val _ = require (List.all (List.all matches) headers andalso List.all same stamps)
      val key = valOf (Proof.render_deps_output_key deps
                        (fn dep => Binarymap.peek (digests, HolbuildBuildPlan.key dep)))
      fun current () =
        List.all (fn (key, text, _) => HolbuildCache.get_action cache key = SOME text) theories andalso
        verified (List.mapPartial (fn entry as (hash, stamp) =>
                    if same entry andalso not (Stat.racy_at started stamp) then NONE else SOME hash) stamps)
    in
      {key = key, hashes = dats, current = fn () => getOpt (usable current, false),
       touch = fn () => List.app (fn (key, _, _) => HolbuildCache.touch_action cache key) theories}
    end)

end
