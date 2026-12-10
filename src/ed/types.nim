import ed/[deps]
from ed/utils/misc import tid
when not defined(ed_embedded):
  # JSON writers for chronicles' structured logs (off on embedded).
  import pkg/[serialization, json_serialization]

template ed_ignore*() {.pragma.}
  ## Mark a field to be ignored during `Ed` serialization.
template ed_identity*() {.pragma.}
  ## The one kind of plain field that travels: an object's identity (`EdRef.id`
  ## and `EdRef.incarnation`). Every other plain field stays on its own side
  ## (docs/ed-objects.md).
template ed_accessor*() {.pragma.}
  ## On a getter `Ed.register` generated for a synced field: lets the field
  ## sugar (`changes`, `+=`, `:=`, `edit`) tell a synced field from any other
  ## call.
template ed_flags*(flags: untyped) {.pragma.}
  ## On a field `{.ed.}` rewrote: the flags its Ed is created with, when they
  ## aren't the default. Read by `init_ed_fields`.
template ed_default*(value: untyped) {.pragma.}
  ## On a field `{.ed.}` rewrote: the default its constructor parameter takes
  ## (the `= value` written on the field).
template ed_id*(id: untyped) {.pragma.}
  ## On a field `{.ed.}` rewrote: the id its Ed is created with, instead of a
  ## generated one. The generated constructor evaluates it with the object's
  ## own `id` in scope, so `{.id: id & ":config".}` stays unique per object.

