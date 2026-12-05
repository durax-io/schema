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
- `workflow_instances.framework` names the runtime that runs the
  instance: `go` (romancy), `python` (edda), `ruby` (shikibu),
  `typescript` (Taikyu). Each runtime claims and resumes only the
  instances of its own framework, and its recovery sweeps (stale locks,
  expired timers, receive timeouts) do the same. Whoever creates an instance therefore writes the framework of
  the runtime that will run it, including a supervisor that spawns a
  child of another runtime (§7). The runtime that implements a workflow
  never runs a row tagged with another framework.
- `TryAcquireLock` is a single conditional UPDATE; the row counts as
  acquired iff `RowsAffected == 1`. No check-then-act. `RowsAffected`
  must count matched rows, not changed rows (MySQL: `clientFoundRows` /
  `CLIENT_FOUND_ROWS`): a same-holder re-acquire or heartbeat in the same
  second as the previous write changes no column value and would report
  0. Model: `spec/InstanceClaimVerdict.tla`.
- Locks are leases (`lock_timeout_seconds`, default 300), extended by
  heartbeat while running. Writes that mutate instance state
  (status/output/history append) are **fenced**: they carry the holder
  identity in their WHERE clause and fail for non-holders.
- Epoch fencing: every claim gets a fresh, unique token in `locked_by`
  (romancy `NewLockIdentity`: `workerID#<64 random bits>`), and fenced
  writes compare it for equality. Uniqueness is what matters, not order:
  a worker that loses its lease and re-acquires gets a new token, so the
  old run's writes fail. Fencing on the worker id alone does not achieve
  this. A stale holder detecting `ErrLockNotHeld` must abort its run
  without further writes.
- Resumption claims on PostgreSQL and MySQL select with `FOR UPDATE SKIP
  LOCKED` and lease the rows in the same transaction, so concurrent
  workers take disjoint batches. MySQL locks every row a locking read
  reads. A claim that orders its candidates (romancy and shikibu take the
  oldest `updated_at` first) must read them in that order from an index:
  when MySQL sorts them, the claim locks them all and a concurrent claim
  finds none. The index `idx_instances_claim` on `(status, framework,
  updated_at)` gives that order for one status. The claim names it in an
  optimizer hint, `/*+ INDEX(workflow_instances idx_instances_claim) */`,
  because MySQL sorts a small table without it, and a claim of two
  statuses (`running` and `recurred`) claims them one after the other.
  PostgreSQL, and MySQL for a claim without an order (edda), lock only
  the rows a claim returns.
- A crashed worker's instances are recovered by the stale-lock sweep,
  which re-claims expired leases and resumes them. Re-execution is safe
  because workflow logic is deterministic replay over recorded history.
- A graceful shutdown hands back the locks it may hold, so that the next
  process does not wait out their leases: the leader lock in
  `system_locks` (released by the process's own id, whatever the process
  believes about its leadership), the claimed instances it has not
  started, the outbox events its relayer claimed and has not sent (back
  to pending), and any lock whose acquisition the shutdown cut short. A
  statement that a cancel cuts short can have committed while the driver
  reports the cancel. So an acquisition that fails is followed by a
  release that matches only its own token, and a batch claim runs apart
  from the cancel, so that the process sees what it claimed. A run
  handed a lock its caller holds (a batch claim) owns that lock, and
  releases it when the run cannot start.
- Model: `spec/InstanceClaim.tla`, `spec/EpochFencing.tla`,
  `spec/EpochFencingRuns.tla` (per-run credentials).
- Terminal statuses are exactly `completed`, `failed` and `cancelled`,
  and they are sticky: no timer, channel, completion, cancel or resume
  path moves a row off them. `recurred` is not terminal (§5).
- The leader lock is held under an id unique to the process, not under
  a configured worker name: processes that share a worker name would
  otherwise all take the lock as its holder and all act as leader.
- A recovery sweep acts only on what its scan read, because a scan can
  be overtaken: two leaders can run for a while (a leader paused longer
  than its lease goes on with the batch it read before the pause), and a
  job queue can hand one timer to two jobs. A receive timeout fires only
  while the wait the scan saw (the same activity id and deadline) is
  still the instance's current one. A timer fire deletes the timer row
  the scan returned, by its `id`, in the transaction that records the
  fire and makes the instance `running`, and goes on only when that
  delete removed the row. Matching the timer id is not enough: the
  instance can wait under the same timer id again (a recur restarts the
  id counters), and firing the stale read would end that wait early.
- `cancel` is accepted for `running`, `waiting_for_*` and `recurred`
  instances only. A `compensating` instance is already winding down;
  cancelling it would stop its compensations half-way, so cancel answers
  "not cancellable" and leaves it alone.
- Names that begin with `durax.` or with a runtime's own prefix
  (`romancy.`, `edda.`, `shikibu.`, `taikyu.`) are reserved for the
  frameworks: channels, actor names, workflow names and activity ids. A `durax.` name
  belongs to a protocol that every runtime speaks (requests §3f, values
  §8). A runtime's own prefix names its internal workflows, steps,
  channels and actor names, which the other runtimes leave alone.

## 2. Deterministic replay

- Workflow code must be deterministic: all side effects live inside
  activities. Activity results are recorded in history exactly once
  (`{name}:{counter}` IDs) and replayed from cache.
- Activity failures are history too. When an activity gives up (a
  terminal error, or its retry policy is exhausted) the failure is
  recorded as `ActivityFailed` at the activity id, for transactional
  activities as well: the failed attempt's transaction is rolled back
  first, then the failure is appended in its own fenced write. A replay
  returns the recorded failure and does not run the body again.
- Each attempt of a transactional activity runs in its own transaction;
  a failed attempt is rolled back before the next one starts, so none of
  its writes, outbox events or post-commit callbacks survive.
- An activity called inside another activity's body (or inside a
  compensation) is part of the outer one, as a primitive is (§2a): its
  function runs directly, in the outer attempt's transaction if there is
  one. It takes no activity id and records nothing. Its own retry
  policy, timeout and compensation do not apply, and no activity hooks
  run for it. An error it raises is the outer attempt's error, handled
  by the outer activity's retry policy. A manual id given to such a call
  is ignored. Before this rule the inner call took an id from the
  workflow's counter; a replay, which returns the outer result without
  running its body, did not, so a later top-level call of the same
  activity received the nested call's result. History recorded that way
  is left as it is.
