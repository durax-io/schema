# Actor OS Semantics — cross-language constitution

This document defines the semantics every implementation of the actor-OS
kernel (romancy/Go, edda/Python, shikibu/Ruby, and future ports) MUST
preserve. The TLA+ models in `spec/` are the formal companion: they pin
down the concurrency protocols. The Go test files next to them are
exhaustive model checkers that need no TLC installation:

```
cd spec && go test ./...
```

Schema changes land in this repository first; implementations pin a commit
of it (git submodule or vendored copy) and migrate in lockstep.

## 1. Instances, locks, and epochs

- A workflow instance runs on at most one worker at a time. Mutual
  exclusion is a database claim, not an external lock service.
- `TryAcquireLock` is a single conditional UPDATE; the row counts as
  acquired iff `RowsAffected == 1`. No check-then-act.
- Locks are leases (`lock_timeout_seconds`, default 300), extended by
  heartbeat while running. Writes that mutate instance state
  (status/output/history append) are **fenced**: they carry the holder
  identity in their WHERE clause and fail for non-holders.
- Epoch fencing: the claim token embeds a monotonically increasing epoch.
  A stale holder detecting `ErrLockNotHeld` must abort its run without
  further writes.
- A crashed worker's instances are recovered by the stale-lock sweep,
  which re-claims expired leases and resumes them. Re-execution is safe
  because workflow logic is deterministic replay over recorded history.
- Model: `spec/InstanceClaim.tla`, `spec/EpochFencing.tla`.

## 2. Deterministic replay

- Workflow code must be deterministic: all side effects live inside
  activities. Activity results are recorded in history exactly once
  (`{name}:{counter}` IDs) and replayed from cache.
- Channel receives, timer sleeps, and event waits are suspension points
  whose outcomes are recorded; replay consumes the recordings.
- Anything nondeterministic needed by workflow logic (status reads of
  other instances, time, randomness) must enter through an activity or a
  recorded suspension outcome.

## 3. Channels

- Three modes: `broadcast` (every subscriber receives every message),
  `competing` (each message is claimed by exactly one subscriber),
  `direct` (point-to-point, channel name suffixed with the target
  instance id).
- Competing delivery is a claim race resolved by a conditional UPDATE —
  exactly one claimant wins; losing claimants must not observe the
  message as theirs. Model: `spec/CompetingMessageClaim.tla`.
- Receive/registering a wait and releasing the instance lock is one
  atomic storage operation; a message pending at registration time keeps
  the instance runnable instead (missed-wakeup closure).
  Model: `spec/WaitRegistration.tla`.
- Transactional publishing: messages inserted inside an activity
  transaction are only delivered to waiting subscribers after commit;
  rollback undoes both.

### 3a. Sealed channels (capability enforcement)

- Capability kinds: `actor`, `channel_pub`, `channel_sub`, `fs_write`.
  Tokens are `cap:{kind}:{target}:{secret}`; only the SHA-256 of the
  secret is stored.
- A channel is **open** while no grant of the matching kind exists for
  it; the first grant **seals** it. Sealed channels require a valid
  `channel_pub` token for publish/send_to and a `channel_sub` token for
  receive. Revoking the last grant re-opens the channel.
- Enforcement in receive runs after the replay-cache lookup so replays
  of a completed receive never re-check (revocation must not break
  replay determinism).
- Capability checks on direct channels use the logical channel name,
  not the instance-suffixed one.

### 3b. Sandboxed actors (Phase B)

- `workflow_instances.sandboxed` is integer boolean state (`0` or `1`).
  An unsandboxed parent may start a child with `sandboxed: true`.
- A sandboxed instance MUST NOT mint capabilities: implementations reject
  `issue_capability` when the caller's own instance row has `sandboxed=1`.
- Sandbox state is inherited downward: when instance creation names a
  parent (spawn/supervision) or a continuation (`continued_from`), a
  sandboxed parent forces the child/continuation row to `sandboxed=1`.
  There is no operation that clears the flag.
- Delegation needs no additional mechanism: a parent passes existing
  capability tokens to the child through the child input.
- Phase B enforcement is application-layer only. Code running in the
  worker process can still bypass it by using storage directly; hard
  database enforcement (for example PostgreSQL row-level security) is
  Phase C scope and is not implied by this flag.

## 4. Tasks (claimable work items)

- `actor_tasks` is the language-neutral work queue: post (with optional
  input data), claim (oldest open task per channel, conditional UPDATE —
  exactly one winner), complete/fail with result.
  Model: `spec/TaskClaim.tla`.
- Claiming stamps `claimed_at` and increments `attempts`.
- **Orphan reclaim**: a claim whose `claimed_at` is older than the lock
  lease (300s) is presumed dead; the leader sweep returns such tasks to
  `open` so another worker can retry. There is exactly one reclaimer
  (the leader) so reclaim itself needs no additional protocol.
- `wait_task`/`wait_any_task` are receives on the `{channel}:tasks`
  lifecycle event stream; poll observations are authoritative, the
  stream is only a wake-up.

## 5. Recur (bounded-history iteration)

- `recur(new_input)` archives the instance's history and continues the
  workflow logically as a tail call, preventing unbounded history growth
  in long-running loops.
- romancy continues on the **same instance id** with `input_data`
  replaced by the new input; edda/shikibu continue on a **new instance**
  linked by `continued_from`. Both must guarantee the new input is what
  the next iteration actually receives — history archival must not drop
  it, and storage inserts into archive tables must name their columns.
- An instance in `recurred` status counts as ALIVE for supervision
  purposes (it is mid-flight, not dead).

## 6. Actors, registry, monitors

- `actor_registry` maps logical actor names to instances; registration
  is idempotent per name, and the mapping is how senders address stable
  actors across restarts.
- `Monitor`/`Unmonitor` produce DOWN notifications to watchers when the
  target terminates. DOWN is a wake-up signal, never the authority:
  watchers must confirm against the actual instance status row.

## 7. Supervision

- A supervisor is an ordinary actor running a library-provided loop over
  a static child set: spawn, observe, restart per strategy.
- Restart means a NEW instance of the same workflow with the same input;
  child ids are deterministic — `{supervisor}:{child_name}:g{gen}` — so
  a replayed spawn is idempotent.
- Strategies: `one_for_one` (restart only the dead child), `one_for_all`
  (restart all non-terminal children), `rest_for_one` (restart the dead
  child and all started after it). Restart modes: `permanent` (always),
  `transient` (only on abnormal termination), `temporary` (never).
- Restart intensity (`max_restarts` within `within_seconds`) escalates
  by crashing the supervisor itself; initial spawns never count.
- The poll is authoritative — instance rows decide who is dead; sleep
  (or DOWN messages, where they survive iteration) only bounds latency.
- Restarting a live child cancels it best-effort before spawning the
  replacement generation; cancellation is cooperative and racy by
  design, so the generation-encoded id is what actually retires the old
  child.

## 8. Shared filesystem

- Two namespaces: `/actor/{id}/...` (private; only the owning instance
  may read/write — ownership derived from the path) and `/shared/...`
  (read-open, write requires an `fs_write` capability).
- Listing (`fs_list`) follows read permission; listing `/` must not
  enumerate other actors' private spaces.
- Writes are conditional PUTs with conflict detection
  (`spec/ActorFS.tla`); large payloads belong in the CAS blob store,
  referenced as `blob:sha256:{hex}`.
