structure HolbuildAnalyserTheorySpanExtract : sig
  exception Error of string

  type boundary =
    {kind : string, name : string, safe_name : string, in_local : bool, theorem_start : int,
     theorem_stop : int, boundary : int, tactic_start : int, tactic_end : int,
     tactic_text : string, proof_attrs : (string * string list) list, prefix_hash : string,
     proof_body : int * int, binds_smlname : bool}
  type termination =
    {name : string, safe_name : string, in_local : bool, definition_start : int,
     induction : string, scope : string list, definition_stop : int, boundary : int,
     quote_start : int, quote_end : int, quote_text : string,
     tactic_start : int, tactic_end : int, tactic_text : string, proof_body : int * int}
  datatype boundary_mode = KeepErrored | Strict | Recovering
  type declaration = {start : int, stop : int, kind : string, name : string}

  val scan_spans:
    string -> string -> {boundaries : boundary_mode option, terminations : bool, declarations : bool} ->
    {boundaries : boundary list, errors : string list, terminations : termination list,
     declarations : declaration list, line_pragmas : {offset : int, line : int, col : int option} list,
     termination_error : string option}
end =
struct

exception Error of string
structure AST = HOLSourceAST
type declaration = {start : int, stop : int, kind : string, name : string}

type boundary = {kind : string, name : string, safe_name : string, in_local : bool, theorem_start : int,
                 theorem_stop : int, boundary : int, tactic_start : int,
                 tactic_end : int, tactic_text : string,
                 proof_attrs : (string * string list) list, prefix_hash : string,
                 proof_body : int * int, binds_smlname : bool}

type termination = {name : string, safe_name : string, in_local : bool, definition_start : int,
                    induction : string, scope : string list,
                    definition_stop : int, boundary : int,
                    quote_start : int, quote_end : int, quote_text : string,
                    tactic_start : int, tactic_end : int, tactic_text : string, proof_body : int * int}

