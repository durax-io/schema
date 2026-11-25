# spec/ — formal models of the cross-language concurrency protocols

This directory is the normative specification of the protocols every
language implementation (romancy/Go, edda/Python, shikibu/Ruby) must
follow. Two artifacts per protocol:

- `<Name>.tla` — the TLA+ model of record, with `*_new.cfg` / `*_old.cfg`
  (or equivalent) configs. The `_old` config deliberately disables the
  protection mechanism and MUST violate the invariant: it proves the
  model has discriminating power (the protection is load-bearing).
- `<name>_check_test.go` — a dependency-free exhaustive BFS checker over
  the same state machine, runnable without TLC: `go test ./...`

## Coverage map: spec action → implementation

| Spec | Key action | romancy (Go) | edda (Python) | shikibu (Ruby) |
|---|---|---|---|---|
| InstanceClaim | CAS claim | `internal/storage/sqlite.go` `ClaimInstance` (+pg/mysql) | `storage/sqlalchemy_storage.py` `claim_instance` | `storage/instance_ops.rb` `claim_instance` |
| InstanceClaim | stale steal | `cleanup_stale_locks` sweep | `auto_resume_stale_workflows_periodically` | `run_stale_lock_cleanup` |
| EpochFencing | fenced write | `UpdateInstanceInputIfLocked`, history append guarded by epoch | same pattern in `record_history` | same pattern in `record_history` |
| CompetingMessageClaim | competing claim | `ClaimChannelMessage` | `claim_channel_message` | `claim_channel_message` |
| WaitRegistration | atomic wait+check | `RegisterWaitAndCheck` | `register_wait` | `register_wait` |
| TaskClaim | CAS claim | `internal/storage/sqlite.go:2496` `ClaimTask` | `sqlalchemy_storage.py:4423` `claim_task` | `actor_ops.rb:227` `claim_task` |
| TaskReclaim | fenced completion write | `sqlite.go:2538` `CompleteTask` — `WHERE claimed_by=? AND state='claimed'` | `sqlalchemy_storage.py:4477` `complete_task` | `actor_ops.rb:250` `complete_task` |
| TaskReclaim | heuristic reclaim | `sqlite.go:2565` `ReclaimStaleTasks` (sweep: `cleanupStaleLocks`) | `reclaim_stale_tasks` (sweep: auto-resume loop) | `reclaim_stale_tasks` (sweep: `run_stale_lock_cleanup`) |
| SupervisorRestart | snapshot expansion + cancel/respawn | `supervisor.go` sync activity | `supervisor.py` sync activity | `supervisor.rb` sync activity |
| ActorFS | conditional write | `FSWrite` / `FSWriteIfVersion` | `fs_write` | `FS.write` |

## What the models say — and what they deliberately don't

**TaskReclaim** — fencing (`claimed_by`-guarded completion write) protects
the row: no completion write can clobber an already-done task. It does
NOT prevent duplicate side-effect execution: task claims have no
heartbeat/renewal, so a slow-but-alive worker's claim can be reclaimed
and a second worker executes the same work. Execution is **at-least-once**;
task handlers must be idempotent. The 135-state fenced exploration shows
`clobbered` unreachable while duplicate execution remains reachable.

**SupervisorRestart** — `CompletedNeverRespawned` holds only when
cancellation is reliable. Cancellation in the implementations is
*cooperative* (a state write the child must observe), so the racy config's
violation is reachable in production: a one_for_all sibling may complete
in the cancel window AND its new generation still spawns. Consequences:
a completed sibling's replacement generation may run its side effects
again — same at-least-once contract as tasks. Closing this gap requires
reliable cancellation or generation-aware fencing in children, neither
of which is currently implemented.

## Known gaps (not yet modeled)

- Recur (archive + input carry-forward). Two implementation bugs were
  found by testing, not modeling (romancy input propagation, shikibu
  archive column list). A model exists nowhere yet.
- Transactional publish (post-commit delivery / rollback non-delivery).
- Compensation (saga) ordering and idempotency.
- Outbox event claiming.

## Running TLC proper

The Go checkers are hand-written transcriptions of the `.tla` models;
they can drift. CI cross-checks one config per spec with real TLC
(`.github/workflows/tla.yml`). To run locally:

```
docker run --rm -v "$PWD:/spec" -w /spec eclipse-temurin:21-jre \
  java -cp /opt/tla2tools.jar tlc2.TLC -config TaskReclaim_new.cfg TaskReclaim.tla
```
