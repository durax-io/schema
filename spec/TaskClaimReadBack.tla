---- MODULE TaskClaimReadBack ----
EXTENDS Naturals, FiniteSets

(***************************************************************************)
(* Review extension of TaskClaim.tla.                                       *)
(*                                                                          *)
(* TaskClaim.tla hands the winner the id of the row its UPDATE changed     *)
(* (won' = won \cup {t}). The UPDATE ... WHERE id = (subquery) statement   *)
(* used by romancy HEAD and edda does not return the id; the claimant      *)
(* reads it back with                                                      *)
(*   SELECT ... WHERE channel = ? AND claimed_by = ? AND state = 'claimed' *)
(*   ORDER BY updated_at DESC LIMIT 1                                      *)
(* which is ambiguous when the claimant holds more than one claimed task   *)
(* and updated_at ties (MySQL TIMESTAMP is whole seconds) or is skewed     *)
(* (updated_at comes from the app clock of whichever host ran the claim).  *)
(*                                                                          *)
(*   ReadBackById = FALSE : the read-back may return any claimed row of w  *)
(*   ReadBackById = TRUE  : pick the id first, CAS on it, read that id     *)
(*                          (romancy working tree, shikibu)                *)
(***************************************************************************)

CONSTANTS Workers, Tasks, ReadBackById

VARIABLES state, claimedBy, picked, pcW, lastWon, believed

vars == <<state, claimedBy, picked, pcW, lastWon, believed>>

None == "none"

Init ==
    /\ state = [t \in Tasks |-> "open"]
    /\ claimedBy = [t \in Tasks |-> None]
    /\ picked = [w \in Workers |-> None]
    /\ pcW = [w \in Workers |-> "idle"]
    /\ lastWon = [w \in Workers |-> None]
    /\ believed = [w \in Workers |-> None]

Pick(w, t) ==
    /\ pcW[w] = "idle"
    /\ picked[w] = None
    /\ state[t] = "open"
    /\ picked' = [picked EXCEPT ![w] = t]
    /\ UNCHANGED <<state, claimedBy, pcW, lastWon, believed>>

\* CAS claim (AND state = 'open'). The statement reports only a row count.
Claim(w) ==
    LET t == picked[w] IN
    /\ t # None
    /\ IF state[t] = "open"
       THEN /\ state' = [state EXCEPT ![t] = "claimed"]
            /\ claimedBy' = [claimedBy EXCEPT ![t] = w]
            /\ lastWon' = [lastWon EXCEPT ![w] = t]
            /\ pcW' = [pcW EXCEPT ![w] = "readback"]
       ELSE UNCHANGED <<state, claimedBy, lastWon, pcW>>
    /\ picked' = [picked EXCEPT ![w] = None]
    /\ UNCHANGED believed

ReadBack(w) ==
    /\ pcW[w] = "readback"
    /\ IF ReadBackById
       THEN believed' = [believed EXCEPT ![w] = lastWon[w]]
       ELSE \E t2 \in Tasks :
              /\ state[t2] = "claimed"
              /\ claimedBy[t2] = w
              /\ believed' = [believed EXCEPT ![w] = t2]
    /\ pcW' = [pcW EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<state, claimedBy, picked, lastWon>>

Complete(w, t) ==
    /\ state[t] = "claimed"
    /\ claimedBy[t] = w
    /\ state' = [state EXCEPT ![t] = "done"]
    /\ UNCHANGED <<claimedBy, picked, pcW, lastWon, believed>>

Next ==
    \/ \E w \in Workers, t \in Tasks : Pick(w, t) \/ Complete(w, t)
    \/ \E w \in Workers : Claim(w) \/ ReadBack(w)

Spec == Init /\ [][Next]_vars

\* The task a claimant works on is the task its claim actually took.
ReadBackIsOwnClaim ==
    \A w \in Workers : (pcW[w] = "idle" /\ believed[w] # None) => believed[w] = lastWon[w]
====
