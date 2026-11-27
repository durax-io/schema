---- MODULE InstanceClaimVerdict ----
EXTENDS Naturals

(***************************************************************************)
(* Review extension of InstanceClaim.tla (current design only).            *)
(*                                                                          *)
(* InstanceClaim.tla equates "the conditional UPDATE succeeded" with "its  *)
(* WHERE clause matched" and lets each worker claim at most once, so the   *)
(* same-holder rewrite path never executes (TLC: NoReentrantAcquire holds). *)
(* romancy HEAD does exercise it: ClaimResumableWorkflows installs the     *)
(* batch token, then ResumeWorkflowWithLockID calls TryAcquireLock with    *)
(* the SAME token (the `locked_by = ?` arm). RefreshLock rewrites the      *)
(* lease likewise.                                                          *)
(*                                                                          *)
(*   ChangedRows = TRUE : the driver reports CHANGED rows (MySQL without   *)
(*       clientFoundRows). A same-holder rewrite within one clock tick of  *)
(*       the column resolution (TIMESTAMP = 1 s) changes nothing and       *)
(*       reports 0.                                                         *)
(*   ChangedRows = FALSE: matched rows (SQLite, PostgreSQL, MySQL with      *)
(*       clientFoundRows / CLIENT_FOUND_ROWS).                              *)
(***************************************************************************)

CONSTANTS Workers, NULL, ChangedRows

VARIABLES lockHolder, leaseExpired, pc, sameTick, falseLoss

vars == <<lockHolder, leaseExpired, pc, sameTick, falseLoss>>

FreeFor(w) == lockHolder = NULL \/ leaseExpired \/ lockHolder = w

\* RowsAffected verdict of a conditional UPDATE whose WHERE `matched`; a
\* same-holder rewrite changes column values only if the clock ticked.
Verdict(matched, sameHolder) ==
    IF ChangedRows /\ sameHolder /\ sameTick THEN FALSE ELSE matched

Init ==
    /\ lockHolder = NULL
    /\ leaseExpired = FALSE
    /\ pc = [w \in Workers |-> "idle"]
    /\ sameTick = FALSE
    /\ falseLoss = FALSE

\* ClaimResumableWorkflows (FOR UPDATE SKIP LOCKED + UPDATE).
BatchClaim(w) ==
    /\ pc[w] = "idle"
    /\ lockHolder = NULL \/ leaseExpired
    /\ lockHolder' = w
    /\ leaseExpired' = FALSE
    /\ sameTick' = TRUE
    /\ pc' = [pc EXCEPT ![w] = "claimed"]
    /\ UNCHANGED falseLoss

\* ResumeWorkflowWithLockID -> TryAcquireLock(same token).
SelfReclaim(w) ==
    /\ pc[w] = "claimed"
    /\ LET matched == FreeFor(w)
           ok == Verdict(matched, lockHolder = w)
       IN IF ok
          THEN /\ pc' = [pc EXCEPT ![w] = "running"]
               /\ lockHolder' = w /\ leaseExpired' = FALSE /\ sameTick' = TRUE
               /\ UNCHANGED falseLoss
          ELSE \* "failed to acquire lock": the run is skipped; the row
               \* stays locked by w's token until the lease expires.
               /\ pc' = [pc EXCEPT ![w] = "idle"]
               /\ falseLoss' = (falseLoss \/ lockHolder = w)
               /\ UNCHANGED <<lockHolder, leaseExpired, sameTick>>

\* RefreshLock heartbeat.
Renew(w) ==
    /\ pc[w] = "running"
    /\ LET ok == Verdict(lockHolder = w, lockHolder = w) IN
       IF ok
       THEN /\ leaseExpired' = FALSE /\ sameTick' = TRUE
            /\ UNCHANGED <<pc, lockHolder, falseLoss>>
       ELSE \* ErrLockNotHeld -> run cancelled
            /\ pc' = [pc EXCEPT ![w] = "aborted"]
            /\ falseLoss' = (falseLoss \/ lockHolder = w)
            /\ UNCHANGED <<lockHolder, leaseExpired, sameTick>>

Finish(w) ==
    /\ pc[w] = "running"
    /\ pc' = [pc EXCEPT ![w] = "done"]
    /\ IF lockHolder = w
       THEN lockHolder' = NULL /\ leaseExpired' = FALSE
       ELSE UNCHANGED <<lockHolder, leaseExpired>>
    /\ UNCHANGED <<sameTick, falseLoss>>

Tick ==
    /\ sameTick
    /\ sameTick' = FALSE
    /\ UNCHANGED <<lockHolder, leaseExpired, pc, falseLoss>>

\* The self-reclaim follows the batch claim within milliseconds; a 300 s
\* lease cannot lapse in between.
ExpireLease ==
    /\ lockHolder # NULL
    /\ ~leaseExpired
    /\ \A w \in Workers : pc[w] # "claimed"
    /\ leaseExpired' = TRUE
    /\ UNCHANGED <<lockHolder, pc, sameTick, falseLoss>>

Next ==
    \/ \E w \in Workers : BatchClaim(w) \/ SelfReclaim(w) \/ Renew(w) \/ Finish(w)
    \/ Tick \/ ExpireLease

Spec == Init /\ [][Next]_vars

\* A worker never concludes it lost a lock it still holds.
NoFalseLoss == ~falseLoss

\* Liveness: some run completes. Fair on every action, including time.
FairSpec == Spec /\ WF_vars(Tick) /\ WF_vars(ExpireLease)
            /\ \A w \in Workers : WF_vars(BatchClaim(w)) /\ WF_vars(SelfReclaim(w)) /\ WF_vars(Finish(w))
SomeDone == \E w \in Workers : pc[w] = "done"
Liveness == <>SomeDone
====
