(* SHA-256 of a canonical sequent. Names include the theories of constants
   and type operators. Bound variables use de Bruijn indices. *)
structure HolbuildFingerprint : sig
  val thm : Thm.thm -> string
  val term : Term.term -> string
  val thm_with_digest : (((string -> unit) -> unit) -> string option) -> Thm.thm -> string
end =
struct

fun str s = Int.toString (size s) ^ ":" ^ s

fun type_parts ty acc =
  if Type.is_vartype ty then str (Type.dest_vartype ty) :: "v" :: acc
  else
    let val {Thy, Tyop, Args} = Type.dest_thy_type ty
    in
      List.foldl (fn (arg, acc) => type_parts arg acc)
                 (":" :: Int.toString (length Args) :: str Tyop :: str Thy :: "t" :: acc) Args
    end

(* dest_abs avoids capture when exposing the standard kernel's bound variables. *)
fun index_of (name, ty) bound =
  let
    fun find _ [] = NONE
      | find i ((b, bty) :: rest) =
          if b = name andalso Type.compare (bty, ty) = EQUAL then SOME i
          else find (i + 1) rest
  in find 0 bound end

fun encode_term type_text emit tm =
  let
    fun visit bound tm =
      case Term.dest_term tm of
          Term.CONST {Thy, Name, Ty} => (emit "c"; emit (str Thy); emit (str Name); emit (type_text Ty))
        | Term.VAR (name, ty) =>
            (case index_of (name, ty) bound of
                 SOME i => (emit "b"; emit (Int.toString i); emit ":")
               | NONE => (emit "f"; emit (str name); emit (type_text ty)))
        | Term.COMB (f, x) => (emit "a"; visit bound f; visit bound x)
        | Term.LAMB (v, body) =>
            let val (name, ty) = Term.dest_var v
            in emit "l"; emit (type_text ty); visit ((name, ty) :: bound) body end
  in visit [] tm end

(* Compare the byte strings without joining shared pieces into separate copies. *)
fun compare_pieces ([], []) = EQUAL
  | compare_pieces ([], _ :: _) = LESS
  | compare_pieces (_ :: _, []) = GREATER
  | compare_pieces (left :: ls, right :: rs) =
      let
        val l = Substring.size left
        val r = Substring.size right
        val n = Int.min (l, r)
      in
        case Substring.compare (Substring.slice (left, 0, SOME n), Substring.slice (right, 0, SOME n)) of
            EQUAL =>
              (case Int.compare (l, r) of
                   LESS => compare_pieces (ls, Substring.triml n right :: rs)
                 | EQUAL => compare_pieces (ls, rs)
                 | GREATER => compare_pieces (Substring.triml n left :: ls, rs))
          | order => order
      end

fun sequent (hyps, concl) write =
  let
    val types = ref (Redblackmap.mkDict Type.compare)
    fun type_text ty =
      case Redblackmap.peek (!types, ty) of
          SOME text => text
        | NONE =>
            let val text = String.concat (rev (type_parts ty []))
            in types := Redblackmap.insert (!types, ty, text); text end
    fun hypothesis tm =
      let val pieces = ref []
      in encode_term type_text (fn s => pieces := Substring.full s :: !pieces) tm;
         rev (!pieces)
      end
    val chunks = ref []
    val bytes = ref 0
    fun flush () =
      if null (!chunks) then ()
      else (write (String.concat (rev (!chunks))); chunks := []; bytes := 0)
    val chunk_limit = 1048576
    fun emit s =
      (if !bytes + size s > chunk_limit then flush () else ();
       if size s >= chunk_limit then write s
       else (chunks := s :: !chunks; bytes := !bytes + size s))
  in
    emit "holbuild-fingerprint-v1\n";
    emit (Int.toString (length hyps));
    emit ":";
    List.app (List.app (emit o Substring.string)) (Listsort.sort compare_pieces (map hypothesis hyps));
    encode_term type_text emit concl;
    flush ()
  end

fun portable_digest produce =
  let
    val hash = Array.fromList HolbuildSha256.initial
    val words = Array.array (64, 0w0 : Word32.word)
    val tail = ref ""
    val bytes = ref (0w0 : LargeWord.word)
    fun feed chunk =
      let
        val text = !tail ^ chunk
        val stop = size text div 64 * 64
        val data = Byte.stringToBytes text
        fun load base i =
          if i < 16 then
            (Array.update (words, i, Word32.fromLarge (PackWord32Big.subVec (data, base + i)));
             load base (i + 1))
          else ()
        fun blocks base =
          if base < stop div 4 then (load base 0; HolbuildSha256.compress (hash, words); blocks (base + 16))
          else ()
      in
        blocks 0;
        tail := String.extract (text, stop, NONE);
        bytes := LargeWord.+ (!bytes, LargeWord.fromInt (size chunk))
      end
    val _ = produce feed
    val bit_length = LargeWord.<< (!bytes, 0w3)
    val carry = size (!tail)
    val padding = (if carry < 56 then 56 else 120) - carry
    val suffix = CharVector.tabulate (padding + 8, fn i =>
      if i = 0 then Char.chr 128
      else if i < padding then Char.chr 0
      else
        Char.chr (LargeWord.toInt (LargeWord.andb (0wxff,
          LargeWord.>> (bit_length, Word.fromInt (8 * (padding + 7 - i)))))))
  in
    feed suffix;
    HolbuildSha256.hex_digest hash
  end

fun thm_with_digest digest th =
  let val produce = sequent (Thm.hyp th, Thm.concl th)
  in case digest produce of SOME hex => hex | NONE => portable_digest produce end

fun thm th = portable_digest (sequent (Thm.hyp th, Thm.concl th))
fun term tm = portable_digest (sequent ([], tm))

end
