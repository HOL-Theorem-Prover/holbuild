(* Retrieval in the HOL worker of holbuild mcp: what the worker's own theorem
   database, definition base and type base know. Nothing here loads a theory:
   what the worker has is what the session has. Every list is ordered by
   theory, then name, and cut to a limit after ordering, so the same query
   gives the same reply. *)

structure HolbuildRetrieval =
struct

(* kind, message: a refusal the worker reports as it stands *)
exception Refuse of string * string

val default_limit = 20
val max_limit = 100
val max_statement_chars = 4000

fun str name text = (name, JSON.STRING text)
fun num name n = (name, JSON.INT (IntInf.fromInt n))
fun flag name b = (name, JSON.BOOL b)

fun message_of e =
  case e of
      Refuse (_, message) => message
    | _ => General.exnMessage e

(* Pattern, occurrence and type search read the current theory segment, and a
   worker started from a checkpoint has none; a scratch segment gives it one.
   It is never exported. *)
fun ensure_segment () =
  (ignore (Theory.current_theory ()))
  handle _ => Theory.new_theory "holmcp_scratch"

(* --- printing ------------------------------------------------------------ *)

(* Cut at a character boundary of UTF-8, not inside one. *)
fun clip text =
  if size text <= max_statement_chars then text
  else
    let
      fun continuation i = Word8.andb (Byte.charToByte (String.sub (text, i)), 0wxC0) = 0wx80
      fun back i = if i > 0 andalso continuation i then back (i - 1) else i
    in
      String.substring (text, 0, back max_statement_chars) ^ " ..."
    end

fun statement tm = clip (Parse.term_to_string tm)
fun typed tm = clip (HOLFlags.with_bflags [(HOLFlags.show_types, true)] Parse.term_to_string tm)
fun type_text ty = Parse.type_to_string ty

(* --- one entry of the theorem database ---------------------------------- *)

fun kind_of class =
  case class of
      DB.Thm => "theorem"
    | DB.Def => "definition"
    | DB.Axm => "axiom"

(* Where HOL recorded the theorem. `file` is the path as recorded, with its
   path variable; `path` is that path resolved on this machine. Where HOL
   recorded nothing, `location` says `unknown`; no script is read to guess. *)
fun source_json (theory, name) loc =
  JSON.OBJECT
    (str "theory" theory :: str "name" name ::
     (case loc of
          DB.Located {scriptpath, linenum, exact} =>
            [str "location" "recorded", str "file" scriptpath,
             str "path" (holpathdb.subst_pathvars scriptpath handle _ => scriptpath),
             num "line" linenum, flag "exact" exact]
        | DB.Unknown => [str "location" "unknown"]))

fun entry_json ((theory, name), (th, class, loc)) =
  JSON.OBJECT [str "name" name, str "theory" theory, str "kind" (kind_of class),
               str "statement" (statement (Thm.concl th)),
               ("source", source_json (theory, name) loc)]

fun public ((key, (th, {private = _, loc, class})) : DB.data) : DB.public_data =
  (key, (th, class, loc))

fun key_order (((t1, n1), _), ((t2, n2), _)) =
  case String.compare (t1, t2) of
      EQUAL => String.compare (n1, n2)
    | other => other

fun ordered entries = Listsort.sort key_order entries

fun clamp limit = if limit < 1 then default_limit else Int.min (limit, max_limit)

(* The first `limit` of a list already in order, and how many there were. *)
fun cut limit items =
  let
    val bound = clamp limit
    val total = length items
  in
    ([num "total" total, num "limit" bound, flag "truncated" (total > bound)],
     if total > bound then List.take (items, bound) else items)
  end

fun in_theory theory entries =
  case theory of
      NONE => entries
    | SOME wanted => List.filter (fn ((t, _), _) => t = wanted) entries

(* --- constants ----------------------------------------------------------- *)

fun mentions constant th =
  Lib.can (HolKernel.find_term (Term.same_const constant)) (Thm.concl th)

fun userdef constant = (DefnBaseCore.lookup_userdef constant) handle _ => NONE

fun constant_kind constant =
  if (TypeBase.is_constructor constant handle _ => false) then "constructor"
  else case userdef constant of
           SOME _ => "defined"
         | NONE => "constant"

fun constant_key constant =
  let val {Thy, Name, ...} = Term.dest_thy_const constant in (Thy, Name) end

