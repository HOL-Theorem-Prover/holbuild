structure HolbuildEditCheckPublication : sig
  val stage :
    {store : string, family : string, previous : string option,
     ready : unit -> unit, write : unit -> unit, publish : unit -> unit} ->
    bool -> unit
end =
struct

structure Storage = HolbuildBuildExecCheckpointStorage

fun stage {store, family, previous, ready, write, publish} =
  let
    fun release () = Storage.release_store_family store family
    fun release_previous () = Option.app (Storage.release_store_family store) previous
    val _ = Storage.lease_store_family store family
    val _ = Option.app (Storage.lease_store_family store) previous
      handle e => (release (); raise e)
    fun commit () = (ready (); write ())
    val _ = (((commit () handle e => (release_previous (); raise e)) before release_previous ())
             handle e => (release (); raise e))
  in
    fn accepted =>
      ((if accepted then publish () else ()) handle e => (release (); raise e)) before release ()
  end

end