- A compensation is stored once for each registration the workflow
  makes. One registered by an activity (romancy `WithCompensation`, edda
  `@on_failure`) is stored with the activity's completion record, for
  transactional and non-transactional activities alike; a replay returns
  the recorded result and does not register it again. One registered by
  workflow code (edda `register_compensation`, shikibu `on_failure`) is
  reached again by every replay: the n-th registration of an
  (activity id, compensation name) pair in a run is the n-th entry stored
  with that pair, and a registration whose entry is stored writes nothing.
  Before this rule every replay stored another entry, and the
  compensation ran once per entry when the workflow failed or was
  cancelled.
- Channel receives, timer sleeps, and event waits are suspension points
  whose outcomes are recorded; replay consumes the recordings.
- Anything nondeterministic needed by workflow logic (status reads of
  other instances, time, randomness) must enter through an activity or a
  recorded suspension outcome.

### 2a. Kernel primitives are recorded steps

- A kernel primitive called from workflow code (names, monitors,
  capabilities, tasks, channel reads, publish/send_to) runs once and
  records its outcome in history; a replay returns the record. A step
  with a side effect proves the lock, applies the effect and records the
  outcome in one transaction, so a run that lost its lease applies
  nothing.
- Inside an activity body a primitive runs directly: the activity is the
  recorded unit, and the primitive consumes no step id.
- A read step can run more than once when the worker dies before its
  record commits; later steps only ever observe the recorded outcome.
- A step records a returned value or a kernel-defined error. The codes:
  `task_conflict`, `task_not_found`, `actor_name_taken`, `fs_conflict`,
  `sandboxed`, `channel_forbidden`, `not_owner`, `cursor_not_found`,
  `invalid_argument` (argument validation, unserializable payloads, bad
  paths or kinds: anything detected before storage is touched),
  `instance_exists` (an instance id that a step would create exists
  already, §7a, §10). A replay restores the code as the port's error
  class.
- Any other error (driver and storage errors, unexpected exceptions) is
  not recorded: it **aborts the run**. The primitive raises a run-abort
  error, every later primitive and activity in the same run fails with
  the same error, and the engine ends the run without completing,
  failing or compensating the instance. It releases the lock and leaves
  the instance `running`, so a later run replays and executes the
  primitive again. In Python the abort error derives from
  `BaseException`, in Ruby from `Exception`, so ordinary handlers do not
  swallow it.
- Lock loss and cancellation of the run's context (shutdown) end a run
  the same way: no compensation, no recorded failure, no completion.
- A blocking receive refused on a sealed channel records the refusal
  (code `channel_forbidden`) at the receive's id, so a replay returns the
  same error even after the grants changed.

### 2b. Patching (changing the code of running workflows)

- `patched(id)` lets workflow code take a new branch in new instances and
  in instances that have not reached the call yet, while an instance that
  went past it on the old code keeps the old branch. A run answers once
  for each id; a later call in the same run returns the same answer.
- The answer, in this order:
  1. the history of the instance's current iteration has the marker of
     `id`: true;
  2. a recorded entry that the run has not replayed yet comes after every
     entry it has replayed (by history row id): false, and nothing is
     recorded. The instance went past this point on the old code;
  3. otherwise the run appends the marker and answers true. The marker is
     a `PatchMarker` event at the activity id `{runtime}.patch:{id}`
     (`romancy.patch:`, `edda.patch:`, `shikibu.patch:`) with the data
     `{"patch_id": id}`, appended in a fenced write (§1).
- The recorded entries are the records a replay hands back in place of
  running code: activity results and failures, step records (§2a), and
  the outcomes of receives, receive timeouts, timers and event waits. The
  record an iteration starts with after a recur (§5) counts as replayed
  from the start of the run. Markers and compensation records are not
  entries.
- So an instance that recorded nothing after the place of the call takes
  the new branch. Nothing the old code did after that place is in its
  history, so the new branch cannot contradict it.
- A marker write that fails aborts the run (§2a): the answer is recorded
  before the workflow acts on it.
- Inside an activity body or a compensation, `patched` answers true and
  records nothing: these always run the current code.
- An id is 1 to 200 bytes. Any other id is a programming error and records
  nothing: romancy aborts the run, and edda and shikibu raise their
  invalid-argument error.
- There is no deprecation call. Once no instance that may take the old
  branch remains, delete the call together with the old branch; markers
  left in histories are ignored. A recur starts a fresh history, so the
  next iteration answers true.

### 2c. Activity identity (idempotency keys)

- A runtime tells an activity body, and a compensation, which call it is
  running: the instance id, the workflow name, the activity id, the
  attempt, whether it is a compensation, and an idempotency key (romancy
  `GetActivityInfo(ctx)`, edda `get_activity_info(ctx)`, shikibu
  `ctx.activity_info`, Taikyu the fields of `ActivityContext`). Workflow
  code gets none. A nested activity (§2) sees the outer call's identity.
- In a compensation the activity id is the id of the call it
  compensates. The attempt is 1 where a compensation runs once (romancy,
  edda, shikibu); Taikyu retries a compensation under its activity's
  retry policy, and the attempt counts those attempts from 1, as for an
  activity.
- The attempt counts the body's attempts in one execution of the call,
  from 1. A restart of an attempt after a database write conflict is not
  a retry and does not count. A later run that executes the call again,
  after the run that started it was lost, counts from 1 again.
- The key is the same on every attempt of one activity call and on every
  execution of it, on any worker. It differs for every other call:
  another activity id, the same id in another iteration (§5), another
  instance. A compensation entry has its own key: the same each time that
  compensation runs, and different from the key of the call it
  compensates.
- The key is the lowercase hex SHA-256 of the JSON text of an array:
  `["{runtime}.activity.v1", instance_id, iteration, activity_id]` for an
  activity, and `["{runtime}.compensation.v1", instance_id,
  compensation_id]` for a compensation, where `compensation_id` is the
  entry's row id in `workflow_compensations`. Keys of different runtimes
  need not be comparable, since an instance runs in one runtime (§1).
- `iteration` is an integer that is the same for every run of one
  iteration. Once an iteration has run an activity, every later
  iteration has a larger value.
  romancy uses the history row id of the record that opened the iteration
  (0 in the first one). edda, shikibu and Taikyu use the largest
  `workflow_history_archive.id` of the instance (0 before the first
  recur): a recur archives the iteration's history in the transaction
  that sets the next input, and nothing deletes archived rows.
