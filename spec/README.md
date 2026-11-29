# spec/ — formal models of the cross-language concurrency protocols

This directory is the normative specification of the protocols every
language implementation (romancy/Go, edda/Python, shikibu/Ruby) must
follow. Per protocol:

- `<Name>.tla` — the TLA+ model of record, with `*_new.cfg` / `*_old.cfg`
  (or equivalent) configs. The `_old` config deliberately disables the
  protection mechanism and MUST violate the invariant: it proves the
  model has discriminating power (the protection is load-bearing).
- `tlc-matrix.txt` — the expected TLC verdict of every config, checked by
  `tlc-check.sh` in CI. A config without a row fails CI.
- `<name>_check_test.go` (some models) — a dependency-free exhaustive BFS
  checker over the same state machine, runnable without TLC:
  `go test ./...`. These are transcriptions; the `.tla` is authoritative.

## Coverage map: spec action → implementation

Names, not line numbers (line numbers rot). Paths: romancy
`internal/storage/{sqlite,postgres,mysql}.go`, edda
`edda/storage/sqlalchemy_storage.py`, shikibu `lib/shikibu/storage/*.rb`
unless noted.

| Spec | Key action | romancy (Go) | edda (Python) | shikibu (Ruby) |
|---|---|---|---|---|
| InstanceClaim | CAS claim | `TryAcquireLock`, `ClaimResumableWorkflows` | `try_acquire_lock`, `claim_resumable_workflows` | `try_acquire_lock`, `claim_resumable_workflows` |
| InstanceClaim | lease renewal, stale steal | `RefreshLock`; expired-lease arm of the claims; `CleanupStaleLocks` (leader `cleanupStaleLocks`, `app.go`) | `refresh_lock`, `cleanup_stale_locks` (`locking.py` loops) | `refresh_lock`, `run_stale_lock_cleanup` (`worker.rb`) |
| InstanceClaimVerdict | RowsAffected verdict of a same-holder rewrite | `TryAcquireLock` after `ClaimResumableWorkflows` (same token), `RefreshLock` | same | same |
| EpochFencing, EpochFencingRuns | fenced write | `locked_by` = `NewLockIdentity` per run; `UpdateInstanceStatusIfLocked`, `AppendHistoryIfLocked` | `append_history`, `update_instance_status` | `append_history`, `update_instance_status` |
| CompetingMessageClaim, CompetingMessageClaimSplit | claim, record, delete | `ClaimChannelMessage`, `DeliverChannelMessageWithLock`, `Receive` (`channels.go`) | `claim_channel_message`, `deliver_channel_message`, `receive` (`channels.py`) | `claim_message`, `claim_message_in_transaction`, `deliver_channel_message` |
| WaitRegistration, WaitRegistrationSub | wait registration, requeue sweep, timeout | `RegisterChannelReceiveAndReleaseLock`, `RequeueChannelWaitsWithPending`, `FindExpiredChannelSubscriptions` | `register_channel_receive_and_release_lock`, `requeue_channel_waits_with_pending` | `register_channel_wait`, `requeue_channel_waits_with_pending` |
| TaskClaim, TaskClaimReadBack | CAS claim + read-back | `ClaimTask` | `claim_task` | `claim_task` |
| TaskReclaim, TaskReclaimAttempts | fenced completion | `CompleteTask` (`WHERE claimed_by = ? AND state = 'claimed'`) | `complete_task` | `complete_task` |
| TaskReclaim | orphan reclaim | `ReclaimStaleTasks` (leader `cleanupStaleLocks`) | `reclaim_stale_tasks` | `reclaim_stale_tasks` |
| SupervisorRestart, SupervisorRestartCAS | snapshot + cancel/respawn | `superviseSync`, `cancelChild` (`supervisor.go`), `CancelInstance` | `supervisor.py` sync activity, `cancel_instance` | `supervisor.rb` sync activity, `cancel_instance` |
| ActorFS | conditional write | `FSPut` (`FSDelete` not modeled) | `fs_put` | `fs_put` (`fs_delete` not modeled) |

## What the models say — and what they deliberately don't

**TaskReclaim** — fencing (`claimed_by`-guarded completion write) protects
the row: no completion write can clobber an already-done task. It does
NOT prevent duplicate side-effect execution: task claims have no
heartbeat/renewal, so a slow-but-alive worker's claim can be reclaimed
and a second worker executes the same work. Execution is **at-least-once**;
task handlers must be idempotent. The 176-state fenced exploration shows
`clobbered` unreachable while duplicate execution remains reachable.
`claimed_by` is the instance id, so the fence cannot tell two attempts of
the same instance apart (a stale run next to its replacement, or a
re-claim after an orphan reclaim): `TaskReclaimAttempts` shows a stale
attempt's completion landing unless the write is also fenced on the
attempt.

**SupervisorRestart** — `CompletedNeverRespawned` (for a child whose
restart mode does not restart normal exits) needs two things, shown by
`SupervisorRestartCAS`: the cancel is a conditional update from a
non-terminal status whose result gates the respawn (a child that
completed first is not respawned), and terminal statuses are sticky (no
timer, channel or completion path moves a row off `cancelled` /
`completed`). Either one alone is not enough. A best-effort cancel whose
result is ignored — the `racy` config — violates it: a completed sibling's
replacement generation may run its side effects again.

## Known gaps (not yet modeled)

- Recur (archive + input carry-forward), and supervision across recur: a
  supervisor that watches a child which recurs onto a new instance id
  (edda, shikibu) must follow `continued_from`.
- Cancellation in general (only the supervisor's cancel is modeled).
- `FSDelete` / `fs_delete` with version 0 (unconditional): delete and
  recreate is an ABA the ActorFS model cannot see.
- Clock bases: every model uses abstract lease expiry. Mixed clocks
  (app-clock writes compared against `NOW()`, session time zones) need a
  conformance test, not a model.
- Transactional publish (post-commit delivery / rollback non-delivery).
- The commit order of a channel's ids (SEMANTICS §3, the channel insert
  lock): covered by the ports' storage conformance tests, not by a model.
- Compensation (saga) ordering and idempotency.
- Outbox event claiming.

## Running TLC proper

The Go checkers are hand-written transcriptions of the `.tla` models;
they can drift. CI runs every config in `tlc-matrix.txt` with real TLC
(`.github/workflows/tla.yml`). To run locally (Java 11+):

```
curl -fsSL -o /tmp/tla2tools.jar \
  https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
spec/tlc-check.sh /tmp/tla2tools.jar
```

One config by hand:

```
java -cp /tmp/tla2tools.jar tlc2.TLC -deadlock -config TaskReclaim_new.cfg TaskReclaim.tla
```

`-deadlock` turns deadlock checking off: workers that finish or abort
legitimately stop.
