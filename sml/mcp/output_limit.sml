(* Cutting a list of goals to fit a total JSON text budget (mcp design
   §7.4). A goal here is the JSON value the worker already produces for it
   ({hyps, concl}); the caller supplies the goal values so this module stays
   independent of HOL and loads both in the worker and in the supervisor.
   When everything fits the answer is {"goals": [...], "cut": false};
   otherwise goals are dropped from the middle first and then long strings
   and arrays are cut in the middle, and "cut" is true. *)
structure HolbuildMcpOutputLimit =
struct

type goal = JSON.value

fun json_size value = size (HolbuildMcpJson.encode value)

fun drop_middle xs =
  let val n = length xs
  in if n <= 1 then xs
     else let val i = n div 2
          in List.take (xs, i) @ List.drop (xs, i + 1) end
  end

(* S with its middle removed, keeping its first and last parts. *)
fun middle_cut s keep =
  if size s <= keep then s
  else if keep <= 3 then String.substring (s, 0, keep)
  else
    let
      val room = keep - 3
      val head = room div 2
      val tail = room - head
    in
      String.substring (s, 0, head) ^ "..." ^
      String.substring (s, size s - tail, tail)
    end

(* Replace the first array of more than one element by itself with its middle
   element dropped. *)
fun drop_middle_array_once value =
  let
    val done = ref false
    fun walk v =
      case v of
          JSON.ARRAY items =>
            if not (!done) andalso length items > 1 then
              (done := true; JSON.ARRAY (drop_middle items))
            else JSON.ARRAY (map walk items)
        | JSON.OBJECT fields =>
            JSON.OBJECT (map (fn (key, x) => (key, walk x)) fields)
        | _ => v
    val v = walk value
  in if !done then SOME v else NONE end

fun max_string_length value =
  let
    fun scan v best =
      case v of
          JSON.STRING s => Int.max (best, size s)
        | JSON.ARRAY items => List.foldl (fn (x, b) => scan x b) best items
        | JSON.OBJECT fields => List.foldl (fn ((_, x), b) => scan x b) best fields
        | _ => best
  in
    case scan value 0 of
        0 => NONE
      | n => SOME n
  end

(* Cut the first JSON string of length LEN in its middle, to KEEP bytes. *)
fun cut_first_string value len keep =
  let
    val done = ref false
    fun walk v =
      case v of
          JSON.STRING s =>
            if not (!done) andalso size s = len then
              (done := true; JSON.STRING (middle_cut s keep))
            else v
        | JSON.ARRAY items => JSON.ARRAY (map walk items)
        | JSON.OBJECT fields =>
            JSON.OBJECT (map (fn (key, x) => (key, walk x)) fields)
        | _ => v
    val v = walk value
  in if !done then SOME v else NONE end

fun shrink_value max_chars value =
  let
    fun loop v =
      if json_size v <= max_chars then v
      else
        case drop_middle_array_once v of
            SOME v' => loop v'
          | NONE =>
              (case max_string_length v of
                   NONE => v
                 | SOME len =>
                     let
                       val excess = Int.max (1, json_size v - max_chars)
                       val keep = Int.max (0, len - excess)
                     in
                       case cut_first_string v len keep of
                           NONE => v
                         | SOME v' =>
                             if json_size v' < json_size v then loop v' else v
                     end)
  in loop value end

fun goals max_chars (items : goal list) =
  let
    fun assemble values cut =
      JSON.OBJECT [("goals", JSON.ARRAY values), ("cut", JSON.BOOL cut)]
    val empty = assemble [] true
    val full = assemble (map (fn x => x) items) false
  in
    if json_size empty > max_chars then empty
    else if json_size full <= max_chars then full
    else
      let
        fun drop values =
          let val out = assemble values true
          in
            if json_size out <= max_chars then out
            else if length values > 2 then drop (drop_middle values)
            else
              let val trimmed = shrink_value max_chars out
              in
                if json_size trimmed <= max_chars then trimmed
                else if length values > 1 then drop (List.take (values, 1))
                else empty
              end
          end
      in drop items end
  end