- A run reads `iteration` once, before the workflow code runs. A run that
  lost its lock to a run that has since recurred keeps the iteration it
  started in, so its keys do not collide with the next iteration's calls
  of the same activity ids.
- The key makes a call that runs again idempotent only where the called
  system deduplicates by it (an `Idempotency-Key` header, a request id).
  The runtime does not deduplicate the effects of activities itself.

## 3. Channels

- Three modes: `broadcast` (every subscriber receives every message),
  `competing` (each message is claimed by exactly one subscriber),
  `direct` (point-to-point, channel name suffixed with the target
  instance id).
- Competing delivery is a claim race resolved by a conditional UPDATE —
  exactly one claimant wins; losing claimants must not observe the
  message as theirs. Model: `spec/CompetingMessageClaim.tla`.
- Claiming, recording the message in the consumer's history and deleting
  it are one transaction that re-checks the claim. As separate statements,
  a stale-claim takeover between claim and record lets two consumers
  record the same message. A push delivery writes into a subscriber's
  wait slot only while that subscriber is waiting on the channel;
  otherwise nothing ever reads the record and the message is lost.
  Model: `spec/CompetingMessageClaimSplit.tla`.
- A message's data is JSON (`data_type` `json`, in `data`) or bytes
  (`binary`, in `data_binary`). Each runtime publishes its byte type as
  bytes and receives bytes as it: Go `[]byte`, Python `bytes`, a Ruby
  String in the binary encoding (ASCII-8BIT). Any other value is JSON, a
  string among them.
- A delivery may record a message in the history of an instance of
  another runtime (a runtime delivers to every instance waiting on the
  channel, whatever its framework), so every runtime replays the receive
  records that the others write. A record says what its data is,
  whatever runtime writes it: JSON data as it is with `"data_type":
  "json"`, bytes in base64 with `"data_type": "binary"`, which a replay
  returns as the same bytes. Edda takes a record without `data_type` for
  one that its versions before 0.17 wrote, which recorded only objects.
- Receive/registering a wait and releasing the instance lock is one
  atomic storage operation; a message pending at registration time keeps
  the instance runnable instead (missed-wakeup closure).
  Model: `spec/WaitRegistration.tla`.
- The registration is fenced: it changes nothing unless the caller still
  holds the lock. The sweep that returns a waiting instance with a
  pending message to running clears its wait registration (activity id,
  timeout) in the same statement, and timeout or delivery resumes move
  only `waiting` to `running`. A wait registration therefore exists only
  while the instance is waiting, and a completed instance is never
  resumed. Model: `spec/WaitRegistrationSub.tla`.
