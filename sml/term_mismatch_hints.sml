(* Printed spans are evidence only for the exact goal that was displayed.
   The caller replays its layout (including any shared-assumption prefix)
   with the same goal flags, through Parse.pp_term. *)
functor HolbuildTermMismatchHintsOf
  (val within : real -> (unit -> unit) -> unit
   val show_types : unit -> int
   val digest : string -> string) :
sig
  datatype kind = lookalike | hidden_tyvar | match_mismatch
  type note = {kind : kind, index : int, total : int, sha256 : string, text : string}
  type goal = {terms : Term.term list * Term.term, index : int, total : int, shown : string, render : (string -> unit) -> unit}
  datatype result = Notes of note list | Omitted of string
  val scan : {goals : goal list, seconds : real} -> result
end =
struct

datatype kind = lookalike | hidden_tyvar | match_mismatch
type note = {kind : kind, index : int, total : int, sha256 : string, text : string}
type goal = {terms : Term.term list * Term.term, index : int, total : int, shown : string, render : (string -> unit) -> unit}
datatype result = Notes of note list | Omitted of string
exception Limit

datatype symbol = Free of string | Bound of string | Constant of string * string
type atom = {symbol : symbol, ty : Type.hol_type, token : string}
datatype event = Start of Term.term | Stop | Open | Annotation | Name of atom | TypeName of string
type expression = {term : Term.term, text : string, names : atom list, start : int, finish : int}

fun annotation s ann =
  let
    fun name symbol ty = SOME (Name {symbol = symbol, ty = ty, token = s})
    fun constant {Thy, Name = original, Ty = (ty, _)} = name (Constant (Thy, original)) ty
  in
    case ann of
        PPBackEnd.FV (ty, _) => name (Free s) ty
      | PPBackEnd.BV (ty, _) => name (Bound s) ty
      | PPBackEnd.Const c => constant c
      | PPBackEnd.SymConst c => constant c
      | PPBackEnd.TyV => SOME (TypeName s)
      | _ => NONE
  end

(* Install a catch-all in a private grammar. On re-entry for this very
   application, fall through to HOL's own rules at the original precedence.
   Marks are smpp actions, so a printer alternative that fails leaves no
   marks in the document. *)
(* Poly/ML transfers a break's indentation to the next nested block.
   A standalone zero-width marker before that block consumes the indent.
   Put such markers inside the block, before its first printed character. *)
fun keep_break_indent tree =
  let
    fun block leading (HOLPP.PrettyBlock (indent, consistent, context, items)) =
          HOLPP.PrettyBlock (indent, consistent, context, children leading items)
      | block _ item = item
    and children leading [] = rev leading
      | children leading ((item as HOLPP.PrettyStringWithWidth (s, width)) :: rest) =
          if width = 0 andalso String.isPrefix "\000" s
          then children (item :: leading) rest
          else List.revAppend (leading, item :: children [] rest)
      | children leading ((item as HOLPP.PrettyBlock _) :: rest) =
          block leading item :: children [] rest
      | children leading (item :: rest) =
          List.revAppend (leading, item :: children [] rest)
  in block [] tree end

fun prepare (types, terms) mark exhausted =
  let
    val {add_break, add_newline, add_string, add_xstring, ustyle, ublock, extras} =
      !Parse.current_backend
    fun tagged (x as {s, ann, ...} : term_pp_types.xstring) =
      case Option.mapPartial (annotation s) ann of
          NONE => add_xstring x
        | SOME e => smpp.>> (mark e, add_xstring x)
    fun literal "(" = smpp.>> (mark Open, add_string "(")
      | literal " :" = smpp.>> (mark Annotation, add_string " :")
      | literal s = add_string s
    val backend = {add_break = add_break, add_newline = add_newline, add_string = literal,
                   add_xstring = tagged, ustyle = ustyle, ublock = ublock, extras = extras}
    val entering = ref NONE
    fun wrap _ _ sysprint _ gravs depth tm state =
      if depth = 0 then (exhausted := true; NONE)
      else if !exhausted orelse Term.is_var tm orelse Term.is_const tm orelse
              Option.getOpt (Option.map (fn parent => PolyML.pointerEq (tm, parent)) (!entering), false)
      then NONE
      else
        let
          fun print_body () =
            let val body = sysprint {gravs = gravs, binderp = false, depth = depth} tm
            in smpp.>> (mark (Start tm), smpp.>> (body, mark Stop)) state end
        in Portable.with_flag (entering, SOME tm) print_body () end
    val pattern = Term.mk_var ("holbuild_span", Type.alpha)
    val grammar = term_grammar.add_user_printer (" holbuild span ", pattern, wrap) terms
    val pp = term_pp.pp_term grammar types backend
  in
    fn tm =>
      keep_break_indent (Parse.mlower
        (if Term.is_var tm orelse Term.is_const tm then
           smpp.>> (mark (Start tm), smpp.>> (pp tm, mark Stop))
         else pp tm))
  end