type
  EID* = uint16
    ## Callback identifier for tracking registered callbacks.

  SyncMode* = enum
    ## How a context replicates its authority. A single enum (rather than separate
    ## partial/blocking flags) so the nonsensical combination -- a full replica that
    ## blocks waiting to materialize, when it never needs to -- can't be expressed.
    FULL          ## full replica; everything syncs, reads never block.
    PARTIAL       ## partial replica, blocking: touching an unmaterialized
                  ## id pumps I/O until it fills (synchronous semantics).
    PARTIAL_ASYNC ## partial replica, non-blocking: a touch returns a
                  ## placeholder that fills on a later tick (frame-paced).

  Lifetime* = ref object
    ## A set of teardown actions (typically untracking callbacks). An owner -- a
    ## Unit or a scope -- holds a Lifetime and `finish`es it on teardown, so
    ## everything bound to it cleans up at once with no manual `zid` bookkeeping.
    ## Standalone (not part of EdBase) so an owner holds one directly.
    cleanups: seq[tuple[key: int, cleanup: proc() {.gcsafe.}]]
    next_key: int
    finished: bool

  RefHandle* = ref object
    ## Per-instance registry-cleanup handle on every `EdRef`. When a registered
    ## ref's last reference drops, ORC destroys this handle and its `=destroy`
    ## records the dead instance for removal from its context's `ref_pool`.
    ##
    ## It identifies the context by *value* (a uid, not a reference): the
    ## destructor must never dereference its `EdContext`, because at teardown the
    ## context can be reclaimed in the same ORC cycle-collection batch as the ref
    ## (a dangling-cursor UAF, caught by ASan). So it only appends the dead id to
    ## `pending_dead_refs`; each context prunes its own dead ids before any
    ## `ref_pool` identity read and on tick. The uid (not `id`, which is reused
    ## across contexts) is what lets a freed ref find the right pool with no live
    ## reference. `ctx_uid`/`ref_id` stay unset until the first `ref_pool` add;
    ## until then `=destroy` is a no-op.
    ctx_uid*: int  # owning context's per-instance uid (0 = unset). NOT the id.
    ref_id*: string
    incarnation*: int64

  DestroyListener = object
    callback: proc(it: EdRef) {.gcsafe.}
    cancelled: ref bool
      ## Set when the listener's own lifetime finishes first.

  EdRef* = ref object of RootObj
    ## Base for registered (network-syncable) refs. Carries a `RefHandle` so the
    ## registry can clean up `ref_pool` when ORC reclaims the instance, keeping the
    ## pool's non-owning (cursor) hold from dangling -- the subtype's own default
    ## destructor stays intact (only the trivial `RefHandle` gets a custom one).
    id* {.ed_identity.}: string
      ## The ref's identity (sync identity rides on it via `ref_id` = tid:id).
      ## Lives on the base so runtime code (the `destroy` method, `own` scopes,
      ## ownership) can use it without knowing the concrete type.
    incarnation* {.ed_identity.}: int64
      ## Which object under this `id` this is. Random, set on first use, and
      ## carried with the id, so every context's copy of one object shares it
      ## while an object later created under the same id (a reload) gets
      ## another. A destroy names the incarnation it ends, so it can't take
      ## down a successor that reused the id.
    ref_handle*: RefHandle
    destroyed* {.ed_ignore.}: bool
      ## Set once `destroy` has run here. Final: a destroyed object is never
      ## brought back -- an object arriving later under its id is a new one.
      ## `ed_ignore`: local teardown state, never synced.
    lifetime*: Lifetime
      ## Teardown actions that run when this object is destroyed -- callbacks
      ## bound to it (via `own`), and nothing else. Never synced.
    destroy_listeners: seq[DestroyListener]
      ## `on_destroy` callbacks, run once when this object is destroyed in this
      ## context.
    ctx* {.cursor.}: EdContext
      ## The context this instance lives in, stamped on first `ref_pool` add. A
      ## registered ref belongs to exactly one context (sync mints a separate
      ## instance per context), so `destroy` uses it -- not `Ed.thread_ctx`, which
      ## is wrong under multiple contexts per thread -- to find the right
      ## `owned_by`/`ref_pool` for the cascade. Non-owning cursor (the context
      ## outlives its refs); never synced.

  EdFlags* = enum
    ## Flags controlling `Ed` container behavior.
    TRACK_CHILDREN    ## Propagate changes from nested `Ed` objects
    SYNC_LOCAL        ## Sync changes to other local contexts (threads)
    SYNC_REMOTE       ## Sync changes to remote contexts (network)
    SYNC_ALL_NO_OVERWRITE  ## Sync without overwriting existing data
    LAZY              ## Pull-only: closure pushes / deep-fetch serving skip
                      ## this container -- it syncs via explicit fetch or per-key
                      ## requests (big voxel tables). Arrives as a placeholder
                      ## otherwise.
    OWNS_MEMBERS      ## This collection's EdRef members are *owned* by the
                      ## collection's owner: membership registers them in
                      ## `owned_by` (removal un-registers), so the owner's
                      ## `destroy_owned` cascades into them. For true child
                      ## collections (a unit's `units`) -- NOT reference
                      ## collections (a sign's owner, a selection list).
    REJECT_STALE      ## Register writes are conditional: the authority drops a
                      ## write made before its writer saw the latest write from
                      ## someone else, so an override isn't undone by a write
                      ## already in flight (docs/consistency.md). First
                      ## committer wins, instead of last.

  ChangeKind* = enum
    ## Types of changes that can occur on an `Ed` container.
    CREATED   ## Object was created
    ADDED     ## Item was added (sequences, sets, tables)
    REMOVED   ## Item was removed
    MODIFIED  ## Value was modified
    TOUCHED   ## Object was touched without modification
    CLOSED    ## Object was destroyed

  ChangeReason* = enum
    ## Why a change fired, orthogonal to `ChangeKind`. (Unrelated to
    ## `Change.triggered_by`, which is the upstream changes that caused this one.)
    Update    ## An ordinary live change -- a mutation or touch
    Fill      ## A placeholder materialized (partial-replica fetch landed)

  MessageKind* = enum
    BLANK
    CREATE
    DESTROY
    ASSIGN
    UNASSIGN
    TOUCH
    SUBSCRIBE
    PACKED
    REQUEST    # partial replica asking the authority for an object by id
    NOT_FOUND  # authority's NACK: the REQUESTed id isn't there (right now)
    RELEASE    # per-key paging: a replica dropped table keys (obj = key batch).
               # Receivers decide by role: a registered partial subscriber's
               # RELEASE retracts its key interest; one arriving from *upstream*
               # is an eviction notice -- drop the keys locally and relay
               # downstream. Full clones forward without evicting; the
               # authority terminates it.
    INTEREST   # live/cache tier change (Option 2). Subscriber -> upstream:
               # `demote` (true) downgrades object_id to cache tier (still
               # streamed, but no longer protects it from eviction); `demote`
               # false promotes it back to live. Lightweight -- no data.
    UNSUBSCRIBE # a LOCAL peer is going away (unsubscribe or context destroy):
                # the receiver drops its reverse subscription and fires the
                # unsubscribed event. REMOTE peers learn this from the dead
                # connection; cross-thread channels have no such signal.
    PROGRESS   # relay -> downstream, each tick it has read further: how far its
               # state has read the authority's order (`base_lsn`). Raises the
               # receiver's write base for REJECT_STALE registers. A relay doesn't
               # forward ops that change nothing it holds, so stamps alone can't
               # tell a context below it where it is.
    REF_DESTROY # a registered ref (EdRef) was destroyed: object_id is its
                # ref_id (tid:id), obj its incarnation. Each receiver destroys
                # its copy if it holds that incarnation, and relays it on.

  BaseChange* = ref object of RootObj
    changes*: set[ChangeKind]
    reason*: ChangeReason
    field_name*: string
    triggered_by*: seq[BaseChange]
    triggered_by_type*: string
    type_name*: string
    # Positional seq ops (`[]=`, indexed `del`/`delete`) are addressed by index,
    # not value: the wire carries `index` (in key_bin) so a replica replaces /
    # removes at the same position instead of the value-based append/remove that
    # loses order. `shift` distinguishes a removal's semantics: shift-delete
    # (order-preserving) vs swap-del (Nim's O(1) `del`). Unset for value ops.
    positional*: bool
    index*: int
    shift*: bool

  OperationContext = object
    source*: HashSet[string]
    origin*: string  # ctx id that originated the op (threaded for own-op dedup)
    op_id*: int64    # originator's op id (threaded so forwards preserve it)
    base_lsn*: int64 # originator's write base (threaded so forwards preserve it)
    initial*: bool
      # the write giving a new Ed its start value: nothing else has the
      # object yet, so nothing can race it
    when defined(ed_trace):
      trace*: string

  PackedMessageOperation* = tuple[
    kind: MessageKind, ref_id: int, change_object_id: string, obj: string,
    # Carried so a packed table op unpacks to the same Message a standalone one
    # would: a receiver's per-key byte accounting / fanout filtering keys off
    # delta + key_bin, and would silently skip packed-delivered table entries
    # without them (the per-key cache then can't account or evict those keys).
    delta: bool, key_bin: string,
  ]

  IdMapping* = tuple[short_id: uint8, full_id: string]

  Message = object
    kind*: MessageKind
    object_id*: string
    owner_id*: string  # CREATE only: the EdRef that owns this container (synced
                       # ownership; "" = unowned). Lets a non-creator destroy it.
    change_object_id*: string
    type_id*: int
    ref_id*: int
    obj*: string
    source*: seq[uint8]  # Short IDs for wire format (Remote)
    source_set*: HashSet[string]  # Full source for internal use (Local) - not serialized
    id_mappings*: seq[IdMapping]  # New mappings for unknown IDs
    flags*: set[EdFlags]
    # Phase 1: global ordering (see docs/consistency.md)
    epoch*: int64   # authority epoch; bumped on host/leader change
    lsn*: int64     # global sequence number from the authority (0 = unordered)
    op_id*: int64   # originator-generated id for ack/commit correlation (0 = none)
    origin*: string # ctx id that originated the op (for own-op dedup)
    base_lsn*: int64 # writes: how far the originator had read the authority's
                     # order when it wrote (REJECT_STALE). CREATE: how far the
                     # sender had read, so the receiver's writes start there.
    delta*: bool    # true for collection (non-idempotent) ops, false for registers
    deep*: bool     # REQUEST only: also send the ownership closure (everything
                    # the requested id owns via owned_by, recursively)
    key_bin*: string # Table ops only: the serialized key, stamped by
                     # build_message so fanout can filter per-key (LAZY tables /
                     # key interest) without deserializing `obj`. Sender-side
                     # only -- blanked from the remote body.
    demote*: bool    # INTEREST only: true = demote (live->cache), false = promote.
    when defined(ed_trace):
      trace*: string
      id*: int
      debug*: string

  CreateInitializer = proc(
    bin: string,
    ctx: EdContext,
    id: string,
    flags: set[EdFlags],
    op_ctx: OperationContext,
  ) {.nimcall.}
    ## Materializer for a received object of one container type. Stored in
    ## `type_initializers` as a raw `pointer` (so registration can launder the
    ## proc reference past gcsafe inference) and cast back to this type at the
    ## `subscribe` call site. `nimcall`, so the pointer round-trips cleanly.

  Change*[O] = ref object of BaseChange
    ## Represents a change to an `Ed` container, including the affected item.
    item*: O

  Pair*[K, V] = object
    ## Key-value pair used for table changes.
    key*: K
    value*: V

  CountedRef = object
    # Non-owning index entry: `obj` is a `{.cursor.}`, so `ref_pool` doesn't keep
    # a registered ref alive. Memory is ORC-owned; the real holders are the
    # containers that `track` it plus the app/Godot node. When the last real
    # reference drops, ORC reclaims the instance and its `RefHandle.=destroy` dels
    # this entry -- so the cursor can never dangle (ref_pool[id] non-nil <=> instance
    # alive). Requires every registered type to inherit `EdRef`.
    obj* {.cursor.}: ref RootObj
    incarnation*: int64
      ## `obj`'s incarnation, so a reclaimed predecessor under the same id
      ## doesn't prune its successor's entry.

  RegisteredType = object
    tid*: int
    stringify*: proc(self: ref RootObj): string {.no_side_effect.}
    parse*:
      proc(ctx: EdContext, clone_from: string): ref RootObj {.no_side_effect.}

  SubscriptionKind* = enum
    BLANK
    LOCAL
    REMOTE

  Subscription* = ref object
    ctx_id*: string
    # Partial replicas: when `partial`, this subscriber only receives objects in
    # `interest` (its roots + ids it has fetched). Default (not partial) gets
    # everything -- the existing full-replica behavior.
    partial*: bool
    # Partial + deep: push the ownership closure of OWNS_MEMBERS collection
    # members (ahead of the collection / the member ADD). A game client wants
    # this -- units arrive render-ready; a narrow utility (enu_mcp) doesn't, and
    # deep-fetches the few things it touches. Explicit per subscription for now;
    # the default may later defer to a per-object preference (an EdFlags bit),
    # making it tri-state.
    deep*: bool
    interest*: HashSet[string]
    # Live/cache interest tiers (Option 2; docs/partial-replicas.md).
    # `interest_cache` is a subset of `interest`: those objects still stream
    # (the subscriber's cache stays current), but they're *cache tier* -- this
    # subscriber holds them cached, not live, so they DON'T protect against
    # eviction. We may evict a cache-tier object under our own memory pressure
    # and invalidate the subscriber. Live interest = `interest - interest_cache`
    # is mandatory: an upstream must hold what's live on a downstream.
    interest_cache*: HashSet[string]
    # Per-key interest (LAZY tables): object_id -> serialized keys this
    # subscriber has requested. A requested key streams its future ops -- even
    # one that was missing at request time (an empty-space voxel chunk someone
    # later builds in). RELEASE retracts. Orthogonal to `interest`: a table in
    # `interest` streams *all* its keys.
    key_interest*: Table[string, HashSet[string]]
    # Capability filter: the set of container type-ids this subscriber can
    # materialize (its registered `type_initializers`). The authority skips any
    # object whose `type_id` isn't here, so a peer never receives an object it
    # can't construct (which would crash/drop on deserialize). Empty = unfiltered
    # (no handshake / same-build peer) -- preserves the full-replica default.
    capabilities*: HashSet[int]
    # Short ID mappings for this connection. Outgoing and incoming are
    # *separate* namespaces -- each peer independently allocates short IDs
    # in messages it sends. Sharing the table would let our own outgoing
    # assignments clobber an incoming mapping the peer expects us to use.
    next_short_id*: uint8  # Next outgoing short ID to assign
    id_to_short*: Table[string, uint8]  # full id -> short we send for it
    outgoing_short_to_id*: Table[uint8, string]  # inverse of id_to_short
    incoming_short_to_id*: Table[uint8, string]  # short the peer sends -> full id
    case kind*: SubscriptionKind
    of LOCAL:
      chan*: Chan[Message]
      chan_buffer*: seq[Message]
    of REMOTE:
      connection*: Connection
      last_sent_time*: float64
    else:
      discard

  FetchState* = enum
    ## Where a `fetch` stands. Resolves on a later tick (the request round-trip).
    Pending   ## request sent; no answer yet
    Found     ## the object (or, for a deep owner fetch, its closure) arrived
    NotFound  ## the authority answered NOT_FOUND -- it didn't exist *at fetch
              ## time*. With `follow` (the default) it still arrives later if
              ## something creates it; the handle stays NotFound either way.

  Fetch* = ref object
    ## Handle returned by `fetch`. Watch `state`; once `Found`, `obj` links the
    ## container -- except for a deep fetch of an *owner* id (a unit), which has
    ## no container of its own: state resolves via its arriving closure and
    ## `obj` stays nil.
    id*: string
    state*: FetchState
    obj*: ref EdBase

  StoreDurability* = enum
    ## When an appended op is considered committed (docs/persistence.md) -- the
    ## durability-ladder rungs that exist today. Quorum replication is a future
    ## rung on the same commit path.
    FlushPerTick  ## buffered appends, flushed to the OS once per tick (default)
    FsyncPerTick  ## flush + fsync once per tick
    FsyncPerOp    ## flush + fsync after every append

  EdStore* = ref object
    ## The durable store attached to an authority context: append-only JSONL log
    ## segments + snapshot directories under `path` (docs/persistence.md). The
    ## layout is git-shaped on purpose -- rotated segments are immutable, a
    ## snapshot is per-object files sealed by a manifest -- so a future "an ed
    ## project is a git repo" layer commits the directory as-is.
    path*: string
    epoch*: int64            ## this session's epoch (max seen + 1 at open)
    read_only*: bool         ## a replay view: no segment, appends forbidden
    durability*: StoreDurability
    snapshot_every*: int     ## appended entries between auto-snapshots (0 = manual)
    retain_snapshots*: int   ## snapshot dirs kept; covered segments pruned with them
    segment*: File           ## active append segment (nil when read_only)
    segment_name*: string    ## relative to `path`
    snapshot_name*: string   ## newest snapshot dir, relative to `path` ("" = none)
    entries_since_snapshot*: int
    dirty*: bool             ## unflushed buffered appends

  EdContext* = ref object
    ## Central coordination object managing `Ed` container lifecycle, subscriptions,
    ## and message passing between threads/network.
    id*: string
    # Per-instance unique id (distinct from `id`, which is user-supplied and
    # reused across contexts). Keys `pending_dead_refs` so a registered ref freed
    # after its context is gone can't prune a *new* same-`id` context's ref_pool.
    # Assigned from a thread-local counter at init; refs are freed on their
    # context's home thread, so the counter and the pending list stay consistent.
    uid*: int
    # Phase 1: global LSN + appointed leader (docs/consistency.md)
    is_authority*: bool   # this context is the sequencer (leader) for its objects
    leader_id*: string    # ctx_id of the authority (own id when is_authority)
    lsn_counter*: int64   # authority-only: next global LSN to assign
    applied_lsn*: int64   # highest global LSN applied (frontier)
    base_hint*: int64     # how far an upstream said its state had read (a
                          # CREATE's base, a relay's PROGRESS): raises our write
                          # base, never the frontier
    progress_sent*: int64 # relay: the base last sent downstream as PROGRESS
    unordered_warned*: HashSet[string] # REJECT_STALE objects we've warned have
                                       # no authority ordering their writes
    op_id_counter*: int64 # next op id to assign to a write we originate
    latest_op_id*: Table[string, int64]  # object_id -> our highest op id (own-op reconciliation)
    # Phase 2: durable log + snapshots (docs/persistence.md)
    store*: EdStore       # nil = no persistence
    epoch*: int64         # authority epoch, stamped onto ordered ops; bumped on
                          # every store open so a restarted authority's ops are
                          # distinguishable from a stale incarnation's
    seen_epoch*: int64    # follower: highest epoch observed on a stamped op. A
                          # higher one resets the frontier -- the restarted
                          # authority may legitimately reissue LSNs it never
                          # made durable
    replaying*: bool      # a restore/replay is feeding the log back through
                          # process_message: bypass the loopback/own-op guards
                          # (entries carry our own id) and suppress
                          # publish/stamp/append (nothing new is happening)
    # Materialize-on-access (partial replicas). `materialize` is wired up at
    # subscribe time (it needs fetch/tick) and called by the read accessors when
    # they touch a placeholder. In PARTIAL the call pumps I/O until the object
    # fills; in PARTIAL_ASYNC it kicks a fetch and returns the empty placeholder.
    materialize*: proc(self: EdContext, id: string) {.gcsafe.}
    # How this context replicates its authority -- the single source of truth for
    # partial-replica behavior. Set by `subscribe` from its `mode` (FULL by
    # default): PARTIAL/PARTIAL_ASYNC mean a partial replica, PARTIAL also means
    # blocking reads. The `blocking:` template raises PARTIAL_ASYNC to PARTIAL for
    # a scope.
    sync_mode*: SyncMode
    # Partial-replica evictor (docs/partial-replicas.md). `mem_limit` is a cache
    # budget for unclaimed bodies, in bytes -- an honest, monotonic value from
    # "no cache" up to "unlimited":
    #     0  no cache -- evict everything the moment it isn't live (a utility
    #        client that holds nothing it isn't actively using). Negatives are
    #        clamped to this at init.
    #   0<n  cache up to n bytes; over budget, shed least-recently-read (LRU).
    #   Unbounded (= int.high)  never evict -- unlimited cache.
    # Only a partial replica evicts (a full clone / authority never does, so the
    # value is moot there). `used_bytes` is the running sum of resident body
    # bytes (finite-budget mode only). See `evicts` / `has_budget`.
    mem_limit*: int
    used_bytes*: int
    sweep_dirty*: bool
      ## Set whenever something an eviction sweep would act on changed since the
      ## last sweep: a message was processed, or a dead proxy/ref was pruned. The
      ## sweep skips its (O(objects)) reconcile/churn/pressure work when this is
      ## false and we're under budget -- so a calm context pays ~nothing per tick.
      ## (A pure read that mints a proxy without any message can delay a promote
      ## by a tick; harmless and self-correcting.)
    last_proxy_prune_epoch*: int # last dead_proxy_epoch this ctx pruned at
    last_ref_prune_epoch*: int   # last dead_ref_epoch this ctx pruned at
    filling*: bool        # set while a placeholder fill applies -> tags Fill changes
    silent*: bool         # silent (blocking) materialize: defer callbacks to next tick
    pending_msgs*: seq[Message]            # received-but-deferred during a silent pump
    pending_fills*: seq[proc() {.gcsafe.}] # Fill callbacks deferred to the next tick
    # Per-key fetch requests buffered between ticks (table object_id -> serialized
    # keys). A frame's worth of request() calls collapse into one REQUEST per
    # table, flushed on the next tick.
    pending_key_requests*: Table[string, seq[string]]
    # Per-key releases buffered between ticks, mirroring pending_key_requests:
    # one RELEASE per table per tick. Broadcast to all peers -- upstream reads it
    # as an interest retract, downstream as an eviction notice.
    pending_key_releases*: Table[string, seq[string]]
    # Contexts we subscribed *to* (our data sources). An eviction notice
    # (RELEASE) is honored only when it arrives from upstream -- we are a clone
    # of that context, so a key it dropped is gone for us too. This is how
    # partiality inherits down a clone chain (a full clone of a full source
    # never receives one); the authority has no upstream and terminates.
    upstream_ctx_ids*: HashSet[string]
    # Objects we've already logged a dropped-op notice for (once per id).
    warned_missing*: HashSet[string]
    changed_callback_eid: EID
    last_id: int
    # zid -> object id, for context-level `untrack(zid)`. Plain data (not a
    # closure) so it pins nothing: a stale entry for a proxy that died untracked
    # lingers as a tiny string, holding nothing alive.
    close_index: Table[EID, string]
    # The body registry: canonical, registry-owned state per id. Proxies are
    # minted on demand over these -- see `resolve_proxy`; `ctx[id]` still returns
    # the proxy, so the public API is unchanged.
    objects*: OrderedTable[string, ref EdBodyBase]
    objects_need_packing*: bool
    # Ownership index: owner EdRef id -> ids of the containers it owns (whose
    # `owner_id` points back here). Built as containers are created/materialized,
    # pruned as they're destroyed. Lets an owner tear down what it owns
    # (`destroy_owned`) in *any* context -- including one that didn't construct it
    # (e.g. the server cleaning up an MCP-created bot after the client drops).
    owned_by*: Table[string, HashSet[string]]
    # In-flight fetches by id; resolved (Found/NotFound) as answers arrive, then
    # removed. Re-fetching after a NotFound mints a fresh handle.
    fetches*: Table[string, Fetch]
    # Request chaining (hubs): wants we couldn't serve locally, forwarded
    # upstream and remembered here. Served when the data arrives; NACK-relayed
    # when the upstream answers NOT_FOUND. The authority never forwards -- a
    # miss there is a real NOT_FOUND.
    pending_obj_wants*:
      Table[string, seq[tuple[sub: Subscription, deep: bool]]]
    # object_id -> key_bin -> waiting subscribers (per-key table requests).
    pending_key_wants*: Table[string, Table[string, seq[Subscription]]]
    ref_pool: Table[string, CountedRef]
    removed_refs: seq[ref RootObj]
      # Registered refs removed from a collection since the last tick, held so a
      # move -- removed here and added there within the tick -- finds the same
      # object instead of a fresh copy. Released at the start of the next tick.
    subscribers*: seq[Subscription]
    chan: Chan[Message]
    last_msg_id: Table[string, int]
    last_received_id: Table[string, int]
    reactor*: Reactor
    remote_messages: seq[netty.Message]
    blocking_recv: bool
    buffer: bool
    min_recv_duration: Duration
    max_recv_duration: Duration
    subscribing*: bool
    value_initializers*: seq[proc() {.gcsafe.}]
    dead_connections: seq[Connection]
    unsubscribed*: seq[string]
    metrics_label*: string
    last_keepalive_tick*: float64
    bytes_sent*: int
    bytes_received*: int
    when defined(ed_debug_messages):
      messages_sent*: int
      messages_received*: int
      obj_bytes_sent*: int
      obj_bytes_received*: int
      pre_compression_bytes*: int  # Total bytes before snappy compression
      messages_by_kind*: array[MessageKind, int]
      messages_sent_by_kind*: array[MessageKind, int]  # Message count sent per kind
      obj_bytes_sent_by_kind*: array[MessageKind, int]
      obj_bytes_recv_by_kind*: array[MessageKind, int]
      obj_bytes_by_id*: Table[string, int]  # Bytes sent per object ID
      obj_bytes_by_type*: Table[int, int]   # Bytes sent per type ID
    when defined(dump_ed_objects):
      dump_at*: MonoTime
      counts*: array[MessageKind, int]

  BodyOps* = object
    ## The sync procs for one Ed type, built once per type in `defaults` and
    ## shared by all its bodies. Each takes the body as a parameter and captures
    ## nothing, so a body pays one pointer for them rather than a proc field
    ## each.
    build_message*: proc(
      body: ref EdBodyBase, change: BaseChange, id: string, trace: string
    ): Message {.gcsafe.}

    # The canonical CREATE for this body right now. `contents = false` skips
    # serializing `tracked` entirely (a handle -- the LAZY push; serializing a
    # big table just to blank it is the cost LAZY exists to avoid); `true` is
    # the full dump regardless of LAZY, shared by publish_create (wire) and
    # the snapshot writer (disk).
    build_create*:
      proc(body: ref EdBodyBase, contents: bool): Message {.gcsafe.}

    publish_create_impl*: proc(
      body: ref EdBodyBase,
      sub = Subscription(),
      broadcast = false,
      op_ctx = OperationContext(),
      contents = true, # false = handle only (empty-body CREATE; LAZY push)
    ) {.gcsafe.}

    change_receiver*:
      proc(body: ref EdBodyBase, msg: Message, op_ctx: OperationContext) {.gcsafe.}

    # Per-key fetch (partial table). Given a serialized key, build the ADD op
    # carrying that key's current value, so a partial subscriber can pull one
    # entry without the whole table. `found = false` if the key isn't present.
    # `nested` lists Ed containers inside the value (a chunk's delta seq) -- the
    # server publishes those *before* the entry so the receiver links them
    # (per-key deep, one round trip). nil for non-table containers.
    publish_key*:
      proc(
        body: ref EdBodyBase, key_bin: string
      ): tuple[found: bool, msg: Message, nested: seq[string]] {.gcsafe.}

    # Per-key eviction (paging). Given a serialized key, drop the entry locally
    # -- fires REMOVED callbacks, no publish -- and report whether it was present
    # plus the ids of Ed containers nested in its value (so the caller can shed
    # interest / relay them). The local half of `release` and the receiving half
    # of a RELEASE eviction notice. nil for non-table containers.
    evict_key*:
      proc(
        body: ref EdBodyBase, key_bin: string
      ): tuple[found: bool, nested: seq[string]] {.gcsafe.}

    # Typed proxy factory, wired in `defaults` (the only place the concrete
    # EdContainer[T, O] is known). Mints over this body, sets the backref + handle.
    mint*: proc(body: ref EdBodyBase): ref EdBase {.gcsafe.}
    # Typed context-level untrack (see EdContext.close_index): untracks `zid`
    # on the live proxy, or no-ops -- a dead proxy already took its callbacks
    # with it. Captures only the body (the mint pattern).
    untrack_zid*: proc(body: ref EdBodyBase, zid: EID) {.gcsafe.}
    # Sweep callbacks registered through a now-dead proxy generation; returns
    # the swept zids so the context can clear its close_index. Typed work
    # behind an untyped hook (the publish_key pattern).
    sweep_gen*: proc(body: ref EdBodyBase, gen: int): seq[EID] {.gcsafe.}
    # Drop every callback without firing: the context is going away.
    drop_callbacks*: proc(body: ref EdBodyBase) {.gcsafe.}

  EdBodyBase* = object of RootObj
    ## Registry-side state of a container -- the *body* of the proxy/body split
    ## (docs/proxy-body.md). Carries the data and everything the wire needs; the
    ## app-facing proxy (`Ed`) forwards here via templates, so call sites read
    ## unchanged. The registry owns the body; the proxy is reached through the
    ## `proxy` backref + `mint` (resolve_proxy).
    id*: string
    # The EdRef (by id) that owns this container, or "" if unowned. Set when the
    # container is created inside an `own` scope, and on materialize from the
    # synced CREATE envelope, so it's the same in every context. Indexed in
    # `EdContext.owned_by`; the owner's `destroy_owned` tears these down. Mutable
    # on purpose -- ownership transfer (re-home a live object) will reset it.
    owner_id*: string
    destroyed*: bool
    # Partial replicas: a placeholder is a non-broadcasting stand-in for a
    # not-yet-materialized object (its contents are empty until fetched). Reading
    # it triggers a fetch; when the real state arrives the bit clears and a Fill
    # change fires. Default false = a normal, fully-loaded object.
    placeholder*: bool
    flags*: set[EdFlags]
    # Eviction accounting (partial-replica evictor, docs/partial-replicas.md).
    # All cheap to maintain; only the partial-replica sweep reads them.
    last_read*: MonoTime  # stamped on a read-touch (value/[]/items/pairs)
    bytes*: int           # wire-weight, stamped where we serialize (drift-ok)
    updates*: int         # arriving ops since the last read -- the churn signal
    # Interest tier we last reported to our upstream for this object (Option 2).
    # Reconciled each sweep against `is_live_here`: when liveness flips we send
    # a demote (live->cache) or promote (cache->live) so the upstream isn't
    # obligated to hold what we only have cached. 0 = none, 1 = live, 2 = cache.
    up_tier*: int
    # Per-key wire bytes for a table (key_bin -> last ASSIGN obj.len). Lets a
    # per-key evict/release subtract exactly what the entry added to `bytes`,
    # so paging out actually shrinks `used_bytes` (whole-body fill leaves this
    # empty -- only delta-grown tables populate it).
    key_bytes*: Table[string, int]
    # Per-key recency (key_bin -> last activity), for the per-key cache LRU on
    # LAZY tables: stamped when a key is served to a downstream (last in-view)
    # or updated. A hub caches released keys instead of shedding them and sheds
    # the least-recently-served under memory pressure (interest-tiers stage 2).
    key_last_read*: Table[string, MonoTime]
    # Authority: the LSN and origin of the latest register write (REJECT_STALE).
    reg_lsn*: int64
    reg_origin*: string
    # The type's sync procs, shared by every body of the type (see BodyOps).
    # nil for a serialization husk, which never syncs.
    ops*: ptr BodyOps
    # Set by release_closures: the body is leaving the registry, so mint,
    # untrack_zid, sweep_gen and publish_create must no longer run on it.
    released*: bool

    # Back-reference to the owning context. `{.cursor.}` (non-owning): the
    # context owns its objects via `objects*` (a strong OrderedTable), so this
    # is the back-edge of that cycle. Marking it a cursor breaks the
    # object<->context reference cycle so a freed object/subtree is reclaimed
    # promptly instead of waiting on ORC's cycle collector. Safe because the
    # context strictly outlives its objects (it holds the only registry refs;
    # teardown that touches `self.ctx` -- untrack/destroy -- is explicit and runs
    # while the context is alive, and no Ed object has an ORC `=destroy` that
    # dereferences `ctx`). Validated under AddressSanitizer (tests/asan.sh).
    ctx* {.cursor.}: EdContext
    # The live proxy for this body, or nil. Non-owning ({.cursor.}): the app
    # and containers own proxies; when the last reference drops, the proxy's
    # ProxyHandle records the death and `prune_dead_proxies` clears this --
    # always *before* an identity read, so the cursor is never read dangling
    # (the RefHandle discipline, applied to containers).
    proxy {.cursor.}: ref EdBase
    proxy_gen: int

  ChangeCallback[O] = proc(
    changes: seq[Change[O]], it: ref EdBase
  ) {.gcsafe.}
    ## Stored callback shape: the live proxy arrives as a *parameter* (`it`),
    ## never a capture -- parameters pin nothing, so a watcher written against
    ## `it` lets its proxy die promptly at refcount zero. `it` is the live proxy,
    ## resolved (and minted if none is currently held) per fire; nil only for a
    ## body with no context, which never fires callbacks.

  EdBody*[T, O] = ref object of EdBodyBase
    ## Typed body: the canonical data AND the callbacks live here -- registry-
    ## owned, no reliance on cycle collection (which Nim's ORC empirically
    ## does not perform for closure environments). A closure stored here must
    ## capture nothing that reaches a body or a context, or it leaks for the
    ## registry's lifetime; the `it` parameter exists so it never needs to.
    tracked: T
    changed_callbacks: OrderedTable[EID, ChangeCallback[O]]
    # zid -> proxy generation that registered it. When a dead proxy's gen is
    # pruned, its callbacks sweep with it -- deterministic next-tick cleanup.
    callback_gens: Table[EID, int]
    link_eid: EID
    paused_eids: seq[EID]
      ## Usually empty, and a few at most: a seq costs nothing until used, where
      ## `set[EID]` was an 8 KB bitmap inline in every body.

  ProxyHandle* = ref object
    ## Per-proxy registry-cleanup handle (the container twin of `RefHandle`).
    ## When a proxy's last reference drops, ORC destroys its fields and this
    ## handle's `=destroy` records the death for the context to prune -- the
    ## destructor dereferences *nothing* (the context, even the body, may be
    ## reclaimed in the same ORC batch). `gen` guards out-of-order prunes: a
    ## body only clears its backref if the dead proxy was its *current* one.
    ctx_uid*: int
    object_id*: string
    gen*: int

  EdBase* = object of RootObj
    ## Base type for all `Ed` containers -- the *proxy* side of the split: what
    ## the app holds. Local, handle-scoped state only (change callbacks and
    ## their EID bookkeeping die with the proxy); everything synced forwards
    ## to `body`. Minted by `ctx[id]`/`resolve_proxy` when none is live --
    ## reference identity holds because the body's backref always points at
    ## *the* live proxy (prune-before-read keeps it honest).
    body*: ref EdBodyBase
    proxy_handle: ProxyHandle
    bound_eids: seq[EID]

  EdObject[T, O] = object of EdBase

  EdContainer*[T, O] = ref object of EdObject[T, O]
    ## The two-parameter core every `Ed[T]` inherits from: T is the contained
    ## type, O the change item type. ed's own procs take it, so they serve every
    ## kind of `Ed`. Not part of the public API (`ed` doesn't export it); apps
    ## name containers as `Ed[T]`.