- One receive may wait on several channels (`wait_event` waits on the
  event type and on the caller's direct channel, §3c). The wait is
  registered on each of those subscriptions with the same activity id,
  its timeout on the first one only, and a message pending on any of
  them keeps the instance runnable. A delivery, a timeout or the requeue
  sweep ends the wait on all of them; a delivery on one channel after
  that finds no wait. Such a receive takes the oldest pending message of
  its channels first.
- Pending messages are taken in row id order (the numeric
  `channel_messages.id`; the broadcast cursor is a row id).
- The ids of one channel commit in id order. Every insert into
  `channel_messages` (a publish or send_to, from workflow code or inside
  an activity, a CloudEvent, a DOWN, a task notice) first takes the
  channel's insert lock in its transaction, before the row gets its id,
  and keeps it until the transaction commits or rolls back. An insert
  outside a transaction runs in a short transaction of its own: an
  autocommit statement would release the lock before the insert. Of two
  ids of a channel, the smaller then belongs to the transaction of the
  larger or to one that ended before the larger was assigned, and the
  database makes a commit visible before it releases the transaction's
  locks. (This relies on ids being assigned in increasing order:
  PostgreSQL's `SERIAL` with the sequence's default `CACHE 1`, InnoDB's
  `AUTO_INCREMENT`.) What a reader sees of a channel is therefore a
  prefix of its ids, and a position it advances (a
  delivery cursor, the `MAX(id)` a subscription starts at, the id a
  `read_channel_after` caller keeps) never passes a message that commits
  later. Without the lock, transaction A takes id 5, B takes 6 and
  commits, a reader delivers 6 and moves its cursor to 6, and 5, committed
  after, is never delivered. Competing receives go by claims, not
  positions, and lose nothing either way.
  - PostgreSQL:
    `SELECT pg_advisory_xact_lock(hashtextextended('durax:channel:' || $1::text, 0))`
    with the channel name as `$1`. The server computes the key, so every
    runtime takes the same lock. Two names whose keys collide share a lock,
    which only makes their publishers wait for each other.
  - MySQL: `INSERT INTO channel_publish_locks (channel) VALUES (?) ON
    DUPLICATE KEY UPDATE channel = channel`, the exclusive lock on the
    channel's row. MySQL has no transaction-scoped advisory lock:
    `GET_LOCK` belongs to the session, and on a pooled connection it
    outlives the transaction. A lock row may be deleted at any time; the
    next insert creates it again.
  - SQLite: none. One connection writes at a time, until it commits.

  Every runtime that writes to the database takes the lock: a single
  inserter without it reopens the race for every reader. A receive that
  reads several channels keeps a position per channel, so the lock of each
  channel is enough; it takes the oldest message pending when it reads
  them, and a message that commits later on another of its channels may
  have a smaller id and comes next. Publishers to one channel wait for each
  other's commits, so a transactional activity that publishes holds the
  channel until it commits. Two transactions that publish to two channels
  in opposite orders can deadlock; the database aborts one (§9). On
  PostgreSQL each channel a transaction locks takes an entry of the shared
  lock table (`max_locks_per_transaction` × `max_connections`), so a
  transaction that publishes to thousands of channels needs it raised or
  its publishes split.
- Transactional publishing: messages inserted inside an activity
  transaction are only delivered to waiting subscribers after commit;
  rollback undoes both.
- Direct channels are private. Subscribing to, receiving from or reading
  (cursor reads, try-receive) a channel `L:X`, where `X` is the id of an
  existing instance other than the caller, fails with
  `channel_forbidden` whatever the seal state. Every `:` is a candidate
  split point, since instance ids may contain `:`. Sending to `L:X`
  (send_to, a publish to the physical name, a targeted CloudEvent) stays
  allowed.
- A direct channel is its instance's mailbox: it keeps what is sent to
  it. A subscription to the caller's own direct channel `L:{self}`
  receives the messages sent to it before the subscription too, but
  never one the instance received: a port that reads direct channels
  with a broadcast cursor starts it, unless a delivery cursor exists,
  after the last message of the channel that the instance's history
  (archived iterations included) records as received, and at 0 when
  there is none. This covers an instance that a version keeping the
  position only in its subscription ran (edda before the durable
  cursors), once a recur or an unsubscribe deleted the subscription.
- Broadcast positions are durable. Every port reads and advances
  `channel_delivery_cursors` (instance, channel → last delivered row id)
  and creates it when a subscription starts. A port that also keeps
  `channel_subscriptions.cursor_message_id` reads the later of the two:
  another runtime's delivery may advance only the durable cursor.
  Unsubscribing and recur (§5) keep the durable cursor, so subscribing
  again continues where the subscription stopped.
- Cursor reads are read steps and need a `channel_sub` token on a sealed
  channel:
  - `read_channel_since(channel, message_id)` returns the messages after
    `message_id`, a message id read earlier from the same channel. When
    no message with that id exists on the channel any more (consumed,
    cleaned up, or never there) the read fails with `cursor_not_found`
    instead of returning the whole channel. An empty id reads from the
    beginning.
  - `read_channel_after(channel, after_id)` takes the numeric row id of
    the last message read and returns the messages with a larger id, in
    id order. It keeps working after the cursor message is deleted; `0`
    reads from the beginning. Returned messages carry both ids.

### 3a. Sealed channels (capability enforcement)

- Capability kinds: `actor`, `channel_pub`, `channel_sub`, `fs_write`.
  Tokens are `cap:{kind}:{target}:{secret}`; only the SHA-256 of the
  secret is stored.
- A channel is **open** while no grant of the matching kind exists for
  it; the first grant **seals** it. Sealed channels require a valid
  `channel_pub` token for publish/send_to and a `channel_sub` token for
  receive. Revoking the last grant re-opens the channel.
- Expiry does not unseal. A channel stays sealed while any grant of the
  kind exists for it, expired or not; an expired token no longer
  validates. The expiry sweep deletes an expired grant only while another
  grant for the same `(kind, target)` remains that is unexpired or newer
  (`created_at`, then `id`), so the newest expired grant stays.
- From workflow code, revoking a capability succeeds only for the
  instance that issued it (`granted_by`). Any other instance gets
  `not_owner`, recorded like other step errors. An unknown capability id
  is a successful no-op. Storage-level and admin APIs keep their
  unconditional forms.
- Capability key. A port can be given a key (an app option, else the
  environment variable `DURAX_CAPABILITY_KEY`, whose UTF-8 bytes are the
  key). With a key, a new capability's secret is
  `hex(HMAC-SHA256(key, capability_id))` (lowercase, 64 characters), and
  the recorded step holds only `{"id", "kind", "target", "derived": true}`;
  a replay derives the token again. Without a key the token is stored in
  plain text in the recorded step. Every worker sharing a database uses
  the same key, and the key must not change while instances that issued
  capabilities are alive.
- CloudEvents ingress respects seals. When the channel an incoming event
  is published to (its `type`, or `type:{instance}` for a targeted event)
  is sealed for `channel_pub`, the event must carry a valid token in the
  extension attribute `capabilitytoken` (binary mode: header
  `ce-capabilitytoken`). Otherwise the endpoint answers HTTP 403 with
  `{"error", "error_type": "Forbidden", "retryable": "false"}`, publishes
  nothing and starts no workflow. The attribute is stripped from the
  extensions stored with the message.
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
  parent (spawn/supervision), a sandboxed parent forces the child row to
  `sandboxed=1`. A recur continues the same instance (§5) and keeps its
  flag; rows that an older version created as a continuation
  (`continued_from`) inherited it the same way. There is no operation
  that clears the flag.
- Delegation needs no additional mechanism: a parent passes existing
  capability tokens to the child through the child input.
- Phase B enforcement is application-layer only. Code running in the
  worker process can still bypass it by using storage directly; hard
  database enforcement (for example PostgreSQL row-level security) is
  Phase C scope and is not implied by this flag.

### 3c. CloudEvents ingress

- The endpoint answers `202` only once the event is stored: its channel
  message is committed, and so is the instance of each workflow that the
  runtime starts for the event's type (none for a targeted event, see
  below). What follows (waking the subscribers waiting on the channel,
  the first runs of those instances, application handlers) may run
  before or after the answer, and its errors do not change the answer:
  a workflow that fails in its first run has still accepted the event.
- The endpoint reads both content modes of the CloudEvents HTTP binding.
  A structured-mode request (Content-Type `application/cloudevents+json`)
  carries the event in its body. A binary-mode request carries the
  attributes in `ce-*` headers (at least `ce-specversion`) and the data
  in its body, its Content-Type being the `datacontenttype`. The body of
  a request in neither mode is read as a structured event, whatever its
  Content-Type. The batched mode is not supported.
- The data is read by its `datacontenttype` (without parameters), the
  same way in both modes:
  - a JSON type (`*/json`, `*/*+json`): its JSON value; data that is not
    JSON is unreadable;
  - `text/*`: a JSON string of the text if it is UTF-8, otherwise bytes;
  - any other type: bytes;
  - no type: in structured mode, the `data` member's JSON value or the
    bytes of `data_base64`; in binary mode, the body's JSON value if it is
    JSON, otherwise bytes.

  A structured `data_base64` is decoded and then read by the type (with
  `application/json` it is a JSON value). With a type that is not JSON,
  the `data` member is the text of the data, and must be a string or the
  event is unreadable: its UTF-8 bytes are the data (with
  `application/xml`, the string's bytes). Empty data (an empty body, an
  empty `data_base64`) is no data. Bytes are stored as a binary message
  (§3), so each runtime receives them as its byte type.
