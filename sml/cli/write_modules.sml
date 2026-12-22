structure HolbuildCliWriteModules : sig
  val run : bool ref -> string option -> int option -> string list -> unit
end =
struct

structure Base = HolbuildBuildExecBase
structure Modules = HolbuildBuildExecWorkerModules
structure Options = HolbuildCliOptions
structure Status = HolbuildStatus
structure Wire = HolbuildMachineOutput

fun required flag value =
  case value of SOME x => x | NONE => raise Options.Error ("write-modules requires " ^ flag)

fun run interrupted holdir maxheap args =
  let
    val _ = HolbuildOffline.enable ()
    val (event_fd, args) =
      Options.split_value "--event-fd" "--event-fd requires N" (SOME o Wire.parse_fd "--event-fd") NONE args
    val event_fd = required "--event-fd" event_fd
    val _ = Wire.output_fd "--event-fd" event_fd
    val (list, args) = Options.split_value "--list" "--list requires a file" SOME NONE args
    val list = required "--list" list
    val _ = case List.filter (fn arg => arg <> "--trknl") args of
                [] => () | arg :: _ => raise Options.Error ("unexpected write-modules argument: " ^ arg)
    val holdir = required "--holdir" holdir
    fun check () = if !interrupted then raise Thread.Interrupt else ()
    val kernel_variant = HolbuildCliProjectContext.command_kernel args
    fun written () =
      let val {physical, ...} = HolbuildHolSharedCache.require_ready_holdir check holdir
      in
        Modules.write_listed_modules list (OS.FileSys.getDir ())
          {holdir = physical, maxheap = maxheap, kernel_variant = kernel_variant}
      end
  in
    Wire.with_events event_fd (fn emit =>
      let
        fun row (key, path) =
          Wire.object [Status.json_string_field "key" key, Status.json_string_field "path" path]
        (* Modules only speed up later loads, and the toolchain or the run's files may be gone by now. *)
        val modules = written ()
          handle Thread.Interrupt => raise Thread.Interrupt
               | e => (Base.warn ("theory modules not written: " ^ General.exnMessage e); [])
      in
        emit (Wire.object [Status.json_string_field "type" "modules_written",
                           Wire.field "modules" (Wire.array (map row modules))])
      end)
  end
  handle Options.Error msg => HolbuildCliRunTheory.reject msg

end
