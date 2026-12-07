(* SHA-256 of a canonical sequent. Names include the theories of constants
   and type operators. Bound variables use de Bruijn indices. *)
structure HolbuildFingerprint : sig
  val thm : Thm.thm -> string
  val term : Term.term -> string
  val thm_with_digest : (((string -> unit) -> unit) -> string option) -> Thm.thm -> string
end =
struct

fun str s = Int.toString (size s) ^ ":" ^ s

datatype piece = Text of string | Parts of piece list | Visit of (string * Type.hol_type) list * Term.term

(* Keep common types cheap to emit and preserve sharing in larger ones. *)
fun type_pieces () =
  let
    val types = ref (Redblackmap.mkDict Type.compare)
    val flat_budget = ref 8388608
    fun join pieces =
      let
        val quota = Int.min (65536, !flat_budget)
        fun small [] left acc =
              (flat_budget := !flat_budget - (quota - left); Text (String.concat (rev acc)))
          | small (Text s :: rest) left acc =
              if size s <= left then small rest (left - size s) (s :: acc)
              else Parts pieces
          | small _ _ _ = Parts pieces
      in small pieces quota [] end
    fun encode ty =
      case Redblackmap.peek (!types, ty) of
          SOME piece => piece
        | NONE =>
            let
              val piece =
                if Type.is_vartype ty then Text ("v" ^ str (Type.dest_vartype ty))
                else
                  let val {Thy, Tyop, Args} = Type.dest_thy_type ty
                      val head = "t" ^ str Thy ^ str Tyop ^ Int.toString (length Args) ^ ":"
                  in join (Text head :: map encode Args) end
            in types := Redblackmap.insert (!types, ty, piece); piece end
  in encode end

(* dest_abs avoids capture when exposing the standard kernel's bound variables. *)
fun index_of (name, ty) bound =
  let
    fun find _ [] = NONE
      | find i ((b, bty) :: rest) =
          if b = name andalso Type.compare (bty, ty) = EQUAL then SOME i
          else find (i + 1) rest
  in find 0 bound end

fun sequent (hyps, concl) write =
  let
    val type_encoding = type_pieces ()
    fun next [] = NONE
      | next ([] :: rest) = next rest
      | next ((Text s :: todo) :: rest) = SOME (s, todo :: rest)
      | next ((Parts pieces :: todo) :: rest) = next (pieces :: todo :: rest)
      | next ((Visit (bound, tm) :: todo) :: rest) =
          let
            val pieces =
              case Term.dest_term tm of
                  Term.CONST {Thy, Name, Ty} =>
                    Text "c" :: Text (str Thy) :: Text (str Name) :: type_encoding Ty :: todo
                | Term.VAR (name, ty) =>
                    (case index_of (name, ty) bound of
                         SOME i => Text "b" :: Text (Int.toString i) :: Text ":" :: todo
                       | NONE => Text "f" :: Text (str name) :: type_encoding ty :: todo)
                | Term.COMB (f, x) => Text "a" :: Visit (bound, f) :: Visit (bound, x) :: todo
                | Term.LAMB (v, body) =>
                    let val binder as (_, ty) = Term.dest_var v
                    in Text "l" :: type_encoding ty :: Visit (binder :: bound, body) :: todo end
          in next (pieces :: rest) end

    fun start tm = [[Visit ([], tm)]]

    fun slice_next todo = Option.map (fn (s, rest) => (Substring.full s, rest)) (next todo)

    fun compare (NONE, NONE) = EQUAL
      | compare (NONE, SOME _) = LESS
      | compare (SOME _, NONE) = GREATER
      | compare (SOME (left, ls), SOME (right, rs)) =
          let
            val l = Substring.size left
            val r = Substring.size right
            val n = Int.min (l, r)
          in
            case Substring.compare (Substring.slice (left, 0, SOME n), Substring.slice (right, 0, SOME n)) of
                EQUAL =>
                  (case Int.compare (l, r) of
                       LESS => compare (slice_next ls, SOME (Substring.triml n right, rs))
                     | EQUAL => compare (slice_next ls, slice_next rs)
                     | GREATER => compare (SOME (Substring.triml n left, ls), slice_next rs))
              | order => order
          end

    val chunks = ref []
    val bytes = ref 0
    fun flush () =
      if null (!chunks) then ()
      else (write (String.concat (rev (!chunks))); chunks := []; bytes := 0)
    val chunk_limit = 1048576
    fun write_slices s offset =
      if size s - offset > chunk_limit then
        (write (String.substring (s, offset, chunk_limit)); write_slices s (offset + chunk_limit))
      else write (String.extract (s, offset, NONE))
    fun emit s =
      (if size s > chunk_limit - !bytes then flush () else ();
       if size s > chunk_limit then write_slices s 0
       else (chunks := s :: !chunks; bytes := !bytes + size s))
    fun encode todo =
      case next todo of
          NONE => ()
        | SOME (s, rest) => (emit s; encode rest)
    fun compare_hyp (left, right) = compare (slice_next (start left), slice_next (start right))
  in
    emit "holbuild-fingerprint-v1\n";
    emit (Int.toString (length hyps));
    emit ":";
    List.app (encode o start) (Listsort.sort compare_hyp hyps);
    encode (start concl);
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
