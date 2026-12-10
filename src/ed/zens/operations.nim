import std/[typetraits, macros, macrocache, tables, sets]
import pkg/flatty
import ed/[core, components/private/tracking, types {.all.}]
import ed/lifecycle
import ./[contexts, validations, private]

proc untrack_all*[T](self: Ed[T]) =
  type O {.used.} = item_type(T)
  privileged
  assert self.valid
  self.trigger_callbacks(@[Change.init(O, {CLOSED})])
  let body = self.typed_body
  for zid, _ in body.changed_callbacks.pairs:
    self.ctx.close_index.del(zid)

  for zid in self.bound_eids:
    self.ctx.untrack(zid)

  body.changed_callbacks.clear
  body.callback_gens.clear

proc untrack*(ctx: EdContext, zid: EID) =
  private_access EdContext
  private_access EdBodyBase

  if zid in ctx.close_index:
    let object_id = ctx.close_index[zid]
    ctx.close_index.del(zid)
    if object_id in ctx.objects and ctx.objects[object_id] != nil:
      let body = ctx.objects[object_id]
      if body.ops != nil and not body.released:
        body.ops.untrack_zid(body, zid)
  else:
    debug "No close index entry for zid", zid = zid

template touch_read(self: untyped) =
  ## Coarse eviction touch: mark the body as recently used and reset its churn
  ## counter. Every read accessor runs this (it precedes `touch_placeholder`),
  ## so the evictor's LRU clock and "updates since read" both advance on real
  ## use -- and never on the hot voxel render path, which doesn't read through
  ## these accessors. Only meaningful on a context with a memory limit.
  if self.ctx != nil and self.ctx.has_budget:
    self.body.last_read = get_mono_time()
    self.body.updates = 0

template touch_placeholder(self: untyped) =
  ## Materialize-on-access: if `self` is an unmaterialized placeholder, ask its
  ## context to materialize it (kick a fetch; block until filled when sync_mode
  ## is PARTIAL). No-op for a loaded object or a context without the hook.
  ## LAZY containers are exempt: they're pull-only by design -- entries arrive
  ## per-key (`request`), so reading one must never materialize the whole table.
  self.touch_read
  if self.placeholder and LAZY notin self.flags and self.ctx.materialize != nil:
    self.ctx.materialize(self.ctx, self.id)

proc contains*[T](self: Ed[T], child: T.item_type): bool =
  privileged
  assert self.valid
  self.touch_placeholder
  child in self.tracked

proc contains*[K, V](self: Ed[Table[K, V]], key: K): bool =
  privileged
  assert self.valid
  self.touch_placeholder
  key in self.tracked

proc contains*[T](self: Ed[T], children: set[T.item_type] | seq[T.item_type]): bool =
  assert self.valid
  result = true
  for child in children:
    if child notin self:
      return false

template materialize_for_write(self: untyped) =
  ## A local mutation of an unmaterialized placeholder materializes it first
  ## (in PARTIAL sync_mode: pumps I/O until filled) so the in-flight fill
  ## can't clobber the write -- a placeholder's tracked state is about to be
  ## replaced wholesale by its CREATE. Unlike `touch_placeholder` this skips
  ## `touch_read`: a write must not reset the evictor's updates-since-read
  ## churn counter.
  privileged
  if self.placeholder and LAZY notin self.flags and self.ctx.materialize != nil:
    self.ctx.materialize(self.ctx, self.id)

template materialize_for_write(self: untyped, op_ctx: untyped) =
  ## Gated variant for accessors the receive path also calls (via
  ## change_receiver): a received op carries a non-empty source and is
  ## replicated state, not local intent -- and materializing inside message
  ## processing would re-enter the pump.
  if op_ctx.source.len == 0:
    self.materialize_for_write

proc clear*[T](self: Ed[T]) =
  assert self.valid
  self.materialize_for_write
  mutate(OperationContext(source: [self.ctx.id].to_hash_set)):
    self.tracked = T.default