fun constant_order (c1, c2) = key_order ((constant_key c1, ()), (constant_key c2, ()))

(* A constant by its name, or by theory$name. More than one theory may have a
   constant of one name: all of them, never one picked silently. *)
fun constants_named text =
  case String.fields (fn c => c = #"$") text of
      [theory, name] =>
        ([Term.prim_mk_const {Thy = theory, Name = name}] handle _ => [])
    | _ => Listsort.sort constant_order (Term.decls text)

(* The theorem that defines a constant: the one its definition registered,
   or else a definition of its theory that mentions it. *)
fun defining_entry constant =
  let
    val (theory, _) = constant_key constant
    fun looked_up key =
      case DB.lookup key of
          SOME (th, {loc, class, ...}) => SOME ((#Thy key, #Name key), (th, class, loc))
        | NONE => NONE
  in
    case userdef constant of
        SOME {thmname, ...} => looked_up thmname
      | NONE =>
          (case ordered (List.filter (fn (_, (th, class, _)) => class = DB.Def andalso mentions constant th)
                                     (List.map public (DB.thy theory))) of
               first :: _ => SOME first
             | [] => NONE)
  end

fun equations constant =
  case userdef constant of
      SOME {thm = DefnBaseCore.STDEQNS th, ...} =>
        List.map (statement o #2 o boolSyntax.strip_forall) (boolSyntax.strip_conj (Thm.concl th))
    | _ => []

fun range ty =
  case Lib.total Type.dom_rng ty of
      SOME (_, result) => range result
    | NONE => ty

fun arguments ty =
  case Lib.total Type.dom_rng ty of
      SOME (argument, result) => argument :: arguments result
    | NONE => []

(* What the type base knows of a datatype; nothing for a type it does not have. *)
fun datatype_rules ty =
  let
    fun rule (name, get) =
      SOME (JSON.OBJECT [str "type" (type_text ty), str "rule" name,
                         str "statement" (statement (Thm.concl (get ty)))])
      handle _ => NONE
  in
    List.mapPartial rule [("induction", TypeBase.induction_of), ("cases", TypeBase.nchotomy_of),
                          ("case_definition", TypeBase.case_def_of),
                          ("distinct", TypeBase.distinct_of), ("injective", TypeBase.one_one_of)]
  end

fun is_constructor constant = TypeBase.is_constructor constant handle _ => false

(* The datatypes a constant is about: the one it builds if it is a
   constructor, the ones it takes as arguments otherwise. *)
fun datatypes_of constant =
  let
    val ty = Term.type_of constant
    val candidates = if is_constructor constant then [range ty] else arguments ty
    fun operator ty = SOME (let val {Thy, Tyop, ...} = Type.dest_thy_type ty in (Thy, Tyop) end) handle _ => NONE
    fun distinct (ty, seen) =
      case operator ty of
          NONE => seen
        | SOME key => if List.exists (fn (k, _) => k = key) seen then seen else seen @ [(key, ty)]
  in
    List.map #2 (List.foldl distinct [] candidates)
  end

fun constant_fields constant =
  let val (theory, name) = constant_key constant
  in [str "name" name, str "theory" theory, str "kind" (constant_kind constant),
      str "type" (type_text (Term.type_of constant))]
  end

fun constant_json constant =
  JSON.OBJECT
    (constant_fields constant @
     [("definition", case defining_entry constant of
                         SOME ((theory, name), _) => JSON.STRING (theory ^ "." ^ name)
                       | NONE => JSON.NULL)])

(* --- search -------------------------------------------------------------- *)

val answered_by = str "answered_by" "session"

fun by_name {name, theory, limit} =
  let
    val (counts, entries) = cut limit (ordered (in_theory theory (DB.find name)))
  in
    [str "by" "name", str "name" name, answered_by] @ counts @
    [("results", JSON.ARRAY (List.map entry_json entries))]
  end

fun parse_type text =
  let val source = if String.isPrefix ":" text then text else ":" ^ text
  in Parse.Type [QUOTE source] end
  handle e => raise Refuse ("parse_failed", "the type did not parse: " ^ message_of e)

fun parse_term text =
  Parse.Term [QUOTE text]
  handle e => raise Refuse ("parse_failed", "the term did not parse: " ^ message_of e)

fun by_type {ty, theory, limit} =
  let
    val _ = ensure_segment ()
    val wanted = parse_type ty
    val found = case theory of
                    SOME name => DB.find_consts_thy [name] wanted
                  | NONE => DB.find_consts wanted
    val (counts, constants) = cut limit (Listsort.sort constant_order found)
  in
    [str "by" "type", str "type" (type_text wanted), answered_by] @ counts @
    [("results", JSON.ARRAY (List.map constant_json constants))]
  end

(* Where a pattern matched: the conclusion itself, under its quantifiers and
   the hypotheses of an implication (a rewrite or rule of that shape), or only
   a subterm of it. *)
fun matches_conclusion wanted th =
  let
    val body = #2 (boolSyntax.strip_forall (Thm.concl th))
    val conclusion = #2 (boolSyntax.strip_imp_only body)
  in
    Lib.can (Term.match_term wanted) body orelse Lib.can (Term.match_term wanted) conclusion
  end

(* Theorems with a subterm that the pattern matches (DB.match), each marked
   with where it matched. The pattern is matched with its types, so the reply
   shows it as it was parsed. *)
fun by_pattern {pattern, theory, limit} =
  let
    val _ = ensure_segment ()
    val wanted = parse_term pattern
    val found = DB.match (case theory of SOME name => [name] | NONE => []) wanted
    val (counts, entries) = cut limit (ordered found)
    fun result (entry as (_, (th, _, _))) =
      case entry_json entry of
          JSON.OBJECT fields =>
            JSON.OBJECT (fields @ [str "at" (if matches_conclusion wanted th then "conclusion" else "subterm")])
        | other => other
  in
    [str "by" "pattern", str "pattern" (typed wanted), answered_by] @ counts @
    [("results", JSON.ARRAY (List.map result entries))]
  end

(* --- one constant -------------------------------------------------------- *)

fun resolve text =
  case constants_named text of
      [] => raise Refuse ("not_found", "no constant named " ^ text ^ " in this session")
    | found => found

fun definition_json constant =
  let
    val built = if is_constructor constant then [range (Term.type_of constant)] else []
    fun rules name get =
      List.mapPartial (fn ty => SOME (statement (Thm.concl (get ty))) handle _ => NONE) built
    val recursion =
      case (DefnBaseCore.lookup_indn constant handle _ => NONE) of
          SOME (th, _) => [statement (Thm.concl th)]
        | NONE => []
    fun texts items = JSON.ARRAY (List.map JSON.STRING items)
  in
    JSON.OBJECT
      (constant_fields constant @
       [("definition", case defining_entry constant of
                           SOME entry => entry_json entry
                         | NONE => JSON.NULL),
        ("equations", texts (equations constant)),
        ("induction", texts (recursion @ rules "induction" TypeBase.induction_of)),
        ("cases", texts (rules "cases" TypeBase.nchotomy_of @
                         rules "case_definition" TypeBase.case_def_of))])
  end

fun definition {constant} =
  [str "constant" constant, answered_by,
   ("constants", JSON.ARRAY (List.map definition_json (resolve constant)))]

(* The facts around a constant: the theorems of its own theory that mention
   it, those of them its theory exports as rewrites, and the rules of the
   datatypes it is about. Uses elsewhere are a pattern search. *)
fun related_json limit constant =
  let
    val (theory, name) = constant_key constant
    val mine = ordered (List.filter (fn (_, (th, _, _)) => mentions constant th)
                                    (List.map public (List.filter (fn (_, (_, {private, ...})) => not private)
                                                                  (DB.thy theory))))
    val (counts, entries) = cut limit mine
    val exported =
      List.mapPartial (fn ThmSetData.ADD ({Thy, Name}, th) =>
                            if mentions constant th then SOME (Thy ^ "." ^ Name) else NONE
                        | _ => NONE)
                      (ThmSetData.theory_data {settype = "simp", thy = theory} handle _ => [])
  in
    JSON.OBJECT
      (constant_fields constant @ counts @
       [("theorems", JSON.ARRAY (List.map entry_json entries)),
        ("rewrites", JSON.ARRAY (List.map JSON.STRING (Listsort.sort String.compare exported))),
        ("datatype", JSON.ARRAY (List.concat (List.map datatype_rules (datatypes_of constant))))])
  end

fun related {constant, limit} =
  [str "constant" constant, answered_by,
   ("constants", JSON.ARRAY (List.map (related_json limit) (resolve constant)))]


(* --- candidates for a goal ----------------------------------------------- *)

(* A suggestion, never a claim that a tactic applies: a theorem is a candidate
   when the left side of one of its equations (or, for a conclusion that is
   not an equation, the conclusion itself) matches a subterm of the goal's
   conclusion with the same head constant. *)
val ranked_by =
  "first-order match of a theorem's rewrite left side (or non-equational conclusion), " ^
  "under its quantifiers and hypotheses, against the subterms of the first goal's conclusion " ^
  "with the same head constant (subterms of function type are skipped); ordered by: more constants " ^
  "in the matched left side first (specific before generic), then matched the whole conclusion, " ^
  "then larger matched subterm, then fewer hypotheses, then theory, then name. " ^
  "Hypotheses of the goal are not searched."

fun head_key tm =
  let val (f, _) = boolSyntax.strip_comb tm
  in if Term.is_const f then SOME (constant_key f) else NONE end

(* How specific a left side is: the constants it mentions. *)
fun specificity side = length (HolKernel.find_terms Term.is_const side)

fun rule_parts th =
  List.map (fn c =>
              let
                val body = #2 (boolSyntax.strip_forall c)
                val (hyps, conclusion) = boolSyntax.strip_imp_only body
                val conclusion = #2 (boolSyntax.strip_forall conclusion)
                val (side, use) = if boolSyntax.is_eq conclusion
                                  then (boolSyntax.lhs conclusion, "rewrite")
                                  else (conclusion, "rule")
              in (side, use, length hyps) end)
           (boolSyntax.strip_conj (Thm.concl th))

fun applicable {goals, limit} =
  case goals of
      [] => raise Refuse ("no_goals", "the state has no goals")
    | (_, goal) :: _ =>
        let
          val body = #2 (boolSyntax.strip_forall goal)
          val subterms = HolKernel.find_terms
                           (fn t => head_key t <> NONE andalso not (Lib.can Type.dom_rng (Term.type_of t)))
                           body
          val heads = List.mapPartial head_key subterms
          fun has_head key = List.exists (fn k => k = key) heads
          fun best_match th =
            let
              fun one (side, use, nhyps) =
                case head_key side of
                    NONE => NONE
                  | SOME key =>
                      if not (has_head key) then NONE
                      else
                        let
                          val hits = List.filter (fn t => head_key t = SOME key andalso Lib.can (Term.match_term side) t) subterms
                          val sized = Listsort.sort (fn (a, b) => Int.compare (HolKernel.term_size b, HolKernel.term_size a)) hits
                        in
                          case sized of
                              [] => NONE
                            | t :: _ => SOME (specificity side, Term.aconv t body, HolKernel.term_size t, nhyps, use, t)
                        end
              fun better (NONE, b) = b
                | better (a, NONE) = a
                | better (a as SOME (c1, w1, s1, h1, _, _), b as SOME (c2, w2, s2, h2, _, _)) =
                    if c1 <> c2 then (if c1 > c2 then a else b)
                    else if w1 <> w2 then (if w1 then a else b)
                    else if s1 <> s2 then (if s1 > s2 then a else b)
                    else if h2 < h1 then b else a
            in
              List.foldl (fn (part, acc) => better (acc, one part)) NONE (rule_parts th)
            end
          val candidates =
            List.mapPartial (fn (key, (th, {private, loc, class})) =>
                               if private then NONE
                               else case (best_match th handle _ => NONE) of
                                        SOME m => SOME (m, (key, (th, class, loc)))
                                      | NONE => NONE)
                            (DB.listDB ())
          fun rank ((((c1, w1, s1, h1, _, _), e1), ((c2, w2, s2, h2, _, _), e2))) =
            if c1 <> c2 then Int.compare (c2, c1)
            else if w1 <> w2 then (if w1 then LESS else GREATER)
            else if s1 <> s2 then Int.compare (s2, s1)
            else if h1 <> h2 then Int.compare (h1, h2)
            else key_order (e1, e2)
          val (counts, chosen) = cut limit (Listsort.sort rank candidates)
          fun result ((_, whole, _, nhyps, use, t), entry) =
            case entry_json entry of
                JSON.OBJECT fields =>
                  JSON.OBJECT (fields @ [str "at" (if whole then "conclusion" else "subterm"),
                                         str "use" use, num "hypotheses" nhyps,
                                         str "matched" (statement t)])
              | other => other
        in
          [str "goal" (statement goal), str "ranked_by" ranked_by, answered_by] @ counts @
          [("results", JSON.ARRAY (List.map result chosen))]
        end

end
