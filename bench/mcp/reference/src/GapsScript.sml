(* Proof gaps for the MCP benchmark (bench/mcp/README.md): small consequences
   of HOL's list, set and finite-map libraries. *)
open HolKernel Parse boolLib bossLib
open listTheory pred_setTheory finite_mapTheory alistTheory

val _ = new_theory "Gaps";

(* Count how often each key occurs. *)
Definition bump_def:
  bump m k = case FLOOKUP m k of
               NONE => m |+ (k, 1n)
             | SOME n => m |+ (k, n + 1)
End

Definition tally_def:
  tally l = FOLDL bump FEMPTY l
End

(* G1 *)
Theorem length_map_append_reverse:
  !f l1 l2. LENGTH (MAP f (l1 ++ REVERSE l2)) = LENGTH l1 + LENGTH l2
Proof
  simp[]
QED

(* G2 *)
Theorem fupdate_twice_apply:
  !f k v w. (f |+ (k, v) |+ (k, w)) ' k = w
Proof
  simp[FAPPLY_FUPDATE_THM]
QED

(* G3 *)
Theorem flookup_update_domsub:
  !f k1 k2 v. k1 <> k2 ==> FLOOKUP ((f |+ (k1, v)) \\ k2) k1 = SOME v
Proof
  simp[DOMSUB_FLOOKUP_THM, FLOOKUP_UPDATE]
QED

(* G4 *)
Theorem card_diff_subset:
  !s t. FINITE s /\ t SUBSET s ==> CARD (s DIFF t) = CARD s - CARD t
Proof
  rw[] >> `s INTER t = t` by (fs[EXTENSION, SUBSET_DEF] >> metis_tac[]) >>
  simp[CARD_DIFF_EQN]
QED

(* G5 *)
Theorem drestrict_card:
  !m s. FDOM (DRESTRICT m s) SUBSET s /\
        CARD (FDOM (DRESTRICT m s)) <= CARD (FDOM m)
Proof
  rw[FDOM_DRESTRICT] >> irule CARD_SUBSET >> simp[]
QED

(* G6 *)
Theorem foldl_add_sum:
  !l n. FOLDL (\a x. a + x) n l = n + SUM l
Proof
  Induct >> simp[]
QED

(* G7 *)
Theorem flookup_fupdate_list_distinct:
  !l k v. ALL_DISTINCT (MAP FST l) /\ MEM (k, v) l ==>
          FLOOKUP (FEMPTY |++ l) k = SOME v
Proof
  rw[flookup_fupdate_list] >>
  `ALOOKUP (REVERSE l) k = SOME v` suffices_by simp[] >>
  irule ALOOKUP_ALL_DISTINCT_MEM >> simp[MAP_REVERSE]
QED

(* G8 *)
Theorem fdom_bump:
  !m k. FDOM (bump m k) = k INSERT FDOM m
Proof
  rw[bump_def] >> CASE_TAC >> simp[]
QED

(* G9 *)
Theorem fdom_tally:
  !l. FDOM (tally l) = set l
Proof
  `!l m. FDOM (FOLDL bump m l) = FDOM m UNION set l` suffices_by simp[tally_def] >>
  Induct >> simp[fdom_bump] >> simp[EXTENSION] >> metis_tac[]
QED

val _ = export_theory();