proc `value=`*[T](self: Ed[T], value: T, op_ctx = OperationContext()) =
  ## Set the container's value. Triggers change callbacks and sync.
  privileged
  assert self.valid
  self.materialize_for_write(op_ctx)
  self.ctx.setup_op_ctx
  if self.tracked != value:
    mutate(op_ctx):
      self.tracked = value

proc loaded*(self: ref EdBase): bool =
  ## False while this object is an unmaterialized placeholder (a partial replica
  ## holds the reference but not the contents yet). Lets a caller distinguish
  ## "exists but not loaded" from "exists and is genuinely empty".
  not self.placeholder

proc value*[T](self: Ed[T]): T =
  ## Get the container's current value.
  privileged
  assert self.valid
  self.touch_placeholder
  self.tracked

proc `[]`*[K, V](self: Ed[Table[K, V]], index: K): V =
  privileged
  assert self.valid
  self.touch_placeholder
  self.tracked[index]

proc loaded*[K, V](self: Ed[Table[K, V]], key: K): bool =
  ## Whether this key's value is materialized locally. Distinct from
  ## `key in self` (shape: whether the key exists at all, once shape sync lands).
  privileged
  assert self.valid
  key in self.tracked

proc request*[K, V](self: Ed[Table[K, V]], key: K) =
  ## Queue a per-key fetch from the authority. Batched and sent on the next
  ## `tick` (a frame's worth of requests collapse into one message per table);
  ## the value arrives as an ADDED change, so existing `track`/`watch` handlers
  ## render it. No-op if the key is already loaded.
  privileged
  assert self.valid
  if key notin self.tracked:
    self.ctx.pending_key_requests.mget_or_put(self.id, @[]).add key.to_flatty

proc request*[K, V](self: Ed[Table[K, V]], keys: open_array[K]) =
  for key in keys:
    self.request(key)

proc release*[K, V](self: Ed[Table[K, V]], key: K) =
  ## Drop a locally-materialized entry to free memory (paging out). Never
  ## deletes on the authority; `request(key)` re-fetches. Three effects:
  ## evict locally (REMOVED fires, watches un-render), retract our per-key
  ## interest upstream (ops for this key stop flowing), and notify downstream
  ## clones so they evict too -- all via one batched RELEASE on the next tick.
  ## Also retracts a pending interest in a key that never loaded (a requested
  ## empty-space chunk).
  privileged
  assert self.valid
  let key_bin = key.to_flatty
  if key in self.tracked:
    let evicted = self.evict_key(self, key_bin)
    # The entry's nested containers (a chunk's delta seq) leave the registry
    # too, so paging out actually frees their memory.
    self.ctx.drop_nested_bodies(evicted.nested)
  self.ctx.pending_key_releases.mget_or_put(self.id, @[]).add key_bin

proc release*[K, V](self: Ed[Table[K, V]], keys: open_array[K]) =
  for key in keys:
    self.release(key)

proc `[]`*[T](self: Ed[seq[T]], index: SomeOrdinal | BackwardsIndex): T =
  privileged
  assert self.valid
  self.touch_placeholder
  self.tracked[index]

proc `[]=`*[K, V](
    self: Ed[Table[K, V]], key: K, value: V, op_ctx = OperationContext()
) =
  self.materialize_for_write(op_ctx)
  self.ctx.setup_op_ctx
  self.put(key, value, touch = false, op_ctx)

proc set_at*[T](self: Ed[T], index: int, value: T.item_type, op_ctx: OperationContext) =
  ## Positional replace at `index` (T is `seq[O]`). Emits REMOVED(old) +
  ## ADDED(new), both keyed by the index. The REMOVED+MODIFIED half fires local
  ## watches (a replace reads as remove-then-add) but isn't sent -- publish_changes
  ## drops REMOVED+MODIFIED; the ADDED half goes on the wire as a positional
  ## ASSIGN so replicas replace in place instead of appending. Mirrors a table
  ## `[]=`, keyed by index rather than table key.
  type O {.used.} = item_type(T)
  privileged
  let old = self.tracked[index]
  self.tracked[index] = value
  let changes = @[
    Change.init(old, {REMOVED, MODIFIED}, index = index),
    Change.init(value, {ADDED, MODIFIED}, index = index),
  ]
  self.link_or_unlink(@[changes[0]], false)
  self.link_or_unlink(@[changes[1]], true)
  when O isnot Ed and O is ref:
    self.ctx.ref_count(changes, self.id)
  self.publish_changes(changes, op_ctx)
  self.trigger_callbacks(changes)

