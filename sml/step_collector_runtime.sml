(* Collects garbage between proof steps.  In a run that saves no state the heap
   can stay the same size while the theory grows.  The allocation area then
   shrinks, and a step that allocates a lot loses its time limit to minor
   collections.  A run from a restored state collects nothing, because that
  could add a second to an edit check. *)
functor HolbuildStepCollectorOf () :
sig
  val start : {restored : bool} -> unit
  (* Called with no step's clock running. *)
  val before_step : unit -> unit
end =
struct
  (* As of the latest step: LOW stays true after a collection until the area
     has grown back, so nothing collects twice for the same shortage. *)
  type seen = {largest : LargeInt.int, low : bool, full_collections : int}

  val low_bytes = LargeInt.fromInt (192 * 1024 * 1024)
  val seen_ref = ref (NONE : seen option)

  fun start {restored} =
    seen_ref := (if restored then NONE
                 else SOME {largest = LargeInt.fromInt 0, low = false, full_collections = 0})

  fun before_step () =
    case !seen_ref of
        NONE => ()
      | SOME {largest, low = was_low, full_collections} =>
          let
            val {sizeAllocation, gcFullGCs, ...} = PolyML.Statistics.getLocalStats ()
            val largest = LargeInt.max (largest, sizeAllocation)
            val low = LargeInt.< (sizeAllocation, low_bytes) andalso
                      LargeInt.< (sizeAllocation, LargeInt.div (largest, LargeInt.fromInt 2))
          in
            seen_ref := SOME {largest = largest, low = low, full_collections = gcFullGCs};
            if low andalso not was_low andalso gcFullGCs = full_collections then PolyML.fullGC () else ()
          end
end
