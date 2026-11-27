---- MODULE WaitRegistrationSub ----
EXTENDS Naturals

(***************************************************************************)
(* Review extension of WaitRegistration.tla.                               *)
(*                                                                          *)
(* WaitRegistration.tla has one variable `waiting` that stands for BOTH    *)
(* the instance status and the subscription's wait registration            *)
(* (channel_subscriptions.activity_id / timeout_at), and its S_Requeue      *)
(* clears it and delivers the message in one step. The implementations    *)
(* keep the two apart, and the requeue sweep only flips the status. Here   *)
(* they are separate variables, the sweep only flips status unless          *)
(* ClearOnRequeue, there is a receive-timeout action, and an old run of    *)
(* R that lost its lease may still perform its registration.               *)
(*                                                                          *)
(*   FencedReg      : registration writes are WHERE locked_by = <run>      *)
(*                    (bug 3: the subscription UPDATE was not)              *)
(*   ClearOnRequeue : the sweep clears activity_id/timeout_at with the     *)
(*                    status flip (bug 4: it did not)                       *)
(*   GuardedResume  : timeout / delivery flips only waiting -> running     *)
(*                    (bug 6: unguarded UPDATE ... SET status='running')    *)
(***************************************************************************)

CONSTANTS FencedReg, ClearOnRequeue, GuardedResume

VARIABLES status,      \* "running" | "waiting" | "completed"
          sub,         \* "none" | "armed"   (activity_id/timeout_at set)
          pending,     \* committed undelivered message (0/1)
          rpc,         \* live run: "checking" | "suspended" | "done"
          ppc,         \* publisher: "publishing" | "scanned" | "done"
          staleRun,    \* an old run of R that lost its lease: "pending" | "gone"
          resurrected  \* a completed instance was flipped back to running

vars == <<status, sub, pending, rpc, ppc, staleRun, resurrected>>

Init ==
    /\ status = "running"
    /\ sub = "none"
    /\ pending = 0
    /\ rpc = "checking"
    /\ ppc = "publishing"
    /\ staleRun = "pending"
    /\ resurrected = FALSE

\* Live run: atomic registration with in-transaction pending re-check.
R_Register ==
    /\ rpc = "checking"
    /\ status = "running"
    /\ IF pending = 1
       THEN /\ pending' = 0 /\ rpc' = "done" /\ UNCHANGED <<sub, status>>
       ELSE /\ sub' = "armed" /\ status' = "waiting" /\ rpc' = "suspended"
            /\ UNCHANGED pending
    /\ UNCHANGED <<ppc, staleRun, resurrected>>

\* Old run (lease lost) runs the same registration. Fenced: rejected.
\* Unfenced (bug 3): the subscription UPDATE lands, the fenced status
\* UPDATE matches no row, and nothing checks RowsAffected.
Stale_Register ==
    /\ staleRun = "pending"
    /\ staleRun' = "gone"
    /\ IF FencedReg THEN UNCHANGED sub ELSE sub' = "armed"
    /\ UNCHANGED <<status, pending, rpc, ppc, resurrected>>

\* Resumed live run: Receive drains the pending message, or the delivered
\* or timed-out slot; then the workflow completes.
R_Resume ==
    /\ rpc = "suspended"
    /\ status = "running"
    /\ pending' = 0
    /\ rpc' = "done"
    /\ UNCHANGED <<status, sub, ppc, staleRun, resurrected>>

R_Complete ==
    /\ rpc = "done"
    /\ status = "running"
    /\ status' = "completed"
    /\ UNCHANGED <<sub, pending, rpc, ppc, staleRun, resurrected>>

P_Insert ==
    /\ ppc = "publishing"
    /\ pending' = 1
    /\ ppc' = "scanned"
    /\ UNCHANGED <<status, sub, rpc, staleRun, resurrected>>

\* Eager delivery to a visible wait registration.
P_Deliver ==
    /\ ppc = "scanned"
    /\ sub = "armed"
    /\ GuardedResume => status = "waiting"
    /\ pending' = 0
    /\ sub' = "none"
    /\ status' = IF GuardedResume /\ status /= "waiting" THEN status ELSE "running"
    /\ resurrected' = (resurrected \/ status = "completed")
    /\ ppc' = "done"
    /\ UNCHANGED <<rpc, staleRun>>

\* The scan misses (no waiter, or a not-yet-committed registration).
P_ScanMiss ==
    /\ ppc = "scanned"
    /\ ppc' = "done"
    /\ UNCHANGED <<status, sub, pending, rpc, staleRun, resurrected>>

\* RequeueChannelWaitsWithPending as implemented.
S_Requeue ==
    /\ status = "waiting"
    /\ pending = 1
    /\ sub = "armed"
    /\ status' = "running"
    /\ IF ClearOnRequeue THEN sub' = "none" ELSE UNCHANGED sub
    /\ UNCHANGED <<pending, rpc, ppc, staleRun, resurrected>>

\* The receive deadline passes for an armed registration.
T_Timeout ==
    /\ sub = "armed"
    /\ GuardedResume => status = "waiting"
    /\ sub' = "none"
    /\ status' = IF GuardedResume /\ status /= "waiting" THEN status ELSE "running"
    /\ resurrected' = (resurrected \/ status = "completed")
    /\ UNCHANGED <<pending, rpc, ppc, staleRun>>

Next ==
    \/ R_Register \/ Stale_Register \/ R_Resume \/ R_Complete
    \/ P_Insert \/ P_Deliver \/ P_ScanMiss
    \/ S_Requeue \/ T_Timeout

Spec == Init /\ [][Next]_vars

\* A wait registration exists only while the instance is waiting.
RegConsistent == (sub = "armed") => (status = "waiting")

\* completed is terminal.
NoResurrection == ~resurrected
====