proc remove_at*[T](
    self: Ed[T], index: int, shift: bool, op_ctx: OperationContext
) =
  ## Positional removal at `index` (T is `seq[O]`). `shift` picks order-preserving
  ## `delete` vs Nim's swap `del`; it rides the wire so the replica reproduces the
  ## same reordering. Emits a REMOVED keyed by the index -> UNASSIGN.
  type O {.used.} = item_type(T)
  privileged
  let obj = self.tracked[index]
  if shift:
    self.tracked.delete(index)
  else:
    self.tracked.del(index)
  let removed = @[Change.init(obj, {REMOVED}, index = index, shift = shift)]
  self.link_or_unlink(removed, false)
  when O isnot Ed and O is ref:
    self.ctx.ref_count(removed, self.id)
  self.publish_changes(removed, op_ctx)
  self.trigger_callbacks(removed)

proc `[]=`*[T](
    self: Ed[seq[T]], index: SomeOrdinal, value: T, op_ctx = OperationContext()
) =
  self.materialize_for_write(op_ctx)
  self.ctx.setup_op_ctx
  assert self.valid
  if index.int < self.tracked.len:
    self.set_at(index.int, value, op_ctx)
  else:
    # Out of range: unreachable on the owner (Nim would defect on tracked[i]=);
    # on a replica it means a prior op was lost or reordered so the slot isn't
    # here yet. Append to keep the element rather than crash or drop it.
    self.add(value, op_ctx)

proc add*[T](self: Ed[T], value: T.item_type, op_ctx = OperationContext()) =
  ## Add an item to a sequence container.
  type O {.used.} = item_type(T)
  privileged
  self.materialize_for_write(op_ctx)
  self.ctx.setup_op_ctx
  when O is Ed:
    assert self.valid(value)
  else:
    assert self.valid
  self.tracked.add value
  let added = @[Change.init(value, {ADDED})]
  self.link_or_unlink(added, true)
  when O isnot Ed and O is ref:
    self.ctx.ref_count(added, self.id)

  self.publish_changes(added, op_ctx)
  self.trigger_callbacks(added)

proc del*[T](self: Ed[T], value: T.item_type, op_ctx = OperationContext()) =
  privileged
  self.materialize_for_write(op_ctx)
  self.ctx.setup_op_ctx
  assert self.valid
  if value in self.tracked:
    remove(self, value, value, del, op_ctx)

proc del*[K, V](self: Ed[Table[K, V]], key: K, op_ctx = OperationContext()) =
  privileged
  self.materialize_for_write(op_ctx)
  self.ctx.setup_op_ctx
  assert self.valid
  if key in self.tracked:
    remove(
      self, key, Pair[K, V](key: key, value: self.tracked[key]), del, op_ctx
    )

proc del*[T: seq](
    self: Ed[T], index: SomeOrdinal, op_ctx = OperationContext()
) =
  privileged
  self.materialize_for_write(op_ctx)
  self.ctx.setup_op_ctx
  assert self.valid
  if index.int < self.tracked.len:
    self.remove_at(index.int, shift = false, op_ctx)

proc delete*[T](self: Ed[T], value: T.item_type) =
  assert self.valid
  self.materialize_for_write
  if value in self.tracked:
    remove(
      self,
      value,
      value,
      delete,
      op_ctx = OperationContext(source: [self.ctx.id].to_hash_set),
    )

proc delete*[K, V](self: Ed[Table[K, V]], key: K) =
  assert self.valid
  self.materialize_for_write
  if key in self.tracked:
    remove(
      self,
      key,
      Pair[K, V](key: key, value: self.tracked[key]),
      delete,
      op_ctx = OperationContext(),
    )

