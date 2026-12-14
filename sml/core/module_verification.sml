structure HolbuildModuleVerification : sig
  val inspect_with_stamp:
   {read_id: string -> string option, read_sha256: string -> string, store: string} ->
     string -> (HolbuildStatCache.ident * {id: string option, sha256: string}) option
  val read_id: string -> string option
  val read_uncached: (string -> 'a) -> string -> {id: string option, sha256: 'a} option
end =
struct

local
  structure Stat = HolbuildStatCache
  structure Path = OS.Path
  structure FS = OS.FileSys
  structure PosixFS = Posix.FileSys

  (* Version 4 ModuleHeader in Poly/ML's savestate.cpp. Other headers
     have no ID holbuild knows how to check. *)
  val header_prefix = "POLYMODU\004\000\000\000\104\000\000\000"

  fun stat_regular path =
    let val st = PosixFS.lstat path
    in if PosixFS.ST.isReg st then SOME (Stat.ident_of_stat st) else NONE end
    handle OS.SysErr _ => NONE | Overflow => NONE

  fun id_text NONE = "-"
    | id_text (SOME id) = String.toString id

  fun parse_id "-" = SOME NONE
    | parse_id text =
        (case String.fromString text of
             SOME id => if size id = 8 andalso id_text (SOME id) = text then SOME (SOME id) else NONE
           | NONE => NONE)

  fun load record stamp =
    let val text = HolbuildFileUtil.read_text record
        val prefix = Stat.ident_text stamp ^ "\t"
    in
      if not (String.isPrefix prefix text) then NONE
      else case String.fields (fn c => c = #"\t") (String.extract (text, size prefix, NONE)) of
          [sha256, id] =>
            if HolbuildHash.valid_sha256 sha256
            then Option.map (fn value => {sha256 = sha256, id = value}) (parse_id id)
            else NONE
        | _ => NONE
    end
    handle IO.Io _ => NONE | OS.SysErr _ => NONE

  fun save directory record stamp {sha256, id} =
    (* Never recreate the module store if cache eviction removed it. *)
    ((FS.mkDir directory
      handle e as OS.SysErr (_, SOME code) => if code = Posix.Error.exist then () else raise e);
     HolbuildFileUtil.write_text_atomic record (Stat.ident_text stamp ^ "\t" ^ sha256 ^ "\t" ^ id_text id))
    handle IO.Io _ => () | OS.SysErr _ => ()
in
  (* Read the ID from the same header the saved state's loader checks. *)
  fun read_id path =
    let
      val input = BinIO.openIn path
      val header = (BinIO.inputN (input, 44) handle e => (BinIO.closeIn input; raise e))
      val _ = BinIO.closeIn input
      val text = Byte.bytesToString header
    in
      if size text = 44 andalso String.isPrefix header_prefix text
      then SOME (String.substring (text, 36, 8))
      else NONE
    end

  (* An independent read for a private verification link. *)
  fun read_uncached sha256 path =
    case stat_regular path of
        NONE => NONE
      | SOME _ => SOME {id = read_id path, sha256 = sha256 path}

  (* Checks a store's regular module file, given its basename. Each record
     is independent so workers verifying disjoint modules never overwrite
     one another. Only a stable, non-racy observation is reusable. *)
  fun inspect_with_stamp {store, read_id, read_sha256} =
    let
      val directory = Path.concat (store, ".verified-modules-v2")
      val started = Time.toNanoseconds (Time.now ())
      fun observe file =
        let val path = Path.concat (store, file)
            val record = Path.concat (directory, file ^ ".stamp")
        in
          case stat_regular path of
              NONE => NONE
            | SOME before_read =>
                let
                  val racy = Stat.racy_at started before_read
                  fun read () =
                    let
                      val value = {id = read_id path, sha256 = read_sha256 path}
                    in
                      case stat_regular path of
                          SOME after_read =>
                            if Stat.same_ident (before_read, after_read) then
                              (if racy then () else save directory record after_read value;
                               SOME (after_read, value))
                            else NONE
                        | NONE => NONE
                    end
                in
                  if racy then read ()
                  else case load record before_read of SOME value => SOME (before_read, value) | NONE => read ()
                end
        end
        handle IO.Io _ => NONE | OS.SysErr _ => NONE
    in
      observe
    end

end

end