template item_type*[K, V](_: typedesc[Table[K, V]]): untyped = Pair[K, V]
  ## The type of what an `Ed[T]` holds: the value itself, one element of a seq
  ## or set, or one `Pair` of a table -- what its `items` yield and what a
  ## change's `item` is.
template item_type*[O](_: typedesc[seq[O]]): untyped = O
template item_type*[O](_: typedesc[set[O]]): untyped = O
template item_type*[T](_: typedesc[T]): untyped = T

type Ed*[T] = ref object of EdContainer[T, T.item_type]
  ## A reactive container holding a `T`. `Ed[int]` holds a value, and its
  ## changes report the value; `Ed[seq[T]]`, `Ed[set[T]]` and
  ## `Ed[Table[K, V]]` are collections, whose changes report one item (a
  ## `Pair[K, V]` for a table). Unparameterized, `Ed` is the namespace for
  ## `Ed.init`, `Ed.register` and `Ed.thread_ctx`, and in a generic signature
  ## it matches any kind (`proc f(x: Ed)`).

template ed_core*[T](_: typedesc[Ed[T]]): untyped =
  ## The core instantiation behind an `Ed[T]` (see `EdContainer`). Type ids,
  ## layouts and registration are keyed on it, so `Ed[T]` and the core agree.
  EdContainer[T, T.item_type]