proc delete*[T: seq](self: Ed[T], index: SomeOrdinal) =
  assert self.valid
  self.materialize_for_write
  if index.int < self.tracked.len:
    self.remove_at(index.int, shift = true, op_ctx = OperationContext())

proc touch*[K, V](
    self: Ed[Table[K, V]], pair: Pair[K, V], op_ctx: OperationContext
) =
  assert self.valid
  self.materialize_for_write(op_ctx)
  self.put(pair.key, pair.value, touch = true, op_ctx = op_ctx)

proc touch*[T, O](
    self: Ed[Table[T, O]], key: T, value: O, op_ctx = OperationContext()
) =
  assert self.valid
  self.materialize_for_write(op_ctx)
  self.put(key, value, touch = true, op_ctx = op_ctx)

proc touch*[T: set](self: Ed[T], value: T.item_type, op_ctx = OperationContext()) =
  assert self.valid
  self.materialize_for_write(op_ctx)
  self.change_and_touch({value}, true, op_ctx = op_ctx)

proc touch*[T: seq](self: Ed[T], value: T.item_type, op_ctx = OperationContext()) =
  assert self.valid
  self.materialize_for_write(op_ctx)
  self.change_and_touch(@[value], true, op_ctx = op_ctx)

proc touch*[T](self: Ed[T], value: T, op_ctx = OperationContext()) =
  type O {.used.} = item_type(T)
  assert self.valid
  self.materialize_for_write(op_ctx)
  when T is O:
    mutate_and_touch(touch = true, op_ctx):
      self.tracked = value
  else:
    self.change_and_touch(value, true, op_ctx = op_ctx)

proc len*[T](self: Ed[T]): int =
  privileged
  assert self.valid
  self.touch_placeholder
  self.tracked.len

proc `+`*[O](self, other: Ed[set[O]]): set[O] =
  privileged
  self.tracked + other.tracked

proc `+=`*[T](self: Ed[T], value: T) =
  assert self.valid
  self.materialize_for_write
  self.change(value, true, op_ctx = OperationContext())

proc `+=`*[O](self: Ed[set[O]], value: O) =
  assert self.valid
  self.materialize_for_write
  self.change({value}, true, op_ctx = OperationContext())

proc `+=`*[T: seq](self: Ed[T], value: T.item_type) =
  assert self.valid
  self.add(value)

proc `+=`*[T, O](self: Ed[Table[T, O]], other: Table[T, O]) =
  assert self.valid
  self.materialize_for_write
  self.put_all(other, touch = false, op_ctx = OperationContext())

proc `-=`*[T](self: Ed[T], value: T) =
  assert self.valid
  self.materialize_for_write
  self.change(value, false, op_ctx = OperationContext())

proc `-=`*[T: set](self: Ed[T], value: T.item_type) =
  assert self.valid
  self.materialize_for_write
  self.change({value}, false, op_ctx = OperationContext())

proc `-=`*[T: seq](self: Ed[T], value: T.item_type) =
  assert self.valid
  self.materialize_for_write
  self.change(@[value], false, op_ctx = OperationContext())

proc `&=`*[T](self: Ed[T], value: T.item_type) =
  assert self.valid
  self.value = self.value & value

proc `==`*[T](a, b: Ed[T]): bool =
  privileged
  a.is_nil == b.is_nil and a.destroyed == b.destroyed and a.tracked == b.tracked and
    a.id == b.id

proc pause_changes*[T](self: Ed[T], eids: varargs[EID]) =
  ## Pause change callbacks. Pass specific EIDs or none to pause all.
  privileged
  assert self.valid
  if eids.len == 0:
    for eid in self.typed_body.changed_callbacks.keys:
      self.typed_body.paused_eids.pause_eid(eid)
  else:
    for eid in eids:
      self.typed_body.paused_eids.pause_eid(eid)