- Every runtime stores an event in one form, so a workflow of any
  runtime receives what another stored: one channel message whose data
  is the event's data (JSON `null` for none), what a receive of the
  channel returns. Its metadata holds the event's attributes under `ce_`
  keys: `ce_specversion`, `ce_id`, `ce_source` and `ce_type`, those of
  `ce_time`, `ce_datacontenttype`, `ce_dataschema` and `ce_subject` that
  the event has (a runtime stamps no time on an event without one), and
  `ce_extensions`, an object of the extension attributes without
  `capabilitytoken`. A runtime may keep keys of its
  own beside them. The `ce_` keys are reserved for the attributes:
  `wait_event` returns the data with them, and the data alone for a
  message without them (one published from workflow code). Earlier
  versions stored other forms (romancy the attributes and the data
  together in the message data, shikibu the attributes under their own
  names in the metadata), and each runtime still reads its own, which
  pending messages and recorded receives keep.
- An event that cannot be read, or lacks one of the required attributes
  `specversion`, `id`, `source` and `type` (an empty one is missing), is
  answered with HTTP 400 and a false `retryable`, and nothing is stored.
  The type names the channel, and the id is what a waiting workflow
  tells a retried event by: a runtime does not make one up for an event
  without it. An event that cannot be stored is answered with
  HTTP 500 and a true `retryable`. A runtime that is not running (not
  started, or shutting down) may refuse events with HTTP 503, also
  retryable.
- Senders retry, so an event is delivered at least once: a retry after a
  partial store or a lost answer stores it again. The ingress does not
  deduplicate on the CloudEvent `id`.
- An event for one instance (the extension attribute
  `romancyinstanceid`, `eddainstanceid` or `shikibuinstanceid`) is stored
  on that instance's direct channel `type:{instance}`, never on `type`:
  no other instance receives it, and the seal check (§3a) is made on that
  channel. It is for its target only, so it starts no workflow and runs
  no application handler of its type. In the instance,
  `wait_event(type)` reads `type` and `type:{self}` and waits on both
  (§3), so it receives the event even when it arrived before the wait.
  A plain receive on `type` reads only the events for every waiter; a
  direct receive (or, where a direct subscription makes `receive(type)`
  read the direct channel, any receive and `wait_event` after it) reads
  only the targeted ones. A publish with a target instance from workflow
  code stores on the same direct channel.
- Upgrade: an instance that began waiting before this rule waits on
  `type` alone (its `type` subscription carries the wait, its
  `type:{self}` subscription does not). When an event for it is stored
  and cannot be delivered, the runtime that stored it takes the
  instance's lock, re-checks that, ends the wait and sets the instance
  running; its next `wait_event` reads the event from the direct channel.
- Work that runs after the answer is tracked: shutdown waits for it or
  cancels it, within a bound, before it closes storage. A crash or a
  cancellation loses nothing that was stored. An undelivered message
  stays pending, and the sweep that returns a waiting instance with a
  pending message to running (§3) resumes its waiters. An instance whose
  first run did not finish is resumed like any other running instance
  (§1). Application handlers that are not workflows are not run again.

### 3d. Transactional outbox

- An outbox event is a row of `outbox_events`, written in the caller's
  transaction. A relayer sends it later, at least once, as a CloudEvent
  over HTTP: `id` is the event id, `type` and `source` are the row's,
  `time` is its `created_at`, and `datacontenttype` is its
  `content_type`. Rows carry no framework: the relayer of every runtime
  sends every row, whichever runtime wrote it.
- The data is JSON or bytes, as in a channel message (§3). Each
  runtime's byte type (Go `[]byte`; Python `bytes`, `bytearray` and
  `memoryview`; a Ruby String in ASCII-8BIT) is written as a binary row:
  `data_type` `binary`, the bytes in `event_data_binary`, `event_data`
  NULL. Any other value is a JSON row: `data_type` `json`, its JSON text
  in `event_data`, `event_data_binary` NULL. A row whose `data_type` is
  not `binary` is read as JSON (romancy wrote an empty `data_type` before
  v0.9.1).
- `content_type` is the media type the caller gives, otherwise
  `application/json` for JSON data and `application/octet-stream` for
  bytes.
- The relayer sends the data in a form that the ingress (§3c) reads back
  as it was written. Bytes are sent as bytes: the body in binary mode,
  `data_base64` in structured mode. JSON data with a JSON type is sent as
  its JSON value. With a type that is not JSON, a JSON string is sent as
  its text, and any other JSON value as its JSON text; with `text/*` the
  ingress reads either back as a string.
- A direct send that does not go through the outbox (edda's
  `send_event`) follows the same rules.
- Earlier versions sent other forms. romancy sent bytes as a base64 JSON
  string and could not send a binary row. edda's relayer sent no
  `datacontenttype` and the send time as `time`, and its `send_event`
  wrapped data that is not an object in `{"_data": ...}` and failed on
  bytes. shikibu could not send a binary row and wrote no
  `content_type`.

### 3e. Messages from outside workflows

- Application code outside any workflow can store a message for
  workflows: `send_to_workflow(instance, channel, data)` on the instance's
  direct channel `channel:{instance}` (what `send_to` does from workflow
  code), and `publish_to_channel(channel, data)` on `channel` (what
  `publish` does). The data and the optional metadata follow §3.
- A direct send needs a target that exists and has not ended. An unknown
  instance is "not found", a completed, failed or cancelled one "already
  ended", and nothing is stored.
- A sealed channel (§3a) needs a valid capability token for the channel
  the message is stored on, as at the ingress (§3c).
- The call returns once the message is stored. Inside the caller's
  database transaction the message commits or rolls back with it. The
  wake of the subscribers waiting on the channel follows the commit; if
  it never runs, the message stays pending and the requeue sweep resumes
  its waiters (§3).
- A runtime whose ingress refuses events while it is not running (§3c)
  refuses these calls too, with an "app not running" error, and stores
  nothing. romancy and edda refuse; shikibu, whose web-only processes
  never start, does not.

### 3f. Requests

- A request is a message with a durable answer. Its protocol is the same
  in every runtime, so a caller of any runtime can ask a workflow of any
  runtime, and its names use the shared prefix `durax.` (§1).
- The request travels on the target instance's direct channel of
  `durax.request.{name}`, that is on `durax.request.{name}:{instance}`,
  as the JSON object `{"id": request id, "data": JSON value}`. A request
  id is 1 to 200 bytes, and it is unique per target instance across
  names.
- The answer is a sequence of JSON messages on the channel
  `durax.reply:{instance}:{request id}`, to which nobody subscribes:
  `{"state": "accepted"}`, then one final state, `{"state": "done",
  "data": JSON value}` or `{"state": "rejected", "reason": string}`. The
  first final state is the answer. Readers skip messages they cannot
  read.