func tid*[T](_: typedesc[Ed[T]]): int =
  ed_core(Ed[T]).tid

template as_ed*[T, O](self: EdContainer[T, O]): Ed[T] =
  ## The `Ed[T]` a core-typed container is (every container is one), for
  ## calling the kind-specific procs from code generic over the core.
  Ed[T](self)

const DEFAULT_FLAGS* = {SYNC_LOCAL, SYNC_REMOTE}
  ## Default flags for `Ed` containers: sync both locally and remotely.

# Proxy -> body forwarding. Templates expand at the call site, so field accesses
# (reads *and* writes) compile unchanged; private body fields still require
# `privileged` there. The typed `tracked` forward casts through `EdBody[T]`;
# everything else lives on the untyped base.
template tracked*[T, O](self: EdContainer[T, O]): untyped =
  EdBody[T, O](self.body).tracked

template typed_body*[T, O](self: EdContainer[T, O]): EdBody[T, O] =
  EdBody[T, O](self.body)

template id*(self: ref EdBase): untyped =
  self.body.id

template owner_id*(self: ref EdBase): untyped =
  self.body.owner_id

template destroyed*(self: ref EdBase): untyped =
  self.body.destroyed

template placeholder*(self: ref EdBase): untyped =
  self.body.placeholder

template flags*(self: ref EdBase): untyped =
  self.body.flags