proc resume_changes*[T](self: Ed[T], eids: varargs[EID]) =
  ## Resume change callbacks. Pass specific EIDs or none to resume all.
  privileged
  assert self.valid
  if eids.len == 0:
    self.typed_body.paused_eids = @[]
  else:
    for eid in eids:
      self.typed_body.paused_eids.resume_eid(eid)

template pause_impl[T](self: Ed[T], eids: untyped, body: untyped) =
  privileged

  let previous = self.typed_body.paused_eids
  for eid in eids:
    self.typed_body.paused_eids.pause_eid(eid)
  try:
    body
  finally:
    self.typed_body.paused_eids = previous

template pause*[T](self: Ed[T], eids: varargs[EID], body: untyped) =
  mixin valid
  assert self.valid
  pause_impl(self, eids, body)

template pause*[T](self: Ed[T], body: untyped) =
  privileged
  mixin valid
  assert self.valid
  pause_impl(self, self.typed_body.changed_callbacks.keys, body)

proc destroy*[T](self: Ed[T], publish = true, op_ctx = OperationContext()) =
  ## Destroy the container and remove it from its context. `op_ctx` carries the
  ## source of the op that triggered this -- for a *received* DESTROY (re-broadcast
  ## by `change_receiver` so it relays past this hop) it's the upstream source, so
  ## the re-broadcast filters the contexts the op already visited and never echoes
  ## back to its origin. Empty (a local destroy) => just this context's id.
  log_defaults
  debug "destroying", unit = self.id, stack = get_stack_trace()
  assert self.valid
  self.untrack_all
  self.destroyed = true
  self.ctx.forget_body_bytes(self.body) # evictor accounting
  self.body.release_closures # break body self-captures (no cycle GC)
  self.ctx.objects[self.id] = nil
  self.ctx.objects_need_packing = true
  self.ctx.latest_op_id.del(self.id)  # drop own-op reconciliation state
  # Keep the ownership index tidy: drop ourselves from our owner's owned-set,
  # and drop any member index keyed under our own id (an ownerless OWNS_MEMBERS
  # collection indexes its members that way).
  if self.owner_id.len > 0 and self.owner_id in self.ctx.owned_by:
    self.ctx.owned_by[self.owner_id].excl(self.id)
  if self.id in self.ctx.owned_by:
    self.ctx.owned_by.del(self.id)

  if publish:
    # incl, not `+`/union: HashSet union instantiates `items(HashSet)` here, where
    # Ed's own `items` overloads shadow std/sets' and break the compile.
    var source = op_ctx.source
    source.add_source self.ctx.id
    self.publish_destroy OperationContext(source: source)

method destroy*(self: EdRef) {.base, gcsafe.}
  # Forward declaration: destroy_owned cascades into owned members through it.

proc set_owner*(ctx: EdContext, obj: EdRef, owner_id: string) =
  ## Attribute a standalone EdRef to `owner_id`, so `destroy_owned(owner_id)`
  ## tears it down (cascading through its own `destroy`). Unlike a container's
  ## baked-in, synced `owner_id`, this ownership isn't sent as data -- it's
  ## re-derived locally on each context, exactly like OWNS_MEMBERS membership
  ## (`type_registry`): call it wherever the ref is created/adopted, on every
  ## context, and the index lands the same everywhere with no extra sync.
  privileged
  # Index by the ref_pool key ("tid:id" -- `ref_id` in type_registry), matching
  # the OWNS_MEMBERS member index: destroy_owned's member pass resolves owned
  # ids through ctx.ref_pool, and a bare id never matches a pool key -- the ref
  # would silently escape the cascade (and leak everything *it* owns).
  ctx.owned_by.mget_or_put(owner_id, init_hash_set[string](2)).incl(
    $obj.type_id & ":" & obj.id
  )