fun spend budget n =
  if n > !budget then raise Limit else budget := !budget - n

fun recording () =
  let
    val node_limit = 8192
    val nodes = ref node_limit
    val exhausted = ref false
    val bytes = ref 131072
    val expressions = ref 256
    (* Zero columns keep HOL's line wrapping. An event id refers to the
       printer action that survived backtracking and was actually laid out. *)
    val events = ref ([] : event list)
    fun mark e state =
      if !nodes = 0 then (exhausted := true; smpp.nothing state)
      else let
        val _ = spend nodes 1
        val id = node_limit - !nodes
        val _ = events := e :: !events
      in smpp.add_stringsz ("\000" ^ Int.toString id ^ "\000", 0) state end
    (* Old HOL builds its token splitter when pp_term receives the backend.
       Keep this partial application for the whole failure. *)
    val cache = ref NONE
    fun printer tm =
      let
        val (types, terms) = Parse.current_grammars ()
        val level = show_types ()
        val octal = !base_tokens.allow_octal_input
        fun build () =
          let val pp = prepare (types, terms) mark exhausted
          in cache := SOME (types, terms, level, octal, pp); pp end
        val pp =
          case !cache of
              SOME (ty, tm, n, flag, previous) =>
                if PolyML.pointerEq (ty, types) andalso PolyML.pointerEq (tm, terms)
                   andalso n = level andalso flag = octal then previous else build ()
            | NONE => build ()
      in pp tm end
    fun replay ({render, shown, ...} : goal) =
      let
        val chunks = ref []
        fun emit s =
          if size s > !bytes then exhausted := true
          else if !exhausted then () else (spend bytes (size s); chunks := s :: !chunks)
        val first = node_limit - !nodes + 1
        val _ = events := []
        val _ = if size shown > !bytes then raise Limit else render emit
        val _ = if !exhausted then raise Limit else ()
        val table = Vector.fromList (rev (!events))
        val parts = String.fields (fn c => c = #"\000") (String.concat (rev (!chunks)))
        val stack = ref []
        val found = ref []
        val atoms = ref []
        val typed = ref []
        val previous = ref Stop
        val penultimate = ref Stop
        val last_stop = ref 0
        val tyvars = ref []
        val count = ref 0
        val offset = ref 0
        fun record tm start prior_names =
          let
            val _ = spend expressions 1
            val names = rev (List.take (!atoms, !count - prior_names))
            val text = String.substring (shown, start, !offset - start)
            val _ = if text = "..." then raise Limit else ()
          in found := {term = tm, text = text, names = names, start = start, finish = !offset} :: !found end
        fun event (Start tm) = stack := (tm, !offset, !count) :: !stack
          | event Stop =
              let val (tm, start, n) = hd (!stack)
              in last_stop := !offset; stack := tl (!stack); record tm start n end
          | event Open = ()
          | event Annotation = (case (!penultimate, !previous) of
                   (Open, Name atom) => typed := atom :: !typed
                 | _ => ())
          | event (Name atom) =
              (count := !count + 1; atoms := atom :: !atoms)
          | event (TypeName token) = tyvars := token :: !tyvars
        fun result () =
          if !offset = size shown andalso null (!stack)
          then SOME (!found, !typed, !tyvars, String.extract (shown, !last_stop, NONE))
          else NONE
        fun consume (s :: rest) =
              if not (Substring.isPrefix s (Substring.extract (shown, !offset, NONE))) then NONE
              else
                (offset := !offset + size s;
                 case rest of
                     [] => result ()
                   | id :: more =>
                       let val e = Vector.sub (table, valOf (Int.fromString id) - first)
                       in
                         event e; penultimate := !previous; previous := e; consume more
                       end)
          | consume [] = NONE
      in
        if String.isSubstring "\000" shown then NONE else consume parts
      end
  in (printer, replay) end

fun describe (Free s) = "free " ^ s
  | describe (Bound s) = "bound " ^ s
  | describe (Constant (thy, name)) = thy ^ "$" ^ name

(* goalStack lists every type of a name in its warning, and every
   free variable when the free-variable list is enabled. *)
fun displayed tail ((assumptions, conclusion), typed : atom list, type_names) =
  let
    val lines = String.fields (fn c => c = #"\n") tail
    val all_free = List.exists (String.isPrefix "Free variables:") lines
    fun listed name =
      all_free orelse List.exists (String.isPrefix ("  " ^ name ^ " : ")) lines
    fun annotated (a : atom) =
      List.exists (fn (b : atom) => #symbol a = #symbol b andalso #ty a = #ty b) typed orelse
      (case #symbol a of Free name => listed name | _ => false)
    fun visible_var tm =
      let val (name, ty) = Term.dest_var tm
      in if listed name then Type.type_vars ty else [] end
    val vars = List.concat (map visible_var (Term.free_varsl (conclusion :: assumptions)))
    fun visible ty name =
      List.exists (fn v => name = v) type_names orelse List.exists (fn v => ty = v) vars
  in (annotated, visible) end

fun variable (Constant _) = false
  | variable _ = true

fun difference annotated (a : atom, b : atom) =
  if #token a <> #token b then NONE
  else if #symbol a <> #symbol b andalso
          not (variable (#symbol a) andalso variable (#symbol b)) then
    SOME (describe (#symbol a) ^ " vs " ^ describe (#symbol b))
  else if #ty a <> #ty b then
    let
      val left = Parse.type_to_string (#ty a)
      val right = Parse.type_to_string (#ty b)
    in
      if annotated a orelse annotated b then NONE
      else SOME (#token a ^ " " ^ left ^ " vs " ^ right)
    end
  else NONE

fun first_difference annotated (a :: more, b :: rest) =
      (case difference annotated (a,b) of
           NONE => first_difference annotated (more, rest)
         | some => some)
  | first_difference _ _ = NONE

fun comparisons annotated (entries : expression list) =
  let
    val pairs = ref ([] : (expression * expression * string) list)
    fun contains (outer : expression) (inner : expression) =
      #start outer <= #start inner andalso #finish inner <= #finish outer
    fun compare (a : expression) (b : expression) =
      let
        fun covered (left, right, _) = contains left a andalso contains right b
      in
        if #text a <> #text b orelse Term.aconv (#term a) (#term b) orelse
           List.exists covered (!pairs) then ()
        else
          Option.app (fn why => pairs := (a, b, why) :: !pairs)
            (first_difference annotated (#names a, #names b))
      end
    fun visit [] = ()
      | visit (a :: rest) = (List.app (compare a) rest; visit rest)
    val _ = visit entries
    fun hint (a : expression, _, why) =
      (lookalike, "\"" ^ #text a ^ "\" prints the same but differs: " ^ why)
  in map hint (rev (!pairs)) end

fun hidden visible (entries : expression list) =
  let
    val seen = ref ([] : Type.hol_type list)
    fun missing text (v, notes) =
      if length notes >= 6 orelse List.exists (fn ty => ty = v) (!seen) then notes
      else
        let
          val _ = if length (!seen) >= 256 then raise Limit else seen := v :: !seen
          val s = String.extract (Parse.type_to_string v, 1, NONE)
        in
          if visible v s then notes
          else (hidden_tyvar, "Hidden type variable " ^ s ^ " in \"" ^ text ^ "\"") :: notes
        end
    and collect ({text, term, ...} : expression, notes) =
      List.foldl (missing text) notes (Term.type_vars_in_term term)
  in List.foldl collect [] entries end

fun scan {goals, seconds} =
  let
    val notes = ref ([] : note list)
    val bytes = ref 1536
    val (pp, replay) = recording ()
    fun check (goal as {terms, index, total, shown, ...} : goal) =
      if length (!notes) >= 6 then ()
      else case replay goal of
          NONE => ()
        | SOME (entries, names, variables, tail) =>
            let
              val (annotated, visible) = displayed tail (terms, names, variables)
              val sha256 = digest (HolbuildMismatchReport.normalized shown)
              fun add (kind, text) =
                if length (!notes) >= 6 then ()
                else
                  let
                    val text = HolbuildDiagnosticLimits.utf8_prefix text 240
                    val _ = spend bytes (size text)
                  in notes := {kind = kind, index = index, total = total,
                               sha256 = sha256, text = text} :: !notes end
            in
              List.app add (comparisons annotated entries @ hidden visible entries)
            end

    (* The deadline can kill the printing thread. Restore in the waiter. *)
    val previous = Parse.get_term_printer ()
    fun restore () = ignore (Parse.set_term_printer previous)
    fun run () =
      (ignore (Parse.set_term_printer pp);
       within seconds (fn () => List.app check goals))
  in
    if not (Real.isFinite seconds) orelse seconds <= 0.0 then Omitted "time limit"
    else
      (Portable.finally restore run ();
       if null (!notes) then Omitted "no verified hint" else Notes (rev (!notes)))
  end
  handle Interrupt => raise Interrupt
       | Limit => Omitted "scan limit"
       | _ => Omitted "scan failed"
end
