  val trace = OS.Process.getEnv "HOLBUILD_TEST_FINGERPRINT_BACKENDS" = SOME "1"
  val openssl = ref 0
  val portable = ref 0
  val digest =
    if trace then fn produce =>
      let val result = HolbuildHash.native_stream_sha256 produce
          val count = if Option.isSome result then openssl else portable
      in count := !count + 1; result end
    else HolbuildHash.native_stream_sha256
  fun oracles th =
    case Listsort.sort String.compare
           (List.filter (fn s => s <> "DISK_THM") (#1 (Tag.dest_tag (Thm.tag th)))) of
        [] => "-"
      | names => String.concatWith "," names
  fun items thy (kind, stored) =
    map (fn (name, th) =>
            String.concatWith "\t"
              ["fingerprint", thy ^ "Theory", kind, name,
               HolbuildFingerprint.thm_with_digest digest th,
               oracles th] ^ "\n")
        (stored thy)
  fun theory_items thy =
    List.concat (map (items thy)
      [("axiom", DB.axioms), ("definition", DB.definitions), ("theorem", DB.theorems)])
  val ancestry = Redblackset.listItems (Redblackset.addList
    (Redblackset.empty String.compare,
     List.concat (map (fn thy => thy :: Theory.ancestry thy) theories)))
  val lines = List.concat (map theory_items ancestry)
in
  val _ = List.app (fn line => TextIO.output (TextIO.stdOut, line))
                   (Listsort.sort String.compare lines)
  val _ = TextIO.flushOut TextIO.stdOut
  val _ = if trace then TextIO.output (TextIO.stdErr,
    "holbuild: fingerprint backends: openssl=" ^ Int.toString (!openssl) ^
    " portable=" ^ Int.toString (!portable) ^ "\n") else ()
end;