proc destroy_owned*(
    ctx: EdContext, owner_id: string, source = HashSet[string].default
) =
  ## Destroy everything owned by `owner_id` (per the `owned_by` index). Two
  ## passes: first owned EdRef *members* (an OWNS_MEMBERS collection's children)
  ## -- cascaded through their `destroy` method while the containers they unlink
  ## themselves from are still alive -- then the owned containers, each firing
  ## its CLOSED, dropping from `ctx.objects`, and broadcasting DESTROY so
  ## replicas tear down their mirrors. Works in *any* context -- including one
  ## that didn't construct the object -- because ownership is synced, not derived
  ## from the constructing context. The owner's `lifetime.finish` handles its
  ## callbacks separately. Containers are type-erased here (`ref EdBase`), so
  ## they're destroyed via their `change_receiver` (the same path a received
  ## DESTROY takes); members are ref_pool keys, dispatched via `EdRef.destroy`.
  ## `source`: contexts that already know (a received destroy's), so the
  ## container DESTROYs aren't sent back to them.
  privileged
  private_access EdBase
  ctx.prune_dead_refs() # cursor safety before reading ref_pool entries
  if owner_id in ctx.owned_by:
    # Snapshot: each destroy excls itself from the set we're iterating.
    let owned = ctx.owned_by[owner_id]
    for id in owned:
      if id notin ctx.objects and id in ctx.ref_pool:
        let member = ctx.ref_pool[id].obj
        if not member.is_nil and member of EdRef and not EdRef(member).destroyed:
          EdRef(member).destroy()
    for id in owned:
      if id in ctx.objects and ?ctx.objects[id]:
        let obj = ctx.objects[id]
        if obj.ops != nil:
          obj.ops.change_receiver(
            obj, Message(kind: DESTROY), OperationContext(source: source)
          )
    ctx.owned_by.del(owner_id)

method destroy*(self: EdRef) {.base, gcsafe.} =
  ## Generic teardown for a registered ref: run its `on_destroy` listeners,
  ## finish its callback lifetime, send the destroy to every other context, tear
  ## down everything it owns -- containers, and owned members recursively --
  ## then latch `destroyed`. Subclasses override with their type-specific
  ## cleanup and call this last (enu: unlink from the parent, clear globals,
  ## then here). Safe to reach twice (an override's removal watchers can
  ## re-enter): listeners and the send happen only the first time.
  privileged
  # The context this ref lives in (stamped on ref_pool add). Fall back to
  # thread_ctx only for a ref that never entered a ref_pool -- i.e. created and
  # destroyed without ever being added to a collection, where it was minted on
  # the current thread anyway.
  let ctx = if self.ctx != nil: self.ctx else: Ed.thread_ctx
  let first = not self.destroyed
  var source = ref_destroy_source
  source.add_source ctx.id
  if first:
    self.run_destroy_listeners()
  if not self.lifetime.is_nil:
    self.lifetime.finish()
  # What's owned under this id belongs to a newer object if one has taken this
  # one's place here (a reload that reused the id) -- leave it to that object.
  let pool_key = $self.type_id & ":" & self.id
  let superseded =
    pool_key in ctx.ref_pool and
    ctx.ref_pool[pool_key].incarnation != self.incarnation
  # Before the owned teardown, so the destroy reaches the other contexts ahead
  # of the container DESTROYs: their listeners see the object whole, as ours
  # did. Each tears down its own copies; our container DESTROYs then find them
  # already gone.
  if first and not self.ctx.is_nil and not publish_ref_destroy_hook.is_nil:
    {.cast(gcsafe).}:
      publish_ref_destroy_hook(ctx, self, source)
  if not superseded:
    ctx.destroy_owned(self.id, source)
  self.destroyed = true

iterator items*[T](self: Ed[set[T]] | Ed[seq[T]]): T =
  privileged
  assert self.valid
  self.touch_placeholder
  for item in self.tracked.items:
    yield item

iterator items*[K, V](self: Ed[Table[K, V]]): Pair[K, V] =
  privileged
  assert self.valid
  self.touch_placeholder
  for key, value in self.tracked.pairs:
    yield Pair[K, V](key: key, value: value)

iterator pairs*[K, V](self: Ed[Table[K, V]]): (K, V) =
  privileged
  assert self.valid
  self.touch_placeholder
  for pair in self.tracked.pairs:
    yield pair
