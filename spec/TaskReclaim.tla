---- MODULE TaskReclaim ----
EXTENDS Naturals

(***************************************************************************)
(* Orphan task reclaim protocol (actor_tasks).                              *)
(*                                                                          *)
(* A worker claims a task, performs its side effect (unconditionally — the *)
(* worker does not consult the DB before doing the work), then writes the  *)
(* completion. Meanwhile a sweep may reclaim tasks whose claimed_at is     *)
(* stale. There is NO heartbeat/renewal for task claims, so staleness is   *)
(* a heuristic: a slow-but-alive worker's claim can be reclaimed, and a    *)
(* second worker can then claim the same task.                             *)
(*                                                                          *)
(* Configs:                                                                 *)
(*   old: unconditional completion write -> violates NoClobber             *)
(*   new: write fenced by claimed_by = me  -> holds                        *)
(*        (matches the implementation: UPDATE ... WHERE claimed_by = ?     *)
(*         AND state = 'claimed')                                          *)
(*                                                                          *)
(* execs is capped at 2 per worker solely to keep the state space finite;  *)
(* every write interleaving is already observable within that bound.        *)
(*                                                                          *)
(* Expected reachability in BOTH configs: duplicate side-effect execution  *)
(* (both workers execute the task's work). Reclaim makes execution         *)
(* at-least-once; fencing protects the row, not the side effect.           *)
(***************************************************************************)

CONSTANTS Workers,   \* set of worker ids
          Task,      \* the single task (a value, e.g. "t1")
          FENCED     \* TRUE: completion write guarded by claimed_by

VARIABLES
    state,      \* "open" | "claimed" | "done"
    claimedBy,  \* worker or none
    phase,      \* phase[w] in {"idle","busy","execed"}
    execs,      \* execs[w]: number of side-effect executions by w
    writer,     \* worker whose completion write landed, or none
    clobbered,  \* TRUE once a write overwrote an already-done row
    writes      \* number of completion writes that landed

vars == <<state, claimedBy, phase, execs, writer, clobbered, writes>>

None == "none"

Init ==
    /\ state = "open"
    /\ claimedBy = None
    /\ phase = [w \in Workers |-> "idle"]
    /\ execs = [w \in Workers |-> 0]
    /\ writer = None
    /\ clobbered = FALSE
    /\ writes = 0

\* CAS claim: only when still open (TaskClaim covers the race itself).
Claim(w) ==
    /\ phase[w] = "idle"
    /\ state = "open"
    /\ state' = "claimed"
    /\ claimedBy' = w
    /\ phase' = [phase EXCEPT ![w] = "busy"]
    /\ UNCHANGED <<execs, writer, clobbered, writes>>

\* The work itself. Unconditional: once the claim is held the worker does
\* the side effect regardless of what the DB row later becomes.
ExecSideEffect(w) ==
    /\ phase[w] = "busy"
    /\ execs[w] < 2
    /\ execs' = [execs EXCEPT ![w] = @ + 1]
    /\ phase' = [phase EXCEPT ![w] = "execed"]
    /\ UNCHANGED <<state, claimedBy, writer, clobbered, writes>>

\* Completion write. Fenced: lands only if the row still names w as the
\* claimant — models WHERE claimed_by = w AND state = 'claimed'.
\* Unfenced: always lands, possibly clobbering a done row.
WriteCompletion(w) ==
    /\ phase[w] = "execed"
    /\ LET guarded == state = "claimed" /\ claimedBy = w
           lands == IF FENCED THEN guarded ELSE TRUE
       IN
        IF lands
        THEN /\ clobbered' = \/ clobbered \/ (state = "done")
             /\ state' = "done"
             /\ writer' = w
             /\ writes' = writes + 1
        ELSE UNCHANGED <<state, writer, clobbered, writes>>
    /\ phase' = [phase EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<claimedBy, execs>>

\* Stale sweep: any claimed task may return to open. Models the absence of
\* heartbeats: the claimant may be slow-but-alive and keeps executing.
Reclaim ==
    /\ state = "claimed"
    /\ state' = "open"
    /\ claimedBy' = None
    /\ UNCHANGED <<phase, execs, writer, clobbered, writes>>

Next ==
    \/ \E w \in Workers : Claim(w) \/ ExecSideEffect(w) \/ WriteCompletion(w)
    \/ Reclaim

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

\* A write never overwrites an already-completed task row.
NoClobber == ~clobbered

\* At most one completion write ever lands. (The original definition,
\* writer = None \/ state = "done", is a tautology: state never leaves done.)
SingleWriter == writes <= 1

====