template ctx*(self: ref EdBase): untyped =
  self.body.ctx

proc init_husk*[T](_: typedesc[Ed[T]], id: string): Ed[T] =
  ## A bare serialization stand-in: proxy + body carrying only the id. Used by
  ## registered-type `stringify`, which clones a ref and reduces its Ed fields
  ## to their ids -- the receiver re-links them from its own registry. Not
  ## registered anywhere; never escapes serialization.
  result = Ed[T]()
  result.body = EdBody[T, T.item_type](id: id)

# The sync closures: the call-arity procs forward invocations (a dotted call
# through a proc field parses as a call of the *symbol*, so a field-resolving
# template alone can't take the arguments). Assignment and nil checks go
# through `self.body.X` directly under `privileged`.
proc build_message*(
    self: ref EdBase, slf: ref EdBase, change: BaseChange, id, trace: string
): Message {.gcsafe.} =
  self.body.ops.build_message(slf.body, change, id, trace)

proc publish_create*(
    body: ref EdBodyBase,
    sub = Subscription(),
    broadcast = false,
    op_ctx = OperationContext(),
    contents = true,
) {.gcsafe.} =
  body.ops.publish_create_impl(body, sub, broadcast, op_ctx, contents)

proc publish_create*(
    self: ref EdBase,
    sub = Subscription(),
    broadcast = false,
    op_ctx = OperationContext(),
    contents = true,
) {.gcsafe.} =
  self.body.publish_create(sub, broadcast, op_ctx, contents)