(* A single message cut in the middle to at most max_chars bytes of JSON. *)
fun cut_text max_chars text =
  let val value = JSON.STRING text
  in
    if json_size value <= max_chars then text
    else case shrink_value max_chars value of
             JSON.STRING s => s
           | _ => ""
  end


(* --- whole answers ------------------------------------------------------- *)

(* Top-level answer fields that are hashes and are never cut. *)
fun hash_key key = key = "file_hash" orelse key = "text_hash"

(* Set a top-level field on an answer object, replacing any existing one. *)
fun set_top key value (JSON.OBJECT fields) =
      JSON.OBJECT
        (if List.exists (fn (k, _) => k = key) fields then
           List.map (fn (k, v) => if k = key then (k, value) else (k, v)) fields
         else fields @ [(key, value)])
  | set_top _ _ other = other

(* Drop the middle element of the first goals array with more than one goal. *)
fun drop_goal_item_once value =
  let
    val done = ref false
    fun walk v =
      case v of
          JSON.OBJECT fields =>
            JSON.OBJECT
              (List.map (fn (key, x) =>
                 if key = "goals" andalso not (!done) then
                   (case x of
                        JSON.ARRAY items =>
                          if length items > 1 then
                            (done := true; (key, JSON.ARRAY (drop_middle items)))
                          else (key, x)
                      | _ => (key, x))
                 else (key, walk x)) fields)
        | JSON.ARRAY items => JSON.ARRAY (map walk items)
        | _ => v
    val v = walk value
  in if !done then SOME v else NONE end

(* The length of the longest string that may be cut: skip hash fields and
   top-level scalar metadata such as theorem and status. *)
fun shrinkable_length value =
  let
    fun scan nested v best =
      case v of
          JSON.STRING s => if nested then Int.max (best, size s) else best
        | JSON.ARRAY items => List.foldl (fn (x, b) => scan true x b) best items
        | JSON.OBJECT fields =>
            List.foldl (fn ((key, x), b) =>
               if hash_key key then b
               else case x of
                        JSON.STRING s => if nested then Int.max (b, size s) else b
                      | _ => scan true x b) best fields
        | _ => best
  in case scan false value 0 of
         0 => NONE
       | n => SOME n
  end

(* Cut the first shrinkable string of length len in its middle, to keep. *)
fun cut_answer_string len keep value =
  let
    val done = ref false
    fun cut s = middle_cut s keep
    fun walk nested v =
      case v of
          JSON.STRING s =>
            if not (!done) andalso nested andalso size s = len then
              (done := true; JSON.STRING (cut s))
            else v
        | JSON.ARRAY items => JSON.ARRAY (map (walk true) items)
        | JSON.OBJECT fields =>
            JSON.OBJECT (List.map (fn (key, x) =>
              if hash_key key then (key, x)
              else case x of
                       JSON.STRING s =>
                         if not (!done) andalso nested andalso size s = len then
                           (done := true; (key, JSON.STRING (cut s)))
                         else (key, x)
                     | _ => (key, walk true x)) fields)
        | _ => v
    val v = walk false value
  in if !done then SOME v else NONE end

fun shrink_answer max_chars value =
  let
    fun loop v =
      if json_size v <= max_chars then v
      else
        case drop_goal_item_once v of
            SOME v' => if json_size v' < json_size v then loop v' else strings v
          | NONE => strings v
    and strings v =
      case shrinkable_length v of
          NONE => v
        | SOME len =>
            let
              val excess = Int.max (1, json_size v - max_chars)
              val keep = Int.max (0, len - excess)
            in
              case cut_answer_string len keep v of
                  SOME v' => if json_size v' < json_size v then loop v' else v
                | NONE => v
            end
  in loop value end

(* An entire answer object limited to max_chars: unchanged when it fits,
   otherwise goals arrays and long strings are cut and top-level cut is true. *)
fun answer max_chars value =
  if json_size value <= max_chars then value
  else
    let
      val marked = set_top "cut" (JSON.BOOL true) value
      val shrunk = shrink_answer max_chars marked
    in set_top "cut" (JSON.BOOL true) shrunk end

end
