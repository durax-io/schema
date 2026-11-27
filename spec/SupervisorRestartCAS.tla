---- MODULE SupervisorRestartCAS ----
EXTENDS Naturals

(***************************************************************************)
(* Review variant of SupervisorRestart.tla.                                *)
(*                                                                          *)
(* CASCancel = TRUE models romancy's superviseSync as written at HEAD:      *)
(*   CancelInstance is UPDATE ... WHERE status IN (non-terminal) and an     *)
(*   affected-rows = 0 result returns ErrWorkflowNotCancellable, which       *)
(*   aborts (rolls back) the sync activity -- no respawn on that pass.       *)
(* CASCancel = FALSE is the original model: respawn from the snapshot no    *)
(*   matter what the cancel did.                                            *)
(* StickyCancel = FALSE models bug 6: a later write of the old generation   *)
(*   (completion fenced only on locked_by, timer/channel resume) can move    *)
(*   the row off 'cancelled'.                                               *)
(***************************************************************************)

CONSTANTS MaxGen, CASCancel, StickyCancel

VARIABLES genA, gsA, gsB, inRestart, compB, respawnedB, phase

vars == <<genA, gsA, gsB, inRestart, compB, respawnedB, phase>>

Init ==
    /\ genA = 1
    /\ gsA = "running"
    /\ gsB = "running"
    /\ inRestart = FALSE
    /\ compB = FALSE
    /\ respawnedB = FALSE
    /\ phase = "stable"

FailA ==
    /\ gsA = "running"
    /\ phase = "stable"
    /\ gsA' = "failed"
    /\ UNCHANGED <<genA, gsB, inRestart, compB, respawnedB, phase>>

DecideRestart ==
    /\ phase = "stable"
    /\ gsA = "failed"
    /\ genA < MaxGen
    /\ inRestart' = (gsB /= "completed")
    /\ phase' = "cancelling"
    /\ UNCHANGED <<genA, gsA, gsB, compB, respawnedB>>

CancelB ==
    /\ phase = "cancelling"
    /\ IF CASCancel /\ inRestart /\ gsB = "completed"
       THEN \* conditional cancel matched no row -> error -> sync rolled back
            /\ phase' = "stable"
            /\ inRestart' = FALSE
            /\ UNCHANGED gsB
       ELSE /\ gsB' = IF gsB = "running" THEN "cancelled" ELSE gsB
            /\ phase' = "spawning"
            /\ UNCHANGED inRestart
    /\ UNCHANGED <<genA, gsA, compB, respawnedB>>

\* Cooperative cancellation: B may complete at any time while running.
\* Without sticky cancellation its completion write also lands on a
\* cancelled row (the write is fenced on the lock, not on the status).
CompleteB ==
    /\ \/ gsB = "running"
       \/ ~StickyCancel /\ gsB = "cancelled"
    /\ compB' = TRUE
    /\ gsB' = "completed"
    /\ UNCHANGED <<genA, gsA, inRestart, respawnedB, phase>>

SpawnNewGens ==
    /\ phase = "spawning"
    /\ genA' = genA + 1
    /\ gsA' = "running"
    /\ gsB' = IF inRestart THEN "running" ELSE gsB
    /\ respawnedB' = (respawnedB \/ (inRestart /\ compB))
    /\ inRestart' = FALSE
    /\ phase' = "stable"
    /\ UNCHANGED compB

Next == FailA \/ DecideRestart \/ CancelB \/ CompleteB \/ SpawnNewGens

Spec == Init /\ [][Next]_vars

CompletedNeverRespawned == ~respawnedB
====