proc change_receiver*(
    self: ref EdBase, slf: ref EdBase, msg: Message, op_ctx: OperationContext
) {.gcsafe.} =
  self.body.ops.change_receiver(slf.body, msg, op_ctx)

proc publish_key*(
    self: ref EdBase, slf: ref EdBase, key_bin: string
): tuple[found: bool, msg: Message, nested: seq[string]] {.gcsafe.} =
  self.body.ops.publish_key(slf.body, key_bin)

proc evict_key*(
    self: ref EdBase, slf: ref EdBase, key_bin: string
): tuple[found: bool, nested: seq[string]] {.gcsafe.} =
  self.body.ops.evict_key(slf.body, key_bin)

var next_ctx_uid*: Atomic[int]
  ## Global source of `EdContext.uid`. Must be process-wide: the dead-handle
  ## pending tables are global (a context can be created on one thread and live
  ## on another), so a uid colliding across threads would misattribute deaths --
  ## one context draining another's records and dangling its backref cursor.

var dead_handles_lock: Lock
dead_handles_lock.init_lock

var dead_proxy_epoch*: Atomic[int]
var dead_ref_epoch*: Atomic[int]
  ## Bumped (under the lock) whenever a proxy/ref death is recorded. A context
  ## remembers the epoch at its last prune (`last_*_prune_epoch`) and skips the
  ## lock entirely when the epoch hasn't moved -- so a tick with no deaths does no
  ## locking, even though `prune_dead_*` is called from several hot paths
  ## (tick, resolve_proxy, from_flatty). Process-global, matching the pending
  ## tables (a context can be created on one thread and pruned on another).