- The workflow side (`receive_request(name)`) subscribes to
  `durax.request.{name}` in direct mode and receives from it. A message
  that is not such an object (no non-empty string `id`, or no `data`) is
  skipped. For the others an effect step accepts the request: it
  publishes `accepted`, unless the reply channel holds a message already.
  Then the request was received before (a redelivery, or a caller that
  sent it again), and it is skipped. Data that the workflow cannot decode
  into the type it expects is rejected with a reason, and the receive
  goes on.
- `respond` and `reject` are effect steps that publish the final state.
  A request is answered once: a second answer is `invalid_argument`.
- The caller side (`request(instance, name, data)`, outside workflows)
  reads the reply channel first. A final state there is the answer, so a
  call with the id of an answered request returns that answer. A request
  that was accepted is not sent again; any other is sent as a direct send
  (§3e). Then the caller reads the reply channel until the final state
  arrives or its own deadline passes. When it sees the instance in a
  terminal status, it reads the reply channel once more, because the
  answer and the end are separate commits; without a final state it
  answers "unanswered". A rejection is an error that carries the reason.
- Answers last as long as channel messages are kept (their retention).

## 4. Tasks (claimable work items)

- `actor_tasks` is the language-neutral work queue: post (with optional
  input data), claim (oldest open task per channel, conditional UPDATE —
  exactly one winner), complete/fail with result.
  Model: `spec/TaskClaim.tla`.
- On PostgreSQL and MySQL a claim picks its task with `SELECT ... ORDER BY
  created_at, id LIMIT 1 FOR UPDATE SKIP LOCKED` and claims it in the same
  transaction, which holds the row until it ends (with no transaction of its
  own, the claim makes one). Concurrent claims on one channel then take
  different tasks instead of waiting for one another's rows. Before, every
  claim picked the oldest open task, the losers waited for the winner's
  commit and retried on the next one, and a claim that lost three times
  returned no task while open tasks remained. The index
  `idx_actor_tasks_channel_state` is `(channel, state, created_at, id)`:
  MySQL locks every row a locking read reads, and without the claim order in
  the index a claim reads and locks every open task of its channel to sort
  them, so a concurrent claim finds none. SQLite has one writer, and its
  claim does not lock.
- A claim returns no task when none can be claimed now: every open task of
  the channel is held by a claim in progress, or there is none. A claim
  that rolls back aborts its run, whose replay claims again, so its task is
  not left behind. Claims of one channel still commit one at a time: each
  publishes its notice on `{channel}:tasks` under that channel's insert
  lock (§3).
- Claiming stamps `claimed_at` and increments `attempts`. The claimant
  learns which task it claimed from the claim itself (pick an id, claim
  that id, read that id), never by re-querying its newest claimed task.
  Model: `spec/TaskClaimReadBack.tla`.
- Completion is fenced on the attempt as well as on `claimed_by`
  (`AND attempts = <attempt the claim returned>`): the claimant is the
  instance id, and one instance can hold two attempts of the same task.
  Model: `spec/TaskReclaimAttempts.tla`.
- **Orphan reclaim**: a claim whose `claimed_at` is older than the lock
  lease (300s by default) is presumed dead; the leader sweep returns such
  tasks to `open` so another worker can retry. There is exactly one
  reclaimer (the leader) so reclaim itself needs no additional protocol.
- `wait_task`/`wait_any_task` are receives on the `{channel}:tasks`
  lifecycle event stream; poll observations are authoritative, the
  stream is only a wake-up.

## 5. Recur (bounded-history iteration)

- `recur(new_input)` archives the instance's history and continues the
  workflow as a tail call on the **same instance id**, preventing
  unbounded history growth in long-running loops.
- One transaction, after proving the run still holds the lock (a run
  that lost its lease changes nothing):
  1. move the instance's history rows to the archive (inserts into
     archive tables name their columns);
  2. delete its channel subscriptions (with their wait registrations),
     timer subscriptions and group memberships, but keep its
     `channel_delivery_cursors`, so a re-subscribed broadcast channel
     continues after the last message delivered before the recur;
  3. delete its registered compensations: each iteration is a finished
     unit, and a failure in a later one must not undo an earlier one;
  4. set `input_data` to the new input;
  5. set status `recurred`.
- A port may run the next iteration at once. In any case a sweep picks up
  `recurred` instances whose lock is free or expired, sets them
  `running` and runs them from empty history with the new input, so a
  crash after the commit loses nothing.
- Everything bound to the instance id survives an iteration: actor
  names, monitors (as target and as watcher), capabilities it issued,
  tasks, `/actor/{id}/` files and the sandbox flag. `recurred` is alive:
  no DOWN is sent and no name is freed for it.
- `continued_from` is no longer written. Rows written by an older
  version that continued on a new id keep theirs.
- `history_stats` (romancy `GetHistoryStats`) is a recorded read step
  (§2a). It returns the number of history rows of the current iteration
  and the total length in bytes of their `event_data` and
  `event_data_binary`, so that a workflow can decide when to recur. The
  numbers are the runtime's own, because the runtimes record different
  amounts. Inside an activity body it reads the current history and
  records nothing.

## 6. Actors, registry, monitors

- `actor_registry` maps logical actor names to instances; registration
  is idempotent per name, and the mapping is how senders address stable
  actors across restarts.
- From workflow code, unregistering a name succeeds only for the instance
  that holds it; any other instance gets `not_owner` (recorded). An
  unbound name is a successful no-op.
- The name of an instance that reached a terminal status is freed
  whether or not anyone monitors it.
- `Monitor`/`Unmonitor` produce DOWN notifications to watchers when the
  target terminates. DOWN is a wake-up signal, never the authority:
  watchers must confirm against the actual instance status row. The
  sweep sends a DOWN only for a monitor row it deleted, so each monitor
  gets at most one.
- The runtime that ends an instance (completion, failure, cancel) sends
  the DOWNs of the monitors on it right after the end commits, and wakes
  the watchers that wait for them. The sweep stays as the backstop. A
  DOWN still goes out only for a monitor row that its sender deleted, so
  each monitor gets at most one.

## 7. Supervision

- A supervisor is an ordinary actor running a library-provided loop over
  a static child set: spawn, observe, restart per strategy.
