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
  type goal = {index : int, total : int, shown : string, render : (string -> unit) -> unit}
  datatype result = Notes of note list | Omitted of string
  val scan : {goals : goal list, seconds : real} -> result
end =
struct

datatype kind = lookalike | hidden_tyvar | match_mismatch
type note = {kind : kind, index : int, total : int, sha256 : string, text : string}
type goal = {index : int, total : int, shown : string, render : (string -> unit) -> unit}
datatype result = Notes of note list | Omitted of string
exception Limit

datatype symbol = Free of string | Bound of string | Constant of string * string
type atom = {symbol : symbol, ty : Type.hol_type, token : string}
datatype event = Start of Term.term | Stop | Name of atom | TypeName of string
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
fun prepare (types, terms) mark exhausted =
  let
    val {add_break, add_newline, add_string, add_xstring, ustyle, ublock, extras} =
      !Parse.current_backend
    fun tagged (x as {s, ann, ...} : term_pp_types.xstring) =
      case Option.mapPartial (annotation s) ann of
          NONE => add_xstring x
        | SOME e => smpp.>> (mark e, add_xstring x)
    val backend = {add_break = add_break, add_newline = add_newline, add_string = add_string,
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
      if Term.is_var tm orelse Term.is_const tm then
        Parse.mlower (smpp.>> (mark (Start tm), smpp.>> (pp tm, mark Stop)))
      else Parse.mlower (pp tm)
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
              in stack := tl (!stack); record tm start n end
          | event (Name atom) =
              (typed := (atom, !offset + size (#token atom)) :: !typed;
               count := !count + 1; atoms := atom :: !atoms)
          | event (TypeName token) = tyvars := token :: !tyvars
        fun result () =
          if !offset = size shown andalso null (!stack)
          then SOME (!found, !typed, !tyvars)
          else NONE
        fun consume (s :: rest) =
              if not (Substring.isPrefix s (Substring.extract (shown, !offset, NONE))) then NONE
              else
                (offset := !offset + size s;
                 case rest of
                     [] => result ()
                   | id :: more => (event (Vector.sub (table, valOf (Int.fromString id) - first)); consume more))
          | consume [] = NONE
      in
        if String.isSubstring "\000" shown then NONE else consume parts
      end
  in (printer, replay) end

fun describe (Free s) = "free " ^ s
  | describe (Bound s) = "bound " ^ s
  | describe (Constant (thy, name)) = thy ^ "$" ^ name

fun compact text = String.concat (String.tokens Char.isSpace text)

(* The free-variable list is printed by goalStack, outside the term
   backend. Here a whole entry is made of a name, a break and a type. *)
fun free_variables shown =
  let
    val header = "\n\nFree variables:"
    val (_, suffix) = Substring.position header (Substring.full shown)
    val body = Substring.string (Substring.triml (size header) suffix)
    fun normalize c = if Char.isSpace c then #" " else c
    fun split text =
      let val (row, more) = Substring.position "  " text
      in
        if Substring.isEmpty more then [compact (Substring.string row)]
        else compact (Substring.string row) :: split (Substring.dropl Char.isSpace more)
      end
  in split (Substring.full (String.map normalize body)) end

fun displayed shown (names : (atom * int) list, type_names) =
  let
    val frees = free_variables shown
    fun matches (a : atom) (b : atom, offset) =
      #symbol a = #symbol b andalso #ty a = #ty b andalso
      Substring.isPrefix ":" (Substring.dropl Char.isSpace (Substring.extract (shown, offset, NONE)))
    fun annotated (a : atom) =
      List.exists (matches a) names orelse
      (case #symbol a of
           Free name => List.exists (fn row => row = name ^ compact (Parse.type_to_string (#ty a))) frees
         | _ => false)
    fun tv name =
      List.exists (fn v => name = v) type_names orelse
      List.exists (fn row =>
        case String.fields (fn c => c = #":") row of
            [_, ty] => List.exists (fn v => name = v)
              (String.tokens (Char.contains "()->#,;[].") ty)
          | _ => false) frees
  in (annotated, tv) end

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
          val s = PP.pp_to_string 240 Parse.pp_type_without_colon v
        in
          if visible s then notes
          else (hidden_tyvar, "Hidden type variable " ^ s ^ " in \"" ^ text ^ "\"") :: notes
        end
    and collect ({text, term, ...} : expression, notes) =
      List.foldl (missing text) notes (Term.type_vars_in_term term)
  in List.foldl collect [] entries end

fun normalized text =
  let
    fun line s =
      if String.isSuffix "\r" s then String.substring (s, 0, size s - 1) else s
    val lines = map line (String.fields (fn c => c = #"\n") text)
    fun trim (s :: rest) = if CharVector.all Char.isSpace s then trim rest else s :: rest
      | trim [] = []
  in String.concatWith "\n" (rev (trim (rev lines))) end

fun scan {goals, seconds} =
  let
    val notes = ref ([] : note list)
    val bytes = ref 1536
    val (pp, replay) = recording ()
    fun check (goal as {index, total, shown, ...} : goal) =
      if length (!notes) >= 6 then ()
      else case replay goal of
          NONE => ()
        | SOME (entries, names, variables) =>
            let
              val (annotated, visible) = displayed shown (names, variables)
              val sha256 = digest (normalized shown)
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