var pending_dead_refs*: Table[int, seq[(string, int64)]]
  ## ctx uid -> ref_ids whose registered instance ORC has reclaimed. Populated by
  ## `RefHandle.=destroy`, which must NOT touch its `EdContext` (it may already be
  ## freed -- even within the same cycle-collection batch). Each context drains its
  ## own uid via `prune_dead_refs` before any `ref_pool` identity read and on tick.
  ## Entries for a context that dies without draining just linger (bounded; freed
  ## at thread exit) and can't be misattributed, since the key is the uid.

proc record_dead_ref(ctx_uid: int, ref_id: string, incarnation: int64) =
  ## Queue a reclaimed registered ref for its context to prune. Touches no
  ## `EdContext` (see RefHandle) -- only the globals above; the drain/cleanup is
  ## `prune_dead_refs` (lifecycle.nim). No-op until the first `ref_pool` add set
  ## these.
  if ctx_uid != 0 and ref_id.len > 0:
    {.cast(gcsafe).}:
      dead_handles_lock.acquire()
      pending_dead_refs.mget_or_put(ctx_uid, @[]).add((ref_id, incarnation))
      discard dead_ref_epoch.fetch_add(1) # wake the lock-free prune skip
      dead_handles_lock.release()

proc `=destroy`(h: var typeof(RefHandle()[])) =
  ## Runs when ORC reclaims the handle (its `EdRef`'s last reference dropped). Must
  ## stay in this module (a custom `=destroy` is bound where the type lives and
  ## must be in scope at every reclaim site). It only records the death; the
  ## custom destructor replaces field destruction, so `ref_id` is freed by hand.
  record_dead_ref(h.ctx_uid, h.ref_id, h.incarnation)
  `=destroy`(h.ref_id)

