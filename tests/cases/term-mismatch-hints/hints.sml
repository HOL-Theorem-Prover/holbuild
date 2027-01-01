val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
fun load name = use (OS.Path.concat (root, "sml/" ^ name ^ ".sml"));
val _ = List.app load ["sha256", "diagnostic_limits"];

val preparations = ref 0;
structure term_pp =
struct
  open term_pp
  fun pp_term tmG tyG backend =
    (preparations := !preparations + 1; term_pp.pp_term tmG tyG backend)
end;
val _ = load "mismatch_report";
val _ = load "term_mismatch_hints";

val modern = Option.isSome (#lookupStruct PolyML.globalNameSpace "HOLFlags");
val flags = if modern then "HOLFlags" else "Feedback";
val types = if modern then "PP.types" else "types";
val setup = TextIO.openString
  ("fun level () = " ^ flags ^ ".current_trace \"" ^ types ^ "\"; " ^
   "fun typed run = " ^ flags ^ ".trace (\"" ^ types ^ "\", 1) run (); " ^
   "fun hide_assumptions run = " ^ flags ^ ".trace (\"Goalstack.howmany_printed_assums\", 0) run (); " ^
   "fun fvs run = " ^ flags ^ ".trace (\"Goalstack.print_goal_fvs\", 1) run ();");
val _ = while not (TextIO.endOfStream setup) do PolyML.compiler (fn () => TextIO.input1 setup, []) ();

structure Hints = HolbuildTermMismatchHintsOf
  (val within = fn _ => fn run => run ()
   val digest = HolbuildSha256.string_hex
   val show_types = level);
open HolKernel Parse boolLib bossLib;

fun require label ok = if ok then () else raise Fail label;

fun display g =
  let
    fun render emit = PP.prettyPrint (emit, 100) (goalStack.std_pp_goal g)
    val parts = ref []
    val _ = render (fn s => parts := s :: !parts)
  in {terms = g, index = 0, total = 0, shown = String.concat (rev (!parts)), render = render} end;

fun scan rows =
  case Hints.scan {goals = rows, seconds = 0.5} of
      Hints.Notes notes => notes
    | Hints.Omitted _ => [];

fun check label fragments g =
  let
    val row = display g
    val notes = scan [row]
    val expected = HolbuildSha256.string_hex (String.substring (#shown row, 0, size (#shown row) - 1))
    fun right ({sha256, kind, text, ...} : Hints.note) =
      kind = Hints.lookalike andalso sha256 = expected andalso
      List.all (fn word => String.isSubstring word text) fragments
  in
    require (label ^ ": " ^ #shown row ^ String.concatWith ", " (map #text notes))
      (List.exists right notes)
  end;

fun quiet label g = require label (null (scan [display g]));

val a = ``I (ARB:num) = I ARB``;
val b = ``I (ARB:num list) = I ARB``;
val _ = temp_overload_on ("f", ``I``);
val _ = temp_overload_on ("x", ``ARB``);
val same = ([a], b);
val _ = check "distinct types" ["f x = f x", "num list", "num"] same;
val _ = typed (fn () => quiet "types shown" same);
val _ = check "types off again" ["f x = f x"] same;
val _ = check "assumptions" ["f x = f x"] ([a, b], boolSyntax.T);

val _ = hide_assumptions (fn () => quiet "omitted assumptions" same);
val plain = display same;
val typed_row = typed (fn () => display same);
val _ = preparations := 0;
val _ = require "flag change inside one scan"
  (not (null (scan [plain, {terms = same, index = 2, total = 2, shown = #shown typed_row,
    render = fn emit => typed (fn () => #render typed_row emit)}])) andalso !preparations = 2);

val _ = temp_overload_on ("g", ``SUC``);
val _ = temp_overload_on ("g", ``PRE``);
val succ = ``SUC n``;
val pred = ``PRE n``;
val g : goal = ([], mk_eq (succ, pred));
val _ = check "two constants" ["g n", "SUC", "PRE"] g;

val argument = mk_var (String.implode (List.tabulate (60, fn _ => #"n")), numSyntax.num);
val lhs = mk_comb (Term.rator succ, argument);
val rhs = mk_comb (Term.rator pred, argument);
val long_equality = mk_eq (lhs, rhs);
fun indent_nested _ _ sysprint (pp : term_pp_types.ppstream_funs) gravs depth tm =
  smpp.>> (#add_string pp (String.implode (List.tabulate (90, fn _ => #"x"))),
    smpp.>> (#add_break pp (1, 2),
      sysprint {gravs = gravs, binderp = false, depth = depth} (rand tm)));
val pretty_goal : goal = ([], boolSyntax.mk_neg long_equality);
val pattern = boolSyntax.mk_neg (mk_eq (mk_var ("x", numSyntax.num), mk_var ("y", numSyntax.num)));
val _ = Parse.temp_add_user_printer ("test nested indentation", pattern, indent_nested);
val _ = check "nested break indentation" ["SUC", "PRE"] pretty_goal;
val _ = Parse.temp_remove_user_printer ("test nested indentation", pattern);

val _ = check "LET fallback" ["g n", "SUC", "PRE"] ([``bool$LET (h:num -> bool) 0``], #2 g);
val nested = scan [display ([``!x:num. I x = x``], ``!x:bool. I x = x``)];
val _ = require "outermost only" (length nested = 1);
val independent = scan [display ([``LENGTH ([]:num list) = 1``, ``LENGTH ([]:bool list) = 1``,
  ``NULL ([]:num list)``], ``NULL ([]:bool list)``)];
val _ = require "two independent pairs"
  (length (List.filter (fn {kind, ...} => kind = Hints.lookalike) independent) = 2);
val _ = check "free and bound" ["LENGTH", "num", "bool"]
  ([``z + LENGTH ([]:num list) = 5``], ``!z. z + LENGTH ([]:bool list) = 5``);
val _ = fvs (fn () => check "unrelated type annotation" ["num", "bool"]
  ([``LENGTH ([]:num list) = 1``, ``(zmax:num) = 0``], ``LENGTH ([]:bool list) = 1``));
val xi = Term.mk_var ("\206\190", Term.type_of (Term.rand succ));
val _ = check "Unicode" ["g \206\190", "SUC", "PRE"]
  ([], mk_eq (Term.mk_comb (Term.rator succ, xi), Term.mk_comb (Term.rator pred, xi)));
val _ = typed (fn () => check "same type" ["SUC", "PRE"] ([], ``SUC 0 = PRE 0``));
val variable = Term.mk_comb (Term.mk_var ("g", Term.type_of ``SUC``), Term.rand succ);
val _ = check "constant vs free" ["g n", "free g", "SUC"]
  ([], mk_eq (succ, variable));
val _ = quiet "different names" ([], ``(\x:num. x) = (\y:num. y)``);
val _ = quiet "operator" ([``x + y = 1``], ``p + q = 2``);
val polymorphic : goal = ([], ``LENGTH [] = 0``);
val _ = require "hidden" (List.exists (fn {kind, ...} => kind = Hints.hidden_tyvar)
  (scan [display polymorphic]));
val _ = fvs (fn () => require "bound variable omitted from the free list"
  (List.exists (fn {kind, ...} => kind = Hints.hidden_tyvar)
    (scan [display ([], ``!z:'a. z = z /\ y``)])));
val _ = hide_assumptions (fn () =>
  (fvs (fn () => quiet "listed hidden assumption"
     ([``NULL (xs:'a list)``], #2 polymorphic));
   quiet "warning from hidden assumptions"
     ([``NULL (xs:'a list)``, ``xs:bool``], #2 polymorphic)));
val alpha = Term.mk_var ("\206\177", bool);
val _ = require "variable named alpha" (List.exists (fn {kind, ...} => kind = Hints.hidden_tyvar)
  (scan [display ([alpha], #2 polymorphic)]));
val _ = typed (fn () => quiet "earlier annotations" ([], ``!z:'a. I z = z``));
val _ = fvs (fn () => quiet "free variables" ([], ``(h:'a -> bool) y``));
val _ = Portable.with_flag (Globals.max_print_depth, 1) (quiet "depth") g;
val {shown, render, ...} = display g;
fun altered text = {terms = g, index = 0, total = 0, shown = text, render = render};
val _ = require "cut" (null (scan [altered (String.substring (shown, 0, 4))]));
val _ = require "mismatch" (null (scan [altered (shown ^ " ")]));
val _ = require "normalized digest" (List.exists
  (fn {sha256, ...} => sha256 = HolbuildSha256.string_hex (String.substring (shown, 0, size shown - 1)))
  (scan [{terms = g, index = 0, total = 0, shown = shown ^ "\r\n \r\n",
          render = fn emit => (render emit; emit "\r\n \r\n")}]));
val _ = Portable.with_flag (Globals.max_print_depth, 1) (quiet "assumption depth") same;
val previous = Parse.set_term_printer (fn _ => PP.add_string "custom");
fun broken _ = raise Fail "replay failed";
val _ = require "error" (null (scan [altered shown, {terms = g, index = 2, total = 2, shown = shown, render = broken}]));
fun interrupted _ = raise Interrupt;
val _ = require "propagate interrupt"
  ((ignore (scan [{terms = g, index = 0, total = 0, shown = shown, render = interrupted}]); false)
   handle Interrupt => true);
val _ = require "restore after failure" (Parse.term_to_string succ = "custom");
val _ = require "custom" (not (null (scan [altered shown])) andalso Parse.term_to_string succ = "custom");
val _ = ignore (Parse.set_term_printer previous);

val large = display (List.tabulate (50, fn _ => a), b);
val _ = preparations := 0;
val start = Time.now ();
val result = scan [large];
val ms = Time.toMilliseconds (Time.- (Time.now (), start));
val _ = print ("50 assumptions: " ^ LargeInt.toString ms ^ " ms, " ^
               Int.toString (!preparations) ^ " printer preparations\n");
val _ = require "printer cost" (!preparations = 1 andalso ms < 500 andalso not (null result));
val _ = require "expression bound" (null (scan [display (List.tabulate (257, fn _ => a), b)]));
val _ = quiet "node limit" (List.tabulate (100, fn _ => list_mk_conj (List.tabulate (50, fn _ => a))), b);
val lists : goal = ([], ``NULL (xs:'a list)``);
val both = ([``(p:'a -> bool) n``], ``(p:'b -> bool) n``);
val cons = ([``!fs. LENGTH::fs = [(LENGTH:num list->num)]``, ``LENGTH ([]:num list) = 1``],
            ``LENGTH ([]:bool list) = 1``);
val _ = fvs (fn () => quiet "list type" lists);
val _ = check "cons" ["LENGTH", "num", "bool"] cons;
val _ = quiet "same-name warning" both;
val _ = fvs (fn () => quiet "wrapped list" ([], ``NULL (xs:'a list list list list list list list list list list list list list list list list list list list list list list list list list)``));
val _ = Portable.with_flag (Parse.current_backend, PPBackEnd.vt100_terminal)
  (fn () => (typed (fn () => quiet "styled binder" ([], ``!z:'a. I z = z``));
             fvs (fn () => (quiet "styled list" lists; quiet "styled warning" both)))) ();
val wrapped = ([``(p:'a # num list # bool list -> bool) n``], ``(p:bool -> bool) n``);
val _ = Portable.with_flag (Globals.linewidth, 18) (quiet "wrapped warning") wrapped;
val _ = new_theory "MismatchHints";
val _ = new_type ("table", 2);
val table_goal = ([``(p:('a,num) table -> bool) n``], ``(p:(bool,num) table -> bool) n``);
val _ = quiet "binary type" table_goal;
val binders = ([``!x:num. p x /\ (p x \/ p x)``], ``!x:bool. p x /\ (p x \/ p x)``);
val update = ([``!g. (LENGTH :> g) = 0``, ``LENGTH ([]:num list) = 1``], #2 cons);
fun annotations () =
  (typed (fn () => quiet "typed binders" binders);
   check "update" ["LENGTH", "num", "bool"] update);
val _ = typed (fn () => quiet "application result" ([], ``!x:num. I (I x) = x``));
val _ = annotations ();
val _ = fvs (fn () => (annotations (); quiet "binary list" table_goal; quiet "long list" wrapped));
val _ = Portable.with_flag (Parse.current_backend, PPBackEnd.vt100_terminal) annotations ();
val _ = Portable.with_flag (Parse.current_backend, PPBackEnd.html_terminal)
  (fn () => (typed (fn () => quiet "html binder" ([], ``!z:'a. I z = z``));
             fvs (fn () => quiet "html list" lists);
             require "html hidden" (List.exists (fn {kind, ...} => kind = Hints.hidden_tyvar)
               (scan [display polymorphic])))) ();
val _ = temp_clear_overloads_on "g";
val _ = hide "SUC";
val _ = hide "PRE";
val _ = require "qualified names" (String.isSubstring "$" (#shown (display g)));
val _ = quiet "qualified" g;