fun is_ident c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"
fun safe_name name =
  let val s = String.map (fn c => if is_ident c then c else #"_") name
  in if s = "" then "unnamed" else s end
fun starts_with text i needle =
  let val n = size text val m = size needle
  in i + m <= n andalso String.substring(text, i, m) = needle end
fun skip_comment text i =
  let val n = size text
      fun loop j depth =
        if j >= n then n
        else if starts_with text j "(*" then loop (j + 2) (depth + 1)
        else if starts_with text j "*)" then if depth = 1 then j + 2 else loop (j + 2) (depth - 1)
        else loop (j + 1) depth
  in loop (i + 2) 1 end
fun skip_ws_comments text i =
  let val n = size text
      fun loop j =
        if j >= n then n
        else if Char.isSpace (String.sub(text, j)) then loop (j + 1)
        else if starts_with text j "(*" then loop (skip_comment text j)
        else j
  in loop i end
fun statement_boundary text i =
  let val j = skip_ws_comments text i
  in if j < size text andalso String.sub(text, j) = #";" then j + 1 else i end
fun slice text start stop =
  if start < 0 orelse stop < start orelse stop > size text then raise Error "AST report span is outside source text"
  else String.substring(text, start, stop - start)

fun attr_args NONE = [] | attr_args (SOME {attrs, ...}) = #args attrs
fun proof_kvals args =
  map (fn {key = (_, key), bind} =>
    (key, case bind of NONE => [] | SOME {vals, ...} => map #2 vals)) args
fun resume_label_and_attrs id attrs =
  let val args = attr_args attrs
      val (label, rest) = case args of {key, bind = NONE} :: rest => (#2 key, rest) | _ => ("", args)
      fun is_smlname {key = (_, "smlname"), ...} = true | is_smlname _ = false
      fun remove_smlname [] = []
        | remove_smlname (arg :: rest) =
            if is_smlname arg then rest else arg :: remove_smlname rest
      val proof_attrs = proof_kvals (remove_smlname rest)
      val suffix = if label = "" then "" else "[" ^ label ^ "]"
  in {name = id ^ suffix, proof_attrs = proof_attrs, binds_smlname = List.exists is_smlname rest} end

fun parser_reader source_text = let val fed = ref false in fn _ => if !fed then "" else (fed := true; source_text) end

fun line_number_at text offset =
  let val limit = Int.min(offset, size text)
      fun loop i line = if i >= limit then line else if String.sub(text, i) = #"\n" then loop (i + 1) (line + 1) else loop (i + 1) line
  in loop 0 1 end
fun column_number_at text offset =
  let val limit = Int.min(offset, size text)
      fun loop i col = if i >= limit then col else if String.sub(text, i) = #"\n" then loop (i + 1) 1 else loop (i + 1) (col + 1)
  in loop 0 1 end
fun line_start text i = if i > 0 andalso String.sub(text, i - 1) <> #"\n" then line_start text (i - 1) else i
fun line_end text i = if i < size text andalso String.sub(text, i) <> #"\n" then line_end text (i + 1) else i
fun spaces n = String.concat (List.tabulate(Int.max(0, n), fn _ => " "))
(* Lines LINE - 2 to LINE + 2 of the source, where LINE holds OFFSET, read
   around OFFSET rather than by splitting the whole source. *)
fun source_context_text source_text offset line =
  let val here = line_start source_text (Int.min(offset, size source_text))
      fun back n start acc =
        if n <= Int.max(1, line - 2) then (n, start) :: acc
        else back (n - 1) (line_start source_text (start - 1)) ((n, start) :: acc)
      fun forward n start acc =
        let val stop = line_end source_text start
        in if n >= line + 2 orelse stop >= size source_text then rev acc
           else forward (n + 1) (stop + 1) ((n + 1, stop + 1) :: acc) end
      val rows = back line here [] @ forward line here []
      val last = #1 (List.last rows)
      val width = size (Int.toString last)
      fun padded n = spaces (width - size (Int.toString n)) ^ Int.toString n
      fun row (n, start) =
        String.concat [if n = line then "> " else "  ", padded n, " | ",
                       String.substring(source_text, start, line_end source_text start - start), "\n"]
  in String.concat (map row rows) end
fun parse_error_text source_path source_text _ (start, _) msg =
  let val line = line_number_at source_text start
      val col = column_number_at source_text start
  in String.concat ["HOL source parse error: ", msg, "\n", "source: ", source_path, ":", Int.toString line, ":", Int.toString col, "\n", source_context_text source_text start line] end

fun qdecl_start (HOLSourceAST.QuoteLiteral (pos, _)) = pos
  | qdecl_start (HOLSourceAST.QuoteAntiq {caret_, ...}) = caret_
  | qdecl_start (HOLSourceAST.DefinitionLabel {left, ...}) = left
fun qdecl_stop (HOLSourceAST.QuoteLiteral (pos, value)) = pos + size value
  | qdecl_stop (HOLSourceAST.QuoteAntiq {exp, ...}) = #2 (HOLSourceAST.expSpan exp)
  | qdecl_stop (HOLSourceAST.DefinitionLabel {stop, ...}) = stop
fun first_qdecl_start [] fallback = fallback | first_qdecl_start (q :: _) _ = qdecl_start q
fun last_qdecl_stop [] fallback = fallback | last_qdecl_stop [q] _ = qdecl_stop q | last_qdecl_stop (_ :: rest) fallback = last_qdecl_stop rest fallback
fun termination_bindings name (attrs : HOLSourceAST.kvals HOLSourceAST.attrs) =
  let
    val args = case attrs of NONE => [] | SOME v => #args (#attrs v)
    val default =
      if String.isSuffix "_def" name then String.substring(name, 0, size name - 4) ^ "_ind"
      else if String.isSuffix "_DEF" name then String.substring(name, 0, size name - 4) ^ "_IND"
      else name ^ "_ind"
    val induction =
      case List.filter (fn {key = (_, k), ...} => k = "induction") args of
          [] => default
        | [{bind = SOME {vals = [(_, target)], ...}, ...}] => target
        | _ => ""
    val scope = List.filter (fn k => List.exists (fn {key = (_, key), ...} => k = key) args)
                 ["nocompute", "schematic", "allow_rebind"]
  in (induction, scope) end

fun termination_diagnostic source in_local {definition_, name, attrs, colon, quote, termination_, tac, end_, stop} =
  let fun quote_start (SOME colon) _ _ = colon + 1 | quote_start NONE quote fallback = first_qdecl_start quote fallback
      val qstart = quote_start colon quote definition_
      val qend = Int.min(termination_, last_qdecl_stop quote termination_)
      val (ts, te) = HOLSourceAST.expSpan tac
      val b = statement_boundary source stop
      val (induction, scope) = termination_bindings name attrs
  in {name = name, safe_name = safe_name name, in_local = in_local,
      definition_start = definition_, definition_stop = stop, induction = induction, scope = scope,
      boundary = b, quote_start = qstart, quote_end = qend, quote_text = slice source qstart qend,
      tactic_start = ts, tactic_end = te, tactic_text = slice source ts te,
      proof_body = (termination_ + size "Termination", end_)} end

(* How a scan treats theorem and resume blocks the parser reported an error
   in.  KeepErrored keeps them and ignores parse errors; Strict fails on the
   first parse error; Recovering drops them and returns the errors.  The
   build instruments the blocks it gets boundaries for, and instrumenting one
   the parser recovered from (a missing QED or Proof, an empty tactic) would
   hide or garble the error: replaying a failed-prefix checkpoint as
   `Theorem name = ...;` closes a block that has no QED.  So the script runs
   it as written and HOL reports the error.  Commands that only show a
   theorem's plan keep such blocks. *)
datatype boundary_mode = KeepErrored | Strict | Recovering

fun head_name (AST.Ident {id = (_, name), ...}) = SOME name
  | head_name (AST.App (f, _)) = head_name f
  | head_name (AST.Parens {exp, ...}) = head_name exp
  | head_name (AST.Typed {exp, ...}) = head_name exp
  | head_name _ = NONE

val basis_constructors = ["false", "true", "nil", "NONE", "LESS", "EQUAL", "GREATER"]

fun pattern_names constructors pat =
  let
    fun names (AST.Ident {id = (_, name), ...}) =
          if String.isSubstring "." name orelse List.exists (fn constructor => constructor = name) constructors
          then [] else [name]
      | names (AST.App (_, arg)) = names arg
      | names (AST.Infix {left, right, ...}) = names left @ names right
      | names (AST.Parens {exp, ...}) = names exp
      | names (AST.Typed {exp, ...}) = names exp
      | names (AST.Tuple {elems = {args, ...}, ...}) = List.concat (map names args)
      | names (AST.List {elems = {args, ...}, ...}) = List.concat (map names args)
      | names (AST.Record {elems = {args, ...}, ...}) = List.concat (map row_names args)
      | names (AST.Layered {id = (_, name), pat, ...}) = name :: names pat
      | names (AST.Or {args = first :: _, ...}) = names first
      | names _ = []
    and row_names (AST.LabEq {exp, ...}) = names exp
      | row_names (AST.LabAs {id = (_, name), aspat, ...}) =
          name :: (case aspat of NONE => [] | SOME {exp, ...} => names exp)
      | row_names _ = []
  in names pat end

fun function_names bindings =
  let fun name ([] : AST.fvalarm list) = NONE
        | name ({pat, ...} :: _) = head_name pat
  in List.mapPartial name bindings end

fun recursive_bindings ([] : AST.valbind list) = []
  | recursive_bindings (binding :: rest) =
      if isSome (#rec_ binding) then binding :: rest else recursive_bindings rest

fun constructor_scope (declaration, constructors) =
  let
    fun datatype_names ({rhs = AST.DatvalElems names, ...} : AST.datbind) = map (#2 o #id) names
      | datatype_names _ = []
    fun exception_name (AST.ExnNew {id, ...}) = #2 id
      | exception_name (AST.ExnReplicate {id, ...}) = #2 id
    fun shadow (name, scope) =
      if List.exists (fn constructor => constructor = name) scope
      then List.filter (fn constructor => constructor <> name) scope else scope
  in
    case declaration of
        AST.DecDatatype {datbind = {args, ...}, ...} =>
          List.concat (map datatype_names args) @ constructors
      | AST.DecException {elems = {args, ...}, ...} =>
          map exception_name args @ constructors
      | AST.DecFun {fvalbind = {args, ...}, ...} =>
          List.foldl shadow constructors (function_names args)
      | AST.DecVal {elems = {args, ...}, ...} =>
          List.foldl shadow constructors (List.mapPartial (head_name o #pat) (recursive_bindings args))
      | AST.DecLocal {dec2, ...} => List.foldl constructor_scope constructors dec2
      | AST.DecAbstype {dec, ...} => List.foldl constructor_scope constructors dec
      | _ => constructors
  end

fun infrastructure_name name =
  case List.last (String.fields (fn c => c = #".") name) of
      "load" => SOME "load"
    | "new_theory" => SOME "new-theory"
    | "export_theory" => SOME "export-theory"
    | _ => NONE

fun first_some f [] = NONE
  | first_some f (x :: xs) =
      case f x of NONE => first_some f xs | found => found

fun infrastructure_call exp =
  let
    fun both (left, right) = first_some infrastructure_call [left, right]
    fun many ({args, ...} : AST.exp AST.separated) = first_some infrastructure_call args
  in
    case exp of
        AST.App (f, x) =>
          (case Option.mapPartial infrastructure_name (head_name f) of
               NONE => both (f, x)
             | found => found)
      | AST.Parens {exp, ...} => infrastructure_call exp
      | AST.Typed {exp, ...} => infrastructure_call exp
      | AST.Sequence {elems, ...} => many elems
      | AST.Tuple {elems, ...} => many elems
      | AST.List {elems, ...} => many elems
      | AST.Record {elems = {args, ...}, ...} =>
          first_some (fn AST.LabEq {exp, ...} => infrastructure_call exp | _ => NONE) args
      | AST.Infix {left, right, ...} => both (left, right)
      | AST.AndAlso {left, right, ...} => both (left, right)
      | AST.OrElse {left, right, ...} => both (left, right)
      | AST.LetInEnd {dec, exps, ...} =>
          (case first_some infrastructure_dec dec of NONE => many exps | found => found)
      | AST.Handle {exp, elems, ...} => first_some infrastructure_call (exp :: map #exp elems)
      | AST.Case {exp, elems, ...} => first_some infrastructure_call (exp :: map #exp elems)
      | AST.IfThenElse {exp1, exp2, else_, ...} =>
          first_some infrastructure_call (exp1 :: exp2 :: List.mapPartial (Option.map #exp3) [else_])
      | AST.While {exp1, exp2, ...} => both (exp1, exp2)
      | AST.Raise {exp, ...} => infrastructure_call exp
      | AST.HOLFullQuote {quote, ...} => first_some antiquote_call quote
      | AST.HOLQuote {quote, ...} => first_some antiquote_call quote
      | _ => NONE
  end
and antiquote_call (AST.QuoteAntiq {exp, ...}) = infrastructure_call exp
  | antiquote_call _ = NONE
and infrastructure_dec (AST.DecVal {elems = {args, ...}, ...}) =
      first_some (fn ({eq, ...} : AST.valbind) => Option.mapPartial (infrastructure_call o #exp) eq) args
  | infrastructure_dec (AST.DecLocal {dec1, dec2, ...}) = first_some infrastructure_dec (dec1 @ dec2)
  | infrastructure_dec (AST.DecExp exp) = infrastructure_call exp
  | infrastructure_dec _ = NONE

fun declaration_label constructors start dec =
  let
    fun label kind names =
      (kind, case names of [] => kind ^ "@" ^ Int.toString start | _ => String.concatWith "," names)
    fun ml kind names = label (getOpt (infrastructure_dec dec, kind)) names
    fun named kind (_, name) = (kind, name)
    fun type_name (AST.UnquotedId (_, name)) = name
      | type_name (AST.QuotedId (_, name)) = name
    fun value_names _ [] = []
      | value_names in_rec (({pat, eq, rec_} : AST.valbind) :: rest) =
          let
            val recursive = in_rec orelse isSome rec_
            val binding = if recursive then List.mapPartial head_name [pat] else pattern_names constructors pat
            val names = case binding of
                            [] => (case eq of SOME {exp, ...} => List.mapPartial head_name [exp] | NONE => [])
                          | _ => binding
          in names @ value_names recursive rest end
  in
    case dec of
        AST.HOLDefinition {id, termination, ...} =>
          named (if isSome termination then "definition-with-termination" else "definition") id
      | AST.HOLDatatype _ => label "datatype" []
      | AST.HOLInductiveDecl {id, co, ...} => named (if co then "coinductive" else "inductive") id
      | AST.HOLQuoteDecl {id, ...} => named "quote" id
      | AST.HOLType {id, overload, ...} => (if overload then "overload" else "type", type_name id)
      | AST.HOLTheoremDecl {id, ...} => named "theorem" id
      | AST.HOLSimpleThm {id, ...} => named "theorem" id
      | AST.HOLResume {id = (_, name), attrs, ...} => ("resume", #name (resume_label_and_attrs name attrs))
      | AST.HOLFinalise {id, ...} => named "finalise" id
      | AST.HOLTheory {id, ...} => named "theory" id
      | AST.HOLTheoryEnd _ => label "theory-end" []
      | AST.DecVal {elems = {args, ...}, ...} => ml "val" (value_names false args)
      | AST.DecFun {fvalbind = {args, ...}, ...} => label "fun" (function_names args)
      | AST.DecExp exp => ml "expression" (List.mapPartial head_name [exp])
      | AST.DecLocal _ => label "local" []
      | AST.DecOpen {elems, ...} => label "open" (map #2 elems)
      | _ => label "other" []
  end

(* The source's theorem boundaries (if BOUNDARIES gives a mode) and its
   termination proofs (if TERMINATIONS), from one parse.  Terminations are
   strict: after a parse error there are none.  With Recovering that error is
   termination_error, so the boundaries still come back; otherwise the scan
   fails with it. *)
fun scan_spans source_path source {boundaries = mode, terminations = want_terminations, declarations = want_declarations} =
  let val errors = ref []
      val error_count = ref 0
      val declarations = ref ([] : declaration list)
      val constructors = ref basis_constructors
      fun error_text (loc, span, msg) = parse_error_text source_path source loc span msg
      (* A parse error fails a strict request, so it stops the parse. *)
      val fatal = mode = SOME Strict orelse (want_terminations andalso mode <> SOME Recovering)
      fun record loc span msg =
        if fatal then raise Error (error_text (loc, span, msg))
        else (errors := (loc, span, msg) :: !errors; error_count := !error_count + 1)
      val result = HOLSourceParser.parseSML source_path (parser_reader source) record HOLSourceParser.initialScope
      fun boundary in_local kind name theorem_start theorem_stop (tactic_start, tactic_end) proof_attrs proof_body binds_smlname =
        {kind = kind, name = name, in_local = in_local,
         theorem_start = theorem_start, theorem_stop = theorem_stop,
         boundary = statement_boundary source theorem_stop, tactic_start = tactic_start,
         tactic_end = tactic_end, proof_attrs = proof_attrs, proof_body = proof_body, binds_smlname = binds_smlname}
      fun collect keep in_local (dec, acc as (bs, ts)) =
        case dec of
            HOLSourceAST.DecLocal {dec1, dec2, ...} =>
              List.foldl (collect keep true) (List.foldl (collect keep true) acc dec1) dec2
          | HOLSourceAST.HOLTheoremDecl {theorem_, id = (_, name), proof_, tac, qed_, stop, ...} =>
              if not keep then acc
              else
                let val (s, e) = HOLSourceAST.expSpan tac
                    val (start, proof_attrs) =
                      case proof_ of
                          SOME {proof_, attrs} =>
                            (getOpt (Option.map #stop attrs, proof_ + size "Proof"), proof_kvals (attr_args attrs))
                        | NONE => (s, [])
                in (boundary in_local "theorem" name theorem_ stop (s, e) proof_attrs (start, getOpt (qed_, e)) false :: bs, ts) end
          | HOLSourceAST.HOLResume {resume_, id = (_, id_name), attrs, colon, tac, qed_, stop} =>
              if not keep then acc
              else
                let val (s, e) = HOLSourceAST.expSpan tac
                    val {name, proof_attrs, binds_smlname} = resume_label_and_attrs id_name attrs
                    val start = getOpt (Option.map (fn i => i + 1) colon, s)
                in (boundary in_local "resume" name resume_ stop (s, e) proof_attrs (start, getOpt (qed_, e)) binds_smlname :: bs, ts) end
          | HOLSourceAST.HOLDefinition {definition_, id = (_, name), attrs, colon, quote, termination = SOME {termination_, tac}, end_ = SOME end_, stop} =>
              if not want_terminations orelse !error_count > 0 then acc
              else
                (bs, termination_diagnostic source in_local
                       {definition_ = definition_, name = name, attrs = attrs, colon = colon, quote = quote,
                        termination_ = termination_, tac = tac, end_ = end_, stop = stop} :: ts)
          | _ => acc
      fun record_declaration (HOLSourceAST.DecSemi _) = ()
        | record_declaration (HOLSourceAST.HOLLinePragmaWith _) = ()
        | record_declaration (HOLSourceAST.HOLFilePragmaWith _) = ()
        | record_declaration declaration =
            let val (start, stop) = HOLSourceAST.decSpan declaration
            in
              if start < stop then
                let val (kind, name) = declaration_label (!constructors) start declaration
                    val _ = declarations := {start = start, stop = statement_boundary source stop,
                                             kind = kind, name = name} :: !declarations
                in constructors := constructor_scope (declaration, !constructors) end
              else ()
            end
      fun loop (acc as (bs, ts)) =
        let val errors_before = !error_count
            val dec = #parseDec result ()
            val keep = case mode of
                           NONE => false
                         | SOME KeepErrored => true
                         | SOME _ => !error_count = errors_before
        in
          case dec of
              NONE => (rev bs, rev ts)
            | SOME d =>
                (if want_declarations andalso !error_count = errors_before then record_declaration d else ();
                 loop (collect keep false (d, acc)))
        end
      val (pending, terminations) = loop ([], [])
      val line_pragmas =
        if not want_declarations then []
        else
          let
            val events = #evts (#events result)
            fun line_pragma (HOLSourceAST.LineEvent (offset, line)) =
                  SOME {offset = offset, line = line + 1, col = NONE}
              | line_pragma (HOLSourceAST.LineColEvent (offset, line, col)) =
                  SOME {offset = offset, line = line + 1, col = SOME (col + 1)}
              | line_pragma (HOLSourceAST.FileEvent _) = NONE
          in List.mapPartial line_pragma (List.tabulate (DArray.size events, fn i => DArray.sub (events, i))) end
      val parse_errors = rev (!errors)
      val first_error = case parse_errors of [] => NONE | e :: _ => SOME (error_text e)
      val (terminations, termination_error) =
        case first_error of
            SOME _ => ([], if want_terminations then first_error else NONE)
          | NONE => (terminations, NONE)
      val hashes = HolbuildHash.prefix_sha256s source (map #boundary pending)
      fun finish ({kind, name, in_local, theorem_start, theorem_stop, boundary, tactic_start, tactic_end,
                   proof_attrs, proof_body, binds_smlname}, hash) =
        {kind = kind, name = name, safe_name = safe_name name, in_local = in_local, theorem_start = theorem_start,
         theorem_stop = theorem_stop, boundary = boundary, tactic_start = tactic_start, tactic_end = tactic_end,
         tactic_text = slice source tactic_start tactic_end, proof_attrs = proof_attrs, prefix_hash = hash,
         proof_body = proof_body, binds_smlname = binds_smlname}
  in
    {boundaries = ListPair.map finish (pending, hashes),
     errors = if mode = SOME Recovering then map error_text parse_errors else [],
     terminations = terminations, declarations = rev (!declarations), line_pragmas = line_pragmas,
     termination_error = termination_error}
  end

end