var pending_dead_proxies*: Table[int, seq[(string, int)]]
  ## ctx uid -> (object_id, gen) of container proxies ORC has reclaimed.
  ## Populated by `ProxyHandle.=destroy` (which must touch nothing); drained by
  ## `prune_dead_proxies` before any proxy-identity read and on tick. Global +
  ## lock-guarded (NOT a threadvar): a context can be created on one thread --
  ## minting proxies there -- and then live on another (the threading tests'
  ## worker handoff), so deaths must be visible to the pruning thread.

proc record_dead_proxy(ctx_uid: int, object_id: string, gen: int) =
  ## Queue a reclaimed container proxy for its context to prune. Touches nothing
  ## but the globals; the drain/cleanup is `prune_dead_proxies` (lifecycle.nim).
  if ctx_uid != 0 and object_id.len > 0:
    {.cast(gcsafe).}:
      dead_handles_lock.acquire()
      pending_dead_proxies.mget_or_put(ctx_uid, @[]).add((object_id, gen))
      discard dead_proxy_epoch.fetch_add(1) # wake the lock-free prune skip
      dead_handles_lock.release()

proc `=destroy`(h: var typeof(ProxyHandle()[])) =
  ## Records a dead proxy for its context to prune. Dereferences nothing -- the
  ## body and even the context may be reclaimed in the same ORC batch. Stays in
  ## this module for the same reason as the RefHandle destructor above.
  record_dead_proxy(h.ctx_uid, h.object_id, h.gen)
  `=destroy`(h.object_id)

proc to_flatty*(s: var string, x: RefHandle) =
  ## Per-context-local state (uid + id), never synced -- its uid is meaningless in
  ## another context. Skip it; `ref_count` re-mints the handle on the receiver's
  ## first ADD.
  discard

proc from_flatty*(s: string, i: var int, x: var RefHandle) =
  discard

proc to_flatty*(s: var string, x: EdContext) =
  ## A context is local runtime state and must never be serialized. The cursor
  ## backref `EdRef.ctx` would otherwise drag the whole context (and its
  ## closures) into a ref's wire form when a collection of refs is `to_flatty`d.
  ## Re-stamped by `ref_count` on the receiver. Mirrors the RefHandle/Lifetime
  ## skips.
  discard

proc from_flatty*(s: string, i: var int, x: var EdContext) =
  discard

when not defined(ed_embedded):
  proc write_value*[T](w: var JsonWriter, self: set[T]) =
    write_value(w, self.to_seq)

  proc write_value*(w: var JsonWriter, self: EdContext) =
    write_value(w, self.id)

  proc write_value*(w: var JsonWriter, self: Subscription) =
    write_value(w, (ctx_id: self.ctx_id, kind: self.kind))

# Custom flatty serializers for Message to skip source_set (internal use only)
proc to_flatty*(s: var string, msg: Message) =
  s.to_flatty msg.kind
  s.to_flatty msg.object_id
  s.to_flatty msg.owner_id
  s.to_flatty msg.change_object_id
  s.to_flatty msg.type_id
  s.to_flatty msg.ref_id
  s.to_flatty msg.obj
  s.to_flatty msg.source
  # Skip source_set - internal use only
  s.to_flatty msg.id_mappings
  s.to_flatty msg.flags
  s.to_flatty msg.epoch
  s.to_flatty msg.lsn
  s.to_flatty msg.op_id
  s.to_flatty msg.origin
  s.to_flatty msg.base_lsn
  s.to_flatty msg.delta
  s.to_flatty msg.deep
  s.to_flatty msg.key_bin
  s.to_flatty msg.demote
  when defined(ed_trace):
    s.to_flatty msg.trace
    s.to_flatty msg.id
    s.to_flatty msg.debug

proc from_flatty*(s: string, i: var int, msg: var Message) =
  s.from_flatty(i, msg.kind)
  s.from_flatty(i, msg.object_id)
  s.from_flatty(i, msg.owner_id)
  s.from_flatty(i, msg.change_object_id)
  s.from_flatty(i, msg.type_id)
  s.from_flatty(i, msg.ref_id)
  s.from_flatty(i, msg.obj)
  s.from_flatty(i, msg.source)
  # source_set not in wire format
  s.from_flatty(i, msg.id_mappings)
  s.from_flatty(i, msg.flags)
  s.from_flatty(i, msg.epoch)
  s.from_flatty(i, msg.lsn)
  s.from_flatty(i, msg.op_id)
  s.from_flatty(i, msg.origin)
  s.from_flatty(i, msg.base_lsn)
  s.from_flatty(i, msg.delta)
  s.from_flatty(i, msg.deep)
  s.from_flatty(i, msg.key_bin)
  s.from_flatty(i, msg.demote)
  when defined(ed_trace):
    s.from_flatty(i, msg.trace)
    s.from_flatty(i, msg.id)
    s.from_flatty(i, msg.debug)

proc pause_eid*(eids: var seq[EID], eid: EID) =
  if eid notin eids:
    eids.add eid

proc resume_eid*(eids: var seq[EID], eid: EID) =
  let at = eids.find(eid)
  if at >= 0:
    eids.del at