- Restart means a NEW instance of the same workflow with the same input;
  child ids are deterministic — `{supervisor}:{child_name}:g{gen}` — so
  a replayed spawn is idempotent. A supervisor that recurs keeps its id,
  so its child ids stay stable; a child that recurs stays the same child
  and is not restarted while alive.
- Strategies: `one_for_one` (restart only the dead child), `one_for_all`
  (restart all non-terminal children), `rest_for_one` (restart the dead
  child and all started after it). Restart modes: `permanent` (always),
  `transient` (only on abnormal termination), `temporary` (never).
- Restart intensity (`max_restarts` within `within_seconds`) escalates
  by crashing the supervisor itself; initial spawns never count.
- The poll is authoritative — instance rows decide who is dead; sleep
  (or DOWN messages, where they survive iteration) only bounds latency.
- Restarting a live child cancels it with a conditional update
  (non-terminal → `cancelled`). If the cancel matches no row the child
  reached a terminal status first: the supervisor applies the child's
  restart mode to that status instead of respawning it unconditionally.
  Terminal statuses are sticky (§1). With both, a
  transient child that completed is never respawned by a sibling's
  restart; with a best-effort cancel whose result is ignored it can be.
  Model: `spec/SupervisorRestartCAS.tla`. The generation-encoded id
  still makes a replayed spawn idempotent.
- A child may be a workflow of another runtime. Its spec names the
  child's framework (by default the supervisor's own), and the supervisor
  writes it on the child row (§1). Status reads and the conditional
  cancel do not depend on the framework, so such a child is watched,
  stopped and restarted like any other.
- The supervisor cannot know another runtime's source hash, so that
  child's row gets an empty `source_hash`, which every runtime accepts
  for any version of the workflow it registers. The supervisor makes sure
  the `(workflow_name, '')` row exists in `workflow_definitions`, which
  the instance row references.
- A child without an input gets its runtime's empty input: `null` for
  `go`, which decodes it into the zero value of the workflow's input
  type, and `{}` for the others: `python` and `ruby` take the input as
  keyword arguments (so it must be a JSON object), and `typescript`
  passes it to the workflow as its one argument.

### 7a. Child workflows

- A workflow starts a child (`start_child`) with an effect step. In one
  transaction it creates the child's instance (`running` and unlocked,
  with the parent as `parent_instance_id` and the framework of the
  parent's runtime) and the parent's monitor on it. A replay returns the
  same child. A child id given by the caller that exists already is
  `instance_exists` (§2a). The child of a sandboxed parent is sandboxed
  (§3b). A child is a workflow of the parent's runtime.
- The logical channel of the monitor says what happens when the parent
  ends first: `{runtime}.link.{child}` (linked, the default) or
  `{runtime}.watch.{child}` (detached). The DOWN arrives on the parent's
  direct channel of it (§6).
- When a parent ends (completed, failed, cancelled) before a linked
  child, its runtime cancels the child right after the parent's end, with
  §1's cancel: the child's compensations run, and a `compensating` child
  is left alone. A child whose run holds its lock at that moment cannot
  be cancelled yet; a run releases its lock when it suspends or ends, so
  the runtime tries again shortly (romancy: after 50 ms, then twice as
  long each time up to 1 s, for up to 30 s). The leader sweep, which finds
  the link monitors whose watcher has ended, is the backstop. A detached
  child keeps running. A parent that recurs has not ended, and its
  monitors survive (§5).
- `result` waits for the DOWN on that direct channel. The channel is a
  mailbox (§3), so a child that ended before the wait is seen at once.
  Then a recorded read step reads the child's row: the output of a
  completed child, or an error for a failed child (with its message) or
  a cancelled one. Calling `result` again on the same handle returns the
  same outcome.

## 8. Shared filesystem

- Two namespaces: `/actor/{id}/...` (private; only the owning instance
  may read/write — ownership derived from the path) and `/shared/...`
  (read-open, write requires an `fs_write` capability).
- Listing (`fs_list`) follows read permission; listing `/` must not
  enumerate other actors' private spaces.
- Writes are conditional PUTs with conflict detection
  (`spec/ActorFS.tla`); large payloads belong in the CAS blob store,
  referenced as `blob:sha256:{hex}`.
- Values publish pieces of workflow state for code outside the workflow.
  `set_value(key, value)` writes the value's JSON to
  `/actor/{id}/.durax/values/{key}` with a conditional put on the version
  it read. From workflow code it is an effect step; inside an activity
  body it is part of the activity's transaction. A key is 1 to 200 bytes
  and has no `/`. `get_value(instance, key)`, outside workflows, reads
  that file: an unknown instance is "not found", a missing file "no
  value". Values survive recur and the end of the instance, and every
  runtime reads the values of the others.

## 9. Database dialects

- Every session uses UTC as its time zone: timestamp columns hold UTC
  wall clocks, and the database's `NOW()` must agree with the timestamps
  the ports write.
- Every MySQL session runs at `READ COMMITTED`, PostgreSQL's default.
  The protocols here are not designed for REPEATABLE READ's stale
  snapshots and next-key/gap locks. `RowsAffected` counts matched rows
  (§1).
