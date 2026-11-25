---- MODULE SupervisorRestart ----
EXTENDS Naturals

(***************************************************************************)
(* Supervisor one_for_all restart with cooperative cancellation.            *)
(*                                                                          *)
(* Child A is the permanent child whose failure triggers a group restart.  *)
(* Child B is a running sibling. The restart expansion set is decided ONCE *)
(* from the observed snapshot (B non-terminal => B is in the set), then   *)
(* the supervisor cancels B and respawns it as a new generation.           *)
(* Cancellation is COOPERATIVE: the cancel is a state write the child must *)
(* observe, so B may complete normally before the cancel lands — but the  *)
(* respawn decision is already fixed.                                      *)
(*                                                                          *)
(* Configs:                                                                 *)
(*   strict: cancellation is reliable — once the supervisor enters the     *)
(*           restart sequence B can no longer complete.                    *)
(*           -> CompletedNeverRespawned holds                              *)
(*   racy:   B may complete in the cancel/spawn window.                    *)
(*           -> CompletedNeverRespawned violated: B-gen1 completed AND     *)
(*              B-gen2 was spawned anyway.                                 *)
(*                                                                          *)
(* The racy violation is inherent to cooperative cancellation: the model   *)
(* pins down exactly which guarantee (reliable cancellation) the           *)
(* "completed is terminal" property depends on.                            *)
(***************************************************************************)

CONSTANTS MaxGen,      \* generation bound for A (finite model)
          STRICTCANCEL \* TRUE: cancel reliable; FALSE: cooperative/racy

VARIABLES
    genA,       \* current generation of child A
    gsA,        \* state of A's current generation: running/failed/completed
    gsB,        \* state of B's current generation: running/completed/cancelled
    inRestart,  \* TRUE if B was non-terminal at decision time (snapshot)
    compB,      \* TRUE once any generation of B completed
    respawnedB, \* violation witness: B respawned despite completion
    phase       \* "stable" | "cancelling" | "spawning"

vars == <<genA, gsA, gsB, inRestart, compB, respawnedB, phase>>

Init ==
    /\ genA = 1
    /\ gsA = "running"
    /\ gsB = "running"
    /\ inRestart = FALSE
    /\ compB = FALSE
    /\ respawnedB = FALSE
    /\ phase = "stable"

\* The trigger child fails.
FailA ==
    /\ gsA = "running"
    /\ phase = "stable"
    /\ gsA' = "failed"
    /\ UNCHANGED <<genA, gsB, inRestart, compB, respawnedB, phase>>

\* Supervisor polls, observes the failure, and snapshots the expansion set.
DecideRestart ==
    /\ phase = "stable"
    /\ gsA = "failed"
    /\ genA < MaxGen
    /\ inRestart' = (gsB /= "completed")
    /\ phase' = "cancelling"
    /\ UNCHANGED <<genA, gsA, gsB, compB, respawnedB>>

\* Cancel attempt on B. Reliable or not, cancel of a completed generation
\* is a no-op. Under STRICTCANCEL, B cannot still be running here unless
\* it was running at decision time — it is then cancelled for sure.
CancelB ==
    /\ phase = "cancelling"
    /\ gsB' = IF gsB = "running" THEN "cancelled" ELSE gsB
    /\ phase' = "spawning"
    /\ UNCHANGED <<genA, gsA, inRestart, compB, respawnedB>>

\* B completes normally. Under reliable cancellation this cannot happen
\* once the restart sequence has begun (the cancel is effective at once);
\* under cooperative cancellation it may land in the window.
CompleteB ==
    /\ gsB = "running"
    /\ (~STRICTCANCEL \/ phase = "stable")
    /\ compB' = TRUE
    /\ gsB' = "completed"
    /\ UNCHANGED <<genA, gsA, inRestart, respawnedB, phase>>

\* Spawn the new generations. A is always respawned; B is respawned iff it
\* was in the expansion set — regardless of what B did since the snapshot.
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

\* A child that completed is never followed by a new generation.
CompletedNeverRespawned == ~respawnedB

\* Sanity: the model does exercise restarts.
GenBounded == genA <= MaxGen

====
