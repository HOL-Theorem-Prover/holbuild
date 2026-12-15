structure HolbuildRemoteCall : sig
  type remote
  val configure : (string -> unit) -> {url : string option, build_record : string option} -> remote option
  val run : remote -> string -> HolbuildCallRequest.t ->
    {path : string, check : unit -> unit} -> HolbuildCallWorker.ending
end =
struct

structure HTTP = HolbuildRemoteExec
structure Worker = HolbuildCallWorker
structure Results = HolbuildCallResults
structure Record = HolbuildCommandSummary

exception Error = HolbuildCliOptions.Error

type remote = {url : string, headers : string list}

fun coordinator_url url =
  case HTTP.call_coordinator_url url of
      SOME coordinator => coordinator
    | NONE => raise Error "a call coordinator must be an HTTP or HTTPS URL without credentials, query or fragment"

fun required field text =
  case HTTP.json_string_field field text of
      SOME value => value
    | NONE => raise Error ("missing " ^ field ^ " in the call protocol")

fun record_field text name =
  let
    val skip_space = Substring.dropl Char.isSpace
    val key = "\"" ^ name ^ "\""
    fun skip_string input =
      case Substring.getc (Substring.dropl (fn c => c <> #"\"" andalso c <> #"\\") input) of
          SOME (#"\"", rest) => rest
        | SOME (_, rest) => skip_string (Substring.triml 1 rest)
        | NONE => Substring.triml (Substring.size input) input
    fun decode input acc =
      let
        fun invalid () = raise Error "invalid string in the build command record"
        val (plain, rest) = Substring.splitl (fn c => c <> #"\"" andalso c <> #"\\") input
        val acc = Substring.string plain :: acc
        fun escape (c, following) =
          case c of
              #"n" => (#"\n", following)
            | #"r" => (#"\r", following)
            | #"t" => (#"\t", following)
            | #"b" => (#"\b", following)
            | #"f" => (#"\f", following)
            | #"\"" => (c, following)
            | #"\\" => (c, following)
            | #"/" => (c, following)
            | #"u" =>
                if Substring.size following < 4 then invalid ()
                else
                  let val (code, tail) = Substring.splitAt (following, 4)
                      val digits = Substring.string code
                  in
                    if Substring.isPrefix "00" code andalso CharVector.all Char.isHexDigit digits
                    then (chr (valOf (StringCvt.scanString (Int.scan StringCvt.HEX) digits)), tail)
                    else invalid ()
                  end
            | _ => invalid ()
      in
        case Substring.getc rest of
            SOME (#"\"", _) => SOME (String.concat (rev acc))
          | SOME (_, escaped) =>
              (case Substring.getc escaped of
                   SOME next => let val (c, following) = escape next in decode following (str c :: acc) end
                 | NONE => invalid ())
          | NONE => invalid ()
      end
    fun search depth input =
      case Substring.getc input of
          SOME (#"\"", rest) =>
            let val following = skip_string rest in
              if depth = 1 andalso Substring.isPrefix key input then
                case Substring.getc (skip_space following) of
                    SOME (#":", value) =>
                      (case Substring.getc (skip_space value) of
                           SOME (#"\"", value) => decode value []
                         | _ => NONE)
                  | _ => search depth following
              else search depth following
            end
        | SOME (c, rest) =>
            if c = #"{" orelse c = #"[" then search (depth + 1) rest
            else if c = #"}" orelse c = #"]" then
              if depth = 1 then NONE else search (depth - 1) rest
            else search depth rest
        | NONE => NONE
  in search 0 (Substring.full text) end

fun configure _ {url = NONE, build_record = NONE} = NONE
  | configure check_config {url, build_record} =
      let
        val _ = HolbuildOffline.require_online "run a remote proof call"
        val (coordinator, config) =
          case build_record of
              NONE => (coordinator_url (valOf url), HTTP.curl_config_path ())
            | SOME path =>
                let
                  val record = HolbuildFileUtil.read_regular_text path
                  val coordinator =
                    case record_field record "call_coordinator" of
                        SOME value => coordinator_url value
                      | NONE => raise Error "missing call_coordinator in the build command record"
                  val _ = if Option.map coordinator_url url = SOME coordinator orelse not (isSome url) then ()
                          else raise Error "the call URL differs from the build command record"
                in (coordinator, record_field record "call_curl_config") end
        val headers =
          case config of
              NONE => []
            | SOME path =>
                (check_config path;
                 case HTTP.headers_from_file path of
                     SOME values => values
                   | NONE => raise Error "the coordinator curl config must be a regular file of header lines")
      in SOME {url = coordinator, headers = headers} end

fun base64 text =
  let
    fun digit c =
      if c >= #"A" andalso c <= #"Z" then ord c - ord #"A"
      else if c >= #"a" andalso c <= #"z" then ord c - ord #"a" + 26
      else if Char.isDigit c then ord c - ord #"0" + 52
      else case c of #"+" => 62 | #"/" => 63 | _ => raise Error "invalid Base64 in a call frame"
    val n = size text
    val padding = if String.isSuffix "==" text then 2 else if String.isSuffix "=" text then 1 else 0
    fun at i = digit (String.sub (text, i))
    fun octet i =
      let val start = 4 * (i div 3) + i mod 3
          val scale = case i mod 3 of 0 => 4 | 1 => 16 | _ => 64
      in chr ((at start * scale + at (start + 1) div (64 div scale)) mod 256) end
  in
    if n mod 4 <> 0 then raise Error "invalid Base64 length in a call frame"
    else CharVector.tabulate (3 * (n div 4) - padding, octet)
  end

fun uuid text =
  case String.fields (fn c => c = #"-") text of
      parts => ListPair.allEq (fn (part, width) => HolbuildHash.valid_hex width part)
                 (parts, [8, 4, 4, 4, 12])

fun curl_headers [] = []
  | curl_headers headers =
      let
        val path = HolbuildTempPath.temporary "call-headers"
        fun escape #"\"" = "\\\""
          | escape #"\\" = "\\\\"
          | escape #"\t" = "\\t"
          | escape #"\v" = "\\v"
          | escape c = str c
        fun line value = "header = \"" ^ String.translate escape value ^ "\"\n"
      in
        HolbuildFileUtil.write_text path (String.concat (map line headers));
        ["--config", path]
      end

fun curl_stream config url body timeout on_line =
  let
    val status = ref 0
    val marker = "holbuild-http-status:"
    val payload =
      case body of
          NONE => []
        | SOME text =>
            let val path = HolbuildTempPath.temporary "call-body"
            in HolbuildFileUtil.write_text path text; ["--data-binary", "@" ^ path] end
    val limit = case timeout of NONE => [] | SOME n => ["--max-time", Int.toString n]
    val result = HolbuildSpawn.run_lines
      {program = "curl",
       args = ["--disable", "--globoff", "--silent", "--no-buffer", "--connect-timeout",
               Int.toString HTTP.connect_timeout_seconds] @ config @ payload @ limit @
              ["--write-out", "\n" ^ marker ^ "%{http_code}\n", url],
       stderr = HolbuildSpawn.Discard}
      (fn line =>
        if String.isPrefix marker line then
          status := Option.getOpt (Int.fromString (String.extract (line, size marker, NONE)), 0)
        else on_line (Substring.string (Substring.dropr (fn c => c = #"\n") (Substring.full line))))
    val failure = if result = Posix.Process.W_EXITED then NONE else SOME "curl request failed"
  in ({status = !status, failure = failure}, "") end

fun run ({url, headers} : remote) body (request : HolbuildCallRequest.t) output =
  let
    val calls = HTTP.endpoint url "/v1/calls"
    fun libcurl_stream url body timeout on_line =
      let
        val chunks = ref []
        fun on_data text =
          let
            fun lines [last] = chunks := last :: !chunks
              | lines (line :: rest) =
                  (on_line (String.concat (rev (line :: !chunks))); chunks := []; lines rest)
              | lines [] = ()
          in lines (String.fields (fn c => c = #"\n") text) end
        val reply = HolbuildHttp.stream HolbuildHttp.WaitForSlot
          {url = url, body = body, headers = headers, connect_timeout = HTTP.connect_timeout_seconds,
           max_time = timeout, on_data = on_data}
      in (reply, String.concat (rev (!chunks))) end
    fun transport () =
      (HolbuildHttp.setup {user = NONE}; libcurl_stream)
      handle HolbuildHttp.Error _ => curl_stream (curl_headers headers)
           | Foreign.Foreign _ => curl_stream (curl_headers headers)
    fun retry (delay :: rest) run =
          (HTTP.retry_after delay; run rest)
      | retry [] _ = raise Error "the call coordinator did not answer"
    fun transient status = status = 0 orelse status = 429 orelse status >= 500
    fun submit stream delays =
      let
        val lines = ref []
        val ({status, failure}, last) = stream calls (SOME body) (SOME HTTP.request_max_time_seconds)
          (fn line => lines := line :: !lines)
      in
        if status = 201 andalso not (isSome failure) then
          let val id = required "call_id" (String.concat (rev (last :: !lines)))
          in if uuid id then id else raise Error "invalid call ID from the coordinator" end
        else if status = 409 then raise Error "the call coordinator rejected the handle or invocation (HTTP 409)"
        else if transient status orelse isSome failure then retry delays (submit stream)
        else raise Error ("the call coordinator rejected the request (HTTP " ^ Int.toString status ^ ")")
      end
    fun execute results =
      let
        val write = Results.write results
        val _ = write "invocation" (#invocation request)
        fun solve () =
          let
            val stream = transport ()
            val cursor = ref (0 : LargeInt.int)
            val id = submit stream (HTTP.retry_delays_seconds ())
            val _ = Record.call_id := SOME id
            val _ = Record.call_cursor := SOME 0
            val tail = ref NONE
            fun ending text =
              case HTTP.json_string_field "outcome" text of
                  SOME "unavailable" => Worker.Unavailable "the saved generation is absent"
                | SOME "stale_handle" => Worker.Unavailable "the checked point is stale"
                | _ => case required "state" text of
                           "done" => Worker.Completed
                         | "cancelled" => Worker.Cancelled
                         | _ => Worker.Failed "the fleet solver did not finish"
            fun consume "" = ()
              | consume line =
                  case HTTP.json_string_field "type" line of
                      SOME "frame" =>
                        let
                          val next = valOf (HTTP.json_int_field "cursor" line)
                          val kind = required "kind" line
                          val _ = if kind = "candidate" orelse kind = "checked" then ()
                                  else raise Error "invalid call result kind"
                        in
                          if next <= !cursor then ()
                          else (write kind (base64 (required "content" line));
                                cursor := next; Record.call_cursor := SOME next)
                        end
                    | SOME "tail" =>
                        if HTTP.json_int_field "cursor" line = SOME (!cursor) then tail := SOME (ending line)
                        else raise Error "the call coordinator did not return all result frames"
                    | NONE => ()
                    | _ => raise Error "invalid call follow record"
            fun follow delays =
              let
                val previous = !cursor
                val path = calls ^ "/" ^ id ^ "/follow?cursor=" ^ LargeInt.toString previous
                fun complete line =
                  if Substring.isSuffix "}" (Substring.dropr Char.isSpace (Substring.full line)) then consume line
                  else ()
                val ({status, ...}, _) = stream path NONE NONE complete
              in
                case !tail of
                    SOME result => if status = 200 then result else raise Error "invalid call follow response"
                  | NONE => if status = 200 orelse transient status then
                              retry (if !cursor > previous then HTTP.retry_delays_seconds () else delays) follow
                            else raise Error ("could not follow the call (HTTP " ^ Int.toString status ^ ")")
              end
          in follow (HTTP.retry_delays_seconds ()) end
        fun failure e =
          if Results.can_write results then
            Worker.Failed (case e of Error why => why | _ => General.exnMessage e)
          else raise e
        val result = solve () handle Thread.Interrupt => raise Thread.Interrupt | e => failure e
        val _ = write "status" (Worker.ending_text result)
      in result end
  in Results.with_file output execute end

end