- A deadline (timer, receive timeout) never passes early. SQLite stores
  timestamps as text to the second and MySQL in `TIMESTAMP(0)` columns,
  so a deadline with a fraction loses it. Either round the deadline up to
  a whole second before storing it (romancy's timers, which expire at
  `deadline <= now`), or expire it only once the stored second is past
  (`deadline < now`, romancy's receive timeouts).
- An insert that may hit an existing row is a no-op on conflict
  (`ON CONFLICT DO NOTHING`; on MySQL, handle the duplicate-key error).
  Never MySQL's `INSERT IGNORE`: it also turns truncation and foreign-key
  errors into warnings.
- MySQL compares identifiers (instance ids, channel names, actor names,
  paths, capability targets) under the database's collation. With the
  default `utf8mb4_0900_ai_ci` that ignores case and accents, which
  PostgreSQL and SQLite do not. Create the database with a binary
  collation (`utf8mb4_0900_bin`) for byte-exact comparison. Do not change
  the collation of single columns: a capability target and the channel
  or path it guards must compare the same way.
- SQLite file databases run in WAL mode. There a transaction that reads
  before its first write fails at once with `SQLITE_BUSY` or
  `SQLITE_BUSY_SNAPSHOT` when another connection wrote in between
  (`busy_timeout` does not help). An activity attempt that fails this way
  is rolled back and run again in a new transaction; the restart is not a
  retry (at most 10 restarts). An activity called inside another
  activity's body is part of the outer attempt (§2), so a conflict there
  restarts the outer attempt. An attempt that runs inside a transaction
  it did not begin (edda's workflow-level `ctx.transaction()`) does not
  restart on its own; the error goes to the code that began the
  transaction. A savepoint belongs to its enclosing transaction even
  when it holds that transaction's first write: a driver that sends
  BEGIN only before the first write (Python's sqlite3) must be made to
  begin the transaction before the SAVEPOINT, or releasing the savepoint
  commits.
- A transaction that PostgreSQL or MySQL aborts to break a deadlock
  (SQLSTATE `40P01`, error 1213), such as one of two that take the insert
  locks of two channels in opposite orders (§3), is a conflict of the same
  kind: an activity attempt it aborts is rolled back and run again in a
  new transaction, and the restart is not a retry (the same bound of 10).
  A primitive's step transaction it aborts ends the run (§2a). MySQL rolls
  the whole transaction back, so the statements after the error would run
  outside any transaction: code that gets the error returns it instead of
  going on with the transaction.
- On PostgreSQL a runtime may send NOTIFY to wake the loops of other
  processes sooner. The runtimes share the channels, so a notification
  has the same JSON payload whichever runtime sends it:
  - `workflow_resumable`: an instance became resumable.
    `{"wf_id": instance id, "wf_name": workflow name}`, the name when
    known.
  - `workflow_channel_message`: a channel message was stored.
    `{"ch": channel, "msg_id": message_id}`.
  - `workflow_outbox_pending`: an outbox event was stored.
    `{"evt_id": event id, "evt_type": event type}`.
  - `workflow_timer_expired`: despite the name, a timer was registered.
    `{"wf_id": instance id, "timer_id": timer id, "expires_at": RFC 3339}`.

  A notification goes out after the commit of what it announces (a
  NOTIFY sent inside the transaction does that) and is only a hint: a
  runtime works without it, through its polling and sweeps, and a
  receiver reads only the keys it uses. A runtime that delivers on a
  channel notification takes the channel from `ch`, and a leader that
  sleeps until its earliest timer can wake for an earlier one from
  `expires_at`.

## 10. Schedules

- A schedule starts runs of a workflow at the times of a cron expression
  or of a fixed interval. It belongs to the runtime that created it: it
  is an instance of that runtime's built-in workflow `{runtime}.schedule`
  (instance id `{runtime}.schedule:{id}:{uuid}`), and it holds the actor
  name `{runtime}.schedule:{id}`, which makes its id unique among that
  runtime's schedules. Creating the instance and taking the name is one
  transaction, and the name of an ended schedule instance is taken over.
- The state (the definition, counters and runs) is the instance's input.
  Every change is a recur (§5), so the history stays short. The current
  time enters through a recorded step.
- A cron expression has five fields (minute, hour, day of month, month,
  day of week) of `*`, numbers, ranges, lists and steps. Month and day
  names are case-insensitive, and day of week 0 and 7 are both Sunday.
  The descriptors `@yearly`, `@annually`, `@monthly`, `@weekly`,
  `@daily`, `@midnight` and `@hourly` stand for the usual expressions. As
  in Vixie cron, the two day fields are ORed when neither begins with
  `*`, and ANDed when either does.
- A cron schedule fires at wall-clock minutes in its IANA time zone (UTC
  by default), each matching minute once. A minute that a backward clock
  change repeats fires at its first occurrence. A minute that a forward
  change skips fires at the first instant after the gap, so all the
  minutes one jump skips share that instant.
- An interval schedule fires at the Unix epoch plus its offset plus every
  multiple of its interval (an interval of at least 1 second, and
  0 <= offset < interval).
- An effect step starts a run: in one transaction it creates the run's
  instance and the schedule's monitor on it, on the schedule's own direct
  channel of `{runtime}.schedule`. The run's id is
  `{schedule id}-{fire time}`, the fire time in UTC in RFC 3339 with a
  fraction of a second only when it has one, without trailing zeros
  (`nightly-2026-12-01T02:00:00Z`). So a fire starts at most one run, and
  an id that exists already counts the fire as skipped. The run may be a workflow of
  another runtime, whose row is written as §7 writes such a child (empty
  source hash, and §7's empty input when there is none).
- The overlap policy says what a fire does while a run that the schedule
  started is running:
  - `skip` (the default): the fire counts as skipped.
  - `buffer_one`: one fire waits and starts when the runs have ended; a
    further fire while one waits is skipped.
  - `allow_all`: the fire starts a run anyway.
  - `cancel_other`: the fire waits, an activity of the schedule cancels
    the running runs with §1's cancel (their compensations run), and the
    fire starts when they have ended. A cancel that finds a run's lock
    held is tried again after 1 second, then after twice as long each
    time, up to 30 seconds. A further fire replaces the waiting one,
    which counts as skipped, and a fire that is due when the runs have
    ended starts in place of the waiting one.
- Catch-up: when a schedule was not running at its fire times (downtime,
  a long replay), it starts only the latest fire it missed, and only if
  that fire is no older than the catch-up window (0 for no limit,
  otherwise at least 10 seconds). The other fires count as missed.
- A paused schedule starts nothing on its own, and pausing it drops a
  waiting fire, which counts as skipped. Resuming counts fires from the
  resume on. An update replaces the definition (with the same id) and
  counts fires from the update on. A trigger starts a run at once,
  whatever the overlap policy and the pause.
- Pause, resume, update and trigger are requests (§3f's message and reply
  channel) on the schedule instance's direct channel of
  `{runtime}.schedule`. A control that changes the state is answered
  after the state that has it is stored: the schedule keeps the answer in
  its state, recurs, and publishes the answer as a recorded step at the
  start of the next iteration. So a describe after the call returns shows
  the change. A control that changes nothing is answered at once, and so
  is one that the schedule rejects (an update for another id, an unknown
  control). A schedule that ends before answering is "not found".
- Delete cancels the schedule's instance (§1's cancel), and tries again
  while the instance is locked. The runs that are running go on.
- Describe and list read the state from the instance's input: the
  definition, the next fire times, the running runs, the last ten runs,
  and the skipped and missed counts.
