---- MODULE CompetingMessageClaimSplit ----
EXTENDS Naturals, FiniteSets

(***************************************************************************)
(* Review extension of CompetingMessageClaim.tla.                          *)
(*                                                                          *)
(* The original Consume(c) re-checks `owner = c` and records + deletes in  *)
(* one atomic step, so AtMostOneConsume holds by construction. In the       *)
(* implementations the three steps are separate statements (romancy HEAD    *)
(* and working tree: DeliverChannelMessageWithLock and Receive; edda pull   *)
(* path; shikibu HEAD): claim (INSERT or takeover UPDATE) -> INSERT history *)
(* (fenced on the INSTANCE lock, not on the claim) -> DELETE claim+message. *)
(*                                                                          *)
(*   AtomicConsume = FALSE : claim, record, delete are separate steps and  *)
(*                           record does not re-check the claim            *)
(*   AtomicConsume = TRUE  : record+delete happen in the claim's           *)
(*                           transaction while the claim row is locked     *)
(*                           (equivalent to the original model)            *)
(*   OnlyWaiting   = FALSE : the push path may deliver to a subscriber      *)
(*                           whose Receive is not suspended; the history   *)
(*                           slot it writes is never read (bug 5)          *)
(***************************************************************************)

CONSTANTS Consumers, Takeover, AtomicConsume, OnlyWaiting

VARIABLES msgState,   \* "unclaimed" | "claimed" | "consumed"
          owner,      \* claim holder
          fresh,      \* claim younger than the stale threshold
          alive,
          pcC,        \* pcC[c]: "idle" | "claimed" | "recorded"
          route,      \* route[c]: "push" (publisher delivers into c's wait slot)
                      \*           | "drain" (c's own running Receive) | "none"
          waiting,    \* waiting[c]: c's Receive is suspended on the channel
          consumedBy, \* consumers that recorded the message in history
          lostRecord  \* a record landed in a slot no Receive reads

vars == <<msgState, owner, fresh, alive, pcC, route, waiting, consumedBy, lostRecord>>

NoOwner == "none"

Init ==
    /\ msgState = "unclaimed"
    /\ owner = NoOwner
    /\ fresh = FALSE
    /\ alive = [c \in Consumers |-> TRUE]
    /\ pcC = [c \in Consumers |-> "idle"]
    /\ route = [c \in Consumers |-> "none"]
    /\ waiting = [c \in Consumers |-> FALSE]
    /\ consumedBy = {}
    /\ lostRecord = FALSE

Claimable(c) ==
    \/ msgState = "unclaimed"
    \/ /\ Takeover
       /\ msgState = "claimed"
       /\ \/ owner = c
          \/ ~fresh
          \/ ~alive[owner]

\* Delivery attempt on behalf of c (push path, holding c's instance lock,
\* or c's own Receive drain). Claims first.
Claim(c, r) ==
    /\ alive[c]
    /\ pcC[c] = "idle"
    /\ msgState /= "consumed"
    /\ Claimable(c)
    /\ IF r = "drain" THEN ~waiting[c] ELSE (OnlyWaiting => waiting[c])
    /\ msgState' = "claimed"
    /\ owner' = c
    /\ fresh' = TRUE
    /\ pcC' = [pcC EXCEPT ![c] = "claimed"]
    /\ route' = [route EXCEPT ![c] = r]
    /\ UNCHANGED <<alive, waiting, consumedBy, lostRecord>>

Record(c) ==
    /\ alive[c]
    /\ pcC[c] = "claimed"
    /\ AtomicConsume => (msgState = "claimed" /\ owner = c)
    /\ consumedBy' = consumedBy \cup {c}
    /\ lostRecord' = (lostRecord \/ (route[c] = "push" /\ ~waiting[c]))
    /\ IF AtomicConsume
       THEN /\ msgState' = "consumed"
            /\ pcC' = [pcC EXCEPT ![c] = "idle"]
       ELSE /\ pcC' = [pcC EXCEPT ![c] = "recorded"]
            /\ UNCHANGED msgState
    /\ UNCHANGED <<owner, fresh, alive, waiting, route>>

\* Separate DELETE of claim + message (no-op if already gone).
Delete(c) ==
    /\ ~AtomicConsume
    /\ pcC[c] = "recorded"
    /\ msgState' = "consumed"
    /\ pcC' = [pcC EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<owner, fresh, alive, waiting, route, consumedBy, lostRecord>>

\* Atomic variant: a consumer whose claim was taken over gives up.
Abandon(c) ==
    /\ AtomicConsume
    /\ pcC[c] = "claimed"
    /\ ~(msgState = "claimed" /\ owner = c)
    /\ pcC' = [pcC EXCEPT ![c] = "idle"]
    /\ UNCHANGED <<msgState, owner, fresh, alive, waiting, route, consumedBy, lostRecord>>

Expire ==
    /\ msgState = "claimed"
    /\ fresh
    /\ fresh' = FALSE
    /\ UNCHANGED <<msgState, owner, alive, pcC, route, waiting, consumedBy, lostRecord>>

Die(c) ==
    /\ alive[c]
    /\ alive' = [alive EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<msgState, owner, fresh, pcC, route, waiting, consumedBy, lostRecord>>

\* c's Receive suspends / is resumed by something else (timer, sweep,
\* another message). Not while a delivery holds c's instance lock.
ToggleWait(c) ==
    /\ alive[c]
    /\ pcC[c] = "idle"
    /\ waiting' = [waiting EXCEPT ![c] = ~waiting[c]]
    /\ UNCHANGED <<msgState, owner, fresh, alive, pcC, route, consumedBy, lostRecord>>

Next ==
    \/ Expire
    \/ \E c \in Consumers :
         Claim(c, "push") \/ Claim(c, "drain") \/ Record(c) \/ Delete(c) \/ Abandon(c) \/ Die(c) \/ ToggleWait(c)

Spec == Init /\ [][Next]_vars

AtMostOneConsume == Cardinality(consumedBy) =< 1
NoLostMessage == ~lostRecord
====
