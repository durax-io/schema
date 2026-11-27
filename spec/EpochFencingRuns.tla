---- MODULE EpochFencingRuns ----
EXTENDS Naturals, FiniteSets

(***************************************************************************)
(* Proposed replacement for EpochFencing.tla (review artifact).             *)
(*                                                                          *)
(* EpochFencing.tla keeps ONE heldEpoch per worker, so when a worker        *)
(* re-acquires, its old credential is overwritten and the case epochs      *)
(* exist for -- an old run of the SAME worker still executing after the    *)
(* worker re-claimed the row -- is unrepresentable (TLC: fencing on        *)
(* worker id alone already satisfies NoStaleWrite there).                  *)
(*                                                                          *)
(* Here the unit of credential is a RUN: [w |-> worker, e |-> epoch]. A    *)
(* worker may start a new run while an older run of its own is still       *)
(* executing (romancy: a goroutine blocked in an activity while the same   *)
(* process's resumption loop re-claims the expired row).                   *)
(*                                                                          *)
(*   FenceMode = "none"   : unfenced writes                                *)
(*   FenceMode = "worker" : WHERE locked_by = <workerID>   (pre-epoch)     *)
(*   FenceMode = "epoch"  : WHERE locked_by = <workerID#token> (romancy)   *)
(* Lock tokens only need to be unique for equality fencing; romancy uses   *)
(* 64 random bits, the model uses a counter.                               *)
(***************************************************************************)

CONSTANTS Workers, FenceMode, MaxEpoch

VARIABLES epoch,      \* last minted token
          lockW,      \* worker part of locked_by ("none" when free)
          lockE,      \* token part of locked_by (0 when free)
          expired,    \* lease expired (abstract time)
          runs,       \* runs still executing
          wrote,      \* runs that had one write accepted
          staleWrite  \* a write by a non-current run was accepted

vars == <<epoch, lockW, lockE, expired, runs, wrote, staleWrite>>

None == "none"
Run == [w : Workers, e : 1..MaxEpoch]

Init ==
    /\ epoch = 0
    /\ lockW = None
    /\ lockE = 0
    /\ expired = FALSE
    /\ runs = {}
    /\ wrote = {}
    /\ staleWrite = FALSE

\* Conditional claim (row free or lease expired) mints a fresh token.
Acquire(w) ==
    /\ epoch < MaxEpoch
    /\ lockW = None \/ expired
    /\ epoch' = epoch + 1
    /\ lockW' = w
    /\ lockE' = epoch + 1
    /\ expired' = FALSE
    /\ runs' = runs \cup {[w |-> w, e |-> epoch + 1]}
    /\ UNCHANGED <<wrote, staleWrite>>

Expire ==
    /\ lockW # None
    /\ ~expired
    /\ expired' = TRUE
    /\ UNCHANGED <<epoch, lockW, lockE, runs, wrote, staleWrite>>

Current(r) == lockW = r.w /\ lockE = r.e

FencePasses(r) ==
    CASE FenceMode = "none"   -> TRUE
      [] FenceMode = "worker" -> lockW = r.w
      [] FenceMode = "epoch"  -> Current(r)

Write(r) ==
    /\ r \notin wrote
    /\ FencePasses(r)
    /\ wrote' = wrote \cup {r}
    /\ staleWrite' = (staleWrite \/ ~Current(r))
    /\ UNCHANGED <<epoch, lockW, lockE, expired, runs>>

\* A run that is told it lost the lock (rejected write / failed refresh) stops.
Abort(r) ==
    /\ ~FencePasses(r)
    /\ runs' = runs \ {r}
    /\ UNCHANGED <<epoch, lockW, lockE, expired, wrote, staleWrite>>

\* A run finishes; its release is conditional on the same fence.
Finish(r) ==
    /\ runs' = runs \ {r}
    /\ IF FencePasses(r)
       THEN /\ lockW' = None /\ lockE' = 0 /\ expired' = FALSE
       ELSE UNCHANGED <<lockW, lockE, expired>>
    /\ UNCHANGED <<epoch, wrote, staleWrite>>

Next ==
    \/ \E w \in Workers : Acquire(w)
    \/ Expire
    \/ \E r \in runs : Write(r) \/ Abort(r) \/ Finish(r)

Spec == Init /\ [][Next]_vars

TypeOK == runs \subseteq Run /\ wrote \subseteq Run

NoStaleWrite == ~staleWrite

\* Witness probe: two live runs of the same worker are reachable.
NoTwoRunsSameWorker == \A r1, r2 \in runs : r1.w = r2.w => r1 = r2
====
