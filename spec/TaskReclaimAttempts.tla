---- MODULE TaskReclaimAttempts ----
EXTENDS Naturals

(***************************************************************************)
(* Review extension of TaskReclaim.tla.                                     *)
(*                                                                          *)
(* TaskReclaim.tla gives each worker ONE phase, so a claimant can never     *)
(* have two executions of the same task in flight. In all three            *)
(* implementations claimed_by is the workflow INSTANCE id, and the same    *)
(* instance can hold two attempts: a stale run of the instance (lost lease)*)
(* next to its replacement run, or (romancy HEAD, edda, shikibu HEAD) a    *)
(* replay that re-executes the unrecorded ClaimTask after an orphan        *)
(* reclaim. The completion fence                                           *)
(*   WHERE id = ? AND claimed_by = ? AND state = 'claimed'                 *)
(* then cannot tell the attempts apart.                                    *)
(*                                                                          *)
(*   FenceAttempt = FALSE : fence on claimant only (all implementations)   *)
(*   FenceAttempt = TRUE  : also AND attempts = <attempt the run claimed>  *)
(***************************************************************************)

CONSTANTS Claimants, MaxAttempts, FenceAttempt

VARIABLES state, claimedBy, attempt, inflight, staleLanded

vars == <<state, claimedBy, attempt, inflight, staleLanded>>

None == "none"

Init ==
    /\ state = "open"
    /\ claimedBy = None
    /\ attempt = 0
    /\ inflight = {}
    /\ staleLanded = FALSE

Claim(c) ==
    /\ state = "open"
    /\ attempt < MaxAttempts
    /\ state' = "claimed"
    /\ claimedBy' = c
    /\ attempt' = attempt + 1
    /\ inflight' = inflight \cup {[c |-> c, a |-> attempt + 1]}
    /\ UNCHANGED staleLanded

\* Orphan sweep: claimed_at older than 300 s (no heartbeat on task claims).
Reclaim ==
    /\ state = "claimed"
    /\ state' = "open"
    /\ claimedBy' = None
    /\ UNCHANGED <<attempt, inflight, staleLanded>>

Complete(x) ==
    /\ x \in inflight
    /\ LET lands == /\ state = "claimed"
                    /\ claimedBy = x.c
                    /\ FenceAttempt => attempt = x.a
       IN IF lands
          THEN /\ state' = "done"
               /\ staleLanded' = (staleLanded \/ attempt # x.a)
          ELSE UNCHANGED <<state, staleLanded>>
    /\ inflight' = inflight \ {x}
    /\ UNCHANGED <<claimedBy, attempt>>

Next ==
    \/ \E c \in Claimants : Claim(c)
    \/ Reclaim
    \/ \E x \in inflight : Complete(x)

Spec == Init /\ [][Next]_vars

\* The completion that lands comes from the attempt that holds the claim.
NoStaleAttemptLands == ~staleLanded
====
