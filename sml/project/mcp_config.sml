structure HolbuildMcpConfig =
struct

(* The optional [mcp] table of the manifest: the ceilings of the MCP server's
   workers (holbuild mcp). They configure a tool, not a build: the table is
   not required, and it takes no part in any fingerprint (see
   HolbuildPlanRecord.fingerprint and text_without_mcp below). A request may
   ask for less than these ceilings, never for more. *)

type config = {max_workers : int, max_total_mb : int, max_heap_mb : int, max_rss_mb : int,
               max_wall_ms : int, max_cpu_ms : int, idle_minutes : int,
               cgroup_root : string option}

val keys = ["max_workers", "max_total_mb", "max_heap_mb", "max_rss_mb", "max_wall_ms",
            "max_cpu_ms", "idle_minutes", "cgroup_root"]

(* max_total_mb = 0: computed from the machine's memory, one quarter of it and
   at least 4096. *)
val defaults : config = {max_workers = 2, max_total_mb = 0, max_heap_mb = 4096,
                         max_rss_mb = 5120, max_wall_ms = 300000, max_cpu_ms = 300000,
                         idle_minutes = 10, cgroup_root = NONE}

fun error msg = raise HolbuildManifestUtil.Error ("[mcp]: " ^ msg)

(* A whole number of at least MINIMUM; a value that does not fit an int is
   refused as one below it would be. *)
fun whole key value minimum =
  let val least = Int.toString minimum
      fun bad () = error (key ^ " must be a whole number of at least " ^ least)
      val limit = IntInf.fromInt (valOf Int.maxInt)
  in case value of
         TOML.INTEGER n =>
           if n >= IntInf.fromInt minimum andalso n <= limit then IntInf.toInt n else bad ()
       | _ => bad ()
  end

fun directory key value =
  case value of
      TOML.STRING path =>
        if OS.FileSys.access (path, []) andalso OS.FileSys.isDir path then SOME path
        else error (key ^ " must be a path to an existing directory")
    | _ => error (key ^ " must be a path to an existing directory")

fun field key f default table =
  case HolbuildManifestUtil.lookup table [key] of
      NONE => default
    | SOME value => f value

fun config_of_table table =
  let
    val _ = HolbuildManifestUtil.require_known_fields "[mcp]" keys table
    val d = defaults
  in
    {max_workers = field "max_workers" (fn v => whole "max_workers" v 1) (#max_workers d) table,
     max_total_mb = field "max_total_mb" (fn v => whole "max_total_mb" v 0) (#max_total_mb d) table,
     max_heap_mb = field "max_heap_mb" (fn v => whole "max_heap_mb" v 256) (#max_heap_mb d) table,
     max_rss_mb = field "max_rss_mb" (fn v => whole "max_rss_mb" v 256) (#max_rss_mb d) table,
     max_wall_ms = field "max_wall_ms" (fn v => whole "max_wall_ms" v 1) (#max_wall_ms d) table,
     max_cpu_ms = field "max_cpu_ms" (fn v => whole "max_cpu_ms" v 1) (#max_cpu_ms d) table,
     idle_minutes = field "idle_minutes" (fn v => whole "idle_minutes" v 1) (#idle_minutes d) table,
     cgroup_root = field "cgroup_root" (fn v => directory "cgroup_root" v) (#cgroup_root d) table}
  end

fun config_of_manifest manifest =
  case HolbuildManifestUtil.table_field manifest ["mcp"] of
      NONE => defaults
    | SOME table => config_of_table table

fun config_of_manifest_text text = config_of_manifest (TOML.fromString text)

(* The manifest text without its [mcp] tables. The plan fingerprint hashes
   this text (HolbuildPlanRecord.fingerprint): the limits of a tool are not
   build inputs. A table starts at a line whose first non-blank character is
   "[", so a line from a header "[mcp]" or "[mcp.…" up to the next table
   header is dropped. A manifest without such a header is returned as it
   is, so every existing manifest keeps its fingerprint. The blank lines
   directly before the table go with it, so a manifest the table was
   appended to hashes as the one it was appended to. *)
fun trimmed line = Substring.string (Substring.dropl Char.isSpace (Substring.full line))
fun mcp_header line =
  let val t = trimmed line
  in String.isPrefix "[mcp]" t orelse String.isPrefix "[mcp." t end
fun table_header line = String.isPrefix "[" (trimmed line)
fun drop_blank [] = []
  | drop_blank (line :: rest) = if line = "" then drop_blank rest else line :: rest
fun text_without_mcp text =
  if not (List.exists mcp_header (String.fields (fn c => c = #"\n") text)) then text
  else
    let
      fun keep (line, (acc, dropping)) =
        if mcp_header line then
          (* the blank lines before the header, kept just before, go too *)
          (drop_blank acc, true)
        else if dropping andalso table_header line then (line :: acc, false)
        else if dropping then (acc, true)
        else (line :: acc, false)
      val (kept, _) = List.foldl keep ([], false) (String.fields (fn c => c = #"\n") text)
    in String.concatWith "\n" (rev kept) ^ "\n" end

(* One line of key=value fields; holbuild context prints it after the ids. *)
fun limits_text ({max_workers, max_total_mb, max_heap_mb, max_rss_mb, max_wall_ms, max_cpu_ms,
                  idle_minutes, cgroup_root} : config) =
  String.concatWith " "
    ["max_workers=" ^ Int.toString max_workers,
     "max_total_mb=" ^ (if max_total_mb = 0 then "auto" else Int.toString max_total_mb),
     "max_heap_mb=" ^ Int.toString max_heap_mb,
     "max_rss_mb=" ^ Int.toString max_rss_mb,
     "max_wall_ms=" ^ Int.toString max_wall_ms,
     "max_cpu_ms=" ^ Int.toString max_cpu_ms,
     "idle_minutes=" ^ Int.toString idle_minutes,
     "cgroup_root=" ^ Option.getOpt (cgroup_root, "-")]

end
